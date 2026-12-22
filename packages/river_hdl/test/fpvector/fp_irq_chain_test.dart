import 'dart:math' as math;
import 'dart:typed_data';

import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import 'fp_boot.dart';

/// A chain of floating-point instructions on rc1-f, each one reading results
/// of the ones before, with a timer interrupt at many points of the chain.
/// A floating-point step holds its result in registers for some cycles before
/// it commits, so an interrupt must not change or repeat a result.
RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  resetVector: fpResetVector,
  interrupts: [],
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

int _fop(int funct7, int rs2, int rs1, int funct3, int rd) =>
    (funct7 << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (funct3 << 12) |
    (rd << 7) |
    0x53;
int _fmadd(int rd, int rs1, int rs2, int rs3) =>
    (rs3 << 27) | (1 << 25) | (rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x43;
int _add(int rd, int rs1, int rs2) =>
    (rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x33;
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
int _bits(double v) =>
    (ByteData(8)..setFloat64(0, v, Endian.little)).getInt64(0, Endian.little);

const _nop = 0x00000013;
const _mret = 0x30200073;

void main() {
  for (final period in [61, 83, 127]) {
    test('a timer interrupt every $period cycles keeps the FP chain', () async {
      await Simulator.reset();
      const rounds = 5;
      const handler = 0x200;
      final setup = [
        _addi(20, 0, handler),
        _csrrw(0x305, 20), //        mtvec
        _addi(20, 0, 0x80),
        _csrrw(0x304, 20), //        mie.MTIE
        _addi(10, 0, rounds),
        _addi(11, 0, 3),
        _addi(12, 0, 1),
        _fop(0x69, 0, 11, 0, 1), //  fcvt.d.w f1, x11: 3.0
        _fop(0x69, 0, 11, 0, 2), //  fcvt.d.w f2, x11: 3.0
        _fop(0x69, 0, 12, 0, 8), //  fcvt.d.w f8, x12: 1.0
        _fop(0x69, 0, 0, 0, 10), //  fcvt.d.w f10, x0: 0.0
        _csrrsi(0x300, 8), //        mstatus.MIE
      ];
      final body = [
        _addi(5, 5, 1),
        _fop(0x01, 8, 1, 0, 1), //   fadd.d f1, f1, f8
        _fop(0x09, 2, 1, 0, 3), //   fmul.d f3, f1, f2
        _fmadd(4, 1, 8, 3), //       fmadd.d f4, f1, f8, f3
        _fop(0x0D, 2, 4, 0, 5), //   fdiv.d f5, f4, f2
        _fop(0x2D, 0, 3, 0, 6), //   fsqrt.d f6, f3
        _fop(0x61, 0, 6, 1, 13), //  fcvt.w.d x13, f6, rtz
        _add(14, 14, 13),
        _fop(0x69, 0, 14, 0, 7), //  fcvt.d.w f7, x14
        _fop(0x51, 1, 6, 1, 15), //  flt.d x15, f6, f1
        _add(16, 16, 15),
        _fop(0x15, 1, 6, 0, 9), //   fmin.d f9, f6, f1
        _fop(0x01, 9, 10, 0, 10), // fadd.d f10, f10, f9
        _fop(0x11, 5, 7, 1, 11), //  fsgnjn.d f11, f7, f5
      ];
      final loop = 4 * setup.length;
      final tail = [
        _bne(5, 10, -4 * body.length),
        _fop(0x71, 0, 1, 0, 21), //  fmv.x.d x21, f1
        _fop(0x71, 0, 4, 0, 22),
        _fop(0x71, 0, 5, 0, 23),
        _fop(0x71, 0, 6, 0, 24),
        _fop(0x71, 0, 7, 0, 25),
        _fop(0x71, 0, 10, 0, 26),
        _fop(0x71, 0, 11, 0, 27),
        _nop,
      ];
      final code = [...setup, ...body, ...tail];
      expect(4 * code.length, lessThan(handler));
      final words = {for (final (i, w) in code.indexed) 4 * i: w};
      words[handler] = _mret;
      final sb = StringBuffer('@0\n');
      for (var a = 0; a <= handler + 8; a += 4) {
        final w = words[a] ?? _nop;
        for (var b = 0; b < 4; b++) {
          sb.write(
            '${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ',
          );
        }
      }

      var f1 = 3.0, f4 = 0.0, f5 = 0.0, f6 = 0.0, f7 = 0.0, f10 = 0.0;
      var f11 = 0.0;
      var x14 = 0, x16 = 0;
      for (var i = 0; i < rounds; i++) {
        f1 = f1 + 1.0;
        final f3 = f1 * 3.0;
        f4 = f1 + f3;
        f5 = f4 / 3.0;
        f6 = math.sqrt(f3);
        x14 += f6.truncate();
        f7 = x14.toDouble();
        if (f6 < f1) x16 += 1;
        f10 = f10 + math.min(f6, f1);
        f11 = f5 < 0 ? f7.abs() : -f7.abs();
      }
      var taken = 0;
      var wasTaking = false;
      await coreTest(
        withFpBoot(sb.toString()),
        {
          Register.x5: rounds,
          Register.x14: x14,
          Register.x16: x16,
          Register.x21: _bits(f1),
          Register.x22: _bits(f4),
          Register.x23: _bits(f5),
          Register.x24: _bits(f6),
          Register.x25: _bits(f7),
          Register.x26: _bits(f10),
          Register.x27: _bits(f11),
        },
        _rc1f(),
        nextPc: loop + 4 * (body.length + tail.length - 1),
        maxCycles: 60000,
        timerIrqPeriod: period,
        timerIrqStart: 400,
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
