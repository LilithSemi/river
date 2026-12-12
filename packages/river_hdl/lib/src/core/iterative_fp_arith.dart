import 'package:rohd/rohd.dart';

import 'fp_status.dart';

/// Shared multi-cycle IEEE-754 add, multiply, divide and precision convert.
///
/// One operation is in flight at a time, which matches the in-order execution
/// unit: an FP arithmetic micro-op parks at its mopStep and waits for [done].
/// The unit replaces the combinational adder and multiplier (an align shifter,
/// a normaliser, a rounder and a full 53x53 partial-product array, together the
/// largest block in the FP datapath) with one narrow step per cycle. It also
/// replaces the Newton-Raphson divide that borrowed those two units.
///
/// The align, add, normalise and divide steps are all carry logic, which is
/// what an FPGA slice does well, so they iterate one step per cycle. The
/// mantissa multiply is the exception: it stays a single wide product, because
/// yosys maps it onto DSP48E1 tiles and the DSP columns are nearly empty on
/// this part while the LUTs are the scarce resource. Measured on xc7s50, the
/// 53x53 product costs 12 DSP tiles and 144 LUTs, so iterating it would only
/// move work out of free silicon and into the resource that decides the route.
/// What the shared unit removes is the rest of the multiplier: the exponent
/// path, the normaliser and the rounder, which the add path already holds.
///
/// Every result is CORRECTLY ROUNDED to nearest, ties to even, because the
/// iteration keeps the exact low bits: the multiply keeps the full 2n-bit
/// product, the divide keeps the exact remainder, and the add keeps a guard,
/// a round and a sticky bit. Divide is therefore bit exact, which the older
/// Newton-Raphson form was not.
///
/// The unit serves the whole arithmetic family through operand-side selects,
/// the same ones the combinational units used:
///   fadd    a + b
///   fsub    a + (-b)                       [selNegB]
///   fmul    a * b                          [selMul]
///   fdiv    a / b                          [selDiv]
///   fmadd   (a*b) + c                      [selFma]
///   fmsub   (a*b) + (-c)                   [selFma, selNegB]
///   fnmsub  (-(a*b)) + c                   [selFma, selNegA]
///   fnmadd  (-(a*b)) + (-c)                [selFma, selNegA, selNegB]
///   fcvt    a, re-rounded at the other precision   [selCvt]
/// A fused multiply-add retains the complete product through alignment and
/// addition, including cancellation, and rounds only the final sum.
///
/// PRECISION. A unit wider than binary32 also serves the binary32 family, and
/// it does so without a converter on either side: [selSingle] tells it to read
/// the operand fields at binary32 and to round the answer back to binary32.
/// Widening is exact; guard and sticky information is retained until the
/// answer is rounded once at the destination precision.
///
/// [selCvt] flips the destination precision against the source, which is what
/// fcvt.s.d and fcvt.d.s ask for. Such a convert runs as an add of the operand
/// and a zero, so it costs no state of its own: the normalise, denormalise and
/// round stages already do the whole job.
///
/// Handshake (level-based, the same one [IterativeFpSqrt] uses): hold [start]
/// high with the operands valid; while idle the unit latches them and begins.
/// [done] rises when [result] is valid, and both hold until [start] drops.
class IterativeFpArith extends Module {
  /// Exponent field width (8 for binary32, 11 for binary64).
  final int exponentWidth;

  /// Mantissa field width (23 for binary32, 52 for binary64).
  final int mantissaWidth;

  /// The narrow format this unit also serves, when it is wider than that
  /// format. A unit built AT binary32 has no narrower format and ignores
  /// [selSingle] and [selCvt].
  final int singleExponentWidth;
  final int singleMantissaWidth;

  Logic get busy => output('busy');
  Logic get done => output('done');

  /// The packed {sign, exponent, mantissa} answer. A binary32 answer sits in
  /// the low bits with zeros above it.
  Logic get result => output('result');

  /// Architectural exception flags, valid with [done].
  Logic get flags => output('flags');

  IterativeFpArith(
    Logic clk,
    Logic reset,
    Logic start,
    Logic opA,
    Logic opB,
    Logic opC,
    Logic selFma,
    Logic selNegA,
    Logic selNegB,
    Logic selDiv,
    Logic selMul,
    Logic selCvt,
    Logic selSingle, {
    Logic? rm,
    int productSplit = 0,
    this.exponentWidth = 11,
    this.mantissaWidth = 52,
    this.singleExponentWidth = 8,
    this.singleMantissaWidth = 23,
    super.name = 'iterative_fp_arith',
  }) {
    final m = mantissaWidth;
    final e = exponentWidth;
    final w = 1 + e + m;
    // Significand bits: the hidden bit and the whole mantissa.
    final n = m + 1;
    if (productSplit < 0 || productSplit >= n) {
      throw ArgumentError.value(
        productSplit,
        'productSplit',
        'must be in [0, n)',
      );
    }
    // Working register: one carry bit, the significand, then guard, round and
    // sticky. Three low bits are enough because the only case that shifts left
    // by more than one is a cancelling subtract, and such a subtract loses no
    // bits in the alignment, so guard and round are zero there.
    final ww = n + 4;
    // The working exponent is signed and reaches about -(2*bias + 2*m).
    final expW = e + 3;
    final bias = (1 << (e - 1)) - 1;
    final fw = 2 * n + 4; // full product, carry and guard/round/sticky
    final cntW = (fw + 2).bitLength;

    // The narrow format. Every internal value stays in the WIDE exponent
    // domain, so a narrow operand adds this offset on the way in and a narrow
    // answer takes it off on the way out.
    final eS = singleExponentWidth;
    final mS = singleMantissaWidth;
    final nS = mS + 1;
    final wS = 1 + eS + mS;
    final biasS = (1 << (eS - 1)) - 1;
    final expOffset = bias - biasS;
    final dual = e > eS && m > mS;
    // Where the narrow significand sits in the working register: its top bit
    // stays at ww-2 and its guard, round and sticky follow underneath.
    final loS = ww - 1 - nS;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    opA = addInput('opA', opA, width: w);
    opB = addInput('opB', opB, width: w);
    opC = addInput('opC', opC, width: w);
    selFma = addInput('selFma', selFma);
    selNegA = addInput('selNegA', selNegA);
    selNegB = addInput('selNegB', selNegB);
    selDiv = addInput('selDiv', selDiv);
    selMul = addInput('selMul', selMul);
    selCvt = addInput('selCvt', selCvt);
    selSingle = addInput('selSingle', selSingle);
    final roundingInput = addInput('rm', rm ?? Const(0, width: 3), width: 3);

    final busy = addOutput('busy');
    final done = addOutput('done');
    final result = addOutput('result', width: w);
    final flags = addOutput('flags', width: 5);

    const sIdle = 0,
        sNormA = 1,
        sNormB = 2,
        sAlign = 3,
        sAddSub = 4,
        sDiv = 5,
        sLoad = 6,
        sNorm = 7,
        sDenorm = 8,
        sRound = 9,
        sDone = 10,
        sFmaNormC = 11,
        sFmaSetup = 12,
        sFmaAlign = 13,
        sFmaAdd = 14,
        sFmaNorm = 15,
        sMul = 16;
    Logic st(int v) => Const(v, width: 5);

    const opAdd = 0, opMul = 1, opDiv = 2;
    Logic oc(int v) => Const(v, width: 2);

    final state = Logic(name: 'state', width: 5);
    final cnt = Logic(name: 'cnt', width: cntW);
    final sigA = Logic(name: 'sigA', width: n);
    final sigB = Logic(name: 'sigB', width: n);
    final expA = Logic(name: 'expA', width: expW);
    final expB = Logic(name: 'expB', width: expW);
    // Running remainder for the divide.
    final acc = Logic(name: 'acc', width: n + 2);
    // The working significand: the aligned addend, then the sum, then the
    // normalised and rounded answer. It also collects the quotient bits.
    final rw = Logic(name: 'rw', width: ww);
    final expR = Logic(name: 'expR', width: expW);
    final sgn = Logic(name: 'sgn');
    final effSub = Logic(name: 'effSub');
    final curOp = Logic(name: 'curOp', width: 2);
    final fmaProduct = Logic(name: 'fmaProduct', width: 2 * n);
    final fmaExponent = Logic(name: 'fmaExponent', width: expW);
    final fmaC = Logic(name: 'fmaC', width: n);
    final fmaCExponent = Logic(name: 'fmaCExponent', width: expW);
    final fmaLarge = Logic(name: 'fmaLarge', width: fw);
    final fmaWork = Logic(name: 'fmaWork', width: fw);
    // The answer takes the narrow format. Latched, because the pack stage
    // reads it many cycles after the operands went in.
    final dstNarrow = Logic(name: 'dstNarrow');
    final roundingMode = Logic(name: 'roundingMode', width: 3);
    final flagsReg = Logic(name: 'flagsReg', width: 5);
    final specialFlags = Logic(name: 'specialFlags', width: 5);
    final tinyAfterRounding = Logic(name: 'tinyAfterRounding');
    final special = Logic(name: 'special');
    final specialHold = Logic(name: 'specialHold', width: w);
    final resReg = Logic(name: 'resReg', width: w);
    final fmaProductBigger = Logic(name: 'fmaProductBigger');
    final fmaCNonZero = Logic(name: 'fmaCNonZero');
    final fmaProductNonZero = Logic(name: 'fmaProductNonZero');

    // ---------------------------------------------------------------- decode

    // FMA sign controls apply to the product and addend, not the multiply's
    // input operands. Keep the product unrounded until the three-operand sum.
    final negAeff = ~selFma & ~selDiv & selNegA;
    final negBeff = ~selFma & ~selDiv & selNegB;
    final rawA = opA;
    final rawB = opB;

    final cvt = dual ? selCvt : Const(0);
    final narrowA = dual ? selSingle : Const(0);
    final narrowB = dual ? selSingle : Const(0);
    final narrowOut = dual ? mux<Logic>(cvt, ~selSingle, selSingle) : Const(0);

    final opNew = mux<Logic>(
      selDiv,
      oc(opDiv),
      mux<Logic>(selMul | selFma, oc(opMul), oc(opAdd)),
    );
    final newIsAdd = opNew.eq(oc(opAdd));
    final newIsMul = opNew.eq(oc(opMul));

    final allOne = Const((1 << e) - 1, width: e);

    // Unpack one operand into the wide domain. A narrow operand widens here
    // exactly: its mantissa moves up and its exponent takes the bias offset.
    // A subnormal carries no hidden bit and its exponent starts at the
    // smallest normal one, so the normalise states below shift it up.
    ({Logic sign, Logic sig, Logic exp, Logic isNaN, Logic isInf, Logic isZero})
    unpack(Logic raw, Logic narrow, Logic neg) {
      final wExp = raw.slice(w - 2, m);
      final wMan = raw.slice(m - 1, 0);
      final wExp0 = ~wExp.or();
      final wMan0 = ~wMan.or();
      final wMax = wExp.eq(allOne);
      if (!dual) {
        return (
          sign: raw[w - 1] ^ neg,
          sig: [~wExp0, wMan].swizzle(),
          exp: mux<Logic>(wExp0, Const(1, width: expW), wExp.zeroExtend(expW)),
          isNaN: wMax & ~wMan0,
          isInf: wMax & wMan0,
          isZero: wExp0 & wMan0,
        );
      }
      final sExp = raw.slice(wS - 2, mS);
      final sMan = raw.slice(mS - 1, 0);
      final sExp0 = ~sExp.or();
      final sMan0 = ~sMan.or();
      final sMax = sExp.eq(Const((1 << eS) - 1, width: eS));
      final exp0 = mux<Logic>(narrow, sExp0, wExp0);
      final man0 = mux<Logic>(narrow, sMan0, wMan0);
      final expMax = mux<Logic>(narrow, sMax, wMax);
      return (
        sign: mux<Logic>(narrow, raw[wS - 1], raw[w - 1]) ^ neg,
        sig: mux<Logic>(
          narrow,
          [~exp0, sMan, Const(0, width: m - mS)].swizzle(),
          [~exp0, wMan].swizzle(),
        ),
        exp: mux<Logic>(
          narrow,
          mux<Logic>(
            sExp0,
            Const(1 + expOffset, width: expW),
            sExp.zeroExtend(expW) + Const(expOffset, width: expW),
          ),
          mux<Logic>(wExp0, Const(1, width: expW), wExp.zeroExtend(expW)),
        ),
        isNaN: expMax & ~man0,
        isInf: expMax & man0,
        isZero: exp0 & man0,
      );
    }

    final ua = unpack(rawA, narrowA, negAeff);
    final ub = unpack(rawB, narrowB, negBeff);
    final uc = unpack(opC, narrowB, selNegB);

    // A convert reads one operand only. It runs as an add of that operand and
    // a zero, so the right side is silenced here: same exponent, so nothing
    // shifts, and a zero significand, so the sum is the operand itself.
    final bSig = mux<Logic>(cvt, Const(0, width: n), ub.sig);
    final bExp = mux<Logic>(cvt, ua.exp, ub.exp);
    final bSign = mux<Logic>(cvt, ua.sign, ub.sign);
    final bNaN = ~cvt & ub.isNaN;
    final bInf = ~cvt & ub.isInf;
    // A convert of a zero must still give a signed zero, so the b side reports
    // the a side's zero and the both-zero rule below returns it.
    final bZeroRaw = mux<Logic>(cvt, ua.isZero, ub.isZero);

    // An add wants the larger magnitude first, so the alignment only ever
    // shifts the right operand and the subtract never borrows. The compare is
    // Magnitudes sort in encoded exponent/fraction order, including the
    // subnormal-to-normal boundary. Compare before unpacking so exponent
    // rebiasing and hidden-bit selection are not on the ordering path.
    // Conversion uses a synthetic zero addend and never needs a swap.
    // Compare short groups in parallel to limit the carry chain.
    Logic magnitudeGte(int magnitudeWidth) {
      const groupWidth = 16;
      final lowEnd = magnitudeWidth < groupWidth ? magnitudeWidth : groupWidth;
      var ordered = rawA.getRange(0, lowEnd).gte(rawB.getRange(0, lowEnd));
      for (var low = lowEnd; low < magnitudeWidth; low += groupWidth) {
        final high = low + groupWidth < magnitudeWidth
            ? low + groupWidth
            : magnitudeWidth;
        final a = rawA.getRange(low, high);
        final b = rawB.getRange(low, high);
        ordered = a.gt(b) | (a.eq(b) & ordered);
      }
      return ordered;
    }

    final wideOrder = magnitudeGte(w - 1);
    final rawOrder = dual
        ? mux<Logic>(narrowA, magnitudeGte(wS - 1), wideOrder)
        : wideOrder;
    final aBigger = cvt | rawOrder;
    final swapAB = (newIsAdd & ~aBigger).named('swapAB');

    final signA = mux<Logic>(swapAB, bSign, ua.sign);
    final signB = mux<Logic>(swapAB, ua.sign, bSign);
    final sigAload = mux<Logic>(swapAB, bSig, ua.sig);
    final sigBload = mux<Logic>(swapAB, ua.sig, bSig);
    // Equal encoded exponents unpack to the same value. Only the
    // significand and sign need the fraction comparison to break the tie.
    final wideExpLess = rawA.getRange(m, w - 1).lt(rawB.getRange(m, w - 1));
    final expLess = dual
        ? mux<Logic>(
            narrowA,
            rawA.getRange(mS, wS - 1).lt(rawB.getRange(mS, wS - 1)),
            wideExpLess,
          )
        : wideExpLess;
    final swapExp = (newIsAdd & ~cvt & expLess).named('swapExp');
    final expAload = mux<Logic>(swapExp, bExp, ua.exp);
    final expBload = mux<Logic>(swapExp, ua.exp, bExp);
    final aNaN = ua.isNaN;
    final bNaNs = bNaN;
    final aInf = ua.isInf;
    final bInfs = bInf;
    final aZero = ua.isZero;
    final bZero = bZeroRaw;

    // Special operands. Every special answer is a constant, so the whole
    // family costs one narrow mux and no wide one. An add with ONE zero
    // operand is not special: it runs the ordinary path with a zero addend,
    // which re-rounds the other operand at the destination format. That is
    // what a convert needs. FMA handles its three-operand specials separately.
    final xorSign = ua.sign ^ bSign;
    final anyNaN = aNaN | bNaNs;
    final mulBad = (aInf & bZero) | (bInfs & aZero);
    final divBad = (aInf & bInfs) | (aZero & bZero);
    final addBad = aInf & bInfs & xorSign;
    final opBad = mux<Logic>(
      newIsAdd,
      addBad,
      mux<Logic>(newIsMul, mulBad, divBad),
    );
    final isNaNres = anyNaN | opBad;
    // An add gives an infinity when either operand is infinite.
    // Divide by zero gives an infinity too.
    final isInfRes =
        ~isNaNres &
        mux<Logic>(
          newIsAdd,
          aInf | bInfs,
          mux<Logic>(newIsMul, aInf | bInfs, aInf | bZero),
        );
    // Opposite-sign zeros give -0 only for RDN; like-sign zeros keep their sign.
    // Initial special cases use the incoming mode, before it is latched.
    final roundDown = roundingInput.eq(Const(2, width: 3));
    final addZeroSign = (ua.sign & bSign) | (roundDown & (ua.sign | bSign));
    final constSign =
        ~isNaNres &
        mux<Logic>(
          newIsAdd,
          mux<Logic>(
            aInf | bInfs,
            mux<Logic>(aInf, ua.sign, bSign),
            addZeroSign,
          ),
          xorSign,
        );
    final specHit = mux<Logic>(
      newIsAdd,
      anyNaN | aInf | bInfs | (aZero & bZero),
      anyNaN | opBad | aInf | bInfs | aZero | bZero,
    );

    // Pack a constant at one format: all-ones exponent for a NaN or an
    // infinity, top mantissa bit for a NaN, zero for everything else.
    Logic constWide() => [
      constSign,
      mux<Logic>(isNaNres | isInfRes, allOne, Const(0, width: e)),
      isNaNres,
      Const(0, width: m - 1),
    ].swizzle();
    Logic constNarrow() => [
      Const(0, width: w - wS),
      constSign,
      mux<Logic>(
        isNaNres | isInfRes,
        Const((1 << eS) - 1, width: eS),
        Const(0, width: eS),
      ),
      isNaNres,
      Const(0, width: mS - 1),
    ].swizzle();
    final specVal = dual
        ? mux<Logic>(narrowOut, constNarrow(), constWide())
        : constWide();

    // Three-operand FMA special cases must be resolved before rounding. A
    // finite product that exceeds the output range is not an infinity here.
    final fmaProductSign = ua.sign ^ ub.sign ^ selNegA;
    final fmaProductInf = (ua.isInf | ub.isInf) & ~anyNaN & ~mulBad;
    final fmaInvalidSum = fmaProductInf & uc.isInf & (fmaProductSign ^ uc.sign);
    final fmaNaN = anyNaN | uc.isNaN | mulBad | fmaInvalidSum;
    final fmaInf = ~fmaNaN & (fmaProductInf | uc.isInf);
    final fmaZero = (ua.isZero | ub.isZero) & uc.isZero;
    final fmaSign =
        ~fmaNaN &
        mux<Logic>(
          fmaProductInf,
          fmaProductSign,
          mux<Logic>(
            uc.isInf,
            uc.sign,
            (fmaProductSign & uc.sign) |
                (roundDown & (fmaProductSign | uc.sign)),
          ),
        );
    Logic fmaConstant(bool narrow) {
      final eb = narrow ? eS : e;
      final mb = narrow ? mS : m;
      return [
        if (narrow && w > wS) Const(0, width: w - wS),
        fmaSign,
        mux<Logic>(
          fmaNaN | fmaInf,
          Const((1 << eb) - 1, width: eb),
          Const(0, width: eb),
        ),
        fmaNaN,
        Const(0, width: mb - 1),
      ].swizzle();
    }

    final fmaSpecialValue = dual
        ? mux<Logic>(narrowOut, fmaConstant(true), fmaConstant(false))
        : fmaConstant(false);
    final initialSpecial = mux<Logic>(
      selFma,
      fmaNaN | fmaInf | fmaZero,
      specHit,
    );
    Logic quietBit(Logic operand) => dual
        ? mux<Logic>(selSingle, operand[mS - 1], operand[m - 1])
        : operand[m - 1];
    final signalingA = ua.isNaN & ~quietBit(opA);
    final signalingB = ub.isNaN & ~quietBit(opB);
    final signalingC = uc.isNaN & ~quietBit(opC);
    final invalid = mux<Logic>(
      selFma,
      signalingA | signalingB | signalingC | mulBad | fmaInvalidSum,
      signalingA | (~cvt & signalingB) | opBad,
    );
    final divideByZero =
        ~selFma & opNew.eq(oc(opDiv)) & bZero & ~aZero & ~aInf & ~anyNaN;
    final initialFlags = fpExceptionFlags(
      invalid: invalid,
      divideByZero: divideByZero,
    );

    // ------------------------------------------------------------- iteration

    // Sticky-preserving right shift: bit 0 keeps the OR of everything that has
    // left the significand, so no low bit is ever lost.
    Logic stickyRight(Logic v) =>
        [Const(0), v.slice(ww - 1, 2), v[1] | v[0]].swizzle();

    // Setup taken when both significands are normalised.
    final dDiff = expA - expB;
    final dCap = mux<Logic>(
      dDiff.gt(Const(ww, width: expW)),
      Const(ww, width: expW),
      dDiff,
    );
    final alignLoad = [Const(0), sigB, Const(0, width: 3)].swizzle();

    // Divide: a radix-2 restoring recurrence against twice the divisor, so the
    // running remainder always stays below it and one subtract per step is
    // enough. n+2 steps give n significand bits plus a guard bit.
    final divisor = [Const(0), sigB, Const(0)].swizzle();
    final rem2 = [acc.slice(n, 0), Const(0)].swizzle();
    final divGe = rem2.gte(divisor);
    final accDiv = mux<Logic>(divGe, rem2 - divisor, rem2);
    final rwDiv = [rw.slice(ww - 2, 0), divGe].swizzle();

    // Add: the left operand sits at the significand position with the guard,
    // round and sticky bits below it. The magnitude order was fixed at load,
    // so a subtract never borrows.
    // Select subtraction at the adder inputs so both operations share a carry
    // chain, including the wider FMA path. Selecting between completed sums
    // and differences builds two wide carry chains and an output mux.
    Logic addSub(Logic a, Logic b) =>
        a + (b ^ effSub.signExtend(b.width)) + effSub.zeroExtend(a.width);
    final aWide = [Const(0), sigA, Const(0, width: 3)].swizzle();
    final addRes = addSub(aWide, rw);

    // Load the multiply or divide answer into the working register. The
    // product of two normalised significands has its top bit in one of two
    // places, and so has the quotient, so each is a two-way shift.
    //
    // The full 2n-bit significand product. The multiplier maps onto DSP
    // tiles, and its result goes to a register, so the normalise and sticky
    // logic after it has its own cycle. The state sMul waits for it.
    // This datapath register needs no reset: reset returns the controller to
    // idle, and the product is captured before sLoad can consume it. Keeping
    // reset off the product also reduces the domain reset's fanout.
    // ECP5 can register two partial products before the final addition.
    // sNormB captures stable operands, sMul captures the sum, and sLoad
    // consumes it, preserving the existing completion cycle (also for FMA).
    Logic productInput;
    if (productSplit == 0) {
      productInput = sigA.zeroExtend(2 * n) * sigB.zeroExtend(2 * n);
    } else {
      final lowWidth = n + productSplit;
      final highWidth = 2 * n - productSplit;
      final low = flop(
        clk,
        sigA.getRange(0, productSplit).zeroExtend(lowWidth) *
            sigB.zeroExtend(lowWidth),
      ).named('prodLowQ');
      final high = flop(
        clk,
        sigA.getRange(productSplit, n).zeroExtend(highWidth) *
            sigB.zeroExtend(highWidth),
      ).named('prodHighQ');
      productInput =
          low.zeroExtend(2 * n) +
          [high, Const(0, width: productSplit)].swizzle();
    }
    final prod = flop(clk, productInput).named('prodQ');
    final prodHi = prod[2 * n - 1];
    final mulR = [
      Const(0),
      mux<Logic>(
        prodHi,
        prod.slice(2 * n - 1, n),
        prod.slice(2 * n - 2, n - 1),
      ),
      mux<Logic>(prodHi, prod[n - 1], prod[n - 2]),
      Const(0),
      mux<Logic>(prodHi, prod.slice(n - 2, 0).or(), prod.slice(n - 3, 0).or()),
    ].swizzle();
    final mulExp =
        expA + expB - Const(bias, width: expW) + prodHi.zeroExtend(expW);

    final quotHi = rw[n + 1];
    final remNz = acc.or();
    final divR =
        mux<Logic>(
          quotHi,
          [rw.slice(ww - 2, 0), Const(0)].swizzle(),
          [rw.slice(ww - 3, 0), Const(0, width: 2)].swizzle(),
        ) |
        remNz.zeroExtend(ww);
    final divExp =
        expA - expB + Const(bias, width: expW) - (~quotHi).zeroExtend(expW);

    final loadIsMul = curOp.eq(oc(opMul));

    final fmaPWide = [Const(0), fmaProduct, Const(0, width: 3)].swizzle();
    final fmaCWide = [Const(0), fmaC, Const(0, width: n + 3)].swizzle();
    final productExpGreater = mux<Logic>(
      fmaExponent[expW - 1] ^ fmaCExponent[expW - 1],
      ~fmaExponent[expW - 1],
      fmaExponent.gt(fmaCExponent),
    );
    final productBiggerNow =
        ~fmaC.or() |
        (fmaProduct.or() &
            (productExpGreater |
                (fmaExponent.eq(fmaCExponent) & fmaPWide.gte(fmaCWide))));
    final productBigger = fmaProductBigger;
    final fmaBigExponent = mux<Logic>(productBigger, fmaExponent, fmaCExponent);
    final fmaSmallExponent = mux<Logic>(
      productBigger,
      fmaCExponent,
      fmaExponent,
    );
    final fmaSmall = mux<Logic>(productBigger, fmaCWide, fmaPWide);
    final fmaDistance = mux<Logic>(
      mux<Logic>(productBigger, fmaCNonZero, fmaProductNonZero),
      fmaBigExponent - fmaSmallExponent,
      Const(0, width: expW),
    );
    final fmaCap = mux<Logic>(
      fmaDistance.gt(Const(fw, width: expW)),
      Const(fw, width: expW),
      fmaDistance,
    );
    Logic fmaShift(Logic v) =>
        [Const(0), v.slice(fw - 1, 2), v[1] | v[0]].swizzle();

    // Normalise. A carry out of the significand shifts right once; a cancelling
    // subtract shifts left until the top bit appears.
    final normCarry = rw[ww - 1];
    final normHit = rw[ww - 2];
    final rZero = ~rw.or();
    // Where the answer stops being normal. The wide format runs out at 1; the
    // narrow one runs out that many wide exponents higher.
    final expThresh = dual
        ? mux<Logic>(
            dstNarrow,
            Const(1 + expOffset, width: expW),
            Const(1, width: expW),
          )
        : Const(1, width: expW);
    // Exponent still to make up before the answer becomes subnormal. It is
    // positive exactly when the answer underflows.
    final downAmt = expThresh - expR;
    final underflow = ~downAmt[expW - 1] & downAmt.or();
    final downCap = mux<Logic>(
      downAmt.gt(Const(ww, width: expW)),
      Const(ww, width: expW),
      downAmt,
    );

    // Round in the accepted instruction's mode, then pack. The destination picks
    // where the significand stops and where guard and sticky begin.
    final sigOutW = rw.slice(ww - 2, 3);
    final sigOut = dual
        ? mux<Logic>(dstNarrow, rw.slice(ww - 2, loS).zeroExtend(n), sigOutW)
        : sigOutW;
    final gBit = dual ? mux<Logic>(dstNarrow, rw[loS - 1], rw[2]) : rw[2];
    final sBit = dual
        ? mux<Logic>(dstNarrow, rw.slice(loS - 2, 0).or(), rw[1] | rw[0])
        : rw[1] | rw[0];
    final lBit = dual ? mux<Logic>(dstNarrow, rw[loS], rw[3]) : rw[3];
    final roundUp = fpRoundUp(
      rm: roundingMode,
      sign: sgn,
      guard: gBit,
      sticky: sBit,
      lsb: lBit,
    );
    final roundedNow = sigOut.zeroExtend(n + 1) + roundUp.zeroExtend(n + 1);
    final roundCarryNow =
        roundUp &
        (dual
            ? mux<Logic>(dstNarrow, rw.slice(ww - 2, loS).and(), sigOutW.and())
            : sigOutW.and());
    // The last denormalize cycle holds rw before the round state.
    final rounded = flop(clk, roundedNow).named('roundedQ');
    final roundCarry = dual
        ? mux<Logic>(dstNarrow, rounded[nS], rounded[n])
        : rounded[n];
    final hidden =
        roundCarry |
        (dual
            ? mux<Logic>(dstNarrow, rounded[nS - 1], rounded[n - 1])
            : rounded[n - 1]);
    // The answer exponent, brought back to the destination bias.
    final expFin = expR + roundCarry.zeroExtend(expW);
    final expDst = dual
        ? mux<Logic>(dstNarrow, expFin - Const(expOffset, width: expW), expFin)
        : expFin;
    final overflow =
        ~expDst[expW - 1] &
        expDst.gte(
          dual
              ? mux<Logic>(
                  dstNarrow,
                  Const((1 << eS) - 1, width: expW),
                  Const((1 << e) - 1, width: expW),
                )
              : Const((1 << e) - 1, width: expW),
        );

    Logic packWide() => [
      sgn,
      mux<Logic>(hidden, expDst.slice(e - 1, 0), Const(0, width: e)),
      mux<Logic>(roundCarry, Const(0, width: m), rounded.slice(m - 1, 0)),
    ].swizzle();
    Logic packNarrow() => [
      Const(0, width: w - wS),
      sgn,
      mux<Logic>(hidden, expDst.slice(eS - 1, 0), Const(0, width: eS)),
      mux<Logic>(roundCarry, Const(0, width: mS), rounded.slice(mS - 1, 0)),
    ].swizzle();
    final overflowInfinity = fpOverflowToInfinity(roundingMode, sgn);
    Logic infWide() => [
      sgn,
      mux<Logic>(overflowInfinity, allOne, Const((1 << e) - 2, width: e)),
      mux<Logic>(
        overflowInfinity,
        Const(0, width: m),
        Const((BigInt.one << m) - BigInt.one, width: m),
      ),
    ].swizzle();
    Logic infNarrow() => [
      Const(0, width: w - wS),
      sgn,
      mux<Logic>(
        overflowInfinity,
        Const((1 << eS) - 1, width: eS),
        Const((1 << eS) - 2, width: eS),
      ),
      mux<Logic>(
        overflowInfinity,
        Const(0, width: mS),
        Const((BigInt.one << mS) - BigInt.one, width: mS),
      ),
    ].swizzle();
    final packed = dual
        ? mux<Logic>(
            overflow,
            mux<Logic>(dstNarrow, infNarrow(), infWide()),
            mux<Logic>(dstNarrow, packNarrow(), packWide()),
          )
        : mux<Logic>(overflow, infWide(), packWide());

    busy <= state.neq(st(sIdle));
    done <= state.eq(st(sDone));
    result <= resReg;
    flags <= flagsReg;
    final inexact = gBit | sBit;
    final roundedFlags = fpExceptionFlags(
      overflow: overflow,
      underflow: tinyAfterRounding & inexact,
      inexact: overflow | inexact,
    );
    final cancelledSign = roundingMode.eq(Const(2, width: 3));
    final cancelledZero = dual
        ? mux<Logic>(
            dstNarrow,
            [
              Const(0, width: w - wS),
              cancelledSign,
              Const(0, width: wS - 1),
            ].swizzle(),
            [cancelledSign, Const(0, width: w - 1)].swizzle(),
          )
        : [cancelledSign, Const(0, width: w - 1)].swizzle();

    Sequential(clk, [
      If(
        reset,
        then: [
          state < sIdle,
          cnt < 0,
          sigA < 0,
          sigB < 0,
          expA < 0,
          expB < 0,
          acc < 0,
          rw < 0,
          expR < 0,
          sgn < 0,
          effSub < 0,
          curOp < 0,
          fmaC < 0,
          fmaCExponent < 0,
          // FMA scratch is loaded before use: product/exponent in sLoad,
          // large/work in sFmaSetup. Resetting the controller is sufficient.
          dstNarrow < 0,
          roundingMode < 0,
          flagsReg < 0,
          specialFlags < 0,
          tinyAfterRounding < 0,
          special < 0,
          specialHold < 0,
          resReg < 0,
          fmaProductBigger < 0,
          fmaCNonZero < 0,
          fmaProductNonZero < 0,
        ],
        orElse: [
          Case(state, [
            CaseItem(st(sIdle), [
              If(
                start,
                then: [
                  curOp < opNew,
                  sgn < mux<Logic>(newIsAdd, signA, xorSign),
                  effSub < (newIsAdd & xorSign),
                  sigA < sigAload,
                  sigB < sigBload,
                  expA < expAload,
                  expB < expBload,
                  dstNarrow < narrowOut,
                  roundingMode < roundingInput,
                  flagsReg < 0,
                  specialFlags < initialFlags,
                  tinyAfterRounding < 0,
                  fmaC < uc.sig,
                  fmaCExponent < uc.exp,
                  special < initialSpecial,
                  specialHold < mux<Logic>(selFma, fmaSpecialValue, specVal),
                  If(
                    initialSpecial,
                    then: [state < sRound],
                    orElse: [state < sNormA],
                  ),
                ],
              ),
            ]),
            // Shift a subnormal up until the hidden bit appears. A normal
            // operand passes through in one cycle. The zero test only guards
            // against a hang: an add with a zero addend reaches sNormB with a
            // zero significand on purpose.
            CaseItem(st(sNormA), [
              If(
                sigA[n - 1] | ~sigA.or(),
                then: [state < sNormB],
                orElse: [
                  sigA < [sigA.slice(n - 2, 0), Const(0)].swizzle(),
                  expA < expA - 1,
                ],
              ),
            ]),
            CaseItem(st(sNormB), [
              If(
                sigB[n - 1] | ~sigB.or(),
                then: [
                  Case(
                    curOp,
                    [
                      // The product register takes the result of the two
                      // significand registers in this state.
                      CaseItem(oc(opMul), [state < sMul]),
                      CaseItem(oc(opDiv), [
                        acc < sigA.zeroExtend(n + 2),
                        // The quotient bits shift into the working register.
                        rw < 0,
                        cnt < Const(n + 2, width: cntW),
                        state < sDiv,
                      ]),
                    ],
                    defaultItem: [
                      rw < alignLoad,
                      expR < expA,
                      cnt < dCap.getRange(0, cntW),
                      state < sAlign,
                    ],
                  ),
                ],
                orElse: [
                  sigB < [sigB.slice(n - 2, 0), Const(0)].swizzle(),
                  expB < expB - 1,
                ],
              ),
            ]),
            CaseItem(st(sDiv), [
              acc < accDiv,
              rw < rwDiv,
              cnt < cnt - 1,
              If(cnt.eq(Const(1, width: cntW)), then: [state < sLoad]),
            ]),
            CaseItem(st(sAlign), [
              If(
                cnt.eq(Const(0, width: cntW)),
                then: [state < sAddSub],
                orElse: [rw < stickyRight(rw), cnt < cnt - 1],
              ),
            ]),
            CaseItem(st(sAddSub), [rw < addRes, state < sNorm]),
            CaseItem(st(sMul), [state < sLoad]),
            CaseItem(st(sLoad), [
              If(
                selFma,
                then: [
                  fmaProduct <
                      mux<Logic>(
                        prodHi,
                        prod,
                        [prod.slice(2 * n - 2, 0), Const(0)].swizzle(),
                      ),
                  fmaExponent < mulExp,
                  state < sFmaNormC,
                ],
                orElse: [
                  rw < mux<Logic>(loadIsMul, mulR, divR),
                  expR < mux<Logic>(loadIsMul, mulExp, divExp),
                  state < sNorm,
                ],
              ),
            ]),
            CaseItem(st(sFmaNormC), [
              // The final normalization cycle holds the operands.
              fmaProductBigger < productBiggerNow,
              fmaCNonZero < fmaC.or(),
              fmaProductNonZero < fmaProduct.or(),
              If(
                fmaC[n - 1] | ~fmaC.or(),
                then: [state < sFmaSetup],
                orElse: [
                  fmaC < [fmaC.slice(n - 2, 0), Const(0)].swizzle(),
                  fmaCExponent < fmaCExponent - 1,
                ],
              ),
            ]),
            CaseItem(st(sFmaSetup), [
              fmaLarge < mux<Logic>(productBigger, fmaPWide, fmaCWide),
              fmaWork < fmaSmall,
              expR < fmaBigExponent,
              sgn < mux<Logic>(productBigger, fmaProductSign, uc.sign),
              effSub < (fmaProductSign ^ uc.sign),
              cnt < fmaCap.getRange(0, cntW),
              state < sFmaAlign,
            ]),
            CaseItem(st(sFmaAlign), [
              If(
                cnt.eq(0),
                then: [state < sFmaAdd],
                orElse: [fmaWork < fmaShift(fmaWork), cnt < cnt - 1],
              ),
            ]),
            CaseItem(st(sFmaAdd), [
              fmaWork < addSub(fmaLarge, fmaWork),
              state < sFmaNorm,
            ]),
            CaseItem(st(sFmaNorm), [
              If(
                fmaWork[fw - 1],
                then: [fmaWork < fmaShift(fmaWork), expR < expR + 1],
                orElse: [
                  If(
                    fmaWork[fw - 2] | ~fmaWork.or(),
                    then: [
                      // Jam only AFTER cancellation: no product bit may be lost
                      // before its position in the final significand is known.
                      rw <
                          [
                            fmaWork.slice(fw - 1, n + 1),
                            fmaWork.slice(n, 0).or(),
                          ].swizzle(),
                      state < sNorm,
                    ],
                    orElse: [
                      fmaWork < [fmaWork.slice(fw - 2, 0), Const(0)].swizzle(),
                      expR < expR - 1,
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(st(sNorm), [
              If(
                normCarry,
                then: [rw < stickyRight(rw), expR < expR + 1],
                orElse: [
                  If(
                    normHit,
                    then: [
                      cnt <
                          mux<Logic>(
                            underflow,
                            downCap.getRange(0, cntW),
                            Const(0, width: cntW),
                          ),
                      // Unbounded-exponent rounding determines tininess;
                      // subnormal rounding can subsequently reach minNormal.
                      tinyAfterRounding <
                          underflow & ~(downAmt.eq(1) & roundCarryNow),
                      expR < mux<Logic>(underflow, expThresh, expR),
                      state < sDenorm,
                    ],
                    orElse: [
                      // Exact cancellation gives -0 only for RDN.
                      If(
                        rZero,
                        then: [
                          special < 1,
                          specialHold < cancelledZero,
                          state < sRound,
                        ],
                        orElse: [
                          rw < [rw.slice(ww - 2, 0), Const(0)].swizzle(),
                          expR < expR - 1,
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(st(sDenorm), [
              If(
                cnt.eq(Const(0, width: cntW)),
                then: [state < sRound],
                orElse: [rw < stickyRight(rw), cnt < cnt - 1],
              ),
            ]),
            CaseItem(st(sRound), [
              resReg < mux<Logic>(special, specialHold, packed),
              flagsReg < mux<Logic>(special, specialFlags, roundedFlags),
              state < sDone,
            ]),
            CaseItem(st(sDone), [
              If(~start, then: [state < sIdle]),
            ]),
          ]),
        ],
      ),
    ]);
  }
}
