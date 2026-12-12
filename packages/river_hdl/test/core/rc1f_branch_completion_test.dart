import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

int _branch(int funct3, int rs1, int rs2, int offset) =>
    (((offset >> 12) & 1) << 31) |
    (((offset >> 5) & 0x3f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (funct3 << 12) |
    (((offset >> 1) & 0xf) << 8) |
    (((offset >> 11) & 1) << 7) |
    0x63;

void main() {
  tearDown(Simulator.reset);
  test('rc1-f branches after division and through a backward loop', () async {
    final words = [
      0xfef00093, // addi x1, x0, -17
      0x00500113, // addi x2, x0, 5
      0x0220c1b3, // div x3, x1, x2
      _branch(4, 3, 0, 8), // blt x3, x0: taken
      0x06300213, // skipped x4 write
      0x00300293, // addi x5, x0, 3
      0x00000313, // addi x6, x0, 0
      0x00130313, // loop: addi x6, x6, 1
      0xfff28293, // addi x5, x5, -1
      _branch(1, 5, 0, -8), // taken twice, then fall through
      _branch(0, 6, 2, 8), // beq x6, x2: not taken
      0x02a00393, // addi x7, x0, 42
      _branch(7, 1, 2, 8), // bgeu x1, x2: taken
      0x06300413, // skipped x8 write
      _branch(4, 1, 2, 8), // blt x1, x2: taken
      0x06300493, // skipped x9 write
      0x05500513, // addi x10, x0, 85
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
        Register.x3: -3,
        Register.x4: 0,
        Register.x5: 0,
        Register.x6: 3,
        Register.x7: 42,
        Register.x8: 0,
        Register.x9: 0,
        Register.x10: 85,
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
      initRegisters: {Register.x4: 0, Register.x8: 0, Register.x9: 0},
      nextPc: words.length * 4,
      maxCycles: 10000,
      memLatency: 5,
    );
  }, timeout: Timeout(Duration(minutes: 20)));
}
