import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// What a microcode step costs, as a regression guard.
///
/// Three instructions with known step counts run as straight-line blocks under
/// mcycle. A three-point fit over the measured cycles gives 1.64 cycles per
/// microcode step and 20.71 cycles that do not scale with steps, the latter
/// being the serialized fetch and decode. The fit holds to 0.2 cycles:
///
///     steps  measured  fit
///       2      24.06   23.99     lui
///       4      27.06   27.28     addi
///       5      29.06   28.92     add
///
/// Each case here is one-sided: the block must finish inside a bound a little
/// above what it measures today, so a change that makes an instruction slower
/// fails and a change that makes it faster does not. The program computes the
/// comparison itself, because the harness only checks register equality.
///
/// To re-read the actual counts, set a bound of 1 and the failure prints x7.
RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
    // Without a cacheable executable region the physical L1s are bypassed for
    // every access, which changes what this measures.
    pma: const HarborPmaConfig(
      regions: [HarborPmaRegion(start: 0, size: 0x10000)],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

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

/// mcycle around [blockLen] copies of [instr], then `x8 = elapsed < bound`.
({Map<int, int> program, int endPc}) _build(
  int instr,
  int blockLen,
  int sltiuBound,
) {
  final p = <int, int>{};
  var a = 0;
  p[a] = 0xB00022F3; // csrr x5, mcycle
  a += 4;
  for (var i = 0; i < blockLen; i++) {
    p[a] = instr;
    a += 4;
  }
  p[a] = 0xB0002373; // csrr x6, mcycle
  a += 4;
  p[a] = 0x405303B3; // sub x7, x6, x5
  a += 4;
  p[a] = sltiuBound; // sltiu x8, x7, bound
  a += 4;
  p[a] = 0x09900593; // addi x11, x0, 0x99
  a += 4;
  p[a] = 0x00000013;
  a += 4;
  return (program: p, endPc: a);
}

void main() {
  const block = 48;

  Future<void> guard(int instr, int sltiuBound) async {
    await Simulator.reset();
    final b = _build(instr, block, sltiuBound);
    await coreTest(
      _memString(b.program),
      {Register.x8: 1, Register.x11: 0x99},
      _rc1f(),
      nextPc: b.endPc,
    );
  }

  // lui is 2 microcode steps. Measured 1155 cycles for 48, bound 1300.
  test('lui, 2 steps, stays under 1300 cycles for 48', () async {
    await guard(0x00000037, 0x5143B413);
  }, timeout: Timeout(Duration(minutes: 15)));

  // addi is 4 steps. Measured 1299, bound 1450.
  test('addi, 4 steps, stays under 1450 cycles for 48', () async {
    await guard(0x00000093, 0x5AA3B413);
  }, timeout: Timeout(Duration(minutes: 15)));

  // add is 5 steps. Measured 1395, bound 1550.
  test('add, 5 steps, stays under 1550 cycles for 48', () async {
    await guard(0x003100B3, 0x60E3B413);
  }, timeout: Timeout(Duration(minutes: 15)));
}
