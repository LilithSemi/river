import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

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

void main() {
  tearDown(Simulator.reset);
  test('buffered stages flush on a trap and return to mepc', () async {
    await coreTest(
      _memString({
        0: 0x08000293,
        4: 0x30529073,
        8: 0x00000073,
        12: 0x04200613,
        16: 0x0900006f,
        20: 0x06300193,
        0x80: 0x34102373,
        0x84: 0x342023f3,
        0x88: 0x00430313,
        0x8c: 0x34131073,
        0x90: 0x30200073,
        0xa0: 0x09900593,
        0xa4: 0x00000013,
      }),
      {
        Register.x3: 0,
        Register.x6: 12,
        Register.x7: 11,
        Register.x12: 0x42,
        Register.x11: 0x99,
      },
      _rc1f(),
      initRegisters: {Register.x3: 0},
      nextPc: 0xa8,
      maxCycles: 6000,
      memLatency: 3,
    );
  }, timeout: Timeout(Duration(minutes: 20)));
  for (final delay in [0, 5]) {
    test(
      'buffered fetch preserves dependencies and redirects, memory delay $delay',
      () async {
        await coreTest(
          _memString({
            0: 0x00700093,
            4: 0x00508113,
            8: 0x00108463,
            12: 0x06300193,
            16: 0x00010085,
            20: 0x00008213,
            24: 0x0080006f,
            28: 0x04d00193,
            32: 0x09900593,
            36: 0x13,
          }),
          {
            Register.x1: 8,
            Register.x2: 12,
            Register.x3: 0,
            Register.x4: 8,
            Register.x11: 0x99,
          },
          _rc1f(),
          initRegisters: {Register.x3: 0},
          nextPc: 40,
          maxCycles: 6000,
          memLatency: delay,
        );
      },
      timeout: Timeout(Duration(minutes: 20)),
    );
  }
}
