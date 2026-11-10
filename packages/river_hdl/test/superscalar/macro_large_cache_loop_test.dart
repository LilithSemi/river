import 'package:harbor/harbor.dart';
import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

void main() {
  tearDown(() async => Simulator.reset());

  int addi(int imm, int rs1, int rd) =>
      ((imm & 0xFFF) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
  int bne(int imm, int rs1, int rs2) =>
      (((imm >> 12) & 1) << 31) |
      (((imm >> 5) & 0x3F) << 25) |
      (rs2 << 20) |
      (rs1 << 15) |
      (1 << 12) |
      (((imm >> 1) & 0xF) << 8) |
      (((imm >> 11) & 1) << 7) |
      0x63;
  int iType(int imm, int rs1, int f3, int rd, int opcode) =>
      ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | opcode;
  int sType(int imm, int rs2, int rs1, int f3) =>
      (((imm >> 5) & 0x7F) << 25) |
      (rs2 << 20) |
      (rs1 << 15) |
      (f3 << 12) |
      ((imm & 0x1F) << 7) |
      0x23;
  String words(List<int> ws) {
    final s = StringBuffer('@0\n');
    for (final w in ws) {
      for (var b = 0; b < 4; b++) {
        s.write(((w >> (b * 8)) & 0xff).toRadixString(16).padLeft(2, '0'));
        s.write(' ');
      }
    }
    return '$s\n';
  }

  String bytes(List<int> values) {
    final s = StringBuffer('@0\n');
    for (final value in values) {
      s.write(value.toRadixString(16).padLeft(2, '0'));
      s.write(' ');
    }
    return '$s\n';
  }

  RiverCoreConfig macroConfig() {
    final macro = RiverCoreConfigV1.macro(
      clock: const HarborClockConfig(
        name: 'sysclk',
        rate: HarborFixedClockRate(33333333),
      ),
      interrupts: [],
      mmu: HarborMmuConfig(
        mxlen: RiscVMxlen.rv64,
        pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
        tlbLevels: const [],
        pmp: HarborPmpConfig.none,
        hasSupervisorUserMemory: true,
        hasMakeExecutableReadable: true,
      ),
    );
    expect(macro.l1cache!.i!.size, 4096);
    expect(macro.l1cache!.d!.size, 4096);
    return macro;
  }

  test(
    'RC1.ma 4KiB I/D cache predicted loop retires all three iterations',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      final code = words([
        addi(3, 0, 20),
        for (var k = 1; k <= 16; k++) addi(k, 0, k),
        addi(-1, 20, 20),
        bne(-68, 20, 0),
        ...List.filled(10, 0x00000013),
      ]);
      await coreTest(
        code,
        {for (var k = 1; k <= 16; k++) Register.values[k]: k, Register.x20: 0},
        macroConfig(),
        nextPc: 0x58,
        maxCycles: 1000,
      );
    },
  );

  test(
    'RC1.ma 4KiB caches preserve 64-bit load/store visibility',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      final program = words([
        0x800000B7, // lui x1,0x80000 -> ffffffff80000000
        iType(32, 1, 1, 1, 0x13), // slli x1,x1,32
        iType(32, 1, 5, 1, 0x13), // srli x1,x1,32 -> 0x0000000080000000
        iType(0, 1, 3, 2, 0x03), // ld x2,0(x1)
        iType(1, 2, 0, 3, 0x13), // addi x3,x2,1
        sType(8, 3, 1, 3), // sd x3,8(x1)
        iType(8, 1, 3, 4, 0x03), // ld x4,8(x1)
        ...List.filled(12, 0x00000013),
      ]);
      await coreTest(
        '$program@80000000\nf0 de bc 9a 78 56 34 12',
        {
          Register.x2: 0x123456789abcdef0,
          Register.x3: 0x123456789abcdef1,
          Register.x4: 0x123456789abcdef1,
        },
        macroConfig(),
        memStates: {0x80000008: 0x123456789abcdef1},
        nextPc: 0x1c,
        maxCycles: 100,
      );
    },
  );

  test(
    'RC1.ma c.jalr keeps PC+2 link aligned across cache refill',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      await coreTest(
        bytes([
          0x93, 0x02, 0x00, 0x01, // addi x5,x0,16
          0x13, 0x03, 0x10, 0x00, // addi x6,x0,1
          0x82, 0x92, // c.jalr x5 at PC8; x1 must become 10
          0x01, 0x00, // c.nop (return address)
          0x93, 0x03, 0x30, 0x06, // addi x7,x0,99 (skipped)
          0x13, 0x01, 0x70, 0x00, // addi x2,x0,7 at PC16, next line
        ]),
        {
          Register.x1: 10,
          Register.x2: 7,
          Register.x5: 16,
          Register.x6: 1,
          Register.x7: 0,
        },
        macroConfig(),
        nextPc: 20,
        maxCycles: 100,
      );
    },
  );
}
