import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

import '../fu_alu.dart';
import '../fu_branch.dart';
import 'branch_predict.dart';
import 'div_unit.dart';
import 'muldiv.dart';
import 'stage_reg.dart';

/// The combinational ALU, branch compare and address adder of EX. The
/// inputs are plain operands, so another user can drive them through a mux.
class InOrderExAlu extends Module {
  /// The [aluCompute] result of a and b for funct. A function that is not
  /// in the functs set gives 0.
  Logic get result => output('result');

  /// The [branchCompute] result of a and b for cond.
  Logic get taken => output('taken');

  /// a + imm.
  Logic get addr => output('addr');

  InOrderExAlu({
    required Logic a,
    required Logic b,
    required Logic imm,
    required Logic funct,
    required Logic cond,
    required int xlen,
    Set<RiscVAluFunct>? functs,
    super.name = 'inorder_ex_alu',
  }) : super(definitionName: 'InOrderExAlu') {
    a = addInput('a', a, width: xlen);
    b = addInput('b', b, width: xlen);
    imm = addInput('imm', imm, width: xlen);
    funct = addInput('funct', funct, width: 7);
    cond = addInput('cond', cond, width: 3);
    addOutput('result', width: xlen) <=
        aluCompute(a, b, funct, xlen, functs: functs);
    addOutput('taken') <= branchCompute(a, b, cond, xlen);
    addOutput('addr', width: xlen) <= a + imm;
  }
}

/// The execute stage of the in-order pipeline. It holds the ID/EX register
/// and puts the forward muxes in front of it.
///
/// [result] is combinational from the ID/EX register, so it is also the EX
/// forward value. [redirect], [misalignFault], [writesRd], [isLoad],
/// [isStore], [illegal], [fetchFault] and [fetchAccessFault] are 0 while
/// [valid] is 0. The other outputs are raw.
class InOrderExStage extends Module {
  /// When true, a misaligned load does not fault, because the core has a
  /// misaligned load sequencer. A misaligned store always faults.
  final bool misalignedLoads;

  /// The ALU functions to build, all when null. Use the ID stage aluFuncts.
  final Set<RiscVAluFunct>? aluFuncts;

  /// IF predicts jalr from the BTB, so EX checks a jalr like a branch.
  final bool predictsJalr;

  Logic get valid => output('valid');

  /// The rd value: the link for jal and jalr, else the ALU result.
  Logic get result => output('result');
  Logic get memAddr => output('mem_addr');
  Logic get storeData => output('store_data');
  Logic get redirect => output('redirect');
  Logic get redirectPc => output('redirect_pc');
  Logic get misalignFault => output('misalign_fault');

  /// pc + 2 for a compressed op, else pc + 4.
  Logic get linkValue => output('link_value');

  Logic get pc => output('pc');
  Logic get instr => output('instr');
  Logic get rd => output('rd');
  Logic get writesRd => output('writes_rd');
  Logic get isLoad => output('is_load');
  Logic get isStore => output('is_store');

  /// A conditional branch.
  Logic get isBranch => output('is_branch');

  /// jal or jalr.
  Logic get isJump => output('is_jump');
  Logic get memSize => output('mem_size');
  Logic get memUnsigned => output('mem_unsigned');
  Logic get illegal => output('illegal');
  Logic get isCompressed => output('is_compressed');
  Logic get fetchFault => output('fetch_fault');
  Logic get fetchAccessFault => output('fetch_access_fault');
  Logic get fetchFaultTval => output('fetch_fault_tval');

  /// A divide in EX that is not done. EX holds and MEM gets a bubble.
  Logic get busy => output('busy');

  /// The return stack pointer from before the jump of the word of the op.
  Logic get rasPtr => output('ras_ptr');
  Logic get actualTaken => output('actual_taken');
  Logic get predTaken => output('pred_taken');
  Logic get isCall => output('is_call');
  Logic get isRet => output('is_ret');
  Logic get isBackward => output('is_backward');

  /// The op of EX goes to MEM in this cycle when MEM takes it.
  Logic get memValid => output('mem_valid');
  Logic get isMul => output('is_mul');

  /// The multiply parts for MEM. Null when EX has no multiplier.
  ({
    Logic isMul,
    Logic kind,
    Logic word,
    Logic ll,
    Logic lh,
    Logic hl,
    Logic hh,
    Logic corr,
  })?
  get mul => tryOutput('mul_ll') == null
      ? null
      : (
          isMul: output('is_mul'),
          kind: output('mul_kind'),
          word: output('mul_word'),
          ll: output('mul_ll'),
          lh: output('mul_lh'),
          hl: output('mul_hl'),
          hh: output('mul_hh'),
          corr: output('mul_corr'),
        );

  InOrderExStage(
    Logic clk,
    Logic reset, {
    required RiscVMxlen mxlen,
    required Logic stall,
    required Logic flush,
    required Logic inValid,
    required Logic pc,
    required Logic instr,
    required Logic imm,
    required Logic rd,
    required Logic writesRd,
    required Logic aluFunct,
    required Logic useImm,
    required Logic isBranch,
    required Logic branchCond,
    required Logic isJal,
    required Logic isJalr,
    required Logic isAuipc,
    required Logic isLoad,
    required Logic isStore,
    required Logic memSize,
    required Logic memUnsigned,
    required Logic illegal,
    required Logic isCompressed,
    required Logic predTaken,
    required Logic predTarget,
    required Logic fetchFault,
    required Logic fetchAccessFault,
    required Logic fetchFaultTval,
    required Logic rs1Data,
    required Logic rs2Data,
    required Logic fwdRs1,
    required Logic fwdRs2,
    required Logic memResult,
    required Logic wbResult,
    Logic? isMul,
    Logic? isDiv,
    Logic? rasPtr,
    this.misalignedLoads = false,
    this.aluFuncts,
    this.predictsJalr = false,
    super.name = 'inorder_ex',
  }) : assert(!predictsJalr || rasPtr != null),
       super(definitionName: 'InOrderExStage') {
    final w = mxlen.size;
    Logic wire(String n, Logic src, [int width = 1]) {
      final port = addInput('in_$n', src, width: width);
      return Logic(name: n, width: width)..gets(port);
    }

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    stall = addInput('stall', stall);
    flush = addInput('flush', flush);
    inValid = addInput('in_valid', inValid);
    rs1Data = addInput('rs1_data', rs1Data, width: w);
    rs2Data = addInput('rs2_data', rs2Data, width: w);
    fwdRs1 = addInput('fwd_rs1', fwdRs1, width: 2);
    fwdRs2 = addInput('fwd_rs2', fwdRs2, width: 2);
    memResult = addInput('mem_result', memResult, width: w);
    wbResult = addInput('wb_result', wbResult, width: w);
    final idPc = addInput('in_pc', pc, width: w);
    isAuipc = addInput('in_is_auipc', isAuipc);

    addOutput('result', width: w);
    final exResult = result;
    Logic forward(Logic sel, Logic regfile, String n) => mux<Logic>(
      sel[1],
      mux<Logic>(sel[0], wbResult, memResult),
      mux<Logic>(sel[0], exResult, regfile),
    ).named(n);

    // auipc does not read rs1, so its regfile value is 0 and the select is
    // always 0. This puts pc on that leg only, off the forward paths.
    final src1In = forward(
      fwdRs1,
      mux<Logic>(isAuipc, idPc, rs1Data),
      'src1_in',
    );
    final src2In = forward(fwdRs2, rs2Data, 'src2_in');

    final exHold = Logic(name: 'ex_hold');
    final idEx = InOrderStageReg(
      clk,
      reset,
      inValid: inValid,
      stall: exHold,
      flush: flush,
      payload: LogicStructure([
        Logic(name: 'pc', width: w)..gets(idPc),
        wire('instr', instr, 32),
        wire('imm', imm, w),
        wire('rd', rd, 5),
        wire('writes_rd', writesRd),
        wire('alu_funct', aluFunct, 7),
        wire('use_imm', useImm),
        wire('is_branch', isBranch),
        wire('branch_cond', branchCond, 3),
        wire('is_jal', isJal),
        wire('is_jalr', isJalr),
        wire('is_load', isLoad),
        wire('is_store', isStore),
        wire('mem_size', memSize, 2),
        wire('mem_unsigned', memUnsigned),
        wire('illegal', illegal),
        wire('is_compressed', isCompressed),
        wire('pred_taken', predTaken),
        wire('pred_target', predTarget, w),
        wire('fetch_fault', fetchFault),
        wire('fetch_access_fault', fetchAccessFault),
        wire('fetch_fault_tval', fetchFaultTval, w),
        Logic(name: 'src1', width: w)..gets(src1In),
        Logic(name: 'src2', width: w)..gets(src2In),
        if (isMul != null) ...[wire('is_mul', isMul), wire('is_div', isDiv!)],
        if (rasPtr != null) wire('ras_ptr', rasPtr, InOrderPredictor.ptrBits),
      ], name: 'id_ex'),
      name: 'id_ex',
    );
    Logic f(String n) => idEx.field(n);
    final v = idEx.outValid;
    final exPc = f('pc');
    final exImm = f('imm');
    final src1 = f('src1');
    final src2 = f('src2');
    final jal = f('is_jal');
    final jalr = f('is_jalr');
    final comp = f('is_compressed');

    var busyNow = Const(0) as Logic;
    var divResult = Const(0, width: w) as Logic;
    var isDivOp = Const(0) as Logic;
    if (isMul != null) {
      Logic fn(RiscVAluFunct x) => f('alu_funct').eq(Const(x.index, width: 7));
      final word =
          (fn(RiscVAluFunct.mulw) |
                  fn(RiscVAluFunct.divw) |
                  fn(RiscVAluFunct.divuw) |
                  fn(RiscVAluFunct.remw) |
                  fn(RiscVAluFunct.remuw))
              .named('muldiv_word');
      final kind = mux<Logic>(
        fn(RiscVAluFunct.mulh),
        Const(InOrderMulKind.highSS, width: 2),
        mux<Logic>(
          fn(RiscVAluFunct.mulhsu),
          Const(InOrderMulKind.highSU, width: 2),
          mux<Logic>(
            fn(RiscVAluFunct.mulhu),
            Const(InOrderMulKind.highUU, width: 2),
            Const(InOrderMulKind.low, width: 2),
          ),
        ),
      ).named('mul_kind_ex');
      final parts = InOrderMulParts(a: src1, b: src2, kind: kind);
      isDivOp = (v & f('is_div')).named('is_div_op');
      // The register takes a new op at this edge, so the divider result is
      // used or dropped.
      final regLoad = (~exHold | flush).named('ex_load');
      // The start is high only in the first cycle of the op in EX.
      final startDiv = Logic(name: 'div_start');
      final div = InOrderDivUnit(
        clk,
        reset,
        start: startDiv,
        clear: regLoad,
        a: src1,
        b: src2,
        signed:
            fn(RiscVAluFunct.div) |
            fn(RiscVAluFunct.rem) |
            fn(RiscVAluFunct.divw) |
            fn(RiscVAluFunct.remw),
        rem:
            fn(RiscVAluFunct.rem) |
            fn(RiscVAluFunct.remu) |
            fn(RiscVAluFunct.remw) |
            fn(RiscVAluFunct.remuw),
        word: word,
      );
      startDiv <= isDivOp & ~div.busy & ~div.ready & ~flush;
      busyNow = (isDivOp & ~div.ready).named('div_wait');
      divResult = div.result;
      addOutput('is_mul') <= v & f('is_mul');
      addOutput('mul_kind', width: 2) <= kind;
      addOutput('mul_word') <= word;
      addOutput('mul_ll', width: w) <= parts.ll;
      addOutput('mul_lh', width: w) <= parts.lh;
      addOutput('mul_hl', width: w) <= parts.hl;
      addOutput('mul_hh', width: w) <= parts.hh;
      addOutput('mul_corr', width: w) <= parts.corr;
    } else {
      addOutput('is_mul') <= Const(0);
    }
    exHold <= stall | busyNow;

    final alu = InOrderExAlu(
      a: src1,
      b: mux<Logic>(f('use_imm'), exImm, src2).named('operand2'),
      imm: exImm,
      funct: f('alu_funct'),
      cond: f('branch_cond'),
      xlen: w,
      functs: aluFuncts,
    );

    final link =
        (exPc + mux<Logic>(comp, Const(2, width: w), Const(4, width: w))).named(
          'link',
        );
    final actual = (jal | jalr | (f('is_branch') & alu.taken)).named(
      'actual_taken',
    );
    final target = mux<Logic>(
      jalr,
      alu.addr & ~Const(1, width: w),
      exPc + exImm,
    ).named('target');
    // Without the BTB, IF does not predict jalr, so a jalr always redirects.
    final miss = predictsJalr
        ? ((actual ^ f('pred_taken')) | (actual & target.neq(f('pred_target'))))
              .named('miss')
        : (jalr |
                  (actual ^ f('pred_taken')) |
                  (actual & target.neq(f('pred_target'))))
              .named('miss');

    final addr = alu.addr;
    final size = f('mem_size');
    final odd =
        ((addr[0] & size.neq(0)) | (addr[1] & size[1]) | (addr[2] & size.eq(3)))
            .named('odd');
    final faults = misalignedLoads
        ? f('is_store')
        : f('is_store') | f('is_load');

    exResult <=
        mux<Logic>(
          jal | jalr,
          link,
          mux<Logic>(isDivOp, divResult, alu.result),
        );
    addOutput('busy') <= busyNow;
    addOutput('mem_valid') <= v & ~busyNow;
    addOutput('valid') <= v;
    addOutput('mem_addr', width: w) <= addr;
    addOutput('store_data', width: w) <= src2;
    addOutput('redirect') <= v & miss;
    addOutput('redirect_pc', width: w) <= mux<Logic>(actual, target, link);
    addOutput('misalign_fault') <= v & faults & odd;
    addOutput('link_value', width: w) <= link;
    addOutput('pc', width: w) <= exPc;
    addOutput('instr', width: 32) <= f('instr');
    addOutput('rd', width: 5) <= f('rd');
    addOutput('writes_rd') <= v & f('writes_rd');
    addOutput('is_load') <= v & f('is_load');
    addOutput('is_store') <= v & f('is_store');
    addOutput('is_branch') <= v & f('is_branch');
    addOutput('is_jump') <= v & (jal | jalr);
    addOutput('mem_size', width: 2) <= size;
    addOutput('mem_unsigned') <= f('mem_unsigned');
    addOutput('illegal') <= v & f('illegal');
    addOutput('is_compressed') <= comp;
    addOutput('fetch_fault') <= v & f('fetch_fault');
    addOutput('fetch_access_fault') <= v & f('fetch_access_fault');
    addOutput('fetch_fault_tval', width: w) <= f('fetch_fault_tval');
    if (predictsJalr) {
      final jump = inOrderJumpInfo(f('instr'), comp, w);
      addOutput('ras_ptr', width: InOrderPredictor.ptrBits) <= f('ras_ptr');
      addOutput('actual_taken') <= v & actual;
      addOutput('pred_taken') <= v & f('pred_taken');
      addOutput('is_call') <= v & (jal | jalr) & jump.isCall;
      addOutput('is_ret') <= v & jalr & jump.isRet;
      addOutput('is_backward') <= exImm[w - 1];
    }
  }
}
