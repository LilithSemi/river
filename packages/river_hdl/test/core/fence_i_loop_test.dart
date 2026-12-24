import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

const _mmu = HarborMmuConfig(
  pma: HarborPmaConfig(regions: [HarborPmaRegion(start: 0, size: 0x10000)]),
  mxlen: RiscVMxlen.rv64,
  pagingModes: [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
);

const _clk = HarborClockConfig(
  name: 'test',
  rate: HarborFixedClockRate(12000000),
);

const _data = 0xc000;

int _jal(int offset) =>
    ((offset >> 20) & 1) << 31 |
    ((offset >> 1) & 0x3ff) << 21 |
    ((offset >> 11) & 1) << 20 |
    ((offset >> 12) & 0xff) << 12 |
    0x6f;

/// The descriptor write in the Weir network poll: three stores, a fence, the
/// store that hands the descriptor over, `fence.i`, and a load back. The loop
/// starts at [loop], so the low address bits match a Weir build.
String _program(int loop) {
  final bytes = List<int>.filled(_data + 0x10, 0);
  void put(int addr, int value) {
    for (var b = 0; b < 4; b++) {
      bytes[addr + b] = (value >> (8 * b)) & 0xFF;
    }
  }

  put(0, _jal(loop));
  final body = [
    0x00552023, // sw x5, 0(x10)
    0x00052223, // sw x0, 4(x10)
    0x00052623, // sw x0, 12(x10)
    0x0330000f, // fence rw, rw
    0x01652423, // sw x22, 8(x10)
    0x0000100f, // fence.i
    0x00852003, // lw x0, 8(x10)
    0x00130313, // addi x6, x6, 1
    0xFE7340E3, // blt x6, x7, loop
    0x00000013, // nop
  ];
  for (var i = 0; i < body.length; i++) {
    put(loop + 4 * i, body[i]);
  }
  final sb = StringBuffer('@0\n');
  for (final b in bytes) {
    sb.write('${b.toRadixString(16).padLeft(2, '0')} ');
  }
  return '${sb.toString().trimRight()}\n';
}

void main() {
  tearDown(Simulator.reset);

  for (final loop in [0xb302, 0xb306, 0xb30a, 0xb312]) {
    for (final memLatency in [0, 5]) {
      test('rc1-f runs fence.i at ${(loop + 20).toRadixString(16)}, '
          'memory latency $memLatency', () async {
        await coreTest(
          _program(loop),
          {Register.x6: 4, Register.x22: 0x80000000},
          RiverCoreConfigV1.full(
            mmu: _mmu,
            interrupts: [],
            clock: _clk,
            resetVector: 0,
          ),
          initRegisters: {
            Register.x5: 0x1234,
            Register.x7: 4,
            Register.x10: _data,
            Register.x22: 0x80000000,
          },
          nextPc: loop + 36,
          memLatency: memLatency,
          maxCycles: 40000,
        );
      }, timeout: const Timeout(Duration(minutes: 30)));
    }
  }
}
