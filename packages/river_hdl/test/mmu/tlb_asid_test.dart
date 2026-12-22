import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'paged_bus_harness.dart';

/// Two address spaces with different identifiers in satp. Each maps the same
/// three virtual pages. Pages 1 and 2 have a different frame in each space
/// and page 3 is one global frame. The tables are outside the cacheable
/// region, so each table read of a walk is a read on the bus. A walk of a
/// test page is the only source of a read of a last level table.
void main() {
  tearDown(Simulator.reset);

  const rootA = 0x80000;
  const rootB = 0x81000;
  const midA = 0x82000;
  const midB = 0x83000;
  const lastA = 0x84000;
  const lastB = 0x85000;

  const frameA1 = 0x20000;
  const frameA2 = 0x21000;
  const frameB1 = 0x22000;
  const frameB2 = 0x23000;
  const frameG = 0x24000;
  const frameN = 0x25000;
  const results = 0x34000;

  const va1 = 0x40001000;
  const va2 = 0x40002000;
  const va3 = 0x40003000;

  const dataA1 = 0x1111111100000A01;
  const dataA2 = 0x1111111100000A02;
  const dataB1 = 0x2222222200000B01;
  const dataB2 = 0x2222222200000B02;
  const dataG = 0x3333333300000C03;
  const dataN = 0x4444444400000D01;

  int satp(int asid, int root) => (8 << 60) | (asid << 44) | (root >> 12);

  // The constants that the program loads before it turns paging on.
  const pool = 0x400;
  final constants = <int, int>{
    10: va1,
    11: va2,
    12: va3,
    20: results,
    21: satp(1, rootA),
    22: satp(2, rootB),
    23: satp(1, rootB),
    24: satp(3, rootB),
    25: lastB + 8,
    26: pagedLeaf(frameN),
    27: pagedLeaf(frameB1),
  };

  // Each step reads a page and stores the value in the result list.
  final expected = <int>[];
  final expectedWalks = <int>[];
  final program = <int>[
    for (final (i, reg) in constants.keys.indexed) rvLd(reg, 0, pool + 8 * i),
  ];
  var walks = 0;
  void step(int reg, int value, {required bool walk}) {
    program.addAll([rvLd(5, reg, 0), rvSd(5, 20, 0), rvAddi(20, 20, 8)]);
    if (walk) walks++;
    expected.add(value);
    expectedWalks.add(walks);
  }

  program.add(rvCsrw(rvCsrSatp, 21));
  step(10, dataA1, walk: true);
  step(12, dataG, walk: true);
  step(10, dataA1, walk: false);
  program.add(rvCsrw(rvCsrSatp, 22));
  step(11, dataB2, walk: true);
  // 4: a global page needs no walk in a second space.
  step(12, dataG, walk: false);
  program.add(rvCsrw(rvCsrSatp, 21));
  // 5: the entry of space A is still there after a visit to space B.
  step(10, dataA1, walk: false);
  program.add(rvCsrw(rvCsrSatp, 22));
  step(11, dataB2, walk: false);
  // 7: the entry of space A for the same page must not hit in space B.
  step(10, dataB1, walk: true);
  program.add(rvCsrw(rvCsrSatp, 21));
  step(10, dataA1, walk: true);
  step(11, dataA2, walk: true);
  // 10: the same identifier with a new root flushes, global entries too.
  program.add(rvCsrw(rvCsrSatp, 23));
  step(10, dataB1, walk: true);
  step(12, dataG, walk: true);
  // 12: a table write is not visible before sfence.vma, and is after it.
  program.add(rvSd(26, 25, 0));
  step(10, dataB1, walk: false);
  program.add(rvSfenceVma);
  step(10, dataN, walk: true);
  // 14: a mode change flushes. The table changes while paging is off.
  program.addAll([rvCsrw(rvCsrSatp, 0), rvSd(27, 25, 0)]);
  program.add(rvCsrw(rvCsrSatp, 23));
  step(10, dataB1, walk: true);
  step(12, dataG, walk: true);
  // 16: a new identifier with the same root keeps the global entry only.
  program.add(rvCsrw(rvCsrSatp, 24));
  step(10, dataB1, walk: true);
  step(12, dataG, walk: false);
  final endPc = 4 * program.length;
  program.addAll([rvNop, rvNop, rvNop]);

  test('identifier tags keep the entries of each address space', () async {
    expect(endPc, lessThan(pool));
    var lastReads = 0;
    final walksAtStore = <int>[];
    final run = await runPaged(
      program,
      endPc,
      maxCycles: 40000,
      setup: (run) {
        for (final (i, value) in constants.values.indexed) {
          run.store64(pool + 8 * i, value);
        }
        for (final (root, mid, last, f1, f2) in [
          (rootA, midA, lastA, frameA1, frameA2),
          (rootB, midB, lastB, frameB1, frameB2),
        ]) {
          // The first gigabyte holds the program, the frames and the tables.
          run.store64(root, pagedLeaf(0, global: true));
          run.store64(root + 8, pagedPointer(mid));
          run.store64(mid, pagedPointer(last));
          run.store64(last + 8, pagedLeaf(f1));
          run.store64(last + 16, pagedLeaf(f2));
          run.store64(last + 24, pagedLeaf(frameG, global: true));
        }
        run.store64(frameA1, dataA1);
        run.store64(frameA2, dataA2);
        run.store64(frameB1, dataB1);
        run.store64(frameB2, dataB2);
        run.store64(frameG, dataG);
        run.store64(frameN, dataN);
        run.onRead = (a) {
          if (a >= lastA && a < lastB + 0x1000) lastReads++;
        };
        run.onWrite = (a) {
          if (a >= results && a < results + 0x1000) {
            walksAtStore.add(lastReads);
          }
        };
      },
    );
    expect(run.reached, isTrue, reason: 'the program did not reach its end');
    for (final (i, value) in expected.indexed) {
      expect(run.word(results + 8 * i), value, reason: 'value of step $i');
    }
    expect(walksAtStore, expectedWalks, reason: 'walks before each step');
  }, timeout: Timeout(Duration(minutes: 20)));
}
