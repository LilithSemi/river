import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

import '../fu_alu.dart';
import '../fu_branch.dart';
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
    this.misalignedLoads = false,
    this.aluFuncts,
    super.name = 'inorder_ex',
  }) : super(definitionName: 'InOrderExStage') {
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

    final idEx = InOrderStageReg(
      clk,
      reset,
      inValid: inValid,
      stall: stall,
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
    // IF does not predict jalr, so a jalr always redirects.
    final miss =
        (jalr |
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

    exResult <= mux<Logic>(jal | jalr, link, alu.result);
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
  }
}
