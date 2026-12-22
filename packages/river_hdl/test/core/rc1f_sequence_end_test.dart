import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// rc1-f ends an instruction in the step of its last microcode row and has no
/// row for the step to the next sequential instruction. These cases check the
/// values that depend on the pc and on the order of the last steps: auipc,
/// the link of each jump, both branch directions, an operation with no rows,
/// and a CSR write that keeps the fetch buffer.
RiverCoreConfig _rc1f(int? regfileReadLatency) => RiverCoreConfigV1.full(
  interrupts: [],
  regfileReadLatency: regfileReadLatency,
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
    pma: const HarborPmaConfig(
      regions: [HarborPmaRegion(start: 0, size: 0x10000)],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

class _Program {
  final bytes = <int>[];

  int get pc => bytes.length;

  void w32(int w) {
    for (var b = 0; b < 4; b++) {
      bytes.add((w >> (8 * b)) & 0xff);
    }
  }

  void w16(int w) {
    bytes
      ..add(w & 0xff)
      ..add((w >> 8) & 0xff);
  }

  String memString() {
    final sb = StringBuffer('@0\n');
    for (final b in [...bytes, 0x13, 0, 0, 0, 0x13, 0, 0, 0]) {
      sb.write('${b.toRadixString(16).padLeft(2, '0')} ');
    }
    return sb.toString();
  }
}

void main() {
  for (final latency in [null, 1]) {
    test('pc values and last steps, regfile latency $latency', () async {
      await Simulator.reset();
      final p = _Program()
        ..w32(0x00000297) // 00 auipc x5, 0
        ..w32(0x00001317) // 04 auipc x6, 1
        ..w32(0x008000EF) // 08 jal x1, +8
        ..w32(0x07F00393) // 0c addi x7, x0, 0x7f (not run)
        ..w32(0x01C00513) // 10 addi x10, x0, 0x1c
        ..w32(0x000501E7) // 14 jalr x3, 0(x10)
        ..w32(0x07F00393) // 18 addi x7, x0, 0x7f (not run)
        ..w16(0x0001) //     1c c.nop
        ..w16(0x0605) //     1e c.addi x12, 1
        ..w32(0x02A00513) // 20 addi x10, x0, 0x2a
        ..w16(0x9502) //     24 c.jalr x10
        ..w16(0x0605) //     26 c.addi x12, 1 (not run)
        ..w16(0x0605) //     28 c.addi x12, 1 (not run)
        ..w16(0x0001) //     2a c.nop
        ..w32(0x00000463) // 2c beq x0, x0, +8
        ..w32(0x07F00393) // 30 addi x7, x0, 0x7f (not run)
        ..w32(0x00001463) // 34 bne x0, x0, +8
        ..w32(0x00500693) // 38 addi x13, x0, 5
        ..w32(0x34069773) // 3c csrrw x14, mscratch, x13
        ..w32(0x340017F3) // 40 csrrw x15, mscratch, x0
        ..w32(0x00000817) // 44 auipc x16, 0
        ..w32(0x10500073) // 48 wfi
        ..w32(0x123458B7) // 4c lui x17, 0x12345
        ..w32(0x09900593); // 50 addi x11, x0, 0x99
      await coreTest(
        p.memString(),
        {
          Register.x5: 0,
          Register.x6: 0x1004,
          Register.x1: 0x26,
          Register.x3: 0x18,
          Register.x7: 0,
          Register.x10: 0x2a,
          Register.x12: 1,
          Register.x13: 5,
          Register.x14: 0,
          Register.x15: 5,
          Register.x16: 0x44,
          Register.x17: 0x12345000,
          Register.x11: 0x99,
        },
        _rc1f(latency),
        nextPc: p.pc,
        maxCycles: 4000,
      );
    }, timeout: Timeout(Duration(minutes: 20)));
  }
}
