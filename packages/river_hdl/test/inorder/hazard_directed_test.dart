import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import '../matrix_configs.dart';
import '../matrix_encoders.dart';
import '../matrix_harness.dart';

/// Directed hazard programs on the five stage build. The emulator gives the
/// golden for each cell.

const _r = Register.values;
List<Register> _regs(int from, int to) => [
  for (var i = from; i <= to; i++) _r[i],
];

const _fenceI = 0x0000100F;
const _mtvec = 0x305, _mepc = 0x341, _mcause = 0x342, _mtval = 0x343;

/// A cell that ends with a nop after [body].
MatrixCell _cell(
  String name,
  List<int> body, {
  Map<Register, int> seed = const {},
  Map<int, List<int>> dataMem = const {},
  List<Register> checkRegs = const [],
  List<int> checkMem = const [],
  Map<Register, Set<int>> anyOf = const {},
}) => MatrixCell(
  name,
  [...body, nop],
  seed: {Register.x10: 0x2000, ...seed},
  dataMem: dataMem,
  checkRegs: checkRegs,
  checkMem: checkMem,
  nextPc: body.length * 4,
  anyOf: anyOf,
);

MatrixCell _aluChains() => _cell('dependent alu chains', [
  iimm(1, 0, 0, 5), // addi x5, x0, 1
  rtype(0, 5, 5, 0, 6), // add x6, x5, x5
  rtype(0, 5, 6, 0, 7), // add x7, x6, x5
  rtype(0x20, 6, 7, 0, 8), // sub x8, x7, x6
  rtype(0, 7, 8, 4, 9), // xor x9, x8, x7
  iimm(3, 9, 1, 11), // slli x11, x9, 3
  rtype(0, 11, 11, 0, 12), // add x12, x11, x11
  iimm(7, 5, 0, 13), // addi x13, x5, 7
  nop,
  rtype(0, 5, 13, 0, 14), // add x14, x13, x5
  iimm(1, 14, 0, 15), // addi x15, x14, 1
  nop,
  nop,
  rtype(0, 14, 15, 0, 16), // add x16, x15, x14
  rtype(0, 15, 16, 0, 17), // add x17, x16, x15
  iimm(9, 5, 0, 0), // addi x0, x5, 9
  rtype(0, 5, 0, 0, 18), // add x18, x0, x5
  iimm(1, 0, 0, 19), // addi x19, x0, 1
  iimm(2, 0, 0, 19), // addi x19, x0, 2
  rtype(0, 19, 19, 0, 20), // add x20, x19, x19
  lui(0x12345, 21),
  iimm(0x678, 21, 0, 21), // addi x21, x21, 0x678
  auipc(0, 22),
  rtype(0, 21, 22, 0, 22), // add x22, x22, x21
  iimmW(-1, 5, 0, 23), // addiw x23, x5, -1
  rtypeW(0, 23, 6, 0, 24), // addw x24, x6, x23
  rtype(0, 6, 5, 3, 25), // sltu x25, x5, x6
], checkRegs: _regs(5, 25));

MatrixCell _loadUse() {
  final body = <int>[
    load(0, 10, 3, 6), // ld x6, 0(x10)
    rtype(0, 6, 6, 0, 7), // add x7, x6, x6
    load(8, 10, 3, 8), // ld x8, 8(x10)
    nop,
    rtype(0, 8, 8, 0, 9), // add x9, x8, x8
    load(16, 10, 2, 11), // lw x11, 16(x10)
    iimm(1, 11, 0, 12), // addi x12, x11, 1
    load(24, 10, 3, 13), // ld x13, 24(x10)
    load(0, 13, 3, 14), // ld x14, 0(x13)
    load(1, 13, 4, 15), // lbu x15, 1(x13)
    rtype(0x20, 15, 14, 0, 16), // sub x16, x14, x15
    load(0, 10, 3, 17), // ld x17, 0(x10)
    store(0x80, 17, 10, 3), // sd x17, 0x80(x10)
    load(8, 10, 3, 18), // ld x18, 8(x10)
    branch(8, 0, 18, 0), // beq x18, x0, +8
    iimm(1, 0, 0, 19), // addi x19, x0, 1
    iimm(2, 0, 0, 20), // addi x20, x0, 2
    load(8, 10, 3, 21), // ld x21, 8(x10)
    branch(8, 0, 21, 1), // bne x21, x0, +8
    iimm(1, 0, 0, 22), // addi x22, x0, 1
    iimm(3, 0, 0, 23), // addi x23, x0, 3
    load(0x48, 10, 3, 24), // ld x24, 0x48(x10)
    jalr(0, 24, 25), // jalr x25, 0(x24)
    iimm(1, 0, 0, 26), // addi x26, x0, 1
  ];
  final target = body.length * 4;
  body.addAll([
    iimm(4, 0, 0, 27), // addi x27, x0, 4
    load(0, 10, 3, 28), // ld x28, 0(x10)
    load(8, 10, 3, 28), // ld x28, 8(x10)
    rtype(0, 28, 28, 0, 29), // add x29, x28, x28
  ]);
  return _cell(
    'a load then a use',
    body,
    dataMem: {
      0x2000: [0x89ABCDEF, 0x01234567, 5, 0, 0x80000001, 0, 0x2040, 0],
      0x2040: [0xCAFEBABE, 0x11112222, target, 0],
    },
    checkRegs: _regs(6, 29),
    checkMem: [0x2080],
  );
}

MatrixCell _storeLoad() => _cell(
  'a store then a load of the same address',
  [
    store(0, 5, 10, 3), // sd x5, 0(x10)
    load(0, 10, 3, 6), // ld x6, 0(x10)
    store(8, 5, 10, 3), // sd x5, 8(x10)
    load(12, 10, 2, 7), // lw x7, 12(x10)
    load(9, 10, 0, 8), // lb x8, 9(x10)
    store(16, 5, 10, 2), // sw x5, 16(x10)
    load(16, 10, 3, 9), // ld x9, 16(x10)
    store(25, 5, 10, 0), // sb x5, 25(x10)
    load(24, 10, 3, 11), // ld x11, 24(x10)
    store(32, 5, 10, 1), // sh x5, 32(x10)
    store(33, 12, 10, 0), // sb x12, 33(x10)
    load(32, 10, 3, 13), // ld x13, 32(x10)
    store(40, 5, 10, 3), // sd x5, 40(x10)
    load(48, 10, 3, 14), // ld x14, 48(x10)
    store(56, 12, 10, 2), // sw x12, 56(x10)
    nop,
    load(60, 10, 5, 15), // lhu x15, 60(x10)
    store(64, 5, 10, 3), // sd x5, 64(x10)
    iimm(1, 0, 0, 16), // addi x16, x0, 1
    load(68, 10, 6, 17), // lwu x17, 68(x10)
  ],
  seed: {Register.x5: 0x1122334455667788, Register.x12: 0xAB},
  dataMem: {
    0x2000: [for (var i = 0; i < 18; i++) i.isEven ? 0xFFEEDDCC : 0xBBAA9988],
  },
  checkRegs: _regs(6, 17),
  checkMem: [for (var a = 0x2000; a <= 0x2040; a += 8) a],
);

/// The patched word is `addi x6, x0, 2` in place of `addi x6, x0, 1`.
final _patch = iimm(2, 0, 0, 6);

MatrixCell _patchFenced() => _cell(
  'a store into the next instruction with fence.i',
  [
    auipc(0, 11), // auipc x11, 0
    store(12, 12, 11, 2), // sw x12, 12(x11)
    _fenceI,
    iimm(1, 0, 0, 6), // addi x6, x0, 1
    rtype(0, 6, 6, 0, 7), // add x7, x6, x6
  ],
  seed: {Register.x12: _patch},
  checkRegs: [Register.x6, Register.x7],
  checkMem: [8],
);

/// With no fence.i the first pass can run the old or the new word. The
/// second pass comes after a fence.i, so it must run the new word.
MatrixCell _patchUnfenced() => _cell(
  'a store into the next instruction without fence.i',
  [
    auipc(0, 11), // auipc x11, 0
    store(8, 12, 11, 2), // sw x12, 8(x11)
    iimm(1, 0, 0, 6), // addi x6, x0, 1
    rtype(0, 6, 7, 0, 7), // add x7, x7, x6
    branch(16, 0, 13, 1), // bne x13, x0, +16
    iimm(1, 0, 0, 13), // addi x13, x0, 1
    _fenceI,
    jalr(8, 11, 0), // jalr x0, 8(x11)
  ],
  seed: {Register.x12: _patch},
  checkRegs: [Register.x6, Register.x13],
  checkMem: [8],
  anyOf: {
    Register.x7: {3, 4},
  },
);

MatrixCell _mixed() => _cell(
  'mixed long and short ops',
  [
    rtype(1, 5, 5, 0, 6), // mul x6, x5, x5
    rtype(0, 5, 6, 0, 7), // add x7, x6, x5
    iimm(1, 7, 0, 8), // addi x8, x7, 1
    rtype(1, 5, 8, 4, 9), // div x9, x8, x5
    load(0, 10, 3, 11), // ld x11, 0(x10)
    rtype(1, 5, 11, 0, 12), // mul x12, x11, x5
    store(8, 12, 10, 3), // sd x12, 8(x10)
    csr(0x340, 12, 1, 0), // csrw mscratch, x12
    csr(0x340, 0, 2, 14), // csrr x14, mscratch
    iimm(1, 14, 0, 15), // addi x15, x14, 1
    rtype(1, 5, 15, 7, 16), // remu x16, x15, x5
    iimm(2, 16, 0, 17), // addi x17, x16, 2
    rtypeW(1, 17, 17, 0, 18), // mulw x18, x17, x17
    lui(0x6, 19),
    csr(0x300, 19, 2, 0), // csrs mstatus, x19
    fpOp(0x69, 2, 5, 7, 5), // fcvt.d.l f5, x5
    fpOp(0x01, 5, 5, 0, 6), // fadd.d f6, f5, f5
    fpOp(0x61, 2, 6, 1, 20), // fcvt.l.d x20, f6, rtz
    rtype(0, 6, 20, 0, 21), // add x21, x20, x6
    fpOp(0x71, 0, 6, 0, 22), // fmv.x.d x22, f6
    load(8, 10, 3, 23), // ld x23, 8(x10)
  ],
  seed: {Register.x5: 7},
  dataMem: {
    0x2000: [9, 0],
  },
  checkRegs: _regs(5, 23),
  checkMem: [0x2008],
);

MatrixCell _amoBetweenLoads() => _cell(
  'an amo between loads',
  [
    iimm(8, 10, 0, 12), // addi x12, x10, 8
    iimm(16, 10, 0, 17), // addi x17, x10, 16
    iimm(24, 10, 0, 19), // addi x19, x10, 24
    load(0, 10, 3, 6), // ld x6, 0(x10)
    amo(0x00, 5, 10, 3, 7), // amoadd.d x7, x5, (x10)
    load(0, 10, 3, 8), // ld x8, 0(x10)
    rtype(0, 7, 8, 0, 9), // add x9, x8, x7
    amo(0x02, 0, 12, 3, 11), // lr.d x11, (x12)
    amo(0x03, 5, 12, 3, 13), // sc.d x13, x5, (x12)
    load(0, 12, 3, 14), // ld x14, 0(x12)
    store(0, 9, 17, 3), // sd x9, 0(x17)
    amo(0x00, 5, 17, 3, 16), // amoadd.d x16, x5, (x17)
    load(0, 17, 3, 18), // ld x18, 0(x17)
    amo(0x01, 5, 19, 2, 20), // amoswap.w x20, x5, (x19)
    load(4, 19, 2, 21), // lw x21, 4(x19)
    load(0, 19, 3, 22), // ld x22, 0(x19)
  ],
  seed: {Register.x5: 3},
  dataMem: {
    0x2000: [10, 0, 0x100, 0, 20, 0, 0xFFFFFFFF, 7],
  },
  checkRegs: _regs(6, 22),
  checkMem: [0x2000, 0x2008, 0x2010, 0x2018],
);

/// [body] starts at 4 after `csrw mtvec, x15`. The handler reads mcause, mepc
/// and mtval into x20 to x22 and jumps to the end.
MatrixCell _memTrap(
  String name,
  List<int> body, {
  List<int> checkMem = const [],
}) {
  final handler = 4 + body.length * 4;
  final end = handler + 16;
  return _cell(
    name,
    [
      csr(_mtvec, 15, 1, 0),
      ...body,
      csr(_mcause, 0, 2, 20),
      csr(_mepc, 0, 2, 21),
      csr(_mtval, 0, 2, 22),
      jal(end - (handler + 12), 0),
    ],
    seed: {Register.x5: 0x55, Register.x15: handler},
    dataMem: {
      0x2000: [for (var i = 0; i < 8; i++) 0x01010101 * (i + 1)],
    },
    checkRegs: [..._regs(1, 9), ..._regs(20, 26)],
    checkMem: checkMem,
  );
}

List<MatrixCell> _memTraps() => [
  _memTrap('a load trap in MEM with a younger taken branch', [
    load(3, 10, 3, 6), // ld x6, 3(x10)
    branch(12, 0, 0, 0), // beq x0, x0, +12
    iimm(1, 0, 0, 24), // addi x24, x0, 1
    nop,
    iimm(1, 0, 0, 23), // addi x23, x0, 1
    nop,
  ]),
  _memTrap(
    'a store trap in MEM with a younger jal and store',
    [
      store(4, 5, 10, 3), // sd x5, 4(x10)
      jal(8, 1), // jal x1, +8
      store(16, 5, 10, 3), // sd x5, 16(x10)
      store(24, 5, 10, 3), // sd x5, 24(x10)
      nop,
    ],
    checkMem: [0x2000, 0x2008, 0x2010, 0x2018],
  ),
  _memTrap('a load trap in MEM with a younger branch on its result', [
    load(6, 10, 2, 6), // lw x6, 6(x10)
    branch(8, 0, 6, 1), // bne x6, x0, +8
    iimm(1, 0, 0, 25), // addi x25, x0, 1
    iimm(1, 0, 0, 26), // addi x26, x0, 1
    nop,
  ]),
];

/// A load-use loop with a timer interrupt that is high for 30 cycles in each
/// period. A take waits for the drain, so a short pulse can go before it is
/// taken. The handler counts in x30.
///
/// The handler runs until the interrupt falls, so each rise comes at the same
/// phase of the loop. The period puts that phase on a load-use stall. The
/// handler is slower with a read latency of 1, so that period is different.
Future<void> _irqInLoadUse(int latency) async {
  const handler = 0x34;
  final words = <int>[
    csr(_mtvec, 15, 1, 0), // csrw mtvec, x15
    csr(0x304, 16, 2, 0), // csrs mie, x16
    csr(0x300, 17, 2, 0), // csrs mstatus, x17
    iimm(100, 0, 0, 5), // addi x5, x0, 100
    load(0, 10, 3, 7), // 0x10: ld x7, 0(x10)
    rtype(0, 7, 6, 0, 6), // add x6, x6, x7
    store(16, 6, 10, 3), // sd x6, 16(x10)
    load(16, 10, 3, 9), // ld x9, 16(x10)
    rtype(0, 9, 11, 0, 11), // add x11, x11, x9
    iimm(-1, 5, 0, 5), // addi x5, x5, -1
    branch(-24, 0, 5, 1), // bne x5, x0, 0x10
    csri(0x300, 8, 7, 0), // 0x2c: csrci mstatus, 8
    0x0000006F, // 0x30: jal x0, 0
    iimm(1, 30, 0, 30), // 0x34: addi x30, x30, 1
    csr(_mcause, 0, 2, 29), // csrr x29, mcause
    0x30200073, // mret
  ];
  final mem = <int, int>{
    for (var i = 0; i < words.length; i++) i * 4: words[i],
    0x2000: 3,
    0x2004: 0,
  };
  expect(words.indexOf(0x0000006F) * 4, 0x30);
  expect(words.indexOf(iimm(1, 30, 0, 30)) * 4, handler);
  final sb = StringBuffer('@0\n');
  for (var a = 0; a <= 0x2004; a += 4) {
    final w = mem[a] ?? 0;
    for (var b = 0; b < 4; b++) {
      sb.write('${((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0')} ');
    }
  }
  RiverCore? seen;
  var stallIrq = 0;
  await Simulator.reset();
  await coreTest(
    sb.toString(),
    {
      Register.x5: 0,
      Register.x6: 300,
      Register.x9: 300,
      Register.x11: 3 * 100 * 101 ~/ 2,
      Register.x29: 0x8000000000000007,
    },
    matrixConfig(
      RiscVMxlen.rv64,
      Uarch.inOrderP5,
      'base',
      regfileReadLatency: latency,
    ),
    initRegisters: {
      Register.x10: 0x2000,
      Register.x15: handler,
      Register.x16: 0x80,
      Register.x17: 8,
    },
    nextPc: 0x30,
    maxCycles: 20000,
    timerIrqPeriod: latency == 0 ? 97 : 100,
    timerIrqHigh: 30,
    timerIrqStart: 30,
    onCycle: (core, cycle) {
      seen = core;
      final hz = (core.pipeline as InOrderPipeline).hazard;
      bool high(Logic s) => s.value.isValid && s.value.toBool();
      final loadUse =
          high(hz.stallId) && !high(hz.drainForLongOp) && !high(hz.holdEx);
      if (loadUse && high(core.input('timerPending'))) stallIrq++;
    },
  );
  final takes = seen!.regs.getData(LogicValue.ofInt(30, 5))!.toInt();
  print('interrupts taken $takes, load-use stall cycles with irq $stallIrq');
  expect(takes, greaterThan(2));
  expect(stallIrq, greaterThan(0));
}

void main() {
  for (final lat in [0, 1]) {
    final config = matrixConfig(
      RiscVMxlen.rv64,
      Uarch.inOrderP5,
      'base',
      regfileReadLatency: lat,
    );
    runMatrix('five stage hazards, read latency $lat', config, [
      _aluChains(),
      _loadUse(),
      _storeLoad(),
      _patchFenced(),
      _patchUnfenced(),
      _mixed(),
      _amoBetweenLoads(),
      ..._memTraps(),
    ], timeout: const Duration(hours: 1));

    test(
      'an interrupt during a load-use stall, read latency $lat',
      () => _irqInLoadUse(lat),
      timeout: const Timeout(Duration(hours: 1)),
    );
  }
}
