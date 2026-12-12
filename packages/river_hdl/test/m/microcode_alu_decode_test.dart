import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  for (final mxlen in [RiscVMxlen.rv32, RiscVMxlen.rv64]) {
    test(
      '${mxlen.name} decoded ALU matches all binary operation codes',
      () async {
        final a = Logic(width: mxlen.size);
        final b = Logic(width: mxlen.size);
        final fn = Logic(width: MicroOpAluFunct.width);
        final binary = MicrocodeAlu(a, b, fn, mxlen: mxlen);
        final decoded = MicrocodeAlu(
          a,
          b,
          fn,
          mxlen: mxlen,
          decodedFuncts: {
            for (final code in MicrocodeAlu.singleCycleFuncts)
              code: fn.eq(Const(code, width: fn.width)),
          },
        );
        await binary.build();
        await decoded.build();
        final values = [
          BigInt.zero,
          BigInt.one,
          -BigInt.one,
          BigInt.one << (mxlen.size - 1),
          BigInt.from(31),
          BigInt.from(32),
          BigInt.from(63),
          BigInt.parse('fedcba9876543210', radix: 16),
        ];
        for (final av in values) {
          a.put(av.toUnsigned(mxlen.size));
          for (final bv in values) {
            b.put(bv.toUnsigned(mxlen.size));
            for (var code = 0; code < 1 << fn.width; code++) {
              fn.put(code);
              expect(
                decoded.result.value,
                binary.result.value,
                reason: 'a=$av b=$bv code=$code',
              );
            }
          }
        }
      },
    );
  }
}
