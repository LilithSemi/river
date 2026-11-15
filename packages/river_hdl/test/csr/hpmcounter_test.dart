import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// The performance counters.
///
/// River had mcycle and minstret and nothing else, so a high cycles per
/// instruction could not be attributed. Silicon read 43.6 cycles per
/// instruction with no idle time, and the counters below say how much of that
/// is the caches.
///
/// Each case runs in M-mode, where every mhpm CSR is legal.
/// The physical caches only answer an address that a PMA region marks
/// cacheable, and executable for a fetch. The default config has no regions, so
/// every access bypasses both caches and no cache event ever fires. The test
/// program runs from 0, so the region has to cover it.
RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  interrupts: [],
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

// One contiguous block from @0, with nop in every gap.
String _memString(Map<int, int> words) {
  const nop = 0x00000013;
  final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
  final sb = StringBuffer('@0\n');
  for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
    final w = words[addr] ?? nop;
    for (var b = 0; b < 4; b++) {
      sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return sb.toString();
}

void main() {
  test('a counter advances for the event its mhpmevent selects', () async {
    await Simulator.reset();
    final program = <int, int>{
      // addi x5, x0, 2        select icacheAccess
      0x00: 0x00200293,
      // csrw mhpmevent3, x5
      0x04: 0x32329073,
      // csrr x12, mhpmevent3   the selector stuck, so a stuck counter below
      //                        is the counting path and not the write path
      0x08: 0x32302673,
      0x0c: 0x00000013,
      // csrr x6, mhpmcounter3
      0x10: 0xB0302373,
      0x14: 0x00000013,
      0x18: 0x00000013,
      0x1c: 0x00000013,
      // csrr x8, mhpmcounter3
      0x20: 0xB0302473,
      // sltu x7, x6, x8       later read is greater
      0x24: 0x008333B3,
      // addi x11, x0, 0x99    the program ran
      0x28: 0x09900593,
      0x2c: 0x00000013,
    };
    await coreTest(
      _memString(program),
      {Register.x12: 2, Register.x7: 1, Register.x11: 0x99},
      _rc1f(),
      nextPc: 0x30,
    );
  }, timeout: Timeout(Duration(minutes: 10)));

  test('a counter that does not exist reads zero and does not trap', () async {
    await Simulator.reset();
    // rc1-f builds four counters, so mhpmcounter7 upwards is absent. A read
    // must answer zero, because software probes the whole range to find how
    // many counters a part has.
    final program = <int, int>{
      // csrr x6, mhpmcounter31   (0xB1F)
      0x00: 0xB1F02373,
      // csrr x8, mhpmcounter7    (0xB07)
      0x04: 0xB0702473,
      // sltiu x7, x6, 1          x7 = 1 when the read was zero
      0x08: 0x00133393,
      // sltiu x10, x8, 1
      0x0c: 0x00143513,
      // addi x11, x0, 0x99
      0x10: 0x09900593,
      0x14: 0x00000013,
    };
    await coreTest(
      _memString(program),
      {Register.x7: 1, Register.x10: 1, Register.x11: 0x99},
      _rc1f(),
      nextPc: 0x18,
    );
  }, timeout: Timeout(Duration(minutes: 10)));

  test('mcountinhibit stops mcycle and leaves its value', () async {
    await Simulator.reset();
    final program = <int, int>{
      // addi x5, x0, 1        bit 0 holds mcycle
      0x00: 0x00100293,
      // csrw mcountinhibit, x5   (0x320)
      0x04: 0x32029073,
      // csrr x6, mcycle
      0x08: 0xB0002373,
      0x0c: 0x00000013,
      0x10: 0x00000013,
      0x14: 0x00000013,
      // csrr x8, mcycle
      0x18: 0xB0002473,
      // sltu x7, x6, x8       stays 0 while inhibited
      0x1c: 0x008333B3,
      // sltu x13, x0, x6      the counter held a value before the inhibit, so
      //                       x7 of 0 cannot come from a dead counter
      0x20: 0x006036B3,
      // addi x11, x0, 0x99
      0x24: 0x09900593,
      0x28: 0x00000013,
    };
    await coreTest(
      _memString(program),
      {Register.x7: 0, Register.x13: 1, Register.x11: 0x99},
      _rc1f(),
      nextPc: 0x2c,
    );
  }, timeout: Timeout(Duration(minutes: 10)));
}
