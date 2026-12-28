import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'paged_bus_harness.dart';

/// The page tables are in the cacheable region, so the walker of rc1-f reads
/// them through the data cache. The program changes a table entry with a
/// store, and the walker must see the entry that the store wrote.
void main() {
  tearDown(Simulator.reset);

  const root = 0x80000;
  const mid = 0x81000;
  const last = 0x82000;
  const frame1 = 0x23000;
  const frame2 = 0x24000;
  const frame3 = 0x25000;
  const results = 0x34000;
  const pool = 0x400;

  const data1 = 0x1111111100000001;
  const data2 = 0x2222222200000002;
  const data3 = 0x3333333300000003;

  final constants = <int, int>{
    10: 0x40001000,
    13: 0x40003000,
    20: results,
    21: (8 << 60) | (1 << 44) | (root >> 12),
    25: last + 8,
    26: pagedLeaf(frame2),
  };
  final expected = <int>[];
  final program = <int>[
    for (final (i, reg) in constants.keys.indexed) rvLd(reg, 0, pool + 8 * i),
    rvCsrw(rvCsrSatp, 21),
  ];
  void step(int reg, int value) {
    program.addAll([rvLd(5, reg, 0), rvSd(5, 20, 0), rvAddi(20, 20, 8)]);
    expected.add(value);
  }

  step(10, data1);
  // 1: the entry of this page is on the line that the walk before read.
  step(13, data3);
  // 2: a store to an entry, then a walk through it.
  program.addAll([rvSd(26, 25, 0), rvSfenceVma]);
  step(10, data2);
  final endPc = 4 * program.length;
  program.addAll([rvNop, rvNop, rvNop]);

  test('the walker sees the table write of the program', () async {
    expect(endPc, lessThan(pool));
    var tableReads = 0;
    final readsAtStore = <int>[];
    final run = await runPaged(
      program,
      endPc,
      cacheable: 0x100000,
      maxCycles: 40000,
      setup: (run) {
        for (final (i, value) in constants.values.indexed) {
          run.store64(pool + 8 * i, value);
        }
        run.store64(root, pagedLeaf(0, global: true));
        run.store64(root + 8, pagedPointer(mid));
        run.store64(mid, pagedPointer(last));
        run.store64(last + 8, pagedLeaf(frame1));
        run.store64(last + 24, pagedLeaf(frame3));
        run.store64(frame1, data1);
        run.store64(frame2, data2);
        run.store64(frame3, data3);
        run.onRead = (a) {
          if (a >= root && a < last + 0x1000) tableReads++;
        };
        run.onWrite = (a) {
          if (a >= results && a < results + 0x1000) {
            readsAtStore.add(tableReads);
          }
        };
      },
    );
    expect(run.reached, isTrue, reason: 'the program did not reach its end');
    for (final (i, value) in expected.indexed) {
      expect(run.word(results + 8 * i), value, reason: 'value of step $i');
    }
    expect(
      readsAtStore[1] - readsAtStore[0],
      0,
      reason: 'a walk with each table line in the cache reads no memory',
    );
  }, timeout: Timeout(Duration(minutes: 20)));
}
