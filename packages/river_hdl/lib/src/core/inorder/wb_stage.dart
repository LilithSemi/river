import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

import 'stage_reg.dart';

/// The WB stage. It owns the MEM/WB register.
///
/// An op with no fault retires and writes rd. An op with a fault raises
/// [trapReq] and does not retire or write rd.
class InOrderWbStage extends Module {
  Logic get valid => output('valid');

  /// The register file write. [rdWriteData] is also the forward value for a
  /// WB select, with [rdWriteAddr] and [rdWriteEn] as the hazard wbRd and
  /// wbWrites.
  Logic get rdWriteEn => output('rd_write_en');
  Logic get rdWriteAddr => output('rd_write_addr');
  Logic get rdWriteData => output('rd_write_data');

  /// High for one cycle per retired op.
  Logic get retire => output('retire');
  Logic get retirePc => output('retire_pc');
  Logic get retireInstr => output('retire_instr');
  Logic get retireNextPc => output('retire_next_pc');

  Logic get trapReq => output('trap_req');
  Logic get trapCause => output('trap_cause');
  Logic get trapTval => output('trap_tval');
  Logic get trapPc => output('trap_pc');

  /// [bubble] is the hazard bubbleWb. The other inputs are the MEM outputs of
  /// the same names, with [fault] from memFault.
  InOrderWbStage(
    Logic clk,
    Logic reset, {
    required RiscVMxlen mxlen,
    required Logic bubble,
    required Logic inValid,
    required Logic pc,
    required Logic instr,
    required Logic rd,
    required Logic writesRd,
    required Logic result,
    required Logic fault,
    required Logic faultCause,
    required Logic faultTval,
    Logic? nextPc,
    super.name = 'inorder_wb',
  }) : super(definitionName: 'InOrderWbStage') {
    final w = mxlen.size;
    Logic wire(String n, Logic src, [int width = 1]) {
      final port = addInput('in_$n', src, width: width);
      return Logic(name: n, width: width)..gets(port);
    }

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    bubble = addInput('bubble', bubble);
    inValid = addInput('in_valid', inValid);

    final memWb = InOrderStageReg(
      clk,
      reset,
      inValid: inValid,
      stall: Const(0),
      flush: bubble,
      payload: LogicStructure([
        wire('pc', pc, w),
        wire('instr', instr, 32),
        wire('rd', rd, 5),
        wire('writes_rd', writesRd),
        wire('result', result, w),
        wire('fault', fault),
        wire('fault_cause', faultCause, 6),
        wire('fault_tval', faultTval, w),
        wire('next_pc', nextPc ?? Const(0, width: w), w),
      ], name: 'mem_wb'),
      name: 'mem_wb',
    );
    Logic f(String n) => memWb.field(n);
    final v = memWb.outValid;
    final ok = (v & ~f('fault')).named('ok');

    addOutput('valid') <= v;
    addOutput('rd_write_en') <= ok & f('writes_rd') & f('rd').neq(0);
    addOutput('rd_write_addr', width: 5) <= f('rd');
    addOutput('rd_write_data', width: w) <= f('result');
    addOutput('retire') <= ok;
    addOutput('retire_pc', width: w) <= f('pc');
    addOutput('retire_instr', width: 32) <= f('instr');
    addOutput('retire_next_pc', width: w) <= f('next_pc');
    addOutput('trap_req') <= v & f('fault');
    addOutput('trap_cause', width: 6) <= f('fault_cause');
    addOutput('trap_tval', width: w) <= f('fault_tval');
    addOutput('trap_pc', width: w) <= f('pc');
  }
}
