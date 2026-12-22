import 'package:rohd/rohd.dart';
import 'package:river/river.dart';

import '../compat.dart' show MicroOpAluFunct;
import '../microcode_rom.dart' show MicrocodeRom;
import 'alu_ops.dart' show bmSignedLt;

/// Shared, control-driven integer ALU for the microcode exec datapath.
///
/// One reusable unit instead of the DynamicExecutionUnit computing every ALU op
/// inline in a ~30-arm Case (separate adders/shifters per arm). [funct] (a
/// [MicroOpAluFunct] value) selects a single [result]. The adder is shared
/// across add/sub/addw/subw via operand-invert (yosys will not merge that on its
/// own). Multiply/divide stay on their own units (BmMulSet / IterativeDivider);
/// this covers single-cycle integer ops only.
class MicrocodeAlu extends Module {
  /// The selected ALU result, XLEN wide.
  Logic get result => output('result');

  MicrocodeAlu(
    Logic a,
    Logic b,
    Logic funct, {
    required RiscVMxlen mxlen,
    Set<int>? functs,
    // The ALU bits of the microcode row. See MicrocodeRom.aluBits. With
    // them the selects below come from these bits and not from [funct].
    Logic? select,
    super.name = 'microcode_alu',
  }) {
    final xlen = mxlen.size;
    a = addInput('a', a, width: xlen);
    b = addInput('b', b, width: xlen);
    funct = addInput('funct', funct, width: MicroOpAluFunct.width);
    final result = addOutput('result', width: xlen);

    Logic f(int v) => funct.eq(Const(v, width: MicroOpAluFunct.width));
    if (select != null) {
      select = addInput('select', select, width: MicrocodeRom.aluBitCount);
    }
    final modifier = select?[MicrocodeRom.aluModifier];
    final arithmetic = select?[MicrocodeRom.aluArithmetic];
    final word = select?[MicrocodeRom.aluWord];

    // ONE shared adder: add/sub/addw/subw. sub-family inverts b and carries in.
    final isSub =
        modifier ?? (f(MicroOpAluFunct.sub) | f(MicroOpAluFunct.subw));
    final addB = mux(isSub, ~b, b);
    // The carry in is an extra low bit on each operand, so this is one adder
    // of two operands and it maps to one carry chain. A third operand makes
    // synthesis build the carry from lookup tables.
    final sum = ([a, Const(1)].swizzle() + [addB, isSub].swizzle()).slice(
      xlen,
      1,
    );
    final sumW = sum.slice(31, 0).signExtend(xlen);

    // Bitwise.
    final andR = a & b;
    final orR = a | b;
    final xorR = a ^ b;
    final masked = a & ~b; // MicroOpAluFunct.masked (andn-style)

    // One right barrel shifter handles both directions by reversing the bits
    // for left shifts. Its extra top bit selects sign or zero fill. Word
    // operations first discard the upper operand bits and mask shamt to five
    // bits, then sign-extend the low word of the result.
    final shiftLeft =
        modifier ?? (f(MicroOpAluFunct.sll) | f(MicroOpAluFunct.sllw));
    final shiftArithmetic =
        arithmetic ?? (f(MicroOpAluFunct.sra) | f(MicroOpAluFunct.sraw));
    final shiftWord =
        word ??
        (f(MicroOpAluFunct.sllw) |
            f(MicroOpAluFunct.srlw) |
            f(MicroOpAluFunct.sraw));
    final wordOperand = mux(
      shiftArithmetic,
      a.slice(31, 0).signExtend(xlen),
      a.slice(31, 0).zeroExtend(xlen),
    );
    final shiftOperand = mux(shiftWord, wordOperand, a);
    Logic reverseBits(Logic value) =>
        [for (var i = 0; i < value.width; i++) value[i]].swizzle();
    final shiftInput = mux(shiftLeft, reverseBits(shiftOperand), shiftOperand);
    final shiftFill = shiftArithmetic & shiftOperand[xlen - 1];
    final shamtWidth = (xlen - 1).bitLength;
    final shamt = mux(
      shiftWord,
      b.slice(4, 0).zeroExtend(shamtWidth),
      b.slice(shamtWidth - 1, 0),
    );
    final shifted = ([shiftFill, shiftInput].swizzle() >> shamt).slice(
      xlen - 1,
      0,
    );
    final directional = mux(shiftLeft, reverseBits(shifted), shifted);
    final shiftResult = mux(
      shiftWord,
      directional.slice(31, 0).signExtend(xlen),
      directional,
    );

    // Compares (the raw bits are reused by min/max below).
    final sLtBit = bmSignedLt(a, b, xlen);
    final uLtBit = a.lt(b);
    final slt = sLtBit.zeroExtend(xlen);
    final sltu = uLtBit.zeroExtend(xlen);

    // Zbb min/max: select a or b on the same comparators. Not emitted by the
    // rc1-f ROM, but the AMO combine drives these functs to reuse this unit.
    final minR = mux(sLtBit, a, b);
    final maxR = mux(sLtBit, b, a);
    final minuR = mux(uLtBit, a, b);
    final maxuR = mux(uLtBit, b, a);

    // Zicond conditional-zero.
    final bZero = b.eq(Const(0, width: xlen));
    final czE = mux(bZero, Const(0, width: xlen), a); // czero.eqz
    final czN = mux(bZero, a, Const(0, width: xlen)); // czero.nez

    // Result selection: a parallel Case over funct (balanced mux, not a priority
    // chain) selecting the precomputed shared-datapath result.
    // With [functs], only the functions the ROM emits get an arm.
    CaseItem? item(int fn, Logic value) => functs == null || functs.contains(fn)
        ? CaseItem(Const(fn, width: MicroOpAluFunct.width), [result < value])
        : null;
    if (select != null) {
      // The functions with no code of their own keep the decode of [funct].
      const coded = {
        MicroOpAluFunct.add,
        MicroOpAluFunct.sub,
        MicroOpAluFunct.addw,
        MicroOpAluFunct.subw,
        MicroOpAluFunct.and,
        MicroOpAluFunct.or,
        MicroOpAluFunct.xor,
        MicroOpAluFunct.sll,
        MicroOpAluFunct.srl,
        MicroOpAluFunct.sra,
        MicroOpAluFunct.sllw,
        MicroOpAluFunct.srlw,
        MicroOpAluFunct.sraw,
        MicroOpAluFunct.slt,
        MicroOpAluFunct.sltu,
      };
      final other = Logic(name: 'otherResult', width: xlen);
      CaseItem? rest(int fn, Logic value) =>
          !coded.contains(fn) && (functs == null || functs.contains(fn))
          ? CaseItem(Const(fn, width: MicroOpAluFunct.width), [other < value])
          : null;
      Combinational([
        Case(
          funct,
          <CaseItem?>[
            rest(MicroOpAluFunct.masked, masked),
            rest(MicroOpAluFunct.minOp, minR),
            rest(MicroOpAluFunct.maxOp, maxR),
            rest(MicroOpAluFunct.minuOp, minuR),
            rest(MicroOpAluFunct.maxuOp, maxuR),
            rest(MicroOpAluFunct.czeroEqz, czE),
            rest(MicroOpAluFunct.czeroNez, czN),
          ].nonNulls.toList(),
          defaultItem: [other < Const(0, width: xlen)],
        ),
      ]);
      final code = select.slice(2, 0);
      CaseItem pick(int c, Logic value) =>
          CaseItem(Const(c, width: 3), [result < value]);
      Combinational([
        Case(
          code,
          [
            pick(MicrocodeRom.aluSum, mux(word!, sumW, sum)),
            pick(MicrocodeRom.aluAnd, andR),
            pick(MicrocodeRom.aluOr, orR),
            pick(MicrocodeRom.aluXor, xorR),
            pick(MicrocodeRom.aluShift, shiftResult),
            pick(MicrocodeRom.aluSlt, slt),
            pick(MicrocodeRom.aluSltu, sltu),
          ],
          defaultItem: [result < other],
        ),
      ]);
      return;
    }
    Combinational([
      Case(
        funct,
        <CaseItem?>[
          item(MicroOpAluFunct.add, sum),
          item(MicroOpAluFunct.sub, sum), // shared adder (b inverted)
          item(MicroOpAluFunct.addw, sumW),
          item(MicroOpAluFunct.subw, sumW),
          item(MicroOpAluFunct.and, andR),
          item(MicroOpAluFunct.or, orR),
          item(MicroOpAluFunct.xor, xorR),
          item(MicroOpAluFunct.masked, masked),
          item(MicroOpAluFunct.sll, shiftResult),
          item(MicroOpAluFunct.srl, shiftResult),
          item(MicroOpAluFunct.sra, shiftResult),
          item(MicroOpAluFunct.sllw, shiftResult),
          item(MicroOpAluFunct.srlw, shiftResult),
          item(MicroOpAluFunct.sraw, shiftResult),
          item(MicroOpAluFunct.slt, slt),
          item(MicroOpAluFunct.sltu, sltu),
          item(MicroOpAluFunct.minOp, minR),
          item(MicroOpAluFunct.maxOp, maxR),
          item(MicroOpAluFunct.minuOp, minuR),
          item(MicroOpAluFunct.maxuOp, maxuR),
          item(MicroOpAluFunct.czeroEqz, czE),
          item(MicroOpAluFunct.czeroNez, czN),
        ].nonNulls.toList(),
        defaultItem: [result < Const(0, width: xlen)],
      ),
    ]);
  }
}
