import 'package:harbor/harbor.dart';
import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import '../matrix_encoders.dart';

// Signed divide and remainder with the Xilinx negate structure, where the
// divider takes raw operands and negates them after the operand registers.
const _intMin = -0x8000000000000000;

String _memString(List<int> words) {
  final sb = StringBuffer('@0\n');
  for (final w in words) {
    for (var b = 0; b < 4; b++) {
      sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return '${sb.toString().trimRight()}\n';
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('rc1-f prefix negate: signed and unsigned div/rem results', () async {
    final program = <int>[
      iimm(-100, 0, 0x0, 1), // li   x1, -100
      iimm(7, 0, 0x0, 2), // li   x2, 7
      iimm(100, 0, 0x0, 3), // li   x3, 100
      iimm(-7, 0, 0x0, 4), // li   x4, -7
      iimm(1, 0, 0x0, 5), // li   x5, 1
      iimm(63, 5, 0x1, 5), // slli x5, x5, 63
      iimm(-1, 0, 0x0, 6), // li   x6, -1
      iimm(5, 0, 0x0, 7), // li   x7, 5
      rtype(0x01, 2, 1, 0x4, 10), // div   x10, x1, x2
      rtype(0x01, 2, 1, 0x6, 11), // rem   x11, x1, x2
      rtype(0x01, 2, 1, 0x5, 12), // divu  x12, x1, x2
      rtype(0x01, 4, 3, 0x4, 13), // div   x13, x3, x4
      rtype(0x01, 4, 3, 0x6, 14), // rem   x14, x3, x4
      rtype(0x01, 6, 5, 0x4, 15), // div   x15, x5, x6
      rtype(0x01, 6, 5, 0x6, 16), // rem   x16, x5, x6
      rtype(0x01, 0, 7, 0x4, 17), // div   x17, x7, x0
      rtype(0x01, 0, 7, 0x6, 18), // rem   x18, x7, x0
      rtypeW(0x01, 2, 1, 0x4, 19), // divw  x19, x1, x2
      rtypeW(0x01, 2, 1, 0x7, 20), // remuw x20, x1, x2
      rtypeW(0x01, 2, 1, 0x5, 21), // divuw x21, x1, x2
      nop,
    ];
    final divu = (BigInt.two.pow(64) - BigInt.from(100)) ~/ BigInt.from(7);
    await coreTest(
      _memString(program),
      {
        Register.x10: -14,
        Register.x11: -2,
        Register.x12: divu.toSigned(64).toInt(),
        Register.x13: -14,
        Register.x14: 2,
        Register.x15: _intMin,
        Register.x16: 0,
        Register.x17: -1,
        Register.x18: 5,
        Register.x19: -14,
        Register.x20: 2,
        Register.x21: 0xFFFFFF9C ~/ 7,
      },
      RiverCoreConfigV1.full(
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv64,
          pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
          hasSupervisorUserMemory: true,
          hasMakeExecutableReadable: true,
        ),
        interrupts: [],
        clock: const HarborClockConfig(
          name: 'test',
          rate: HarborFixedClockRate(12000000),
        ),
        resetVector: 0,
      ),
      nextPc: program.length * 4,
      prefixNegate: true,
    );
  }, timeout: Timeout(Duration(minutes: 20)));
}
