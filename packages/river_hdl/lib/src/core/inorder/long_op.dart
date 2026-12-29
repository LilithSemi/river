import 'package:river/river.dart';
import 'package:rohd/rohd.dart';

import '../../data_port.dart';
import '../../microcode_rom.dart';
import '../decoder.dart';
import '../exec.dart';
import 'id_stage.dart';

/// The long-op unit of the in-order pipeline. It drains the pipeline, then
/// gives the register file, CSR and data ports to the microcode engine for an
/// op that the pipeline does not run. It also takes the traps, the interrupts
/// and the debug halt, each with the pipeline empty and the store buffer
/// drained.
///
/// The states are run, drain, grant and halted. Feed [longOpInId] and
/// [olderInFlight] to the hazard unit, [redirect] and [redirectPc] to the IF
/// trap inputs, and OR [redirect] into the IF/ID flush. The commit outputs
/// ([done], [trap], [nextPc] and the others) have the names and meaning of
/// the RiverPipeline outputs, and they are valid only while [done] is 1.
class InOrderLongOp extends Module {
  static const stateRun = 0, stateDrain = 1, stateGrant = 2, stateHalted = 3;

  /// The engine that runs the long ops.
  late final DynamicExecutionUnit engine;

  Logic get state => output('state');
  Logic get grant => output('grant');
  Logic get longOpInId => output('long_op_in_id');
  Logic get olderInFlight => output('older_in_flight');
  Logic get drainReq => output('drain_req');
  Logic get redirect => output('redirect');
  Logic get redirectPc => output('redirect_pc');
  Logic get halted => output('halted');
  Logic get haltTake => output('halt_take');
  Logic get dpc => output('dpc');
  Logic get loadSize => output('load_size');
  Logic get memExclusive => output('mem_exclusive');

  /// High while the engine runs a fence step.
  Logic get fenceWait => output('fence_wait');

  /// High in the cycle that an ebreak goes to the halted state.
  Logic get ebreakEnter => output('ebreak_enter');

  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get nextPc => output('next_pc');
  Logic get nextMode => output('next_mode');
  Logic get trap => output('trap');
  Logic get trapCause => output('trap_cause');
  Logic get trapInterrupt => output('trap_interrupt');
  Logic get trapTval => output('trap_tval');
  Logic get trapEpc => output('trap_epc');
  Logic get isReturn => output('is_return');
  Logic get returnLevel => output('return_level');
  Logic get fence => output('fence');
  Logic get dataFence => output('data_fence');
  Logic get xlateFence => output('xlate_fence');
  Logic get interruptHold => output('interrupt_hold');
  Logic get fpFlags => output('fp_flags');

  /// The ID inputs are the [InOrderIdStage] outputs of the same names. The
  /// pipe ports come from the pipeline stages and the other ports go to the
  /// register file, the CSR file and the data port. [storesIdle] is high
  /// when no store is in flight below the store buffer. [interruptTake] is
  /// the core interrupt select and [haltReq] the debug halt request.
  /// [ebreakHalt] high sends an ebreak to the halted state.
  InOrderLongOp(
    Logic clk,
    Logic reset, {
    required MicrocodeRom microcode,
    required RiscVMxlen mxlen,
    required Logic idValid,
    required Logic idIsLongOp,
    required Logic idTrapTag,
    required Logic idPc,
    required Logic idIndex,
    required Map<String, Logic> idFields,
    required Map<String, Logic> idTypes,
    required Logic idFetchFault,
    required Logic idFetchAccessFault,
    required Logic idFetchFaultTval,
    Logic? idLongClass,
    required Logic exValid,
    required Logic memValid,
    required Logic wbValid,
    required Logic sbEmpty,
    required Logic storesIdle,
    required Logic wbTrapReq,
    required Logic wbTrapCause,
    required Logic wbTrapTval,
    required Logic wbTrapPc,
    required Logic currentMode,
    required DataPortInterface pipeRs1Read,
    required DataPortInterface pipeRs2Read,
    required DataPortInterface pipeRdWrite,
    required DataPortInterface pipeMemRead,
    required DataPortInterface pipeMemWrite,
    required Logic pipeLoadSize,
    required DataPortInterface rs1Read,
    required DataPortInterface rs2Read,
    required DataPortInterface rdWrite,
    required DataPortInterface memRead,
    required DataPortInterface memWrite,
    required DataPortInterface microcodeRead,
    DataPortInterface? csrRead,
    DataPortInterface? csrWrite,
    Logic? mideleg,
    Logic? medeleg,
    Logic? mtvec,
    Logic? stvec,
    Logic? mepc,
    Logic? sepc,
    Logic? interruptTake,
    Logic? interruptCause,
    Logic? haltReq,
    Logic? ebreakHalt,
    Logic? resumeReq,
    Logic? resumePc,
    Logic? memDoneReg,
    Logic? memExOkay,
    Logic? reservationLost,
    Logic? memAccessFault,
    Logic? loadFaultTval,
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
    bool hasSupervisor = false,
    bool hasUser = false,
    bool enableMisalignedLoads = false,
    bool exactMemoryReads = false,
    bool satpWriteFence = true,
    bool csrIntent = false,
    bool exclusiveAmo = false,
    bool microcodePrefetch = false,
    int counterWidth = 32,
    List<String> staticInstructions = const [],
    super.name = 'inorder_long_op',
  }) : super(definitionName: 'InOrderLongOp') {
    final w = mxlen.size;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    Logic inp(String n, Logic l, [int width = 1]) =>
        addInput(n, l, width: width);
    Logic? opt(String n, Logic? l, [int width = 1]) =>
        l == null ? null : addInput(n, l, width: width);

    idValid = inp('id_valid', idValid);
    idIsLongOp = inp('id_is_long_op', idIsLongOp);
    idTrapTag = inp('id_trap_tag', idTrapTag);
    idPc = inp('id_pc', idPc, w);
    idIndex = inp('id_index', idIndex, idIndex.width);
    final fields = {
      for (final e in idFields.entries)
        e.key: inp(
          'id_f_${InstructionDecoder.computeName(e.key)}',
          e.value,
          e.value.width,
        ),
    };
    final types = {
      for (final e in idTypes.entries) e.key: inp('id_is_${e.key}', e.value),
    };
    idFetchFault = inp('id_fetch_fault', idFetchFault);
    idFetchAccessFault = inp('id_fetch_access_fault', idFetchAccessFault);
    idFetchFaultTval = inp('id_fetch_fault_tval', idFetchFaultTval, w);
    final idClass = idLongClass == null
        ? Const(InOrderLongClass.other, width: InOrderLongClass.width)
        : inp('id_long_class', idLongClass, InOrderLongClass.width);
    final cls = Logic(name: 'long_class_r', width: InOrderLongClass.width);
    exValid = inp('ex_valid', exValid);
    memValid = inp('mem_valid', memValid);
    wbValid = inp('wb_valid', wbValid);
    sbEmpty = inp('sb_empty', sbEmpty);
    storesIdle = inp('stores_idle', storesIdle);
    wbTrapReq = inp('wb_trap_req', wbTrapReq);
    wbTrapCause = inp('wb_trap_cause', wbTrapCause, 6);
    wbTrapTval = inp('wb_trap_tval', wbTrapTval, w);
    wbTrapPc = inp('wb_trap_pc', wbTrapPc, w);
    currentMode = inp('current_mode', currentMode, 3);
    pipeLoadSize = inp('pipe_load_size', pipeLoadSize, 3);
    mideleg = opt('mideleg', mideleg, w);
    medeleg = opt('medeleg', medeleg, w);
    mtvec = opt('mtvec', mtvec, w);
    stvec = opt('stvec', stvec, w);
    mepc = opt('mepc', mepc, w);
    sepc = opt('sepc', sepc, w);
    final irq = opt('interrupt_take', interruptTake) ?? Const(0);
    final irqCause = interruptTake == null
        ? Const(0, width: 6)
        : inp('interrupt_cause', interruptCause!, 6);
    final halt = opt('halt_req', haltReq) ?? Const(0);
    final ebreakDebug = opt('ebreak_halt', ebreakHalt) ?? Const(0);
    final resume = opt('resume_req', resumeReq) ?? Const(0);
    final resumeAt = opt('resume_pc', resumePc, w) ?? Const(0, width: w);

    DataPortInterface slave(
      DataPortInterface p,
      String n, {
      required bool write,
    }) => p.clone()
      ..connectIO(
        this,
        p,
        inputTags: {DataPortGroup.control, if (write) DataPortGroup.data},
        outputTags: {if (!write) DataPortGroup.data, DataPortGroup.integrity},
        uniquify: (o) => '${n}_$o',
      );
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

    final pRs1 = slave(pipeRs1Read, 'pipe_rs1', write: false);
    final pRs2 = slave(pipeRs2Read, 'pipe_rs2', write: false);
    final pRd = slave(pipeRdWrite, 'pipe_rd', write: true);
    final pMemR = slave(pipeMemRead, 'pipe_mem_read', write: false);
    final pMemW = slave(pipeMemWrite, 'pipe_mem_write', write: true);
    final oRs1 = master(rs1Read, 'rs1', write: false);
    final oRs2 = master(rs2Read, 'rs2', write: false);
    final oRd = master(rdWrite, 'rd', write: true);
    final oMemR = master(memRead, 'mem_read', write: false);
    final oMemW = master(memWrite, 'mem_write', write: true);
    final rom = master(microcodeRead, 'microcode', write: false);
    final oCsrR = csrRead == null
        ? null
        : master(csrRead, 'csr_read', write: false);
    final oCsrW = csrWrite == null
        ? null
        : master(csrWrite, 'csr_write', write: true);
    final fp1 = fpRs1Port == null
        ? null
        : master(fpRs1Port, 'fp_rs1', write: false);
    final fp2 = fpRs2Port == null
        ? null
        : master(fpRs2Port, 'fp_rs2', write: false);
    final fpd = fpRdPort == null
        ? null
        : master(fpRdPort, 'fp_rd', write: true);

    final state = Logic(name: 'state_r', width: 2);
    // The port select. A flop, high only in grant, so the engine state has no
    // path to the pipeline ports.
    final sel = Logic(name: 'sel_r');
    final trapPend = Logic(name: 'trap_pend');
    final pendCause = Logic(name: 'pend_cause', width: 6);
    final pendTval = Logic(name: 'pend_tval', width: w);
    final pendPc = Logic(name: 'pend_pc', width: w);
    final dpcR = Logic(name: 'dpc_r', width: w);

    DataPortInterface engPort(DataPortInterface like) => like.clone();
    final eRs1 = engPort(oRs1);
    final eRs2 = engPort(oRs2);
    final eRd = engPort(oRd);
    final eMemR = engPort(oMemR);
    final eMemW = engPort(oMemW);

    void readMux(
      DataPortInterface out,
      DataPortInterface pipe,
      DataPortInterface eng,
    ) {
      out.en <= mux(sel, eng.en, pipe.en);
      out.addr <= mux(sel, eng.addr, pipe.addr);
      pipe.data <= out.data;
      eng.data <= out.data;
      pipe.done <= out.done & ~sel;
      pipe.valid <= out.valid & ~sel;
      eng.done <= out.done & sel;
      eng.valid <= out.valid & sel;
    }

    void writeMux(
      DataPortInterface out,
      DataPortInterface pipe,
      DataPortInterface eng,
    ) {
      out.en <= mux(sel, eng.en, pipe.en);
      out.addr <= mux(sel, eng.addr, pipe.addr);
      out.data <= mux(sel, eng.data, pipe.data);
      pipe.done <= out.done & ~sel;
      pipe.valid <= out.valid & ~sel;
      eng.done <= out.done & sel;
      eng.valid <= out.valid & sel;
    }

    readMux(oRs1, pRs1, eRs1);
    readMux(oRs2, pRs2, eRs2);
    writeMux(oRd, pRd, eRd);
    readMux(oMemR, pMemR, eMemR);
    writeMux(oMemW, pMemW, eMemW);

    // With the early register read the engine reads x2 from the register
    // file. Without it, it keeps x2 in a copy, so this unit follows each
    // write of x2.
    final early = microcode.earlyStart && microcode.earlyRegRead;
    final sp = Logic(name: 'sp_copy', width: w);
    if (early) {
      sp <= Const(0, width: w);
    } else {
      Sequential(clk, [
        If(
          reset,
          then: [sp < 0],
          orElse: [
            If(oRd.en & oRd.addr.eq(Const(2, width: 5)), then: [sp < oRd.data]),
          ],
        ),
      ]);
    }

    final storesDone = (sbEmpty & storesIdle).named('stores_done');
    engine = DynamicExecutionUnit(
      clk,
      reset,
      sel,
      sp,
      idPc,
      currentMode,
      idIndex,
      types,
      fields,
      oCsrR,
      oCsrW,
      eMemR,
      eMemW,
      eRs1,
      eRs2,
      eRd,
      rom,
      hasSupervisor: hasSupervisor,
      hasUser: hasUser,
      enableMisalignedLoads: enableMisalignedLoads,
      exactMemoryReads: exactMemoryReads,
      satpWriteFence: satpWriteFence,
      csrIntent: csrIntent,
      loadFaultTval: opt('load_fault_tval', loadFaultTval, w),
      microcode: microcode,
      mxlen: mxlen,
      exclusiveAmo: exclusiveAmo,
      mideleg: mideleg,
      medeleg: medeleg,
      mtvec: mtvec,
      stvec: stvec,
      memDoneReg: opt('mem_done_reg', memDoneReg),
      memDrained: storesDone,
      memExOkay: opt('mem_ex_okay', memExOkay),
      reservationLost: opt('reservation_lost', reservationLost),
      memAccessFault: opt('mem_access_fault', memAccessFault),
      frm: opt('frm', frm, 3),
      tsr: opt('tsr', tsr),
      tvm: opt('tvm', tvm),
      tw: opt('tw', tw),
      seipSoftware: opt('seip_software', seipSoftware),
      fpEnabled: opt('fp_enabled', fpEnabled),
      microcodeInvalidate: opt('microcode_invalidate', microcodeInvalidate),
      // The engine keeps a copy of the index one cycle behind. ID holds the
      // op for at least one drain cycle, so the copy is right at grant.
      instrIndexNext: idIndex,
      readGuess1: early ? fields['rs1']!.slice(4, 0) : null,
      readGuess2: early ? fields['rs2']!.slice(4, 0) : null,
      fpRs1Port: fp1,
      fpRs2Port: fp2,
      fpRdPort: fpd,
      microcodePrefetch: microcodePrefetch,
      counterWidth: counterWidth,
      staticInstructions: staticInstructions,
    );

    final isRun = state.eq(stateRun);
    final isDrain = state.eq(stateDrain);
    final isGrant = state.eq(stateGrant);
    final isHalted = state.eq(stateHalted);

    // Older work: an op in EX, MEM or WB, a queued store, or a store that
    // left the buffer and is not done.
    final older = (exValid | memValid | wbValid | ~storesDone).named('older');
    // A halt request also stops ID at once, so no op passes ID after it.
    final stop = (~isRun | wbTrapReq | halt).named('stop');
    addOutput('long_op_in_id') <= idIsLongOp | idTrapTag | (stop & idValid);
    addOutput('older_in_flight') <= older | stop | idIsLongOp | idTrapTag;

    final want = (idIsLongOp | idTrapTag | wbTrapReq | irq | halt).named(
      'want',
    );
    final ready = (isDrain & ~older).named('ready');
    final atOp = (ready & ~trapPend & idValid).named('at_op');
    final takeTrap = (ready & trapPend).named('take_trap');
    final takeHalt = (atOp & halt).named('take_halt');
    final takeIrq = (atOp & ~halt & irq).named('take_irq');
    final takeIdTrap = (atOp & ~halt & ~irq & idTrapTag).named('take_id_trap');
    final takeGrant = (atOp & ~halt & ~irq & ~idTrapTag & idIsLongOp).named(
      'take_grant',
    );
    final idle =
        (ready &
                ~trapPend &
                ~halt &
                ~irq &
                ~(idValid & (idTrapTag | idIsLongOp)))
            .named('idle');
    final engDone = (isGrant & engine.done).named('eng_done');
    // An ebreak that dcsr sends to debug mode halts at the ebreak with no
    // redirect. The core sees the commit as cause 3 and drops the trap.
    final ebreakEnter =
        (engDone & engine.trap & engine.trapCause.eq(3) & ebreakDebug).named(
          'ebreak_enter',
        );
    final unitTrap = (takeTrap | takeIrq | takeIdTrap).named('unit_trap');
    final commit = (engDone | unitTrap).named('commit');
    final resumeGo = (isHalted & resume).named('resume_go');

    // The trap that this unit takes itself: an older trap from WB, an
    // interrupt, or the trap tag of the op in ID.
    final idCause = mux<Logic>(
      idFetchFault | idFetchAccessFault,
      mux<Logic>(
        idFetchAccessFault,
        Const(Trap.instructionAccessFault.causeCode, width: 6),
        Const(Trap.instructionPageFault.causeCode, width: 6),
      ),
      Const(Trap.illegal.causeCode, width: 6),
    );
    final idTval = mux<Logic>(
      idFetchFault | idFetchAccessFault,
      idFetchFaultTval,
      Const(0, width: w),
    );
    final uIntr = (~trapPend & irq & ~halt).named('u_interrupt');
    final uCause = mux<Logic>(
      trapPend,
      pendCause,
      mux<Logic>(irq, irqCause, idCause),
    ).named('u_cause');
    final uTval = mux<Logic>(
      trapPend,
      pendTval,
      mux<Logic>(irq, Const(0, width: w), idTval),
    ).named('u_tval');
    final uEpc = mux<Logic>(trapPend, pendPc, idPc).named('u_epc');
    final machine = Const(PrivilegeMode.machine.id, width: 3);
    final uMode = selectTrapTargetModeTop(
      uIntr,
      uCause,
      currentMode,
      mideleg,
      medeleg,
      hasCsr: csrRead != null && csrWrite != null,
      hasSupervisor: hasSupervisor,
    ).named('u_mode');
    final mt = mtvec ?? Const(0, width: w);
    final tvec = stvec == null ? mt : mux<Logic>(uMode.eq(machine), mt, stvec);
    final uVector = computeTrapVectorPcTop(
      tvec,
      uCause,
      uIntr,
      mxlen,
      suffix: 'LongOp',
    );

    Logic pick(Logic u, Logic e) => mux<Logic>(unitTrap, u, e);
    Logic onEng(Logic e) => engDone & e;
    final zero = Const(0, width: w);

    addOutput('done') <= commit;
    addOutput('valid') <= unitTrap | onEng(engine.valid);
    addOutput('trap') <= unitTrap | onEng(engine.trap);
    addOutput('trap_cause', width: 6) <= pick(uCause, engine.trapCause);
    addOutput('trap_interrupt') <= pick(uIntr, engine.trapInterrupt);
    addOutput('trap_tval', width: w) <= pick(uTval, engine.trapTval);
    addOutput('trap_epc', width: w) <= pick(uEpc, engine.trapEpc);
    addOutput('next_mode', width: 3) <= pick(uMode, engine.nextMode);
    addOutput('next_pc', width: w) <= pick(uVector, engine.nextPcOut);
    addOutput('is_return') <= onEng(engine.isReturn);
    addOutput('return_level', width: 3) <= engine.returnLevel;
    addOutput('fence') <= onEng(engine.fence);
    addOutput('data_fence') <= onEng(engine.dataFence);
    addOutput('xlate_fence') <= onEng(engine.xlateFence);
    addOutput('interrupt_hold') <= onEng(engine.interruptHold);
    addOutput('fp_flags', width: engine.fpFlags.width) <=
        mux<Logic>(engDone, engine.fpFlags, Const(0, width: 5));

    // An xRET goes to the saved pc. Every other commit goes to the next pc,
    // which has the vector for a trap.
    final retPc = mux<Logic>(
      engine.returnLevel.eq(Const(PrivilegeMode.machine.id, width: 3)),
      mepc ?? zero,
      sepc ?? zero,
    );
    addOutput('ebreak_enter') <= ebreakEnter;
    addOutput('redirect') <= (commit & ~ebreakEnter) | resumeGo;
    addOutput('redirect_pc', width: w) <=
        mux<Logic>(
          resumeGo,
          resumeAt,
          mux<Logic>(onEng(engine.isReturn), retPc, nextPc),
        );

    addOutput('state', width: 2) <= state;
    addOutput('grant') <= sel;
    // The unit is busy from the drain to the commit of its op. A drain counts
    // as a trap when the unit takes a trap or an interrupt at its end.
    final busy = (isDrain | isGrant).named('long_busy');
    final drainClass = mux<Logic>(
      trapPend | wbTrapReq | irq | idTrapTag,
      Const(InOrderLongClass.trap, width: InOrderLongClass.width),
      idClass,
    );
    final busyClass = mux<Logic>(
      isDrain,
      drainClass,
      cls,
    ).named('long_busy_class');
    for (final (n, c) in [
      ('muldiv', InOrderLongClass.mulDiv),
      ('csr', InOrderLongClass.csr),
      ('amo', InOrderLongClass.amo),
      ('fp', InOrderLongClass.fp),
      ('trap', InOrderLongClass.trap),
      ('other', InOrderLongClass.other),
    ]) {
      addOutput('perf_long_$n') <=
          busy & busyClass.eq(Const(c, width: InOrderLongClass.width));
    }
    addOutput('drain_req') <= ~isRun;
    addOutput('halted') <= isHalted;
    addOutput('halt_take') <= takeHalt;
    addOutput('dpc', width: w) <= dpcR;
    addOutput('load_size', width: 3) <=
        mux<Logic>(sel, engine.loadSize, pipeLoadSize);
    addOutput('mem_exclusive') <= sel & engine.memExclusive;
    addOutput('fence_wait') <= sel & (engine.fence | engine.dataFence);
    if (csrIntent) {
      addOutput('csr_write_kind', width: 2) <= engine.output('csrWriteKind');
      addOutput('csr_operand', width: w) <= engine.output('csrOperand');
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          state < stateRun,
          sel < 0,
          trapPend < 0,
          pendCause < 0,
          pendTval < 0,
          pendPc < 0,
          dpcR < 0,
          cls < 0,
        ],
        orElse: [
          If(
            wbTrapReq,
            then: [
              trapPend < 1,
              pendCause < wbTrapCause,
              pendTval < wbTrapTval,
              pendPc < wbTrapPc,
            ],
          ),
          If(commit, then: [trapPend < 0]),
          If(isRun & want, then: [state < stateDrain]),
          If(takeGrant, then: [cls < idClass]),
          If(takeGrant, then: [state < stateGrant, sel < 1]),
          If(takeHalt, then: [state < stateHalted, dpcR < idPc]),
          If(commit | idle | resumeGo, then: [state < stateRun, sel < 0]),
          If(ebreakEnter, then: [state < stateHalted, dpcR < idPc]),
        ],
      ),
    ]);
  }
}
