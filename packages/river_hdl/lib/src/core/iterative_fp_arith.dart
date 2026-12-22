import 'dart:math' as math;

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
        sMul = 16,
        sSetup = 17;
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
    // The operand signs and classes, held so that the special cases and the
    // magnitude order have their own cycle after the unpack.
    final signAQ = Logic(name: 'signAQ');
    final signBQ = Logic(name: 'signBQ');
    final signCQ = Logic(name: 'signCQ');
    final classA = Logic(name: 'classA', width: 3);
    final classB = Logic(name: 'classB', width: 3);
    final classC = Logic(name: 'classC', width: 3);
    final signalingQ = Logic(name: 'signalingQ');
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
    // on the unpacked exponent and significand, including the conversion's
    // synthetic zero addend. It reads the registers in the setup state, one
    // cycle after the unpack, and the swap exchanges the registers there.
    final curIsAdd = curOp.eq(oc(opAdd));
    final curIsMul = curOp.eq(oc(opMul));
    final aBigger = expA.gt(expB) | (expA.eq(expB) & sigA.gte(sigB));
    final swapAB = curIsAdd & ~aBigger;

    final signA = mux<Logic>(swapAB, signBQ, signAQ);
    final aNaN = classA[2];
    final aInf = classA[1];
    final aZero = classA[0];
    final bNaNs = classB[2];
    final bInfs = classB[1];
    final bZero = classB[0];
    final cNaN = classC[2];
    final cInf = classC[1];
    final cZero = classC[0];

    // Special operands. Every special answer is a constant, so the whole
    // family costs one narrow mux and no wide one. An add with ONE zero
    // operand is not special: it runs the ordinary path with a zero addend,
    // which re-rounds the other operand at the destination format. That is
    // what a convert needs. FMA handles its three-operand specials separately.
    // Each test reads the class registers and does not need the swap.
    final xorSign = signAQ ^ signBQ;
    final anyNaN = aNaN | bNaNs;
    final mulBad = (aInf & bZero) | (bInfs & aZero);
    final divBad = (aInf & bInfs) | (aZero & bZero);
    final addBad = aInf & bInfs & xorSign;
    final opBad = mux<Logic>(
      curIsAdd,
      addBad,
      mux<Logic>(curIsMul, mulBad, divBad),
    );
    final isNaNres = anyNaN | opBad;
    // An add gives an infinity when one operand is infinite. Divide by zero
    // gives an infinity too.
    final isInfRes =
        ~isNaNres & mux<Logic>(curIsAdd | curIsMul, aInf | bInfs, aInf | bZero);
    // Opposite-sign zeros give -0 only for RDN; like-sign zeros keep their sign.
    final roundDown = roundingMode.eq(Const(2, width: 3));
    final addZeroSign = (signAQ & signBQ) | (roundDown & (signAQ | signBQ));
    final constSign =
        ~isNaNres &
        mux<Logic>(
          curIsAdd,
          mux<Logic>(
            aInf | bInfs,
            mux<Logic>(aInf, signAQ, signBQ),
            addZeroSign,
          ),
          xorSign,
        );
    final specHit = mux<Logic>(
      curIsAdd,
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
        ? mux<Logic>(dstNarrow, constNarrow(), constWide())
        : constWide();

    // Three-operand FMA special cases must be resolved before rounding. A
    // finite product that exceeds the output range is not an infinity here.
    final fmaProductSign = signAQ ^ signBQ ^ selNegA;
    final fmaProductInf = (aInf | bInfs) & ~anyNaN & ~mulBad;
    final fmaInvalidSum = fmaProductInf & cInf & (fmaProductSign ^ signCQ);
    final fmaNaN = anyNaN | cNaN | mulBad | fmaInvalidSum;
    final fmaInf = ~fmaNaN & (fmaProductInf | cInf);
    final fmaZero = (aZero | bZero) & cZero;
    final fmaSign =
        ~fmaNaN &
        mux<Logic>(
          fmaProductInf,
          fmaProductSign,
          mux<Logic>(
            cInf,
            signCQ,
            (fmaProductSign & signCQ) | (roundDown & (fmaProductSign | signCQ)),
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
        ? mux<Logic>(dstNarrow, fmaConstant(true), fmaConstant(false))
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
    final signalingLoad = mux<Logic>(
      selFma,
      signalingA | signalingB | signalingC,
      signalingA | (~cvt & signalingB),
    );
    final invalid =
        signalingQ | mux<Logic>(selFma, mulBad | fmaInvalidSum, opBad);
    final divideByZero =
        ~selFma & curOp.eq(oc(opDiv)) & bZero & ~aZero & ~aInf & ~anyNaN;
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
    // The full 2n-bit significand product, in registered stages. A column is
    // one 24-bit slice of A times all of B. It is a chain of rows, each a
    // 17-bit slice of B plus the bits above the last row, which is the
    // cascade a DSP tile has. There is a register after each second row and
    // one after the sum of the columns. The state sMul waits for them.
    const aChunk = 24;
    const bChunk = 17;
    final mulRows = (n / bChunk).ceil();
    final mulStages = (mulRows / 2).ceil() + 1;
    Logic column(Logic a) {
      final low = <Logic>[];
      Logic? carry;
      late Logic top;
      for (var j = 0; j < mulRows; j++) {
        final lo = j * bChunk;
        final hi = math.min(lo + bChunk, n) - 1;
        final width = a.width + hi - lo + 1;
        var row = a.zeroExtend(width) * sigB.slice(hi, lo).zeroExtend(width);
        if (carry != null) row = row + carry.zeroExtend(width);
        final last = j == mulRows - 1;
        if (j.isOdd || last) row = flop(clk, row);
        if (last) {
          top = row;
        } else {
          final bits = row.slice(bChunk - 1, 0);
          low.add(j.isOdd ? bits : flop(clk, bits));
          carry = row.slice(width - 1, bChunk);
        }
      }
      return [top, ...low.reversed].swizzle();
    }

    Logic? columnSum;
    for (var lo = 0; lo < n; lo += aChunk) {
      final hi = math.min(lo + aChunk, n) - 1;
      final shifted = [
        column(sigA.slice(hi, lo)),
        if (lo > 0) Const(0, width: lo),
      ].swizzle().zeroExtend(2 * n);
      columnSum = columnSum == null ? shifted : columnSum + shifted;
    }
    final prod = flop(clk, columnSum!).named('prodQ');
    // Cycles since the last write of a significand register. The product
    // register is valid when the count reaches the number of stages.
    final normDoneA = sigA[n - 1] | ~sigA.or();
    final normDoneB = sigB[n - 1] | ~sigB.or();
    final mulAge = Logic(name: 'mulAge', width: mulStages.bitLength);
    mulAge <=
        flop(
          clk,
          mux<Logic>(
            state.eq(st(sIdle)) |
                state.eq(st(sSetup)) |
                (state.eq(st(sNormA)) & ~normDoneA) |
                (state.eq(st(sNormB)) & ~normDoneB),
            Const(0, width: mulAge.width),
            mux<Logic>(
              mulAge.eq(Const(mulStages, width: mulAge.width)),
              mulAge,
              mulAge + 1,
            ),
          ),
          reset: reset,
        );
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
    // The compare goes to a register in the state before the setup.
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
    // The round carries out when it adds to a significand of all ones.
    final roundCarryNow =
        roundUp &
        (dual
            ? mux<Logic>(dstNarrow, rw.slice(ww - 2, loS).and(), sigOutW.and())
            : sigOutW.and());
    // The pack reads the rounded significand from a register. The working
    // register does not change in the cycle before the round state, so the
    // register has the value of that state.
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
          fmaProduct < 0,
          fmaExponent < 0,
          fmaC < 0,
          fmaCExponent < 0,
          fmaLarge < 0,
          fmaWork < 0,
          dstNarrow < 0,
          roundingMode < 0,
          flagsReg < 0,
          specialFlags < 0,
          tinyAfterRounding < 0,
          special < 0,
          specialHold < 0,
          resReg < 0,
          signAQ < 0,
          signBQ < 0,
          signCQ < 0,
          classA < 0,
          classB < 0,
          classC < 0,
          signalingQ < 0,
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
                  sigA < ua.sig,
                  sigB < bSig,
                  expA < ua.exp,
                  expB < bExp,
                  signAQ < ua.sign,
                  signBQ < bSign,
                  signCQ < uc.sign,
                  classA < [ua.isNaN, ua.isInf, ua.isZero].swizzle(),
                  classB < [bNaN, bInf, bZeroRaw].swizzle(),
                  classC < [uc.isNaN, uc.isInf, uc.isZero].swizzle(),
                  signalingQ < signalingLoad,
                  dstNarrow < narrowOut,
                  roundingMode < roundingInput,
                  flagsReg < 0,
                  tinyAfterRounding < 0,
                  fmaC < uc.sig,
                  fmaCExponent < uc.exp,
                  state < sSetup,
                ],
              ),
            ]),
            // Order the two magnitudes of an add and settle the special
            // cases, from the registers the unpack wrote.
            CaseItem(st(sSetup), [
              sgn < mux<Logic>(curIsAdd, signA, xorSign),
              effSub < (curIsAdd & xorSign),
              If(
                swapAB,
                then: [sigA < sigB, sigB < sigA, expA < expB, expB < expA],
              ),
              specialFlags < initialFlags,
              special < initialSpecial,
              specialHold < mux<Logic>(selFma, fmaSpecialValue, specVal),
              If(
                initialSpecial,
                then: [state < sRound],
                orElse: [state < sNormA],
              ),
            ]),
            // Shift a subnormal up until the hidden bit appears. A normal
            // operand passes through in one cycle. The zero test only guards
            // against a hang: an add with a zero addend reaches sNormB with a
            // zero significand on purpose.
            CaseItem(st(sNormA), [
              If(
                normDoneA,
                then: [state < sNormB],
                orElse: [
                  sigA < [sigA.slice(n - 2, 0), Const(0)].swizzle(),
                  expA < expA - 1,
                ],
              ),
            ]),
            CaseItem(st(sNormB), [
              If(
                normDoneB,
                then: [
                  Case(
                    curOp,
                    [
                      // The significand registers hold their final values
                      // from here, and the product stages follow them.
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
            CaseItem(st(sMul), [
              If(
                mulAge.gte(Const(mulStages - 1, width: mulAge.width)),
                then: [state < sLoad],
              ),
            ]),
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
              // The last cycle of this state changes no operand, so the
              // register has the compare of the final values.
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
              sgn < mux<Logic>(productBigger, fmaProductSign, signCQ),
              effSub < (fmaProductSign ^ signCQ),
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
