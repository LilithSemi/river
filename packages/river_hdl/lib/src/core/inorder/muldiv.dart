import 'package:rohd/rohd.dart';

/// The selects of the multiply result.
abstract final class InOrderMulKind {
  static const low = 0, highSS = 1, highSU = 2, highUU = 3;
}

/// The EX half of the pipelined multiply. It gives four half-width
/// products, which map to DSP slices, and the sign correction of the high
/// word. [kind] is an [InOrderMulKind] value.
class InOrderMulParts extends Module {
  Logic get ll => output('ll');
  Logic get lh => output('lh');
  Logic get hl => output('hl');
  Logic get hh => output('hh');
  Logic get corr => output('corr');

  InOrderMulParts({
    required Logic a,
    required Logic b,
    required Logic kind,
    super.name = 'inorder_mul_parts',
  }) : super(definitionName: 'InOrderMulParts') {
    final w = a.width;
    final h = w ~/ 2;
    a = addInput('a', a, width: w);
    b = addInput('b', b, width: w);
    kind = addInput('kind', kind, width: 2);
    Logic part(Logic x, Logic y) => x.zeroExtend(w) * y.zeroExtend(w);
    final aLo = a.getRange(0, h), aHi = a.getRange(h);
    final bLo = b.getRange(0, h), bHi = b.getRange(h);
    addOutput('ll', width: w) <= part(aLo, bLo);
    addOutput('lh', width: w) <= part(aLo, bHi);
    addOutput('hl', width: w) <= part(aHi, bLo);
    addOutput('hh', width: w) <= part(aHi, bHi);
    // The identity of BmMulSet: high_su = high_uu - (a < 0 ? b : 0), and
    // high_ss also takes away (b < 0 ? a : 0).
    final z = Const(0, width: w);
    final ss = kind.eq(Const(InOrderMulKind.highSS, width: 2));
    final su = kind.eq(Const(InOrderMulKind.highSU, width: 2));
    final aNeg = a[w - 1] & (ss | su);
    final bNeg = b[w - 1] & ss;
    addOutput('corr', width: w) <=
        mux<Logic>(aNeg, b, z) + mux<Logic>(bNeg, a, z);
  }
}

/// The MEM half of the pipelined multiply: the sum of the parts and the
/// word that [kind] selects. [word] gives the sign-extended low 32 bits.
Logic inOrderMulResult({
  required Logic ll,
  required Logic lh,
  required Logic hl,
  required Logic hh,
  required Logic corr,
  required Logic kind,
  required Logic word,
}) {
  final w = ll.width;
  final h = w ~/ 2;
  final mid = lh.zeroExtend(w + 1) + hl.zeroExtend(w + 1);
  final full =
      ll.zeroExtend(2 * w) +
      (mid.zeroExtend(2 * w) << h) +
      (hh.zeroExtend(2 * w) << w);
  final low = full.getRange(0, w).named('mul_low');
  final high = (full.getRange(w) - corr).named('mul_high');
  final value = mux<Logic>(
    kind.eq(Const(InOrderMulKind.low, width: 2)),
    low,
    high,
  );
  return mux<Logic>(
    word,
    low.getRange(0, 32).signExtend(w),
    value,
  ).named('mul_result');
}
