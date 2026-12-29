import 'package:rohd/rohd.dart';

import '../alu_ops.dart';

/// A radix-2 divider for the EX stage of the in-order pipeline.
///
/// A [start] pulse loads the operands and the kind. [clear] stops a
/// division and drops its result. [ready] is high from the end of the last
/// step until [clear].
class InOrderDivUnit extends Module {
  Logic get busy => output('busy');
  Logic get ready => output('ready');
  Logic get result => output('result');

  InOrderDivUnit(
    Logic clk,
    Logic reset, {
    required Logic start,
    required Logic clear,
    required Logic a,
    required Logic b,
    required Logic signed,
    required Logic rem,
    required Logic word,
    super.name = 'inorder_div',
  }) : super(definitionName: 'InOrderDivUnit') {
    final w = a.width;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    clear = addInput('clear', clear);
    a = addInput('a', a, width: w);
    b = addInput('b', b, width: w);
    signed = addInput('is_signed', signed);
    rem = addInput('rem', rem);
    word = addInput('word', word);

    // A word op divides the low 32 bits, sign or zero extended.
    Logic narrow(Logic x) => w == 32
        ? x
        : mux<Logic>(
            word,
            mux<Logic>(
              signed,
              x.getRange(0, 32).signExtend(w),
              x.getRange(0, 32).zeroExtend(w),
            ),
            x,
          );
    final aIn = narrow(a).named('a_in');
    final bIn = narrow(b).named('b_in');
    final aMag = mux<Logic>(signed, bmAbs(aIn, w), aIn);
    final bMag = mux<Logic>(signed, bmAbs(bIn, w), bIn);
    final zero = Const(0, width: w);

    final aR = Logic(name: 'a_r', width: w);
    final bR = Logic(name: 'b_r', width: w);
    final signedR = Logic(name: 'signed_r');
    final remR = Logic(name: 'rem_r');
    final wordR = Logic(name: 'word_r');
    final remainder = Logic(name: 'remainder', width: w);
    final quot = Logic(name: 'quot', width: w);
    final divisor = Logic(name: 'divisor', width: w);
    final cnt = Logic(name: 'cnt', width: w.bitLength);
    final running = Logic(name: 'running');
    final done = Logic(name: 'done');

    final remCat = [remainder, quot[w - 1]].swizzle();
    final diff = remCat.zeroExtend(w + 2) - divisor.zeroExtend(w + 2);
    final ge = ~diff[w + 1];
    Sequential(clk, [
      If(
        reset | clear,
        then: [running < 0, done < 0],
        orElse: [
          If(
            start,
            then: [
              aR < aIn,
              bR < bIn,
              signedR < signed,
              remR < rem,
              wordR < word,
              remainder < zero,
              quot < aMag,
              divisor < mux<Logic>(bMag.eq(zero), Const(1, width: w), bMag),
              cnt < w,
              running < 1,
              done < 0,
            ],
            orElse: [
              If(
                running,
                then: [
                  remainder <
                      mux<Logic>(
                        ge,
                        diff.getRange(0, w),
                        remCat.getRange(0, w),
                      ),
                  quot < ((quot << 1) | ge.zeroExtend(w)),
                  cnt < cnt - 1,
                  If(cnt.eq(1), then: [running < 0, done < 1]),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);

    Logic pick(Logic x, Logic y, Logic q, Logic r, int bits) => mux<Logic>(
      remR,
      mux<Logic>(signedR, remFixupS(x, y, r, bits), remFixupU(x, y, r, bits)),
      mux<Logic>(signedR, divFixupS(x, y, q, bits), divFixupU(x, y, q, bits)),
    );
    final full = pick(aR, bR, quot, remainder, w);
    final value = w == 32
        ? full
        : mux<Logic>(
            wordR,
            pick(
              aR.getRange(0, 32),
              bR.getRange(0, 32),
              quot.getRange(0, 32),
              remainder.getRange(0, 32),
              32,
            ).signExtend(w),
            full,
          );
    addOutput('busy') <= running;
    addOutput('ready') <= done;
    addOutput('result', width: w) <= value;
  }
}
