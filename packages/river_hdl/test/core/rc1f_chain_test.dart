import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// An ALU instruction that ends in one row starts the next instruction in
/// its commit cycle. The next instruction reads its registers one cycle
/// before the write, so each read of the register just written must see
/// the new value.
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

int _r(int f7, int rs2, int rs1, int f3, int rd) =>
    (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x33;
int _i(int imm, int rs1, int f3, int rd, [int op = 0x13]) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
int _add(int rd, int a, int b) => _r(0, b, a, 0, rd);
int _sub(int rd, int a, int b) => _r(0x20, b, a, 0, rd);
int _xor(int rd, int a, int b) => _r(0, b, a, 4, rd);
int _or(int rd, int a, int b) => _r(0, b, a, 6, rd);
int _addi(int rd, int a, int imm) => _i(imm, a, 0, rd);
int _slli(int rd, int a, int sh) => _i(sh, a, 1, rd);
int _ld(int rd, int a, int imm) => _i(imm, a, 3, rd, 0x03);
int _sd(int rs2, int a, int imm) =>
    (((imm >> 5) & 0x7f) << 25) |
    (rs2 << 20) |
    (a << 15) |
    (3 << 12) |
    ((imm & 0x1f) << 7) |
    0x23;
int _beq(int a, int b, int off) =>
    (((off >> 12) & 1) << 31) |
    (((off >> 5) & 0x3f) << 25) |
    (b << 20) |
    (a << 15) |
    (((off >> 1) & 0xf) << 8) |
    (((off >> 11) & 1) << 7) |
    0x63;

String _mem(List<int> words) {
  final sb = StringBuffer('@0\n');
  for (final w in words) {
    for (var b = 0; b < 4; b++) {
      sb.write('${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ');
    }
  }
  return sb.toString();
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  // c.addi x13, 1 and c.mv x14, x13 in one word, c.add x14, x13 and c.nop
  // in the next.
  const cAddiMv = 0x8736 << 16 | 0x0685;
  const cAddNop = 0x0001 << 16 | 0x9736;

  final program = [
    _addi(1, 0, 5),
    _add(2, 1, 1),
    _add(3, 2, 1),
    _sub(4, 3, 2),
    _slli(5, 4, 3),
    _xor(6, 5, 3),
    _addi(6, 6, 1),
    _or(7, 6, 6),
    _sd(7, 0, 0x100),
    _ld(8, 0, 0x100),
    _add(9, 8, 7),
    _addi(10, 9, -1),
    _add(0, 10, 10),
    _add(11, 0, 10),
    _addi(12, 11, 1),
    _beq(12, 9, 8),
    _addi(12, 12, 100),
    _add(13, 12, 12),
    cAddiMv,
    cAddNop,
  ];

  for (final latency in <int?>[null, 1]) {
    test('each read after a write sees the new value, regfile latency '
        '$latency', () async {
      await coreTest(
        _mem(program),
        {
          Register.x1: 5,
          Register.x2: 10,
          Register.x3: 15,
          Register.x4: 5,
          Register.x5: 40,
          Register.x6: 40,
          Register.x7: 40,
          Register.x8: 40,
          Register.x9: 80,
          Register.x10: 79,
          Register.x11: 79,
          Register.x12: 80,
          Register.x13: 161,
          Register.x14: 322,
        },
        _rc1f(latency),
        nextPc: program.length * 4,
      );
    }, timeout: Timeout(Duration(minutes: 30)));
  }

  // The pc compare of the chain is a register. A compare of the next pc
  // from the cycle before the first cycle of an instruction stops most
  // chains, and this count finds that.
  test('each chain that the program can take comes', () async {
    Logic? chain;
    var chains = 0;
    await coreTest(
      _mem(program),
      {Register.x13: 161, Register.x14: 322},
      _rc1f(null),
      nextPc: program.length * 4,
      onCycle: (core, _) {
        chain ??= core.pipeline.subModules
            .firstWhere((m) => m.outputs.containsKey('chain'))
            .output('chain');
        if (chain!.value.toBool()) chains++;
      },
    );
    expect(chains, 15);
  }, timeout: Timeout(Duration(minutes: 30)));
}
