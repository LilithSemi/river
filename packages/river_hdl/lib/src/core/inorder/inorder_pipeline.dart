import 'package:river/river.dart';
import 'package:rohd/rohd.dart';

import '../../data_port.dart';
import '../../microcode_rom.dart';
import '../commit_pipeline.dart';
import 'branch_predict.dart';
import 'ex_stage.dart';
import 'hazard.dart';
import 'id_stage.dart';
import 'if_stage.dart';
import 'long_op.dart';
import 'mem_stage.dart';
import 'wb_stage.dart';

/// The in-order pipeline: IF, ID, EX, MEM and WB, with the hazard unit, the
/// store buffer and the long-op unit.
///
/// The commit outputs show each retire of WB and each commit of the long-op
/// unit. Between them, nextPc is [currentPc] and done is low. The positional
/// arguments are those of RiverPipeline.
///
/// A store in MEM sends a probe on the read port, with the output memProbe
/// high, and the core gives it to the MMU as a write that only checks. The
/// answer is the precise fault of the store. Data bit 0 of the answer is high
/// for a store that is not to idempotent memory.
class InOrderPipeline extends RiverCommitPipeline {
  late final InOrderIfStage fetch;
  late final InOrderIdStage decode;
  late final InOrderExStage ex;
  late final InOrderMemStage mem;
  late final InOrderWbStage wb;
  late final InOrderHazard hazard;
  late final InOrderLongOp longOp;

  /// The counter events of this pipeline and the output that gives each.
  static const perfEvents = <RiscVHpmEvent, String>{
    RiscVHpmEvent.loadUseStall: 'perf_load_use',
    RiscVHpmEvent.memoryWaitCycle: 'perf_mem_wait',
    RiscVHpmEvent.fetchBubbleCycle: 'perf_fetch_bubble',
    RiscVHpmEvent.branchRedirect: 'perf_branch_redirect',
    RiscVHpmEvent.jumpRedirect: 'perf_jump_redirect',
    RiscVHpmEvent.longOpMulDivCycle: 'perf_long_muldiv',
    RiscVHpmEvent.longOpCsrCycle: 'perf_long_csr',
    RiscVHpmEvent.longOpAmoCycle: 'perf_long_amo',
    RiscVHpmEvent.longOpFpCycle: 'perf_long_fp',
    RiscVHpmEvent.longOpTrapCycle: 'perf_long_trap',
    RiscVHpmEvent.longOpOtherCycle: 'perf_long_other',
    RiscVHpmEvent.storeBufferFullCycle: 'perf_sb_full',
    RiscVHpmEvent.loadUseStoreDataStall: 'perf_load_use_sd',
    RiscVHpmEvent.divBusyCycle: 'perf_div_busy',
  };

  /// The owner of the MEM data port: 0 none, 1 the read side, 2 the store
  /// buffer.
  late final Logic portOwner;

  InOrderPipeline(
    Logic clk,
    Logic reset,
    Logic enable,
    Logic currentSp,
    Logic currentPc,
    Logic currentMode,
    DataPortInterface? csrRead,
    DataPortInterface? csrWrite,
    DataPortInterface memFetchRead,
    DataPortInterface memExecRead,
    DataPortInterface memWrite,
    DataPortInterface rs1Read,
    DataPortInterface rs2Read,
    DataPortInterface rdWrite,
    DataPortInterface? microcodeDecodeRead,
    DataPortInterface? microcodeKeyRead,
    DataPortInterface? microcodeExecRead, {
    required MicrocodeRom microcode,
    required RiscVMxlen mxlen,
    required RiverPipelineStages stages,
    required int regfileReadLatency,
    bool hasSupervisor = false,
    bool hasUser = false,
    bool exactMemoryReads = false,
    // EX lets a misaligned load go to MEM, which traps one that crosses a word.
    bool misalignedLoads = false,
    bool satpWriteFence = true,
    // Export the CSR write intent of the long-op engine for the CSR file. See
    // [ExecutionUnit.csrIntent].
    bool csrIntent = false,
    bool exclusiveAmo = false,
    bool microcodePrefetch = false,
    int? fetchLineBytes,
    bool branchTargetBuffer = false,
    bool returnAddressStack = false,
    // The BTB and the stack predict a target only in these regions, or when
    // [fetchTranslated] is high.
    List<HarborPmaRegion> fetchRegions = const [],
    Logic? fetchTranslated,
    int counterWidth = 32,
    List<String> staticInstructions = const [],
    Logic? mideleg,
    Logic? medeleg,
    Logic? mtvec,
    Logic? stvec,
    Logic? mepc,
    Logic? sepc,
    Logic? interruptTake,
    Logic? interruptCause,
    Logic? memDoneReg,
    // High when no store is in flight below the store buffer.
    Logic? memDrained,
    Logic? memExOkay,
    Logic? reservationLost,
    // A data read that got done with valid low is an access fault.
    Logic? memAccessFault,
    Logic? ifetchFault,
    Logic? ifetchAccessFault,
    Logic? frm,
    Logic? tsr,
    Logic? tvm,
    Logic? tw,
    Logic? seipSoftware,
    Logic? fpEnabled,
    Logic? microcodeInvalidate,
    DataPortInterface? fpRs1Port,
    DataPortInterface? fpRs2Port,
    DataPortInterface? fpRdPort,
    // The debug halt request, the resume request and its pc. [step] is high
    // while the hart steps one instruction. [ebreakHalt] sends an ebreak to
    // debug mode.
    Logic? haltReq,
    Logic? resumeReq,
    Logic? resumePc,
    Logic? step,
    Logic? ebreakHalt,
    // Clears the drain bus error of the store buffer.
    Logic? busErrorAck,
    super.name = 'inorder_pipeline',
  }) : super(definitionName: 'InOrderPipeline') {
    if (stages != RiverPipelineStages.five) {
      throw UnsupportedError(
        'the in-order pipeline has five stages only, not ${stages.name}',
      );
    }
    if (microcodeExecRead == null) {
      throw ArgumentError.notNull('microcodeExecRead');
    }
    if (microcodeDecodeRead != null || microcodeKeyRead != null) {
      throw UnsupportedError('the in-order pipeline decodes with logic only');
    }
    final w = mxlen.size;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    addInput('enable', enable);
    currentSp = addInput('currentSp', currentSp, width: w);
    currentPc = addInput('currentPc', currentPc, width: w);
    currentMode = addInput('currentMode', currentMode, width: 3);
    Logic? opt(String n, Logic? l, [int width = 1]) =>
        l == null ? null : addInput(n, l, width: width);

    DataPortInterface master(
      DataPortInterface p,
      String n, {
      required bool write,
    }) => p.clone()
      ..connectIO(
        this,
        p,
        outputTags: {DataPortGroup.control, if (write) DataPortGroup.data},
        inputTags: {if (!write) DataPortGroup.data, DataPortGroup.integrity},
        uniquify: (o) => '${n}_$o',
      );
    final csrR = csrRead == null
        ? null
        : master(csrRead, 'csrRead', write: false);
    final csrW = csrWrite == null
        ? null
        : master(csrWrite, 'csrWrite', write: true);
    final fetchPort = master(memFetchRead, 'memFetchRead', write: false);
    final execRead = master(memExecRead, 'memExecRead', write: false);
    final execWrite = master(memWrite, 'memWrite', write: true);
    final r1 = master(rs1Read, 'rs1Read', write: false);
    final r2 = master(rs2Read, 'rs2Read', write: false);
    final rd = master(rdWrite, 'rdWrite', write: true);
    final rom = master(microcodeExecRead, 'microcodeExecRead', write: false);
    final fp1 = fpRs1Port == null
        ? null
        : master(fpRs1Port, 'fpRs1Port', write: false);
    final fp2 = fpRs2Port == null
        ? null
        : master(fpRs2Port, 'fpRs2Port', write: false);
    final fpd = fpRdPort == null
        ? null
        : master(fpRdPort, 'fpRdPort', write: true);

    final irq = opt('interruptTake', interruptTake);
    final stepIn = opt('step', step) ?? Const(0);

    // The hazard outputs and the long-op outputs feed the stages before the
    // hazard unit and the long-op unit exist.
    final holdEx = Logic(name: 'hold_ex');
    final stallId = Logic(name: 'stall_id');
    final pcHold = Logic(name: 'pc_hold');
    final flushIfId = Logic(name: 'flush_if_id');
    final flushEx = Logic(name: 'flush_ex');
    final flushMem = Logic(name: 'flush_mem');
    final bubbleWb = Logic(name: 'bubble_wb');
    final redirectGo = Logic(name: 'redirect_go');
    final fwdRs1 = Logic(name: 'fwd_rs1', width: 2);
    final fwdRs2 = Logic(name: 'fwd_rs2', width: 2);
    final loRedirect = Logic(name: 'lo_redirect');
    final loRedirectPc = Logic(name: 'lo_redirect_pc', width: w);
    final loDrainReq = Logic(name: 'lo_drain_req');
    final loGrant = Logic(name: 'lo_grant');
    final memResult = Logic(name: 'mem_result', width: w);
    final wbResult = Logic(name: 'wb_result', width: w);
    final wbTrap = Logic(name: 'wb_trap');

    // The long-op redirect goes to IF one cycle late, so the next fetch has
    // the new privilege, translation and caches of the commit.
    final trapTake = flop(clk, loRedirect, reset: reset).named('if_trap_take');
    final trapPc = flop(clk, loRedirectPc, reset: reset).named('if_trap_pc');

    final exRedirectPc = Logic(name: 'ex_redirect_pc', width: w);
    final jumpHit = Logic(name: 'jump_hit');
    final jumpEnd = Logic(
      name: 'jump_end',
      width: (memFetchRead.data.width ~/ 16).bitLength,
    );
    final jumpTarget = Logic(name: 'jump_target', width: w);
    final jumpTag = Logic(name: 'jump_tag', width: InOrderPredictor.ptrBits);
    final jumpSamePage = Logic(name: 'jump_same_page');
    fetch = InOrderIfStage(
      clk,
      reset,
      currentPc,
      fetchPort,
      redirectGo: redirectGo,
      redirectPc: exRedirectPc,
      trapTake: trapTake,
      trapPc: trapPc,
      pcHold: pcHold,
      fault: opt('ifetchFault', ifetchFault) ?? Const(0),
      accessFault: opt('ifetchAccessFault', ifetchAccessFault) ?? Const(0),
      cacheLineBytes: fetchLineBytes,
      predictedJumps: branchTargetBuffer,
      jumpHit: branchTargetBuffer ? jumpHit : null,
      jumpEnd: branchTargetBuffer ? jumpEnd : null,
      jumpTarget: branchTargetBuffer ? jumpTarget : null,
      jumpTag: branchTargetBuffer ? jumpTag : null,
      jumpSamePage: branchTargetBuffer ? jumpSamePage : null,
    );

    final idRs1 = DataPortInterface(w, 5);
    final idRs2 = DataPortInterface(w, 5);
    decode = InOrderIdStage(
      clk,
      reset,
      microcode: microcode,
      mxlen: mxlen,
      inValid: fetch.valid,
      pc: fetch.pc,
      instr: fetch.instr,
      isCompressed: fetch.isCompressed,
      predTaken: fetch.predTaken,
      predTarget: fetch.predTarget,
      fetchFault: fetch.fetchFault,
      fetchAccessFault: fetch.fetchAccessFault,
      fetchFaultTval: fetch.fetchFaultTval,
      rasPtr: fetch.rasPtr,
      stall: stallId,
      flush: flushIfId | loRedirect,
      rs1Read: idRs1,
      rs2Read: idRs2,
      regfileReadLatency: regfileReadLatency,
    );
    final id = decode;

    ex = InOrderExStage(
      clk,
      reset,
      mxlen: mxlen,
      stall: holdEx,
      flush: flushEx,
      inValid: id.valid,
      pc: id.pc,
      instr: id.instr,
      imm: id.imm,
      rd: id.rd,
      writesRd: id.writesRd,
      aluFunct: id.aluFunct,
      useImm: id.useImm,
      isBranch: id.isBranch,
      branchCond: id.branchCond,
      isJal: id.isJal,
      isJalr: id.isJalr,
      isAuipc: id.isAuipc,
      isLoad: id.isLoad,
      isStore: id.isStore,
      memSize: id.memSize,
      memUnsigned: id.memUnsigned,
      illegal: id.illegal,
      isCompressed: id.isCompressed,
      predTaken: id.predTaken,
      predTarget: id.predTarget,
      fetchFault: id.fetchFault,
      fetchAccessFault: id.fetchAccessFault,
      fetchFaultTval: id.fetchFaultTval,
      rs1Data: id.rs1Data,
      rs2Data: id.rs2Data,
      fwdRs1: fwdRs1,
      fwdRs2: fwdRs2,
      memResult: memResult,
      wbResult: wbResult,
      isMul: id.isMul,
      isDiv: id.isDiv,
      rasPtr: id.rasPtr,
      aluFuncts: id.aluFuncts,
      misalignedLoads: misalignedLoads,
      predictsJalr: branchTargetBuffer,
    );
    exRedirectPc <= ex.redirectPc;

    // MEM reads for a load and probes for a store on one port. The store
    // buffer writes on the other. A grant holds until the done of its
    // request, because the MMU takes one request at a time.
    final memRead = DataPortInterface(w, w);
    final sbWrite = DataPortInterface(w + 7, w);
    final sideRead = DataPortInterface(w, w);
    final sideWrite = DataPortInterface(w + 7, w);
    final storeCheck = Logic(name: 'store_check');
    final storeAddr = Logic(name: 'store_addr', width: w);
    final probeHeld = Logic(name: 'probe_held');
    final probeEn = (storeCheck & ~probeHeld).named('probe_en');
    final readReq = (memRead.en | probeEn).named('read_req');
    final own = portOwner = Logic(name: 'port_owner', width: 2);
    final readGrant = (own.eq(1) | (own.eq(0) & ~sbWrite.en)).named(
      'read_grant',
    );
    final writeGrant = (own.eq(2) | (own.eq(0) & sbWrite.en)).named(
      'write_grant',
    );
    sideRead.en <= readReq & readGrant;
    sideRead.addr <= mux<Logic>(probeEn, storeAddr, memRead.addr);
    memRead.data <= sideRead.data;
    memRead.done <= sideRead.done & memRead.en;
    memRead.valid <= sideRead.valid & memRead.en;
    sideWrite.en <= sbWrite.en & writeGrant;
    sideWrite.addr <= sbWrite.addr;
    sideWrite.data <= sbWrite.data;
    sbWrite.done <= sideWrite.done;
    sbWrite.valid <= sideWrite.valid;
    Sequential(clk, [
      If(
        reset,
        then: [own < 0],
        orElse: [
          If.block([
            Iff(sideRead.en & ~sideRead.done, [own < 1]),
            ElseIf(sideWrite.en & ~sideWrite.done, [own < 2]),
            Else([own < 0]),
          ]),
        ],
      ),
    ]);

    // The probe answer. It is kept while the store waits for a free entry.
    final accessIn = opt('memAccessFault', memAccessFault) ?? Const(0);
    final probeDone = (sideRead.done & probeEn).named('probe_done');
    final nowAccess = (~sideRead.valid & accessIn).named('probe_access');
    final nowPage = (~sideRead.valid & ~accessIn).named('probe_page');
    final nowMmio = (sideRead.valid & sideRead.data[0]).named('probe_mmio');
    final heldPage = Logic(name: 'held_page');
    final heldAccess = Logic(name: 'held_access');
    final heldMmio = Logic(name: 'held_mmio');
    Sequential(clk, [
      If(
        reset | ~holdEx,
        then: [probeHeld < 0, heldPage < 0, heldAccess < 0, heldMmio < 0],
        orElse: [
          If(
            probeDone,
            then: [
              probeHeld < 1,
              heldPage < nowPage,
              heldAccess < nowAccess,
              heldMmio < nowMmio,
            ],
          ),
        ],
      ),
    ]);

    mem = InOrderMemStage(
      clk,
      reset,
      memRead,
      sbWrite,
      mxlen: mxlen,
      exactMemoryReads: exactMemoryReads,
      stall: holdEx,
      flush: flushMem,
      inValid: ex.memValid,
      pc: ex.pc,
      instr: ex.instr,
      rd: ex.rd,
      writesRd: ex.writesRd,
      isLoad: ex.isLoad,
      isStore: ex.isStore,
      memSize: ex.memSize,
      memUnsigned: ex.memUnsigned,
      result: ex.result,
      memAddr: ex.memAddr,
      storeData: ex.storeData,
      misalignFault: ex.misalignFault,
      readAccessFault: accessIn,
      storeReady: probeDone | probeHeld,
      storePageFault: mux<Logic>(probeHeld, heldPage, nowPage),
      storeAccessFault: mux<Logic>(probeHeld, heldAccess, nowAccess),
      storeMmio: mux<Logic>(probeHeld, heldMmio, nowMmio),
      olderTrap: wbTrap,
      drainReq: loDrainReq,
      busErrorAck: opt('busErrorAck', busErrorAck) ?? Const(0),
      nextPc: ex.redirectPc,
      mul: ex.mul,
    );
    storeCheck <= mem.storeCheck;
    storeAddr <= mem.addr;
    memResult <= mem.result;

    wb = InOrderWbStage(
      clk,
      reset,
      mxlen: mxlen,
      bubble: bubbleWb,
      inValid: mem.valid,
      pc: mem.pc,
      instr: mem.instr,
      rd: mem.rd,
      writesRd: mem.writesRd,
      result: mem.result,
      fault: mem.memFault,
      faultCause: mem.trapCause,
      faultTval: mem.trapTval,
      nextPc: mem.nextPc,
    );
    wbResult <= wb.rdWriteData;
    wbTrap <= wb.trapReq;
    final wbRd = DataPortInterface(w, 5);
    wbRd.en <= wb.rdWriteEn;
    wbRd.addr <= wb.rdWriteAddr;
    wbRd.data <= wb.rdWriteData;

    // A step lets one op leave ID, then asks for a halt at the next one.
    final stepSeen = Logic(name: 'step_seen');
    final loDone = Logic(name: 'lo_done');
    Sequential(clk, [
      If(
        reset | ~stepIn,
        then: [stepSeen < 0],
        orElse: [
          If(ex.valid | loDone, then: [stepSeen < 1]),
        ],
      ),
    ]);
    final stepHalt = (stepIn & (stepSeen | ex.valid)).named('step_halt');
    final haltIn = opt('haltReq', haltReq) ?? Const(0);

    longOp = InOrderLongOp(
      clk,
      reset,
      microcode: microcode,
      mxlen: mxlen,
      idValid: id.valid,
      idIsLongOp: id.isLongOp,
      idTrapTag: id.trapTag,
      idPc: id.pc,
      idIndex: id.index,
      idFields: id.fields,
      idTypes: id.instrTypeMap,
      idFetchFault: id.fetchFault,
      idFetchAccessFault: id.fetchAccessFault,
      idFetchFaultTval: id.fetchFaultTval,
      idLongClass: id.longClass,
      exValid: ex.valid,
      memValid: mem.valid,
      wbValid: wb.valid,
      sbEmpty: mem.sbEmpty,
      storesIdle: opt('memDrained', memDrained) ?? Const(1),
      wbTrapReq: wb.trapReq,
      wbTrapCause: wb.trapCause,
      wbTrapTval: wb.trapTval,
      wbTrapPc: wb.trapPc,
      currentMode: currentMode,
      pipeRs1Read: idRs1,
      pipeRs2Read: idRs2,
      pipeRdWrite: wbRd,
      pipeMemRead: sideRead,
      pipeMemWrite: sideWrite,
      pipeLoadSize: mem.readSize,
      rs1Read: r1,
      rs2Read: r2,
      rdWrite: rd,
      memRead: execRead,
      memWrite: execWrite,
      microcodeRead: rom,
      csrRead: csrR,
      csrWrite: csrW,
      mideleg: opt('mideleg', mideleg, w),
      medeleg: opt('medeleg', medeleg, w),
      mtvec: opt('mtvec', mtvec, w),
      stvec: opt('stvec', stvec, w),
      mepc: opt('mepc', mepc, w),
      sepc: opt('sepc', sepc, w),
      // A step runs with interrupts off, as dcsr.stepie 0 asks.
      interruptTake: irq == null ? null : irq & ~stepIn,
      interruptCause: interruptTake == null
          ? null
          : addInput('interruptCause', interruptCause!, width: 6),
      haltReq: haltIn | stepHalt,
      resumeReq: opt('resumeReq', resumeReq),
      resumePc: opt('resumePc', resumePc, w),
      ebreakHalt: opt('ebreakHalt', ebreakHalt),
      memDoneReg: opt('memDoneReg', memDoneReg),
      memExOkay: opt('memExOkay', memExOkay),
      reservationLost: opt('reservationLost', reservationLost),
      memAccessFault: memAccessFault == null ? null : accessIn,
      frm: opt('frm', frm, 3),
      tsr: opt('tsr', tsr),
      tvm: opt('tvm', tvm),
      tw: opt('tw', tw),
      seipSoftware: opt('seipSoftware', seipSoftware),
      fpEnabled: opt('fpEnabled', fpEnabled),
      microcodeInvalidate: opt('microcodeInvalidate', microcodeInvalidate),
      fpRs1Port: fp1,
      fpRs2Port: fp2,
      fpRdPort: fpd,
      hasSupervisor: hasSupervisor,
      hasUser: hasUser,
      exactMemoryReads: exactMemoryReads,
      satpWriteFence: satpWriteFence,
      csrIntent: csrIntent,
      exclusiveAmo: exclusiveAmo,
      microcodePrefetch: microcodePrefetch,
      counterWidth: counterWidth,
      staticInstructions: staticInstructions,
    );
    final lo = longOp;
    loRedirect <= lo.redirect;
    loRedirectPc <= lo.redirectPc;
    loDrainReq <= lo.drainReq;
    loGrant <= lo.grant;
    loDone <= lo.done;

    hazard = InOrderHazard(
      idRs1: id.rs1,
      idRs2: id.rs2,
      idUsesRs1: id.usesRs1,
      idUsesRs2: id.usesRs2,
      exRd: ex.rd,
      exWrites: ex.writesRd,
      exIsLoad: ex.isLoad | ex.isMul,
      memRd: mem.rd,
      memWrites: mem.writesRd,
      memAccessWait: mem.memAccessWait,
      memTrap: mem.memFault,
      wbRd: wb.rdWriteAddr,
      wbWrites: wb.rdWriteEn,
      longOpInId: lo.longOpInId,
      olderInFlight: lo.olderInFlight,
      redirect: ex.redirect,
      idIsStore: id.isStore,
      exBusy: ex.busy,
    );
    holdEx <= hazard.holdEx;
    stallId <= hazard.stallId;
    pcHold <= hazard.pcHold;
    flushIfId <= hazard.flushIfId;
    flushEx <= hazard.flushEx;
    flushMem <= hazard.flushMem;
    bubbleWb <= hazard.bubbleWb;
    redirectGo <= hazard.redirectGo;
    fwdRs1 <= hazard.fwdRs1;
    fwdRs2 <= hazard.fwdRs2;

    if (branchTargetBuffer) {
      final wordBytes = memFetchRead.data.width ~/ 8;
      final halves = wordBytes ~/ 2;
      final hb = halves.bitLength;
      final offBits = (halves - 1).bitLength;
      // The op leaves EX at this edge.
      final leaves = (ex.valid & ~holdEx & ~ex.busy).named('ex_leaves');
      final endHalf =
          (ex.pc.getRange(1, 1 + offBits).zeroExtend(hb) +
                  mux<Logic>(
                    ex.isCompressed,
                    Const(1, width: hb),
                    Const(2, width: hb),
                  ))
              .named('ex_end_half');
      final fits = endHalf.lte(Const(halves, width: hb));
      final kind = returnAddressStack
          ? mux<Logic>(
              ex.isCall,
              Const(InOrderJumpKind.call, width: InOrderJumpKind.width),
              mux<Logic>(
                ex.isRet,
                Const(InOrderJumpKind.ret, width: InOrderJumpKind.width),
                Const(InOrderJumpKind.jump, width: InOrderJumpKind.width),
              ),
            )
          : Const(InOrderJumpKind.jump, width: InOrderJumpKind.width);
      final pred = InOrderPredictor(
        clk,
        reset,
        wordBytes: wordBytes,
        rasEntries: returnAddressStack ? 8 : 0,
        lookupPc: fetch.output('lookup_pc'),
        take: fetch.output('jump_take'),
        headFix: fetch.output('head_fix'),
        headPtr: fetch.rasPtr,
        headPush: fetch.output('head_push'),
        headLink: fetch.output('head_link'),
        // A long-op commit, trap or xRET flushes the words that IF took
        // behind the op in ID. The stack goes back to the pointer of that op.
        trapFix: trapTake,
        trapPtr: flop(clk, id.rasPtr).named('trap_ras_ptr'),
        exFix: redirectGo,
        exPtr: ex.rasPtr,
        exPush: ex.isCall,
        exPop: ex.isRet,
        exLink: ex.linkValue,
        updValid:
            leaves &
            ex.actualTaken &
            fits &
            (ex.isJump | (ex.isBranch & ex.isBackward)),
        updPc: ex.pc,
        updEnd: endHalf,
        updTarget: ex.redirectPc,
        updKind: kind,
        invValid: leaves & ex.predTaken & ~ex.actualTaken & ~ex.isBranch,
        invPc: ex.pc,
        badValid: fetch.output('cut_bad'),
        badPc: fetch.output('cut_bad_pc'),
        clear: lo.fence | lo.xlateFence,
        translated: opt('fetchTranslated', fetchTranslated) ?? Const(0),
        fetchRegions: fetchRegions,
      );
      jumpHit <= pred.hit;
      jumpEnd <= pred.end;
      jumpTarget <= pred.target;
      jumpTag <= pred.tag;
      jumpSamePage <= pred.samePage;
    }

    final retire = wb.retire;
    addOutput('done') <= lo.done | retire;
    addOutput('valid') <= lo.valid | retire;
    addOutput('nextSp', width: w) <= currentSp;
    addOutput('nextPc', width: w) <=
        mux<Logic>(
          lo.done,
          lo.nextPc,
          mux<Logic>(retire, wb.retireNextPc, currentPc),
        );
    addOutput('nextMode', width: 3) <=
        mux<Logic>(lo.done, lo.nextMode, currentMode);
    addOutput('trap') <= lo.trap;
    addOutput('trapCause', width: 6) <= lo.trapCause;
    addOutput('trapInterrupt') <= lo.trapInterrupt;
    addOutput('trapTval', width: w) <= lo.trapTval;
    addOutput('fpFlags', width: 5) <= lo.fpFlags;
    addOutput('trapEpc', width: w) <= lo.trapEpc;
    addOutput('isReturn') <= lo.isReturn;
    addOutput('returnLevel', width: 3) <= lo.returnLevel;
    addOutput('memGuest') <= Const(0);
    addOutput('memExclusive') <= lo.memExclusive;
    addOutput('fence') <= lo.fence;
    addOutput('dataFence') <= lo.dataFence;
    addOutput('xlateFence') <= lo.xlateFence;
    addOutput('interruptHold') <= lo.interruptHold;
    addOutput('counter', width: counterWidth) <= Const(0, width: counterWidth);
    addOutput('misalignedLoad') <= Const(0);
    addOutput('loadSize', width: 3) <= lo.loadSize;
    addOutput('seqOk') <= Const(0);
    // A drain also sends the store slot of the data cache to the bus.
    addOutput('fenceWait') <= lo.drainReq | lo.fenceWait;
    addOutput('memProbe') <= sideRead.en & probeEn & ~loGrant;
    addOutput('retire') <= retire;
    addOutput('id_pc', width: w) <= id.pc;
    addOutput('id_valid') <= id.valid;
    addOutput('halt_take') <= lo.haltTake;
    addOutput('ebreak_enter') <= lo.ebreakEnter;
    // The halt pc in the cycle of the halt, when the dpc register of the
    // long-op unit does not have it yet.
    addOutput('dpc', width: w) <= mux<Logic>(lo.haltTake, id.pc, lo.dpc);
    addOutput('drain_bus_error') <= mem.drainBusError;
    addOutput('drain_bus_error_addr', width: w) <= mem.drainBusErrorAddr;
    if (csrIntent) {
      addOutput('csrWriteKind', width: 2) <= lo.output('csr_write_kind');
      addOutput('csrOperand', width: w) <= lo.output('csr_operand');
    }

    final running = lo.state.eq(Const(InOrderLongOp.stateRun, width: 2));
    final pureLoadUse =
        hazard.loadUse &
        ~hazard.memWait &
        ~hazard.drainForLongOp &
        ~hazard.flushMem;
    addOutput('perf_load_use') <= pureLoadUse;
    addOutput('perf_load_use_sd') <= pureLoadUse & hazard.loadUseStoreData;
    addOutput('perf_mem_wait') <= hazard.memWait;
    addOutput('perf_fetch_bubble') <= ~fetch.valid & ~stallId & running;
    addOutput('perf_branch_redirect') <= redirectGo & ex.isBranch;
    addOutput('perf_jump_redirect') <= redirectGo & ex.isJump;
    addOutput('perf_sb_full') <= mem.sbFullWait;
    addOutput('perf_div_busy') <= ex.busy;
    for (final n in ['muldiv', 'csr', 'amo', 'fp', 'trap', 'other']) {
      addOutput('perf_long_$n') <= lo.output('perf_long_$n');
    }
    // The address of the load in EX, for an early read of the data cache.
    addOutput('early_load_valid') <= ex.isLoad;
    addOutput('early_load_addr', width: w) <= ex.memAddr;
  }
}
