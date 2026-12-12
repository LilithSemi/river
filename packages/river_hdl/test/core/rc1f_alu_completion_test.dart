import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

void main() {
  tearDown(Simulator.reset);
  test('rc1-f retires every multiply and divide form', () async {
    final unsigned64 = (BigInt.one << 64) - BigInt.from(17);
    final cases = <(int, int, int)>[
      (0x33, 0, -85),
      (0x33, 1, -1),
      (0x33, 2, -1),
      (0x33, 3, 4),
      (0x33, 4, -3),
      (0x33, 5, (unsigned64 ~/ BigInt.from(5)).toInt()),
      (0x33, 6, -2),
      (0x33, 7, 4),
      (0x3b, 0, -85),
      (0x3b, 4, -3),
      (0x3b, 5, 858993455),
      (0x3b, 6, -2),
      (0x3b, 7, 4),
    ];
    final words = [
      0xfef00093,
      0x00500113,
      for (final (i, c) in cases.indexed)
        (1 << 25) |
            (2 << 20) |
            (1 << 15) |
            (c.$2 << 12) |
            ((i + 3) << 7) |
            c.$1,
      0x00208833,
      0x00000013,
      0x00000013,
    ];
    final bytes = [
      for (final word in words)
        for (var b = 0; b < 4; b++)
          ((word >> (8 * b)) & 255).toRadixString(16).padLeft(2, '0'),
    ].join(' ');
    await coreTest(
      '@0\n$bytes',
      {
        Register.x1: -17,
        Register.x2: 5,
        for (final (i, c) in cases.indexed) Register.values[i + 3]: c.$3,
        Register.x16: -12,
      },
      RiverCoreConfigV1.full(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv64,
          pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
          pma: const HarborPmaConfig(
            regions: [HarborPmaRegion(start: 0, size: 0x10000)],
          ),
        ),
        clock: const HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(60000000),
        ),
      ),
      nextPc: (words.length - 1) * 4,
      maxCycles: 10000,
      memLatency: 3,
    );
  }, timeout: Timeout(Duration(minutes: 20)));
}
