import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// On rc1-f a register write can be in the register file at the clock edge
/// of the commit of its instruction. The next instruction must read that
/// value. These cases run instructions that each read the result of the one
/// before, through rs1 and through rs2, for x registers and for the stack
/// pointer, with both shapes of the register file. The second group takes a
/// timer interrupt at many points of the same chain, also at the boundary
/// right after a write.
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
int _add(int rd, int rs1, int rs2) => _r(0, rs2, rs1, 0, rd);
int _sub(int rd, int rs1, int rs2) => _r(0x20, rs2, rs1, 0, rd);
int _xor(int rd, int rs1, int rs2) => _r(0, rs2, rs1, 4, rd);
int _addi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
int _bne(int rs1, int rs2, int off) =>
    (((off >> 12) & 1) << 31) |
    (((off >> 5) & 0x3f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (1 << 12) |
    (((off >> 1) & 0xf) << 8) |
    (((off >> 11) & 1) << 7) |
    0x63;
int _csrrw(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (1 << 12) | 0x73;
int _csrrsi(int csr, int imm) => (csr << 20) | (imm << 15) | (6 << 12) | 0x73;

const _nop = 0x00000013;
const _mret = 0x30200073;

String _mem(Map<int, int> words) {
  final last = words.keys.reduce((a, b) => a > b ? a : b);
  final sb = StringBuffer('@0\n');
  for (var a = 0; a <= last + 8; a += 4) {
    final w = words[a] ?? _nop;
    for (var b = 0; b < 4; b++) {
      sb.write('${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ');
    }
  }
  return sb.toString();
}

void main() {
  for (final latency in [null, 1]) {
    test('each instruction reads the write of the one before, '
        'regfile latency $latency', () async {
      await Simulator.reset();
      final code = [
        _addi(5, 0, 3), //      x5 = 3
        _addi(6, 5, 4), //      x6 = 7, rs1
        _add(7, 6, 6), //       x7 = 14, rs1 and rs2
        _add(8, 5, 7), //       x8 = 17, rs2
        _sub(9, 8, 7), //       x9 = 3
        _addi(2, 0, 0x40), //   sp = 0x40
        _addi(2, 2, -16), //    sp = 0x30, sp as rs1
        _add(10, 2, 2), //      x10 = 0x60, sp as rs1 and rs2
        _addi(11, 2, 8), //     x11 = 0x38
        _add(12, 11, 2), //     x12 = 0x68, sp as rs2
        _add(2, 12, 2), //      sp = 0x98
        _sub(13, 2, 12), //     x13 = 0x30
        0x004000EF, //          jal x1, +4, x1 = 0x34
        _addi(14, 1, 1), //     x14 = 0x35, the link as rs1
        0x000017B7, //          lui x15, 1
        _add(15, 15, 15), //    x15 = 0x2000
        _add(16, 15, 14), //    x16 = 0x2035
        _nop,
      ];
      final words = {for (final (i, w) in code.indexed) 4 * i: w};
      await coreTest(
        _mem(words),
        {
          Register.x5: 3,
          Register.x6: 7,
          Register.x7: 14,
          Register.x8: 17,
          Register.x9: 3,
          Register.x10: 0x60,
          Register.x11: 0x38,
          Register.x12: 0x68,
          Register.x2: 0x98,
          Register.x13: 0x30,
          Register.x1: 0x34,
          Register.x14: 0x35,
          Register.x15: 0x2000,
          Register.x16: 0x2035,
        },
        _rc1f(latency),
        nextPc: 4 * code.length,
        maxCycles: 4000,
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    for (final period in [61, 83]) {
      test('a timer interrupt every $period cycles keeps the chain, '
          'regfile latency $latency', () async {
        await Simulator.reset();
        const rounds = 12;
        const handler = 0x100;
        const loop = 0x18;
        final words = <int, int>{
          0x00: _addi(20, 0, handler),
          0x04: _csrrw(0x305, 20), //   mtvec
          0x08: _addi(20, 0, 0x80),
          0x0c: _csrrw(0x304, 20), //   mie.MTIE
          0x10: _addi(10, 0, rounds),
          0x14: _csrrsi(0x300, 8), //   mstatus.MIE
          loop + 0x00: _addi(5, 5, 1),
          loop + 0x04: _add(6, 6, 5),
          loop + 0x08: _add(7, 6, 5),
          loop + 0x0c: _xor(8, 8, 7),
          loop + 0x10: _addi(2, 2, 3),
          loop + 0x14: _add(9, 9, 2),
          loop + 0x18: _add(11, 2, 9),
          loop + 0x1c: _bne(5, 10, -0x1c),
          loop + 0x20: _nop,
          handler: _mret,
        };
        var x5 = 0, x6 = 0, x7 = 0, x8 = 0, sp = 0, x9 = 0, x11 = 0;
        for (var i = 0; i < rounds; i++) {
          x5 += 1;
          x6 += x5;
          x7 = x6 + x5;
          x8 ^= x7;
          sp += 3;
          x9 += sp;
          x11 = sp + x9;
        }
        var taken = 0;
        var wasTaking = false;
        await coreTest(
          _mem(words),
          {
            Register.x5: x5,
            Register.x6: x6,
            Register.x7: x7,
            Register.x8: x8,
            Register.x2: sp,
            Register.x9: x9,
            Register.x11: x11,
          },
          _rc1f(latency),
          nextPc: loop + 0x20,
          maxCycles: 20000,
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
}
