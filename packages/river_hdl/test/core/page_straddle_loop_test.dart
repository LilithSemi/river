import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

HarborMmuConfig _mmu({bool cached = false}) => HarborMmuConfig(
  pma: cached
      ? const HarborPmaConfig(
          regions: [HarborPmaRegion(start: 0, size: 0x10000)],
        )
      : const HarborPmaConfig(),
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
);

const _clk = HarborClockConfig(
  name: 'test',
  rate: HarborFixedClockRate(12000000),
);

/// A loop whose `sltiu` starts at 0xffe, so it lies across a 4 KiB edge.
/// The sequence is the one around the edge in the Weir build that stops the
/// hart: two loads, a compressed move, the `sltiu`, a compressed add and a
/// branch back.
String _program() {
  final bytes = List<int>.filled(0x2008, 0);
  void put(int addr, int value, int size) {
    for (var b = 0; b < size; b++) {
      bytes[addr + b] = (value >> (8 * b)) & 0xFF;
    }
  }

  put(0x000, 0x7F10006F, 4); // jal x0, 0xff0
  put(0xff0, 0x00130313, 4); // addi x6, x6, 1
  put(0xff4, 0x00022503, 4); // lw x10, 0(x4)
  put(0xff8, 0x00422583, 4); // lw x11, 4(x4)
  put(0xffc, 0x862A, 2); // c.mv x12, x10
  put(0xffe, 0x0015B613, 4); // sltiu x12, x11, 1
  put(0x1002, 0x95B2, 2); // c.add x11, x12
  put(0x1004, 0xFE7346E3, 4); // blt x6, x7, 0xff0
  put(0x1008, 0x00000013, 4); // nop
  put(0x2000, 5, 4);
  put(0x2004, 7, 4);
  final sb = StringBuffer('@0\n');
  for (final b in bytes) {
    sb.write('${b.toRadixString(16).padLeft(2, '0')} ');
  }
  return '${sb.toString().trimRight()}\n';
}

void main() {
  tearDown(Simulator.reset);

  for (final (cached, memLatency) in [(true, 0), (true, 5)]) {
    test('rc1-f runs a loop across a page edge, L1 $cached, '
        'memory latency $memLatency', () async {
      await coreTest(
        _program(),
        {Register.x6: 20, Register.x11: 7, Register.x12: 0},
        RiverCoreConfigV1.full(
          mmu: _mmu(cached: cached),
          interrupts: [],
          clock: _clk,
          resetVector: 0,
        ),
        initRegisters: {Register.x4: 0x2000, Register.x7: 20},
        nextPc: 0x1008,
        memLatency: memLatency,
        maxCycles: 40000,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}
