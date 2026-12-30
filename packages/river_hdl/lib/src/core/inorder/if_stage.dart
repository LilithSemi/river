import 'package:rohd/rohd.dart';

import '../../data_port.dart';
import '../compressed_fetch_buffer.dart';
import 'branch_predict.dart';

/// The fetch stage of the in-order pipeline. It gives one 16 or 32-bit
/// instruction each cycle to the IF/ID register, with a static BTFN
/// prediction. A fetch fault comes out as an instruction with a fault tag.
///
/// The next PC is the trap target, else the redirect target, else the held
/// PC, else the predicted or sequential PC. A trap or a redirect drops the
/// queued words and the response of a fetch that is in flight.
///
/// The pred_*, fetch_fault and fetch_access_fault outputs are only correct
/// while valid is 1.
class InOrderIfStage extends Module {
  Logic get valid => output('valid');
  Logic get pc => output('pc');
  Logic get instr => output('instr');
  Logic get isCompressed => output('is_compressed');
  Logic get predTaken => output('pred_taken');
  Logic get predTarget => output('pred_target');
  Logic get fetchFault => output('fetch_fault');
  Logic get fetchAccessFault => output('fetch_access_fault');

  /// The address that faulted. For a 32-bit instruction that crosses into a
  /// faulting word, this is the address of its upper half.
  Logic get fetchFaultTval => output('fetch_fault_tval');

  /// The return stack pointer from before the jump of the head word.
  Logic get rasPtr => output('ras_ptr');

  InOrderIfStage(
    Logic clk,
    Logic reset,
    Logic resetPc,
    DataPortInterface fetchPort, {
    required Logic redirectGo,
    required Logic redirectPc,
    required Logic trapTake,
    required Logic trapPc,
    required Logic pcHold,
    required Logic fault,
    required Logic accessFault,
    int? cacheLineBytes,
    int queueDepth = 4,
    bool predictedJumps = false,
    Logic? jumpHit,
    Logic? jumpEnd,
    Logic? jumpTarget,
    Logic? jumpTag,
    Logic? jumpSamePage,
    super.name = 'inorder_if',
  }) : super(definitionName: 'InOrderIfStage') {
    final w = resetPc.width;
    final dataW = fetchPort.dataWidth;
    if (dataW != 32 && dataW != 64) {
      throw ArgumentError.value(
        fetchPort,
        'fetchPort',
        'data width $dataW is not 32 or 64',
      );
    }
    if (fetchPort.addrWidth != w) {
      throw ArgumentError.value(
        fetchPort,
        'fetchPort',
        'address width ${fetchPort.addrWidth} is not the pc width $w',
      );
    }
    final wordBytes = dataW ~/ 8;
    final minDepth = dataW == 64 ? 2 : 4;
    if (queueDepth < minDepth || queueDepth & (queueDepth - 1) != 0) {
      throw ArgumentError.value(
        queueDepth,
        'queueDepth',
        'must be a power of two of at least $minDepth',
      );
    }
    if (cacheLineBytes != null &&
        (cacheLineBytes < wordBytes ||
            cacheLineBytes & (cacheLineBytes - 1) != 0)) {
      throw ArgumentError.value(
        cacheLineBytes,
        'cacheLineBytes',
        'must be a power of two of at least $wordBytes',
      );
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    resetPc = addInput('reset_pc', resetPc, width: w);
    redirectGo = addInput('redirect_go', redirectGo);
    redirectPc = addInput('redirect_pc', redirectPc, width: w);
    trapTake = addInput('trap_take', trapTake);
    trapPc = addInput('trap_pc', trapPc, width: w);
    pcHold = addInput('pc_hold', pcHold);
    fault = addInput('fault', fault);
    accessFault = addInput('access_fault', accessFault);
    final port = fetchPort.clone()
      ..connectIO(
        this,
        fetchPort,
        outputTags: {DataPortGroup.control},
        inputTags: {DataPortGroup.data, DataPortGroup.integrity},
        uniquify: (og) => 'fetch_$og',
      );

    addOutput('valid');
    addOutput('pc', width: w);
    addOutput('instr', width: 32);
    addOutput('is_compressed');
    addOutput('pred_taken');
    addOutput('pred_target', width: w);
    addOutput('fetch_fault');
    addOutput('fetch_access_fault');
    addOutput('fetch_fault_tval', width: w);

    final bufRedirect = Logic(name: 'buf_redirect');
    final bufRedirectPc = Logic(name: 'buf_redirect_pc', width: w);
    final accept = Logic(name: 'accept');
    final buf = CompressedFetchBuffer(
      clk,
      reset,
      Const(1),
      resetPc,
      port,
      redirect: bufRedirect,
      redirectPc: bufRedirectPc,
      consume0: accept,
      fault: fault,
      accessFault: accessFault,
      preciseInOrder: true,
      continuousRequests: true,
      launchOnRedirect: true,
      cacheLineBytes: cacheLineBytes,
      predictedJumps: predictedJumps,
      jumpTagBits: InOrderPredictor.ptrBits,
      jumpHit: jumpHit == null ? null : addInput('jump_hit', jumpHit),
      jumpEnd: jumpEnd == null
          ? null
          : addInput('jump_end', jumpEnd, width: jumpEnd.width),
      jumpTarget: jumpTarget == null
          ? null
          : addInput('jump_target', jumpTarget, width: w),
      jumpTag: jumpTag == null
          ? null
          : addInput('jump_tag', jumpTag, width: InOrderPredictor.ptrBits),
      jumpSamePage: jumpSamePage == null
          ? null
          : addInput('jump_same_page', jumpSamePage),
      depth: queueDepth,
    );

    // The buffer shows a faulted head until a redirect. Give it to ID once.
    final faultSent = Logic(name: 'fault_sent');
    final head = (buf.valid0 & ~(buf.fetchFault & faultSent)).named('head');
    final kill = (trapTake | redirectGo).named('kill');
    accept <= head & ~kill & ~pcHold;

    final i = buf.instr0;
    final comp = buf.compressed0;
    final isB = ~comp & i.getRange(0, 7).eq(0x63);
    final isJal = ~comp & i.getRange(0, 7).eq(0x6f);
    final q1 = comp & i.getRange(0, 2).eq(1);
    final cFunct3 = i.getRange(13, 16);
    final isCBranch = q1 & i.getRange(14, 16).eq(3);
    // c.jal is RV32 only. On RV64 the same encoding is c.addiw.
    final isCJump = q1 & (cFunct3.eq(5) | (w == 32 ? cFunct3.eq(1) : Const(0)));

    final immB = [
      i[31],
      i[7],
      i.getRange(25, 31),
      i.getRange(8, 12),
      Const(0),
    ].concat().signExtend(w);
    final immJ = [
      i[31],
      i.getRange(12, 20),
      i[20],
      i.getRange(21, 31),
      Const(0),
    ].concat().signExtend(w);
    final immCB = [
      i[12],
      i.getRange(5, 7),
      i[2],
      i.getRange(10, 12),
      i.getRange(3, 5),
      Const(0),
    ].concat().signExtend(w);
    final immCJ = [
      i[12],
      i[8],
      i.getRange(9, 11),
      i[6],
      i[7],
      i[2],
      i[11],
      i.getRange(3, 6),
      Const(0),
    ].concat().signExtend(w);
    final imm = mux<Logic>(
      isJal,
      immJ,
      mux<Logic>(isCBranch, immCB, mux<Logic>(isCJump, immCJ, immB)),
    ).named('pred_imm');
    final taken =
        (~buf.fetchFault &
                (isJal | isCJump | (isB & i[31]) | (isCBranch & i[12])))
            .named('taken');
    final target = (buf.pc0 + imm).named('target');

    final jump0 = predictedJumps ? buf.output('jump0') : null;
    final cutBad = predictedJumps
        ? (buf.output('cut_bad') & ~kill).named('cut_bad')
        : null;
    // The queue head redirects only for a jump that the BTB did not give.
    final headTaken = predictedJumps
        ? (accept & taken & ~jump0!).named('head_taken')
        : accept & taken;
    bufRedirect <=
        (cutBad == null ? kill | headTaken : kill | headTaken | cutBad);
    bufRedirectPc <=
        mux<Logic>(
          trapTake,
          trapPc,
          mux<Logic>(
            redirectGo,
            redirectPc,
            cutBad == null ? target : mux<Logic>(cutBad, buf.pc0, target),
          ),
        );

    Sequential(clk, reset: reset, [
      If.block([
        Iff(bufRedirect, [faultSent < 0]),
        ElseIf(accept & buf.fetchFault, [faultSent < 1]),
      ]),
    ]);

    valid <= head & ~kill;
    pc <= buf.pc0;
    instr <= i;
    isCompressed <= comp;
    predTaken <= (jump0 == null ? taken : taken | jump0);
    predTarget <=
        (jump0 == null
            ? target
            : mux<Logic>(jump0, buf.output('jump_target0'), target));
    fetchFault <= buf.fetchFault;
    fetchAccessFault <= buf.output('fetch_access_fault');
    fetchFaultTval <= buf.output('fetch_fault_tval');

    if (predictedJumps) {
      final rd = i.getRange(7, 12);
      final linkRd = rd.eq(1) | rd.eq(5);
      final linkPc =
          (buf.pc0 + mux<Logic>(comp, Const(2, width: w), Const(4, width: w)))
              .named('head_link');
      addOutput('lookup_pc', width: w) <= buf.output('lookup_pc');
      addOutput('jump_take') <= buf.output('jump_take');
      addOutput('head_fix') <= headTaken | cutBad!;
      addOutput('head_push') <=
          headTaken &
              ((isJal & linkRd) |
                  (w == 32 ? isCJump & cFunct3.eq(1) : Const(0)));
      addOutput('head_link', width: w) <= linkPc;
      addOutput('cut_bad') <= cutBad!;
      addOutput('cut_bad_pc', width: w) <= buf.pc0;
      addOutput('ras_ptr', width: InOrderPredictor.ptrBits) <=
          buf.output('tag0');
    }
  }
}
