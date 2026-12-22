import 'dart:io';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../mmu/paged_bus_harness.dart';

/// Prints the cycles of each Sv39 walk of rc1-f, for each level of the
/// table. The tables are in the cacheable region, as they are on the SoC.
/// RIVER_MEM_LATENCY sets the cycles that the memory takes for a request.
final _latency =
    int.tryParse(Platform.environment['RIVER_MEM_LATENCY'] ?? '') ?? 8;

class _Walk {
  final bool fetch;
  // Cycles before the bus request and cycles of the request, for the levels
  // 2, 1, 0 and then the access.
  final wait = [0, 0, 0, 0];
  final bus = [0, 0, 0, 0];
  var busReads = 0;
  _Walk(this.fetch);
  int get total => wait.fold(0, (a, b) => a + b) + bus.fold(0, (a, b) => a + b);
}

void main() {
  tearDown(Simulator.reset);

  // The tables and the frames are on different lines of a 16 KiB data
  // cache, so they do not replace each other.
  const root = 0x80000;
  const mid = 0x81000;
  const last = 0x82000;
  const frame = 0x23000;
  const code = 0x27000;
  const pool = 0x400;

  // Data pages 1 and 2 have entries in one cache line. The entry of page 8
  // is in a second line. The code pages 16 and 17 are in a third line.
  final constants = <int, int>{
    10: 0x40001000,
    11: 0x40002000,
    12: 0x40008000,
    13: 0x40010000,
    14: 0x40011000,
    21: (8 << 60) | (1 << 44) | (root >> 12),
  };
  final program = <int>[
    for (final (i, reg) in constants.keys.indexed) rvLd(reg, 0, pool + 8 * i),
    rvCsrw(rvCsrSatp, 21),
    rvLd(5, 10, 0),
    rvLd(5, 11, 0),
    rvLd(5, 12, 0),
    rvJalr(1, 13, 0),
    rvJalr(1, 14, 0),
  ];
  final endPc = 4 * program.length;
  program.addAll([rvNop, rvNop, rvNop]);

  test('rc1-f walk cycles for each level', () async {
    final walks = <_Walk>[];
    _Walk? open;
    late Logic busActive, walking, walkLevel, cycR, arbState;
    var busReads = 0;
    final run = await runPaged(
      program,
      endPc,
      cacheable: 0x100000,
      latency: _latency,
      setup: (run) {
        for (final (i, value) in constants.values.indexed) {
          run.store64(pool + 8 * i, value);
        }
        run.store64(root, pagedLeaf(0, global: true));
        run.store64(root + 8, pagedPointer(mid));
        run.store64(mid, pagedPointer(last));
        for (final page in [1, 2, 8]) {
          run.store64(last + 8 * page, pagedLeaf(frame));
        }
        for (final page in [16, 17]) {
          run.store64(last + 8 * page, pagedLeaf(code));
        }
        run.loadWords(code, [rvJalr(0, 1, 0), rvNop]);
        run.onRead = (_) => busReads++;
      },
      built: (core) {
        final mmu = core.subModules.whereType<RiverMmu>().first;
        Logic find(String name) =>
            mmu.internalSignals.firstWhere((s) => s.name == name);
        busActive = find('busActive');
        walking = find('walking');
        walkLevel = find('walkLevel');
        cycR = find('cycR');
        arbState = find('arbState');
      },
      eachCycle: (_) {
        if (!busActive.value.isValid || !busActive.value.toBool()) {
          if (open != null) {
            open!.busReads = busReads - open!.busReads;
            walks.add(open!);
            open = null;
          }
          return;
        }
        final inWalk = walking.value.toBool();
        if (open == null) {
          if (!inWalk) return;
          open = _Walk(arbState.value.toInt() == 2)..busReads = busReads;
        }
        final slot = inWalk ? 2 - walkLevel.value.toInt() : 3;
        if (cycR.value.toBool()) {
          open!.bus[slot]++;
        } else {
          open!.wait[slot]++;
        }
      },
    );
    expect(run.reached, isTrue, reason: 'the program did not reach its end');
    for (final (i, w) in walks.indexed) {
      // ignore: avoid_print
      print(
        'RESULT walk $i ${w.fetch ? 'fetch' : 'data'} latency=$_latency: '
        'L2 ${w.wait[0]}+${w.bus[0]} L1 ${w.wait[1]}+${w.bus[1]} '
        'L0 ${w.wait[2]}+${w.bus[2]} access ${w.wait[3]}+${w.bus[3]} '
        'total ${w.total} cycles, ${w.busReads} bus reads',
      );
    }
    // The first fetch after the satp write walks to the gigabyte leaf of the
    // program. Then come three data walks and two fetch walks of 4 KiB pages.
    expect(walks.where((w) => !w.fetch).length, 3);
    expect(walks.where((w) => w.fetch).length, greaterThanOrEqualTo(3));
  }, timeout: Timeout(Duration(minutes: 20)));
}
