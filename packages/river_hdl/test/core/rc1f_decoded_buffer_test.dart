import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// What rc1-f promises about the instruction after the one that runs, with a
/// front end that fetches and decodes ahead.
///
/// - A store into an instruction that is already fetched is visible after a
///   fence.i. With no fence.i the old or the new instruction runs, the core
///   does not hang, and an instruction inside one fetch word is not a mix of
///   the two.
/// - An instruction after a taken branch, a jump, a return or a trap does
///   not run and has no effect.
/// - A fetch fault belongs to the instruction that becomes the next one. An
///   instruction that is only fetched ahead reports nothing.
/// - A change of satp is in effect for the next instruction.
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

int _r(int f7, int rs2, int rs1, int f3, int rd, [int op = 0x33]) =>
    (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
int _i(int imm, int rs1, int f3, int rd, [int op = 0x13]) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
int _s(int imm, int rs2, int rs1, int f3) =>
    (((imm >> 5) & 0x7f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (f3 << 12) |
    ((imm & 0x1f) << 7) |
    0x23;
int _b(int off, int rs2, int rs1, int f3) =>
    (((off >> 12) & 1) << 31) |
    (((off >> 5) & 0x3f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (f3 << 12) |
    (((off >> 1) & 0xf) << 8) |
    (((off >> 11) & 1) << 7) |
    0x63;
int _j(int off, int rd) =>
    (((off >> 20) & 1) << 31) |
    (((off >> 1) & 0x3ff) << 21) |
    (((off >> 11) & 1) << 20) |
    (((off >> 12) & 0xff) << 12) |
    (rd << 7) |
    0x6f;
int _addi(int rd, int rs1, int imm) => _i(imm, rs1, 0, rd);
int _lui(int rd, int imm20) => ((imm20 & 0xfffff) << 12) | (rd << 7) | 0x37;
int _csrrw(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (1 << 12) | 0x73;
int _csrrs(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (2 << 12) | 0x73;
int _csrrc(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (3 << 12) | 0x73;
int _csrr(int rd, int csr) => (csr << 20) | (2 << 12) | (rd << 7) | 0x73;

const _nop = 0x00000013;
const _mret = 0x30200073;
const _sret = 0x10200073;
const _ecall = 0x00000073;
const _fenceI = 0x0000100f;
const _mstatus = 0x300;
const _mtvec = 0x305;
const _mepc = 0x341;
const _mcause = 0x342;
const _mtval = 0x343;
const _sepc = 0x141;
const _satp = 0x180;

/// A memory image from bytes at addresses.
class _Image {
  final bytes = <int, int>{};

  void w32(int addr, int w) {
    for (var b = 0; b < 4; b++) {
      bytes[addr + b] = (w >> (8 * b)) & 0xff;
    }
  }

  void w16(int addr, int w) {
    bytes[addr] = w & 0xff;
    bytes[addr + 1] = (w >> 8) & 0xff;
  }

  void w64(int addr, int w) {
    for (var b = 0; b < 8; b++) {
      bytes[addr + b] = (w >> (8 * b)) & 0xff;
    }
  }

  /// Puts [words] at [addr] and gives the address after them.
  int code(int addr, List<int> words) {
    for (final w in words) {
      w32(addr, w);
      addr += 4;
    }
    return addr;
  }

  String memString() {
    final sb = StringBuffer();
    final addrs = bytes.keys.toList()..sort();
    int? last;
    for (final a in addrs) {
      if (last == null || a != last + 1) {
        sb.write('\n@${a.toRadixString(16)}\n');
      }
      sb.write('${bytes[a]!.toRadixString(16).padLeft(2, '0')} ');
      last = a;
    }
    return sb.toString();
  }
}

void main() {
  for (final latency in <int?>[null, 1]) {
    final tag = 'regfile latency $latency';

    // A store of `addi x5,x0,2` over `addi x5,x0,1`, [gap] instructions
    // before it runs.
    for (final gap in [0, 1]) {
      for (final fence in [false, true]) {
        test('a store into the instruction ${gap + 1} ahead, '
            '${fence ? 'with' : 'no'} fence.i, $tag', () async {
          await Simulator.reset();
          // The store is a whole memory word: the new instruction and a
          // copy of the one after it. The test memory writes whole words.
          final tail = [
            _s(0, 11, 10, 3), // sd x11, 0(x10)
            if (fence) _fenceI,
            for (var i = 0; i < gap; i++) _nop,
          ];
          final head = [
            _addi(10, 0, 0), // patched below: x10 = address of the target
            _i(0x400, 0, 3, 11, 0x03), // ld x11, 0x400(x0)
            // The target starts a memory word.
            if ((2 + tail.length).isOdd) _nop,
            ...tail,
          ];
          final target = 4 * head.length;
          head[0] = _addi(10, 0, target);
          final image = _Image();
          image.w32(0x400, _addi(5, 0, 2));
          image.w32(0x404, _addi(6, 5, -1));
          final end = image.code(0, [
            ...head,
            _addi(5, 0, 1), // the target
            _addi(6, 5, -1),
            _addi(7, 5, -2),
            _r(1, 7, 6, 0, 8), // mul x8, x6, x7: 0 when x5 is 1 or 2
            _addi(9, 0, 0x55),
            _nop,
          ]);
          image.code(end, [_nop, _nop]);
          await coreTest(
            image.memString(),
            {Register.x8: 0, Register.x9: 0x55, if (fence) Register.x5: 2},
            _rc1f(latency),
            nextPc: end,
            maxCycles: 4000,
          );
        }, timeout: Timeout(Duration(minutes: 20)));
      }
    }

    test('nothing after a branch, a jump or a return runs, $tag', () async {
      await Simulator.reset();
      const handler = 0x200;
      final image = _Image();
      const bad = 0x07F00393; // addi x7, x0, 0x7f
      var a = image.code(0, [
        _addi(20, 0, handler),
        _csrrw(_mtvec, 20),
        _b(8, 0, 0, 0), // beq x0, x0, +8
        bad,
        _j(8, 1), // jal x1, +8
        bad,
      ]);
      a = image.code(a, [
        _addi(21, 0, a + 20), // x21 = address after the jalr and its bad word
        _i(0, 21, 0, 3, 0x67), // jalr x3, 0(x21)
        bad,
        _nop,
        _nop,
      ]);
      a = image.code(a, [
        _addi(21, 0, a + 28),
        _csrrw(_mepc, 21),
        _lui(22, 2),
        _addi(22, 22, -0x800), // 0x1800: MPP = machine
        _csrrs(_mstatus, 22),
        _mret,
        bad,
      ]);
      // In machine mode after the mret. sret goes to supervisor mode.
      a = image.code(a, [
        _addi(21, 0, a + 24),
        _csrrw(_sepc, 21),
        _addi(22, 0, 0x100), // SPP = supervisor
        _csrrs(_mstatus, 22),
        _sret,
        bad,
      ]);
      final ecallPc = a;
      image.code(a, [_ecall, bad, bad]);
      final end = image.code(handler, [
        _csrr(28, _mcause),
        _csrr(29, _mepc),
        _addi(9, 0, 0x55),
        _nop,
      ]);
      image.code(end, [_nop, _nop]);
      await coreTest(
        image.memString(),
        {
          Register.x7: 0,
          Register.x28: 9, // ecall from supervisor mode
          Register.x29: ecallPc,
          Register.x9: 0x55,
        },
        _rc1f(latency),
        nextPc: end,
        maxCycles: 6000,
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    test('a chain of 16 bit and 32 bit instructions across fetch words and '
        'cache lines, $tag', () async {
      await Simulator.reset();
      final image = _Image();
      var a = 0;
      var x12 = 0, x13 = 0, x14 = 0;
      for (var i = 0; i < 14; i++) {
        image.w16(a, 0x0605); // c.addi x12, 1
        a += 2;
        x12 += 1;
        image.w32(a, _addi(13, 12, 3)); // addi x13, x12, 3
        a += 4;
        x13 = x12 + 3;
        image.w16(a, 0x9636); // c.add x12, x13
        a += 2;
        x12 += x13;
        image.w32(a, _r(0, 13, 12, 0, 14)); // add x14, x12, x13
        a += 4;
        x14 = x12 + x13;
        if (i.isOdd) {
          image.w16(a, 0x0001); // c.nop, to move the alignment
          a += 2;
        }
      }
      if (a % 4 != 0) {
        image.w16(a, 0x0001);
        a += 2;
      }
      final end = image.code(a, [_addi(9, 0, 0x55), _nop]);
      image.code(end, [_nop, _nop]);
      await coreTest(
        image.memString(),
        {
          Register.x12: x12,
          Register.x13: x13,
          Register.x14: x14,
          Register.x9: 0x55,
        },
        _rc1f(latency),
        nextPc: end,
        maxCycles: 6000,
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    // Supervisor code at the end of page 0 under Sv39. Page 0 maps to itself
    // and page 1 has no mapping. The handler is machine code at 0x200.
    Future<void> paged(
      void Function(_Image image) supervisor,
      Map<Register, int> expected,
    ) async {
      await Simulator.reset();
      const handler = 0x200;
      const entry = 0xFC0;
      final image = _Image();
      image.code(0, [
        _addi(20, 0, handler),
        _csrrw(_mtvec, 20),
        _lui(21, 1),
        _addi(21, 21, entry - 0x1000),
        _csrrw(_mepc, 21),
        _lui(23, 2),
        _addi(23, 23, -0x800), // 0x1800
        _csrrc(_mstatus, 23),
        _lui(22, 1),
        _i(1, 22, 5, 22), // srli x22, x22, 1: 0x800, MPP = supervisor
        _csrrs(_mstatus, 22),
        _addi(24, 0, 1),
        _i(63, 24, 1, 24), // slli x24, x24, 63
        _i(8, 24, 6, 24), // ori x24, x24, 8: Sv39, root table at 0x8000
        _addi(25, 24, 3), // the same with the root table at 0xB000
        _csrrw(_satp, 24),
        _mret,
      ]);
      final end = image.code(handler, [
        _csrr(28, _mcause),
        _csrr(29, _mepc),
        _csrr(30, _mtval),
        _addi(9, 0, 0x55),
        _nop,
      ]);
      image.code(end, [_nop, _nop]);
      // Root 0x8000: page 0 to physical page 0.
      image.w64(0x8000, (9 << 10) | 1);
      image.w64(0x9000, (0xA << 10) | 1);
      image.w64(0xA000, 0xCF);
      // Root 0xB000: page 0 to physical page 4.
      image.w64(0xB000, (0xC << 10) | 1);
      image.w64(0xC000, (0xD << 10) | 1);
      image.w64(0xD000, (4 << 10) | 0xCF);
      supervisor(image);
      await coreTest(
        image.memString(),
        {...expected, Register.x9: 0x55},
        _rc1f(latency),
        nextPc: end,
        maxCycles: 8000,
      );
    }

    test('a jump in the last word of a page reports no fault of the next '
        'page, $tag', () async {
      await paged((image) {
        image.code(0xFC0, [_j(0x38, 0), _ecall]); // to 0xFF8
        image.code(0xFF8, [_addi(5, 0, 1), _j(-0x38, 0)]); // to 0xFC4
      }, {Register.x5: 1, Register.x28: 9, Register.x29: 0xFC4});
    }, timeout: Timeout(Duration(minutes: 20)));

    test('a fall into a page with no mapping faults at its first '
        'instruction, $tag', () async {
      await paged(
        (image) {
          image.code(0xFC0, [_j(0x38, 0)]);
          image.code(0xFF8, [_addi(5, 0, 1), _addi(6, 0, 2)]);
        },
        {
          Register.x5: 1,
          Register.x6: 2,
          Register.x28: 12,
          Register.x29: 0x1000,
          Register.x30: 0x1000,
        },
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    test('a jump before an instruction that crosses into a page with no '
        'mapping reports no fault, $tag', () async {
      await paged((image) {
        image.code(0xFC0, [_j(0x38, 0), _ecall]);
        image.code(0xFF8, [_addi(5, 0, 1)]);
        image.w16(0xFFC, 0xB7E1); // c.j to 0xFC4
        image.w16(0xFFE, 0x0293); // the low half of a 32 bit instruction
      }, {Register.x5: 1, Register.x28: 9, Register.x29: 0xFC4});
    }, timeout: Timeout(Duration(minutes: 20)));

    test('an instruction that crosses into a page with no mapping faults '
        'at its own pc, $tag', () async {
      await paged(
        (image) {
          image.code(0xFC0, [_j(0x38, 0)]);
          image.code(0xFF8, [_addi(5, 0, 1)]);
          image.w16(0xFFC, 0x0001); // c.nop
          image.w16(0xFFE, 0x0293);
        },
        {
          Register.x5: 1,
          Register.x28: 12,
          Register.x29: 0xFFE,
          Register.x30: 0x1000,
        },
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    test('the instruction after a satp write comes from the new mapping, '
        '$tag', () async {
      await paged((image) {
        image.code(0xFC0, [
          _csrrw(_satp, 25), // page 0 now maps to physical page 4
          _addi(5, 0, 1),
          _ecall,
        ]);
        image.code(0x4FC4, [_addi(5, 0, 2), _ecall]);
      }, {Register.x5: 2, Register.x28: 9, Register.x29: 0xFC8});
    }, timeout: Timeout(Duration(minutes: 20)));
  }

  for (final period in [61, 83]) {
    test('a timer interrupt every $period cycles keeps a loop of loads, '
        'stores and compressed instructions', () async {
      await Simulator.reset();
      const rounds = 30;
      const handler = 0x100;
      const loop = 0x20;
      final image = _Image();
      image.code(0, [
        _addi(20, 0, handler),
        _csrrw(_mtvec, 20),
        _addi(20, 0, 0x80),
        _csrrw(0x304, 20), // mie.MTIE
        _addi(10, 0, rounds),
        _lui(16, 2), // x16 = 0x2000
        (0x300 << 20) | (8 << 15) | (6 << 12) | 0x73, // csrrsi mstatus, 8
        _nop,
      ]);
      var a = loop;
      image.w32(a, _i(0, 16, 3, 15, 0x03)); // ld x15, 0(x16)
      a += 4;
      image.w16(a, 0x0785); // c.addi x15, 1
      a += 2;
      image.w32(a, _s(0, 15, 16, 3)); // sd x15, 0(x16)
      a += 4;
      image.w16(a, 0x0605); // c.addi x12, 1
      a += 2;
      image.w32(a, _r(0, 15, 12, 0, 13)); // add x13, x12, x15
      a += 4;
      image.w32(a, _r(0, 13, 14, 4, 14)); // xor x14, x14, x13
      a += 4;
      image.w32(a, _b(loop - a, 10, 12, 1)); // bne x12, x10, loop
      a += 4;
      final end = image.code(a, [_nop]);
      image.code(end, [_nop, _nop]);
      image.code(handler, [_mret]);
      var x14 = 0;
      for (var i = 1; i <= rounds; i++) {
        x14 ^= i + i;
      }
      var taken = 0;
      var wasTaking = false;
      await coreTest(
        image.memString(),
        {Register.x12: rounds, Register.x15: rounds, Register.x14: x14},
        _rc1f(1),
        nextPc: end,
        maxCycles: 20000,
        memStates: {0x2000: rounds},
        timerIrqPeriod: period,
        timerIrqStart: 150,
        onCycle: (core, _) {
          final done = core.pipeline.done.value;
          final irq = core.pipeline.trapInterrupt.value;
          final taking =
              done.isValid && done.toBool() && irq.isValid && irq.toBool();
          if (taking && !wasTaking) taken++;
          wasTaking = taking;
        },
      );
      expect(taken, greaterThan(5), reason: 'interrupts taken: $taken');
    }, timeout: Timeout(Duration(minutes: 30)));
  }
}
