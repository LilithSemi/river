import 'package:river/river.dart';
import 'package:river_hdl/src/core/exec.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// x2 on rc1-f comes from the register file like any other register.
///
/// The program reads x2 in the first cycle of an instruction, directly after
/// a write of x2, as the base of a load and of a store, and through c.mv,
/// whose one register read is a read of rs2. The step check is on, so the
/// step from the row bits must agree with the step each micro-op asks for.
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

String _memString(List<int> words) {
  final sb = StringBuffer('@0\n');
  for (final w in [...words, 0x13, 0x13]) {
    for (var b = 0; b < 4; b++) {
      sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return sb.toString();
}

void main() {
  setUp(() => ExecutionUnit.checkStep = true);
  tearDown(() => ExecutionUnit.checkStep = false);

  const program = [
    0x10000113, // addi x2, x0, 0x100
    0x00700193, // addi x3, x0, 7
    0x828E820A, // c.mv x4, x2 ; c.mv x5, x3
    0xFF010113, // addi x2, x2, -16
    0x00313423, // sd x3, 8(x2)
    0x00813303, // ld x6, 8(x2)
    0x0001838A, // c.mv x7, x2 ; c.nop
    0x00210433, // add x8, x2, x2
    0x00310113, // addi x2, x2, 3
    0x002104B3, // add x9, x2, x2
    0x8516850A, // c.mv x10, x2 ; c.mv x10, x5
    0x00010613, // addi x12, x2, 0
  ];

  for (final latency in [null, 1]) {
    test('x2 reads and c.mv, register file latency ${latency ?? 0}', () async {
      await Simulator.reset();
      await coreTest(
        _memString(program),
        {
          Register.x2: 0xF3,
          Register.x4: 0x100,
          Register.x5: 7,
          Register.x6: 7,
          Register.x7: 0xF0,
          Register.x8: 0x1E0,
          Register.x9: 0x1E6,
          Register.x10: 7,
          Register.x12: 0xF3,
        },
        _rc1f(latency),
        nextPc: program.length * 4,
      );
    }, timeout: Timeout(Duration(minutes: 15)));
  }
}
