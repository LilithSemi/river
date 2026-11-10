import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:rohd/rohd.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

class _FpCompareHarness extends Module {
  _FpCompareHarness(Logic a, Logic b, int width, int expBits)
    : super(name: 'fp_compare_harness_$width') {
    a = addInput('a', a, width: width);
    b = addInput('b', b, width: width);
    final cmp = fpCompare(a, b, width, expBits);
    addOutput('lt') <= cmp.lt;
    addOutput('eq') <= cmp.eq;
    addOutput('ordered') <= cmp.ordered;
  }
}

BigInt _big(int x) =>
    BigInt.from(x) & BigInt.parse('FFFFFFFFFFFFFFFF', radix: 16);

double _asFloat(int width, BigInt bits) {
  final bytes = ByteData(8);
  if (width == 32) {
    bytes.setUint32(0, bits.toUnsigned(32).toInt(), Endian.little);
    return bytes.getFloat32(0, Endian.little);
  }
  bytes.setUint32(0, (bits & BigInt.from(0xffffffff)).toInt(), Endian.little);
  bytes.setUint32(
    4,
    ((bits >> 32) & BigInt.from(0xffffffff)).toInt(),
    Endian.little,
  );
  return bytes.getFloat64(0, Endian.little);
}

void main() {
  for (final (width, expBits, mantBits, patterns) in [
    (
      32,
      8,
      23,
      <BigInt>[
        BigInt.zero,
        BigInt.parse('80000000', radix: 16),
        BigInt.parse('3F800000', radix: 16),
        BigInt.parse('BF800000', radix: 16),
        BigInt.parse('40000000', radix: 16),
        BigInt.parse('C0000000', radix: 16),
        BigInt.parse('7F800000', radix: 16),
        BigInt.parse('FF800000', radix: 16),
        BigInt.parse('7FC00000', radix: 16),
        BigInt.one,
        BigInt.parse('80000001', radix: 16),
      ],
    ),
    (
      64,
      11,
      52,
      <BigInt>[
        BigInt.zero,
        BigInt.parse('8000000000000000', radix: 16),
        BigInt.parse('3FF0000000000000', radix: 16),
        BigInt.parse('BFF0000000000000', radix: 16),
        BigInt.parse('4000000000000000', radix: 16),
        BigInt.parse('C000000000000000', radix: 16),
        BigInt.parse('7FF0000000000000', radix: 16),
        BigInt.parse('FFF0000000000000', radix: 16),
        BigInt.parse('7FF8000000000000', radix: 16),
        BigInt.one,
        BigInt.parse('8000000000000001', radix: 16),
      ],
    ),
  ]) {
    test(
      'fpCompare $width-bit signed magnitude, zeros, specials, random',
      () async {
        await Simulator.reset();
        final a = Logic(width: width);
        final b = Logic(width: width);
        final dut = _FpCompareHarness(a, b, width, expBits);
        await dut.build();
        final clk = SimpleClockGenerator(10).clk;
        unawaited(Simulator.run());
        await clk.nextPosedge;

        final pairs = <(BigInt, BigInt)>[];
        for (final x in patterns) {
          for (final y in patterns) {
            pairs.add((x, y));
          }
        }
        final rnd = math.Random(width + 0x51A7);
        for (var i = 0; i < 300; i++) {
          pairs.add((
            BigInt.from(rnd.nextInt(1 << 32)) << 32 |
                BigInt.from(rnd.nextInt(1 << 32)),
            BigInt.from(rnd.nextInt(1 << 32)) << 32 |
                BigInt.from(rnd.nextInt(1 << 32)),
          ));
        }

        final magMask = (BigInt.one << (width - 1)) - BigInt.one;
        final signMask = BigInt.one << (width - 1);
        for (final (x, y) in pairs) {
          final xx = x & ((BigInt.one << width) - BigInt.one);
          final yy = y & ((BigInt.one << width) - BigInt.one);
          a.inject(LogicValue.ofBigInt(xx, width));
          b.inject(LogicValue.ofBigInt(yy, width));
          await clk.nextPosedge;

          final ax = _asFloat(width, xx);
          final by = _asFloat(width, yy);
          final expectedOrdered = !ax.isNaN && !by.isNaN;
          final outOrdered = dut.output('ordered').value.toInt() != 0;
          expect(outOrdered, expectedOrdered, reason: '$width ordered $xx $yy');
          if (expectedOrdered) {
            final expectedLt = ax < by;
            final expectedEq = ax == by;
            expect(
              dut.output('lt').value.toInt() != 0,
              expectedLt,
              reason: '$width lt $xx $yy',
            );
            expect(
              dut.output('eq').value.toInt() != 0,
              expectedEq,
              reason: '$width eq $xx $yy',
            );
          } else {
            // The caller masks raw comparison bits with the ordered/NaN flag.
          }
          final bothZero =
              (xx & magMask) == BigInt.zero && (yy & magMask) == BigInt.zero;
          if (bothZero) {
            expect(
              dut.output('eq').value.toInt(),
              1,
              reason: '$width signed zero equality',
            );
            expect(
              dut.output('lt').value.toInt(),
              0,
              reason: '$width signed zero ordering',
            );
          }
          if ((xx & signMask) != BigInt.zero &&
              (yy & signMask) != BigInt.zero &&
              !ax.isNaN &&
              !by.isNaN) {
            // Explicitly exercise the reverse-magnitude branch changed by the
            // sharing: -2 < -1 and -1 !< -2.
            if (ax == -2.0 && by == -1.0) {
              expect(dut.output('lt').value.toInt(), 1);
            }
            if (ax == -1.0 && by == -2.0) {
              expect(dut.output('lt').value.toInt(), 0);
            }
          }
        }

        await Simulator.endSimulation();
        await Simulator.simulationEnded;
      },
    );
  }
}
