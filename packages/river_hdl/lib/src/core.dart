import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'data_port.dart';

import 'core/csr.dart';
import 'core/debug_reset_hold.dart';
import 'core/fence_flush_control.dart';
import 'core/imsic_port.dart';
import 'formal/rvfi.dart';
import 'core/mmu.dart';
import 'core/misaligned_load.dart';
import 'core/physical_l1.dart' show riverAddressInRange;
import 'core/commit_pipeline.dart';
import 'core/inorder/inorder_pipeline.dart';
import 'core/pipeline.dart';
import 'inferred_rom.dart';

import 'compat.dart' show kMicroOpTable;
import 'microcode_rom.dart';

class RiverCore extends BridgeModule {
  final RiverCoreConfig config;

  late final HarborRegisterFile regs;
  late final DataPortInterface regWritePort;
  late final RiverCommitPipeline pipeline;

  /// True when the data cache has a snoop port: the core was given the
  /// invalidate inputs and its caches are behind the MMU. The core then has
  /// the inputs `inval_valid`, `inval_addr` and `inval_hold` and the outputs
  /// `inval_busy` and `fill_line`. See [HarborDmaSnoop].
  late final bool hasDataSnoop;

  RiverCore(
    this.config, {
    Map<String, Logic> srcIrqs = const {},
    // Supervisor external interrupt-pending line from the interrupt controller,
    // the S-mode counterpart of [srcIrqs]. Drives mip.SEIP(9); null ties the bit
    // to 0. The SoC wires this from the PLIC context that belongs to this hart's
    // S-mode (see genip). Kept a separate port from [srcIrqs] because an S-mode
    // OS claims from its OWN context window, so the two lines are independent.
    Logic? supervisorExternalPending,
    // Machine timer / software interrupt-pending lines from the CLINT. Drive
    // mip.MTIP(7) and mip.MSIP(3) respectively; null ties the bit to 0. The SoC
    // wires these from the CLINT's timer_irq/sw_irq outputs (see genip).
    Logic? timerPending,
    Logic? swPending,
    Logic? timeIn,
    // The IMSIC CSR port, with Ssaia only. Null ties it off, so the *ireg and
    // *topei accesses trap. See [RiverImsicCsrInterface].
    RiverImsicCsrInterface? imsic,
    List<String> staticInstructions = const [],
    WishboneConfig? busConfig,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    // The fabric runs on its own clock. The memory port crosses to it.
    bool crossFabricClock = false,
    HarborDeviceTarget? target,
    bool withDebug = false,
    // Number of hardware execute-breakpoint triggers (RISC-V mcontrol, type 2)
    // exposed to the Debug Module. 0 = no triggers (byte-identical to before).
    // Each trigger is tselect/tdata1/tdata2 and fires a cause-2 debug entry when
    // an enabled execute trigger's tdata2 matches the instruction PC.
    int debugTriggers = 0,
    // Expose plain bustap_ack/bustap_datmiso outputs mirroring the Wishbone
    // master's incoming ACK/read data for a logic analyzer. ACK is an input
    // here, so it must be mirrored to a plain output to stay hierarchy-legal.
    // Off in production.
    bool busTap = false,
    // Sticky user-mode excursion probe. Off by default and BYTE IDENTICAL when
    // off: nothing below elaborates. When on, seven sticky bits appear in the
    // reserved field of the dcsr READ path (they are not stored in dcsr, so a
    // debugger write cannot clobber them) and answer, over JTAG, whether this
    // core ever entered user mode and what put it there. See the probe block
    // below for the bit map.
    bool userProbe = false,
    // A `debug_reset` input that resets the core with `reset`, for the
    // dmcontrol.ndmreset of the Debug Module. The `debug_in_reset` output is
    // high while the core is in that reset or in `reset`. Needs [withDebug].
    bool debugReset = false,
    // Test-only backdoor: when high, an architectural regWritePort write also
    // seeds the OoO physical regfile. Asserted only while frozen during seeding;
    // null leaves it tied off.
    Logic? prfSeedMode,
    // Test-only backdoor: the privilege the core holds coming out of reset.
    // Real RISC-V resets to machine; a unit test that exercises S/U behavior
    // (e.g. paged data translation) can pre-position the core in that mode
    // instead of running a boot-time mret. null keeps the machine-mode reset.
    int? resetPrivilege,
    // Line invalidates for the physical data cache from a DMA snoop. Null
    // builds no snoop port. See [hasDataSnoop].
    Logic? invalValid,
    Logic? invalAddr,
    Logic? invalHold,
    // Another hart shares memory with this core. On an AXI4 fabric LR and SC
    // are then exclusive accesses, and each AMO is an exclusive read and
    // write that runs again until the write gets EXOKAY. Else they are plain.
    bool sharedMemory = false,
    super.name = 'river_core',
  }) : // The cores of one SoC differ in the hart ID, so each needs its own
       // definition name.
       super('RiverCore', reserveDefinitionName: false) {
    // Lockstep scalar debug entry drains the current instruction rather than
    // cancelling externally visible memory operations. H/OoO and speculative
    // execution retain their existing debug path.
    final boundaryDebug =
        withDebug &&
        !config.speculativeFetch &&
        config.executionMode == ExecutionMode.inOrder &&
        !config.hasHypervisor;
    final wbConfig =
        busConfig ??
        WishboneConfig(
          addressWidth: config.mxlen.size,
          dataWidth: config.mxlen.size,
          selWidth: config.mxlen.size ~/ 8,
        );

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    final clk = input('clk');
    if (debugReset && !withDebug) {
      throw ArgumentError('debugReset needs withDebug');
    }
    // The debug reset starts only when the data bus is idle. While
    // debug_reset is high, and until the core flops take the reset, a bus
    // request that has not started waits.
    RiverDebugResetHold? debugResetHold;
    var reset = input('reset');
    if (debugReset) {
      createPort('debug_reset', PortDirection.input);
      final hold = RiverDebugResetHold(
        clk,
        input('reset'),
        input('debug_reset'),
        lateReset: target is HarborFpgaTarget,
      );
      reset = hold.hartReset;
      addOutput('debug_in_reset') <= hold.hartReset;
      debugResetHold = hold;
    }

    // Each block gets a local flop copy of reset, one cycle late on both
    // edges. The copy holds run, so a flop at power up holds the block in reset.
    var resetCopies = 0;
    Logic resetBranch() {
      if (target is! HarborFpgaTarget) return reset;
      final run = Logic(name: 'core_reset_run_${resetCopies++}');
      run <= flop(clk, ~reset);
      return ~run;
    }

    final microcode = MicrocodeRom(
      config.isa,
      encodings: kMicroOpTable,
      slotRows: config.microcodeSlotRows,
      endInRow: config.microcodeEndInRow,
      stepBits: config.microcodeStepBits,
      aluBits: config.microcodeAluBits,
    );

    final pipelineEnable = Logic(name: 'pipelineEnable');
    final pc = Logic(name: 'pc', width: config.mxlen.size);
    // The five stage pipeline. Its ID pc is the trigger compare pc, and a
    // trigger hit is a halt request. Driven after the pipeline exists.
    final five = config.pipelineStages != RiverPipelineStages.single;
    if (five && withDebug && !boundaryDebug) {
      throw UnsupportedError('the five stage pipeline needs boundary debug');
    }
    if (five && config.rvfi) {
      throw UnsupportedError('the five stage pipeline has no rvfi trace');
    }
    // The MMU checks the execute attribute of each fetch, so the reset fetch
    // must be in an executable region. mtvec resets to 0 with no config value.
    final regions = config.mmu.pma.regions;
    if (config.branchTargetBuffer &&
        regions.isNotEmpty &&
        !regions.any((r) => r.executable && r.contains(config.resetVector))) {
      throw ArgumentError(
        'the reset vector 0x${config.resetVector.toRadixString(16)} is in no '
        'executable PMA region, so the first fetch gives an access fault',
      );
    }
    final fiveIdPc = five
        ? Logic(name: 'fiveIdPc', width: config.mxlen.size)
        : null;
    final fiveTrigger = five && withDebug && debugTriggers > 0
        ? Logic(name: 'fiveTrigger')
        : null;
    final fiveEbreak = five && withDebug ? Logic(name: 'fiveEbreak') : null;
    final sp = Logic(name: 'sp', width: config.mxlen.size);
    final mode = Logic(name: 'mode', width: 3);
    // Virtualization (V) mode bit, only meaningful with H. Pushed to
    // {m,s}status.{MPV,SPV} and restored on MRET/SRET.
    final virt = config.hasHypervisor ? Logic(name: 'virt') : null;
    // Per-access "treat as guest" = virt | (HLV/HSV in flight). Drives the MMU's
    // VS/G-stage routing. Forward-declared; driven after the pipeline.
    final guestAccessWire = config.hasHypervisor
        ? Logic(name: 'guestAccess')
        : null;
    final interruptHold = Logic(name: 'interruptHold');
    final fence = Logic(name: 'fence');

    // Optional external debug (RISC-V Debug Module) halt/resume. Freezes the
    // core at an instruction boundary and latches its PC into dpc.
    Logic? debugHalted;
    Logic? debugDpc;
    // Debug control/status register (dcsr, CSR 0x7b0). Must be a real
    // readable/writable register (OpenOCD reads cause/priv and writes
    // ebreak/step bits during resume) or resume wedges.
    Logic? debugDcsr;
    // High when a committing ebreak should enter Debug Mode (dcsr.ebreak* set for
    // the current privilege) instead of taking a breakpoint trap.
    Logic? ebreakDebug;
    // Single-step in flight: set on resume when dcsr.step is high, cleared when
    // the one stepped instruction commits (which re-enters Debug Mode, cause 4).
    Logic? stepping;
    Logic? haltReqIn;
    Logic? boundaryHaltRequest;
    Logic? resumeReqIn;
    // Abstract-command register access (driven by the Debug Module while halted).
    Logic? dbgGprRead; // read a GPR onto the regfile read port
    Logic? dbgGprWrite; // write a GPR through the regfile write port
    Logic? dbgGprIdx; // 5-bit GPR index
    Logic? dbgIsDpc; // regno == dpc (0x7b1)
    Logic? dbgIsDcsr; // regno == dcsr (0x7b0)
    Logic? dbgIsMisa; // regno == misa (0x301)
    Logic? dbgRegWdata;
    Logic? dbgIsGpr; // regno is a GPR (bit 12 set)
    Logic? dbgRegAddr12; // low 12 bits of the regno = the CSR address
    Logic? dbgCsrSel; // halted && the regno is a CSR (borrow the CSR read port)
    Logic? dbgCsrData; // CSR file read result for a debug CSR access
    Logic? dbgCsrWrite; // halted && an abstract write names a CSR
    // halted && the regno is an AIA CSR that the IMSIC port serves
    Logic? dbgCsrPort;
    // Hardware execute triggers (mcontrol, type 2). Present only when
    // debugTriggers > 0. tdata1[i]/tdata2[i] are the per-trigger config/match;
    // triggerMatch fires when an enabled execute trigger matches the current PC.
    final hasTriggers = withDebug && debugTriggers > 0;
    final tselectW = hasTriggers
        ? (debugTriggers <= 1 ? 1 : (debugTriggers - 1).bitLength)
        : 1;
    Logic? tselect;
    final List<Logic> tdata1 = [];
    final List<Logic> tdata2 = [];
    Logic? triggerMatch; // execute trigger matched the committing PC this cycle
    Logic? dbgTselWrite; // debugger writing tselect
    Logic? dbgTdata1Write; // debugger writing tdata1 (selected trigger)
    Logic? dbgTdata2Write; // debugger writing tdata2 (selected trigger)
    Logic? dbgTrigRdata; // read value for tselect/tdata1/tdata2/tinfo
    Logic? dbgIsTrigCsr; // regno is one of the trigger CSRs (0x7a0..0x7a4)
    // Sticky user-mode entry witnesses (userProbe only). Declared here and
    // driven from their own sequential block at the end of the constructor, so
    // the dcsr read path below can fold them in.
    Logic? probeUserFromMret; // an MRET restored MPP = user
    Logic? probeUserFromSret; // an SRET restored SPP = user
    Logic? probeUserFromTrap; // a trap targeted user mode
    if (withDebug) {
      createPort('debug_halt_req', PortDirection.input);
      createPort('debug_resume_req', PortDirection.input);
      createPort('debug_reg_read', PortDirection.input);
      createPort('debug_reg_write', PortDirection.input);
      createPort('debug_reg_addr', PortDirection.input, width: 16);
      createPort(
        'debug_reg_wdata',
        PortDirection.input,
        width: config.mxlen.size,
      );
      addOutput('debug_halted');
      addOutput('debug_dpc', width: config.mxlen.size);
      addOutput('debug_reg_rdata', width: config.mxlen.size);
      addOutput('debug_reg_ready');
      if (config.hasSsaia) addOutput('debug_reg_error');
      haltReqIn = input('debug_halt_req');
      resumeReqIn = input('debug_resume_req');
      debugHalted = Logic(name: 'debugHalted');
      if (boundaryDebug) {
        final pending = Logic(name: 'boundaryHaltPending');
        // Keep accepting one-cycle halt pulses while the current instruction
        // drains. Clear on entry so an old request cannot halt a later resume.
        Sequential(clk, [
          If(
            reset | debugHalted,
            then: [pending < 0],
            orElse: [
              If(haltReqIn, then: [pending < 1]),
            ],
          ),
        ]);
        boundaryHaltRequest = haltReqIn | pending;
      }
      debugDpc = Logic(name: 'debugDpc', width: config.mxlen.size);
      debugDcsr = Logic(name: 'debugDcsr', width: 32);
      if (userProbe) {
        probeUserFromMret = Logic(name: 'probeUserFromMret');
        probeUserFromSret = Logic(name: 'probeUserFromSret');
        probeUserFromTrap = Logic(name: 'probeUserFromTrap');
      }
      ebreakDebug = Logic(name: 'ebreakDebug');
      stepping = Logic(name: 'stepping');
      output('debug_halted') <= debugHalted;
      output('debug_dpc') <= debugDpc;

      final regAddr = input('debug_reg_addr');
      // GPR regnos are 0x1000..0x101f (bit 12 set); CSRs are < 0x1000.
      final isGpr = regAddr[12];
      dbgGprIdx = regAddr.getRange(0, 5);
      dbgIsDpc = regAddr.eq(0x7b1);
      dbgIsDcsr = regAddr.eq(0x7b0);
      // misa is a read-only constant (the configured ISA). Serve it directly so
      // a debugger can probe extensions over JTAG; else the abstract CSR read
      // falls through to the GPR port and reads 0.
      dbgIsMisa = regAddr.eq(0x301);
      dbgRegWdata = input('debug_reg_wdata');
      dbgGprRead = input('debug_reg_read') & isGpr;
      dbgGprWrite = input('debug_reg_write') & isGpr & debugHalted;
      // CSR abstract reads: while halted the pipeline is frozen, so the Debug
      // Module borrows the CSR read port. The regno IS the CSR address (regnos
      // < 0x1000), so present regAddr[11:0] and route the result back. Only the
      // read port is borrowed here. A CSR write takes the write port below.
      dbgIsGpr = isGpr;
      dbgRegAddr12 = regAddr.getRange(0, 12);
      if (config.hasCsrs) {
        dbgCsrSel = ~isGpr & debugHalted;
        dbgCsrData = Logic(name: 'dbgCsrData', width: config.mxlen.size);
        dbgCsrWrite = input('debug_reg_write') & ~isGpr & debugHalted;
        if (config.hasSsaia) {
          final base = dbgRegAddr12 & Const(0xDFF, width: 12);
          dbgCsrPort =
              (dbgCsrSel &
                      (base.eq(Const(0x151, width: 12)) |
                          base.eq(Const(0x15C, width: 12))))
                  .named('dbgCsrPort');
        }
      }
      // debug_reg_ready is driven below, once `regs` exists: it must honor the
      // regfile read latency (a registered BRAM read is 1+ cycles behind the
      // address), otherwise the Debug Module latches stale read data.

      // Hardware execute triggers (RISC-V trigger module, mcontrol type 2).
      // OpenOCD programs tdata1/tdata2 over the abstract command while halted;
      // an enabled execute trigger whose tdata2 matches the committing PC fires
      // a cause-2 debug entry BEFORE the matched instruction runs (dpc = pc).
      if (hasTriggers) {
        tselect = Logic(name: 'tselect', width: tselectW);
        for (var i = 0; i < debugTriggers; i++) {
          tdata1.add(Logic(name: 'tdata1_$i', width: 32));
          tdata2.add(Logic(name: 'tdata2_$i', width: config.mxlen.size));
        }
        final isTsel = dbgRegAddr12.eq(0x7a0);
        final isTd1 = dbgRegAddr12.eq(0x7a1);
        final isTd2 = dbgRegAddr12.eq(0x7a2);
        final isTinfo = dbgRegAddr12.eq(0x7a4);
        dbgIsTrigCsr = isTsel | isTd1 | isTd2 | isTinfo;
        final wr = input('debug_reg_write') & debugHalted;
        dbgTselWrite = wr & isTsel;
        dbgTdata1Write = wr & isTd1;
        dbgTdata2Write = wr & isTd2;
        // Read multiplexers over the selected trigger. tselect out of range
        // reads 0 so a debugger can count triggers (0..debugTriggers-1). Widen
        // tselect before the compare: debugTriggers may not fit in tselectW bits
        // (e.g. 4 needs 3 bits but tselectW is 2), which would truncate the bound
        // and force the reads to 0 (breaks OpenOCD trigger discovery).
        final selInRange = tselect.zeroExtend(32).lt(debugTriggers);
        Logic selTdata1 = Const(0, width: 32);
        Logic selTdata2 = Const(0, width: config.mxlen.size);
        for (var i = 0; i < debugTriggers; i++) {
          selTdata1 = mux<Logic>(tselect.eq(i), tdata1[i], selTdata1);
          selTdata2 = mux<Logic>(tselect.eq(i), tdata2[i], selTdata2);
        }
        selTdata1 = mux<Logic>(selInRange, selTdata1, Const(0, width: 32));
        selTdata2 = mux<Logic>(
          selInRange,
          selTdata2,
          Const(0, width: config.mxlen.size),
        );
        // tinfo: bit N set for supported trigger type N. Only mcontrol (2).
        dbgTrigRdata = mux<Logic>(
          isTsel,
          tselect.zeroExtend(config.mxlen.size),
          mux<Logic>(
            isTd1,
            selTdata1.zeroExtend(config.mxlen.size),
            mux<Logic>(
              isTd2,
              selTdata2,
              Const(1 << 2, width: config.mxlen.size), // tinfo
            ),
          ),
        );
        // Combinational execute-match against the committing PC.
        Logic m = Const(0);
        for (var i = 0; i < debugTriggers; i++) {
          final t1 = tdata1[i];
          final typeOk = t1.getRange(28, 32).eq(2);
          final execute = t1[2];
          final actionDebug = t1.getRange(12, 16).eq(1);
          final modeEn =
              (t1[6] & mode.eq(PrivilegeMode.machine.id)) |
              (t1[4] & mode.eq(PrivilegeMode.supervisor.id)) |
              (t1[3] & mode.eq(PrivilegeMode.user.id));
          m =
              m |
              (typeOk &
                  execute &
                  actionDebug &
                  modeEn &
                  tdata2[i].eq(fiveIdPc ?? pc));
        }
        triggerMatch = m.named('triggerMatch');
      }
    }

    final pagingMode = Logic(
      name: 'pagingMode',
      width: config.mmu.pagingModes
          .map((m) => m.id)
          .fold(0, (a, b) => a > b ? a : b)
          .bitLength
          .clamp(1, 64),
    );

    final pageTableAddress = Logic(
      name: 'pageTableAddress',
      width: config.mxlen.size,
    );

    // satp.MODE (4 bits) and root PPN, forward-declared to feed the MMU (built
    // before the CSR file). Assigned from the CSR file's satp once it exists.
    final satpModeWire = Logic(name: 'satpModeWire', width: 4);
    final satpRootWire = Logic(name: 'satpRootWire', width: config.mxlen.size);

    // Hypervisor G-stage (hgatp) mode/root for two-stage translation, fed to the
    // MMU when the config has H. Driven from an hgatp shadow register below.
    final gModeWire = config.hasHypervisor
        ? Logic(name: 'gModeWire', width: 4)
        : null;
    final gRootWire = config.hasHypervisor
        ? Logic(name: 'gRootWire', width: config.mxlen.size)
        : null;

    final enableMxr = Logic(name: 'enableMxr');
    final enableSum = Logic(name: 'enableSum');
    final effectiveDataPriv = Logic(name: 'effectiveDataPriv', width: 3);
    // DTLBFC (rpipelinectl[3]): drives the MMU's flush-data-TLB-on-priv-change.
    // Forward-declared here, driven from the CSR file below (mirrors enableMxr).
    final dtlbFlushOnPriv = Logic(name: 'dtlbFlushOnPriv');

    // Pipeline uses DataPortInterfaces internally; bridge them to the MMU ports.

    final dualDispatch = config.issueWidth == IssueWidth.dual;

    // Fetch read: pipeline drives en/addr, MMU responds with data/done/valid
    final pipeFetchRead = DataPortInterface(
      config.mxlen.size,
      config.mxlen.size,
    );
    // Dual-dispatch: a second fetch port (lane 1). Both lanes arbitrate onto the
    // MMU's single ifetch port below (lane 0 priority), serialising on the shared
    // bus, but each lane keeps its own request/response interface so the
    // front-end can present a 2-instruction bundle to rename.
    final pipeFetchRead1 = dualDispatch
        ? DataPortInterface(config.mxlen.size, config.mxlen.size)
        : null;
    // Exec read: same pattern
    final pipeExecRead = DataPortInterface(
      config.mxlen.size,
      config.mxlen.size,
    );
    final l1 = config.l1cache;
    // Keep unsupported execution/translation profiles on the legacy path.
    // Scalar Sv39 checks translation and permission before physical cache hits.
    final physicalCaches =
        l1 != null &&
        !dualDispatch &&
        l1.d != null &&
        l1.d!.lineSize <= 4096 &&
        (l1.i == null || l1.i!.lineSize <= 4096) &&
        config.mmu.hasPaging &&
        !config.hasHypervisor &&
        !config.speculativeFetch &&
        config.executionMode == ExecutionMode.inOrder &&
        config.mmu.pmp.entries == 0 &&
        !config.mmu.hasPageBasedMemoryTypes &&
        config.mmu.pagingModes.every(
          (m) =>
              m == RiscVPagingMode.bare ||
              (config.mxlen == RiscVMxlen.rv64 && m == RiscVPagingMode.sv39),
        ) &&
        wbConfig.dataWidth == config.mxlen.size &&
        wbConfig.addressWidth <= config.mxlen.size &&
        wbConfig.effectiveSelWidth == config.mxlen.size ~/ 8;
    if (five && !physicalCaches) {
      throw UnsupportedError('the five stage pipeline needs physical caches');
    }
    // LR, SC and AMO go on the bus as exclusive accesses only when another
    // hart shares memory, and only behind the AXI4 waist, which gives EXOKAY.
    final exclusiveBus =
        sharedMemory && physicalCaches && fabricKind == HarborFabricKind.axi4;
    if (sharedMemory && !exclusiveBus) {
      throw ArgumentError(
        'sharedMemory needs exclusive bus accesses for atomics across harts: '
        'fabricKind must be axi4 (got ${fabricKind.name}) and the core must '
        'have physical caches (got $physicalCaches, executionMode '
        '${config.executionMode.name}). Else the atomics are not atomic.',
      );
    }
    // The tags need the 16 identifier bits of an RV64 satp. The caches in
    // front of the MMU have virtual tags and no identifier, so a satp write
    // must empty them.
    final asidTlb =
        config.tlbAsid && physicalCaches && config.mxlen == RiscVMxlen.rv64;
    final satpAsidWire = asidTlb
        ? Logic(name: 'satpAsidWire', width: 16)
        : null;

    // Cached misaligned loads remain disabled, including on the physical path.
    // Do not advertise this path with unimplemented PMP/PBMT or H/OoO contexts.
    // A platform opts in by describing safe, full-beat-readable RAM in its PMAs.
    final enableMisalignedLoads =
        config.l1cache == null &&
        !config.hasHypervisor &&
        config.executionMode != ExecutionMode.outOfOrder &&
        config.mmu.pmp.entries == 0 &&
        !config.mmu.hasPageBasedMemoryTypes &&
        config.mmu.pagingModes.every(
          (m) =>
              m == RiscVPagingMode.bare ||
              (config.mxlen == RiscVMxlen.rv64 && m == RiscVPagingMode.sv39),
        ) &&
        wbConfig.dataWidth == config.mxlen.size &&
        wbConfig.addressWidth <= config.mxlen.size &&
        wbConfig.effectiveSelWidth == config.mxlen.size ~/ 8 &&
        config.mmu.pma.regions.any(
          (r) =>
              r.memoryType == HarborPmaMemoryType.memory &&
              r.readable &&
              r.idempotent &&
              r.misalignedSupport &&
              r.accessWidths.contains(config.mxlen.size ~/ 8),
        );
    final loadMisaligned = Logic(name: 'loadMisaligned');
    final loadSize = Logic(name: 'loadSize', width: 3);
    final loadPageFault = Logic(name: 'loadPageFault');
    final mmuExecRead = enableMisalignedLoads
        ? DataPortInterface(config.mxlen.size, config.mxlen.size)
        : pipeExecRead;
    final loadUnit = enableMisalignedLoads
        ? MisalignedLoad(
            clk,
            resetBranch(),
            pipeExecRead.en,
            pipeExecRead.addr,
            loadSize,
            loadMisaligned,
            mmuExecRead.done,
            mmuExecRead.valid,
            mmuExecRead.data,
            loadPageFault,
          )
        : null;
    if (loadUnit != null) {
      mmuExecRead.en <= loadUnit.readEnable;
      mmuExecRead.addr <= loadUnit.readAddress;
      pipeExecRead.done <= loadUnit.done;
      pipeExecRead.valid <= loadUnit.valid;
      pipeExecRead.data <= loadUnit.data;
    }

    // Exec write: pipeline drives en/addr/data (with sized prefix), MMU responds done/valid
    final pipeExecWrite = DataPortInterface(
      config.mxlen.size + 7,
      config.mxlen.size,
    );

    // Bridge fetch → MMU ifetch
    // Bridge exec read/write → single dport
    final execWriteActive = pipeExecWrite.en;

    // swizzle layout: {size[6:0], value[xlen-1:0]} MSB-first
    // So value is bits [xlen-1:0] and size is bits [xlen+6:xlen]
    final writeValue = pipeExecWrite.data.getRange(0, config.mxlen.size);
    final writeSizePrefix = pipeExecWrite.data.getRange(
      config.mxlen.size,
      config.mxlen.size + 7,
    );
    final writeLog2Size = mux<Logic>(
      writeSizePrefix[0],
      Const(0, width: 3),
      mux<Logic>(
        writeSizePrefix[1],
        Const(1, width: 3),
        mux<Logic>(
          writeSizePrefix[2],
          Const(2, width: 3),
          mux<Logic>(
            writeSizePrefix[3],
            Const(3, width: 3),
            Const(2, width: 3),
          ),
        ),
      ),
    );

    final dportEn = mux<Logic>(execWriteActive, Const(1), mmuExecRead.en);
    final dportAddr = mux<Logic>(
      execWriteActive,
      pipeExecWrite.addr,
      mmuExecRead.addr,
    );
    // A store probe of the five stage pipeline checks like a write.
    final memProbe = five ? Logic(name: 'memProbe') : null;
    final dportWe = memProbe == null
        ? execWriteActive
        : (execWriteActive | memProbe);
    final dportWdata = mux<Logic>(
      execWriteActive,
      writeValue.zeroExtend(config.mxlen.size),
      Const(0, width: config.mxlen.size),
    );
    final dportSize = mux<Logic>(
      execWriteActive,
      writeLog2Size,
      loadUnit == null
          ? (physicalCaches ? loadSize : Const(2, width: 3))
          : mux<Logic>(
              loadUnit.restricted,
              Const((config.mxlen.size ~/ 8).bitLength - 1, width: 3),
              Const(2, width: 3),
            ),
    );

    // Wishbone responses from the external bus
    final wbAckExt = Logic(name: 'wbAckExt');
    final wbErrExt = Logic(name: 'wbErrExt');
    // OoO still needs fault addresses carried through the ROB and precise
    // store-queue retirement. Preserve its existing ERR behavior for now.
    final handleAccessFaults = config.executionMode == ExecutionMode.inOrder;
    if (five && !handleAccessFaults) {
      throw UnsupportedError('the five stage pipeline needs access faults');
    }
    final wbDatMisoExt = Logic(name: 'wbDatMisoExt', width: wbConfig.dataWidth);

    // Fetch arbiter (dual-dispatch): multiplex the two fetch lanes onto the
    // MMU's single ifetch port. Round-robin so both lanes make progress (a
    // FetchUnit keeps its request asserted while holding a delivered instruction,
    // so fixed priority would starve the other lane). A grant is held until the
    // in-flight fetch completes; the next grant prefers the lane not served last.
    final fetchActive = Logic(name: 'fetchActive');
    final fetchGrantP1 = Logic(name: 'fetchGrantP1');
    final lastGrantP1 = Logic(name: 'lastGrantP1');
    final bothReq = dualDispatch
        ? (pipeFetchRead.en & pipeFetchRead1!.en)
        : Const(0);
    final onlyP1 = dualDispatch
        ? (~pipeFetchRead.en & pipeFetchRead1!.en)
        : Const(0);
    final newGrantP1 = mux<Logic>(bothReq, ~lastGrantP1, onlyP1);
    final grantP1Now = dualDispatch
        ? mux<Logic>(fetchActive, fetchGrantP1, newGrantP1)
        : Const(0);
    final ifetchEnArb = dualDispatch
        ? mux<Logic>(grantP1Now, pipeFetchRead1!.en, pipeFetchRead.en)
        : pipeFetchRead.en;
    final ifetchAddrArb = dualDispatch
        ? mux<Logic>(grantP1Now, pipeFetchRead1!.addr, pipeFetchRead.addr)
        : pipeFetchRead.addr;

    // Legacy L1 wiring (for profiles not using physical caches below).
    // Optional L1 instruction cache between the fetch unit(s) and the MMU ifetch
    // port. Hits in one cycle; misses fill a line from the MMU (its miss port
    // drives the MMU ifetch instead of the arbiter). Dual-dispatch serves both
    // lanes the same cycle on a shared-line hit.
    // On creek (DDR behind the FPGA PHY) the L1 is a correctness lever: each miss
    // fills one paced word at a time, so the PHY only sees single reads it
    // captures correctly, never a back-to-back burst. The D-cache extends the
    // same pacing to data loads.
    final useICache = l1?.i != null && !physicalCaches;
    final useDCache = l1?.d != null && !physicalCaches;

    // Permission context for legacy L1 tags. Those caches are in FRONT of the MMU,
    // so a HIT never reaches the MMU and no permission check runs on it. Without
    // this tag a line filled by one privilege mode stayed usable by a mode the
    // page table forbids: user code read a supervisor-only page out of the
    // D-cache and executed a supervisor-only page out of the I-cache, and a
    // supervisor load with sstatus.SUM clear read a user page. The privilege
    // change itself flushes nothing here (the MMU DTLBFC does not reach the L1).
    //
    // Tagging each line with its context makes the offending access MISS, so it
    // goes to the MMU and faults. It costs one flop per line per context bit and
    // does not flush the cache on every trap, which whole-cache invalidation on
    // a privilege change would.
    //
    // Fetch uses actual privilege; data uses effective privilege and, for
    // non-H cores, SUM/MXR. Two privilege bits separate U (0), S (1) and M (3),
    // including translated S/U addresses from physical M addresses. Without
    // CSRs the permission controls are tied low.
    final privContext =
        (useICache || useDCache) && (config.hasSupervisor || config.hasUser);
    Logic? iCtx;
    Logic? dCtx;
    if (privContext) {
      final privTag = mode.slice(1, 0);
      iCtx = virt == null ? privTag : [virt, privTag].swizzle();
      // A data hit bypasses the MMU. A change to MPRV/MPP, SUM or MXR must
      // therefore miss under the old authorization, without a software fence.
      // H keeps its existing context until guest permission selection is wired.
      dCtx = [
        if (guestAccessWire != null) guestAccessWire,
        if (!config.hasHypervisor) ...[enableSum, enableMxr],
        effectiveDataPriv.slice(1, 0),
      ].swizzle();
    }

    // Significant low address bits BOTH L1 caches must tag on.
    //
    // The caches sit in FRONT of the MMU, so they are virtually indexed and
    // virtually tagged: with paging on they are shown a VIRTUAL address and only
    // a miss is translated. The tag must span the widest VIRTUAL address the
    // core can present, not the physical map. This used to be a flat 32, which
    // is the physical map width, so VA[63:32] was never compared and under Sv39
    // the linear map, vmalloc and kernel text aliased onto each other.
    //
    // 39 for Sv39 (VA[63:39] is a sign extension of VA[38], so VA[38:0] carries
    // every bit that distinguishes one canonical address from another). The
    // floor of 32 covers M-mode and satp=Bare, where the request is a physical
    // address on a <=4 GB map.
    final l1AddrBits = config.mmu.pagingModes
        .map((m) => m.virtualBits)
        .fold<int>(32, (a, b) => b > a ? b : a);

    final icMemDone = Logic(name: 'icMemDone');
    final icMemValid = Logic(name: 'icMemValid');
    final icMemFault = Logic(name: 'icMemFault');
    final icMemRdata = Logic(name: 'icMemRdata', width: config.mxlen.size);
    final icFlush = Logic(name: 'icFlush');
    // The physical caches are tagged by physical address, so a change of
    // translation does not make a line wrong. Only fence.i empties them, and
    // it must empty the data cache too: firmware uses it to read new flash
    // contents through the XIP window.
    final physFlush = Logic(name: 'physFlush');
    // A fence sends the store slot to the bus, so that it does not wait for
    // the slot to get old.
    final storeDrain = physicalCaches ? Logic(name: 'storeDrain') : null;
    // High while the data access of the pipeline is exclusive (LR, SC or AMO).
    final memExclusive = exclusiveBus ? Logic(name: 'memExclusive') : null;
    // Driven from pipeline.fence below (forward ref); flushes the MMU fetch TLB.
    final mmuTlbFlush = Logic(name: 'mmuTlbFlush');

    hasDataSnoop = physicalCaches && invalValid != null;
    HarborL1ICache? icache;
    _CacheBeats? icBeats;
    if (useICache) {
      icache = HarborL1ICache(
        config: _pageWayI(l1!.i!),
        xlen: config.mxlen.size,
        dualPort: dualDispatch,
        ctxBits: iCtx?.width ?? 0,
        reqAddrBits: l1AddrBits,
        // Maps the per-line data to a block RAM (DP16KD / RAMB36E1).
        target: target,
      );
      addSubModule(icache);
      icBeats = _CacheBeats(
        'ic',
        clk,
        resetBranch(),
        icache.memEn,
        icache.memAddr,
        icache.memLen,
        icMemDone,
        wordBytes: config.mxlen.size ~/ 8,
      );
      icache.input('clk').srcConnection! <= clk;
      icache.input('reset').srcConnection! <= resetBranch();
      icache.input('req_addr').srcConnection! <= pipeFetchRead.addr;
      icache.input('req_valid').srcConnection! <= pipeFetchRead.en;
      if (iCtx != null) icache.input('req_ctx').srcConnection! <= iCtx;
      icache.input('flush').srcConnection! <= icFlush;
      icache.input('mem_done').srcConnection! <= icMemDone;
      icache.input('mem_valid').srcConnection! <= icMemValid;
      icache.input('mem_fault').srcConnection! <= icMemFault;
      icache.input('mem_rdata').srcConnection! <= icMemRdata;
      icache.input('mem_last').srcConnection! <= icBeats.last;
      if (dualDispatch) {
        icache.input('req_addr1').srcConnection! <= pipeFetchRead1!.addr;
        icache.input('req_valid1').srcConnection! <= pipeFetchRead1.en;
      }
    }
    final ifetchEnFinal = useICache ? icBeats!.en : ifetchEnArb;
    final ifetchAddrFinal = useICache ? icBeats!.addr : ifetchAddrArb;

    // L1 data cache. Instantiated before the MMU because it drives the MMU dport
    // (load fills and write-through stores); the response feeds back through the
    // dc* wires. Write-through, no-write-allocate: stores go straight to DRAM
    // and invalidate any resident line, so no dirty-eviction burst is launched
    // into the marginal PHY.
    final dcMemDone = Logic(name: 'dcMemDone');
    final dcMemValid = Logic(name: 'dcMemValid');
    final dcMemFault = Logic(name: 'dcMemFault');
    final dcMemRdata = Logic(name: 'dcMemRdata', width: config.mxlen.size);
    final dFlush = Logic(name: 'dFlush');
    HarborL1DCache? dcache;
    _CacheBeats? dcBeats;
    if (useDCache) {
      dcache = HarborL1DCache(
        config: _pageWayD(l1!.d!),
        xlen: config.mxlen.size,
        ctxBits: dCtx?.width ?? 0,
        reqAddrBits: l1AddrBits,
        memFaultIn: dcMemFault,
        target: target,
      );
      addSubModule(dcache);
      dcBeats = _CacheBeats(
        'dc',
        clk,
        resetBranch(),
        dcache.memEn,
        dcache.memAddr,
        dcache.memLen,
        dcMemDone,
        wordBytes: config.mxlen.size ~/ 8,
      );
      dcache.input('clk').srcConnection! <= clk;
      dcache.input('reset').srcConnection! <= resetBranch();

      dcache.input('req_addr').srcConnection! <= dportAddr;
      dcache.input('req_valid').srcConnection! <= dportEn;
      if (dCtx != null) dcache.input('req_ctx').srcConnection! <= dCtx;
      dcache.input('req_write').srcConnection! <= dportWe;
      dcache.input('req_data').srcConnection! <= writeValue;
      dcache.input('req_size').srcConnection! <= dportSize;
      dcache.input('flush').srcConnection! <= dFlush;
      dcache.input('mem_done').srcConnection! <= dcMemDone;
      dcache.input('mem_valid').srcConnection! <= dcMemValid;
      dcache.input('mem_rdata').srcConnection! <= dcMemRdata;
      dcache.input('mem_last').srcConnection! <= dcBeats.last;
    }
    // Data-port request to the MMU: from the D-cache when present, else direct.
    final dportEnFinal = useDCache ? dcBeats!.en : dportEn;
    final dportAddrFinal = useDCache ? dcBeats!.addr : dportAddr;
    final dportWeFinal = useDCache ? dcache!.memWe : dportWe;
    final dportWdataFinal = useDCache ? dcache!.memWdata : dportWdata;
    final dportSizeFinal = useDCache ? dcache!.memSize : dportSize;

    final fiveEarlyLoadValid = five ? Logic(name: 'fiveEarlyLoadValid') : null;
    final fiveMemLoad = five ? Logic(name: 'fiveMemLoad') : null;
    final fiveEarlyLoadAddr = five
        ? Logic(name: 'fiveEarlyLoadAddr', width: config.mxlen.size)
        : null;
    // MMU.
    final mmu = RiverMmu(
      clk,
      resetBranch(),
      ifetchEnFinal,
      ifetchAddrFinal,
      dportEnFinal,
      dportAddrFinal,
      dportWeFinal,
      dportWdataFinal,
      dportSizeFinal,
      wbAckExt,
      wbDatMisoExt,
      mmuConfig: config.mmu,
      busConfig: wbConfig,
      fetchTlbEntries: config.fetchTlbEntries,
      dataTlbEntries: config.dataTlbEntries,
      restrictedRead: loadUnit?.restricted,
      wbErr: wbErrExt,
      satpMode: config.mmu.hasPaging ? satpModeWire : null,
      satpRoot: config.mmu.hasPaging ? satpRootWire : null,
      satpAsid: satpAsidWire,
      virtIn: config.hasHypervisor ? guestAccessWire : null,
      gMode: config.hasHypervisor ? gModeWire : null,
      gRoot: config.hasHypervisor ? gRootWire : null,
      privMode: config.mmu.hasPaging ? mode : null,
      dataPrivMode: config.mmu.hasPaging ? effectiveDataPriv : null,
      sum: config.mmu.hasPaging ? enableSum : null,
      mxr: config.mmu.hasPaging ? enableMxr : null,
      // Translate instruction fetches (below M-mode). The icache is VIRTUALLY
      // addressed, so its refill request carries a virtual address that the MMU
      // MUST translate; gating this off left the refill reading the untranslated
      // virtual address, which fetches garbage under any non-identity map (e.g.
      // Linux's swapper mapping virtual 0xffffffff8000xxxx -> physical
      // 0x8aaxxxxx). Fetch page-fault (ifetch_fault) reporting through the icache
      // is still a gap, but a valid mapping (the common case) now translates.
      translateFetch: config.mmu.hasPaging,
      // A predicted target can be any address, so the MMU stops a fetch
      // from memory that is not executable.
      checkFetchExecute: config.branchTargetBuffer,
      tlbFlush: config.mmu.hasPaging ? mmuTlbFlush : null,
      dtlbFlushOnPrivChange: config.mmu.hasPaging ? dtlbFlushOnPriv : null,
      physicalL1: physicalCaches ? l1 : null,
      walkDataCache: physicalCaches && config.walkDataCache,
      postStores: physicalCaches && config.postedStores,
      earlyDataDone: physicalCaches && config.postedStores,
      cacheTarget: target,
      cacheFlush: physicalCaches ? physFlush : null,
      storeDrain: storeDrain,
      exclusive: memExclusive,
      invalValid: hasDataSnoop ? addInput('inval_valid', invalValid!) : null,
      invalAddr: hasDataSnoop
          ? addInput('inval_addr', invalAddr!, width: wbConfig.addressWidth)
          : null,
      invalHold: hasDataSnoop ? addInput('inval_hold', invalHold!) : null,
      userProbe: userProbe,
      dportProbe: memProbe,
      earlyLoadValid: fiveEarlyLoadValid,
      earlyLoadAddr: fiveEarlyLoadAddr,
      memLoad: fiveMemLoad,
    );
    if (hasDataSnoop) {
      addOutput('inval_busy') <= mmu.output('inval_busy');
      addOutput('fill_line', width: wbConfig.addressWidth) <=
          mmu.output('fill_line');
    }

    if (useICache) {
      // The icache owns the MMU ifetch port (its miss fills); fetch responses
      // come from the cache. flush on fence.i (driven from the pipeline below).
      icMemDone <= mmu.ifetchDone;
      icMemValid <= mmu.ifetchValid;
      icMemFault <= mmu.ifetchFault;
      icMemRdata <= mmu.ifetchRdata;
      // A faulting fetch is delivered as done AND not valid with respFault set, so
      // the FetchUnit raises an instruction page fault (see ifetchFault below).
      pipeFetchRead.done <= icache!.respValid | icache.respFault;
      pipeFetchRead.valid <= icache.respValid;
      pipeFetchRead.data <= icache.respData;
      if (dualDispatch) {
        pipeFetchRead1!.done <= icache.respValid1;
        pipeFetchRead1.valid <= icache.respValid1;
        pipeFetchRead1.data <= icache.respData1;
      }
    } else if (dualDispatch) {
      // Route the ifetch response to whichever lane currently holds the grant.
      pipeFetchRead.done <= mmu.ifetchDone & ~grantP1Now;
      pipeFetchRead.valid <= mmu.ifetchValid & ~grantP1Now;
      pipeFetchRead.data <= mmu.ifetchRdata;
      pipeFetchRead1!.done <= mmu.ifetchDone & grantP1Now;
      pipeFetchRead1.valid <= mmu.ifetchValid & grantP1Now;
      pipeFetchRead1.data <= mmu.ifetchRdata;
      Sequential(clk, [
        If(
          resetBranch(),
          then: [fetchActive < 0, fetchGrantP1 < 0, lastGrantP1 < 0],
          orElse: [
            If(
              ~fetchActive,
              then: [
                If(
                  pipeFetchRead.en | pipeFetchRead1.en,
                  then: [
                    fetchActive < 1,
                    fetchGrantP1 < newGrantP1,
                    lastGrantP1 < newGrantP1,
                  ],
                ),
              ],
              orElse: [
                If(mmu.ifetchDone, then: [fetchActive < 0]),
              ],
            ),
          ],
        ),
      ]);
    } else {
      pipeFetchRead.done <= mmu.ifetchDone;
      pipeFetchRead.valid <= mmu.ifetchValid;
      pipeFetchRead.data <= mmu.ifetchRdata;
    }

    if (useDCache) {
      // MMU dport response feeds the D-cache; the D-cache serves the pipeline
      // (a hit in one cycle, a miss after its paced fill, a store once memory
      // acknowledges the write-through).
      dcMemDone <= mmu.dportDone;
      dcMemValid <= mmu.dportValid;
      dcMemFault <= mmu.dportFault;
      dcMemRdata <= mmu.dportRdata;
      // A faulting access is delivered as done AND NOT valid, the same contract
      // the no-D-cache path below uses. Response metadata selects a page or
      // access fault. Previously, done and valid were BOTH driven from respValid,
      // making `done & ~valid` structurally impossible: the core could not report
      // a data page fault at all while the D-cache was in the path, and the
      // cache's fill/bypass FSM hung on the faulting access anyway. A NULL
      // pointer dereference froze the machine instead of trapping.
      pipeExecRead.done <=
          (dcache!.respValid | dcache.respFault) & ~execWriteActive;
      pipeExecRead.valid <= dcache.respValid & ~execWriteActive;
      pipeExecRead.data <= dcache.respData;
      pipeExecWrite.done <=
          (dcache.respValid | dcache.respFault) & execWriteActive;
      pipeExecWrite.valid <= dcache.respValid & execWriteActive;
    } else {
      mmuExecRead.done <= mmu.dportDone & ~execWriteActive;
      mmuExecRead.valid <= mmu.dportValid & ~execWriteActive;
      mmuExecRead.data <= mmu.dportRdata;

      pipeExecWrite.done <= mmu.dportDone & execWriteActive;
      pipeExecWrite.valid <= mmu.dportValid & execWriteActive;
    }

    // A core with physical caches sends a line refill as one burst, so it
    // needs a memory port. The other cores keep the register port.
    // An AXI4 read has no strobes, and a device with more than one register
    // in a bus word finds the register from the address. So an access to a
    // device keeps its byte address on AXI4, with the full bus size. The
    // other kinds keep the word address: Wishbone and TileLink give the
    // lanes of a read in SEL and in the mask.
    final busAddress = fabricKind == HarborFabricKind.axi4
        ? (mmu.wbAdr | mmu.wbLane.zeroExtend(wbConfig.addressWidth)).named(
            'busAddress',
          )
        : mmu.wbAdr;
    final Logic busAck;

    final Logic busErr;
    final Logic busDataIn;
    // High when no posted write waits for its response.
    Logic busDrained = Const(1);
    // The MMU request as the bus sees it.
    var busStb = mmu.wbStb;
    Logic gateStb(Logic started) => debugResetHold!.gate(mmu.wbStb, started);
    // The last exclusive access on the bus had EXOKAY.
    Logic busExOkay = Const(0);
    // The line of the last exclusive read had a snoop invalidate after it.
    Logic reservationLost = Const(0);
    if (!physicalCaches) {
      final port = BusMasterPort.create(
        module: this,
        name: 'dataBus',
        kind: fabricKind,
        addressWidth: wbConfig.addressWidth,
        dataWidth: wbConfig.dataWidth,
        clk: clk,
        reset: resetBranch(),
        useErr: wbConfig.useErr,
      );
      if (debugReset) {
        final started = Logic(name: 'busStarted');
        busStb = gateStb(started);
        Sequential(clk, reset: resetBranch(), [started < busStb & ~port.ack]);
      }
      port.stb <= busStb;
      port.we <= mmu.wbWe;
      port.addr <= busAddress;
      port.dataOut <= mmu.wbDatMosi;
      port.sel <= mmu.wbSel;
      busAck = port.ack;
      busErr = port.err;
      busDataIn = port.dataIn;
    } else if (fabricKind == HarborFabricKind.wishbone) {
      // The MMU bus is a registered feedback burst already: CYC stays high,
      // the address moves one word for each ACK, and ERR ends the cycle.
      final wb = addInterface(
        WishboneInterface(
          WishboneConfig(
            addressWidth: wbConfig.addressWidth,
            dataWidth: wbConfig.dataWidth,
            useErr: wbConfig.useErr,
            useCti: true,
            useBte: true,
          ),
        ),
        name: 'dataBus',
        role: PairRole.provider,
      ).internalInterface!;
      final wbError = wb.err ?? Const(0);
      if (debugReset) {
        // A burst has started until its last ACK or an ERR.
        final started = Logic(name: 'busStarted');
        busStb = gateStb(started);
        final last = mmu.wbLen.eq(0) | mmu.wbLast;
        Sequential(clk, reset: resetBranch(), [
          started < busStb & ~((wb.ack & last) | wbError),
        ]);
      }
      wb.cyc <= busStb;
      wb.stb <= busStb;
      wb.we <= mmu.wbWe;
      wb.adr <= mmu.wbAdr;
      wb.datMosi <= mmu.wbDatMosi;
      wb.sel <= mmu.wbSel;
      wb.cti! <=
          mux(
            mmu.wbLen.eq(0),
            Const(0, width: 3),
            mux(mmu.wbLast, Const(7, width: 3), Const(2, width: 3)),
          );
      wb.bte! <= Const(0, width: 2);
      busAck = busStb & (wb.ack | wbError);
      busErr = busStb & wbError;
      busDataIn = wb.datMiso;
    } else {
      // A write to idempotent memory ends when the bus takes it, and up to
      // [postDepth] of them wait for their responses. A bus error of such a
      // write is lost. A read or another write waits until they all answer.
      const postDepth = 4;
      final waist = HarborMemoryMasterPort.create(
        module: this,
        name: 'dataBus',
        kind: fabricKind,
        config: HarborMemoryWaistConfig(
          addressWidth: wbConfig.addressWidth,
          dataWidth: wbConfig.dataWidth,
          outstanding: postDepth,
        ),
        clk: clk,
        reset: resetBranch(),
        fabricClock: crossFabricClock
            ? BusSlavePort.fabricClockInputs(this, cross: true)
            : null,
      ).waist;
      // One waist request for each MMU bus request. A burst holds its
      // request up while the address moves, so [sent] hides the later beats.
      final sent = Logic(name: 'busReqSent');
      final dataSent = Logic(name: 'busDataSent');
      // Read beats still to come. They also come after an error, when the
      // MMU side has ended the request, and the port then drops them.
      final reading = Logic(name: 'busReading');
      // A request has started when its address or its data went out.
      if (debugReset) busStb = gateStb(sent | dataSent);
      final stb = busStb;
      final write = stb & mmu.wbWe;
      Logic inMemory = Const(0);
      for (final region in config.mmu.pma.regions) {
        if (region.memoryType == HarborPmaMemoryType.memory &&
            region.idempotent &&
            region.size > 0) {
          inMemory |= riverAddressInRange(mmu.wbAdr, region.start, region.size);
        }
      }
      final posted = Logic(name: 'busPosted', width: postDepth.bitLength);
      final drained = posted.eq(0).named('busDrained');
      busDrained = drained;
      final lock = mmu.wbLock;
      final postable = (write & inMemory & ~lock).named('busPostable');
      final wait = (~postable & ~drained).named('busPostWait');
      waist.reqValid <= stb & ~sent & ~reading & ~wait;
      waist.reqId <= Const(0, width: waist.config.idWidth);
      waist.reqWrite <= mmu.wbWe;
      waist.reqAddr <= busAddress;
      waist.reqLen <= mmu.wbLen;
      waist.reqSize <=
          Const(
            (wbConfig.dataWidth ~/ 8).bitLength - 1,
            width: HarborMemoryWaistConfig.sizeWidth,
          );
      waist.reqBurst <=
          Const(
            HarborMemoryBurst.incr.value,
            width: HarborMemoryWaistConfig.burstWidth,
          );
      waist.reqExclusive <= lock;
      waist.wdataValid <= write & ~dataSent & ~reading & ~wait;
      waist.wdataData <= mmu.wbDatMosi;
      waist.wdataStrb <= mmu.wbSel;
      waist.wdataLast <= Const(1);
      waist.wrespReady <= ~drained | (write & sent & ~postable);
      waist.rdataReady <= reading;
      final reqFire = waist.reqValid & waist.reqReady;
      final dataFire = waist.wdataValid & waist.wdataReady;
      final respFire = waist.wrespValid & waist.wrespReady;
      // With writes posted, the response is theirs. An exact write goes out
      // only when none is posted.
      final writeEnd = respFire & drained;
      final postEnd = (postable & (sent | reqFire) & (dataSent | dataFire))
          .named('busPostEnd');
      final readBeat = waist.rdataValid & reading;
      final liveBeat = readBeat & stb & ~mmu.wbWe & sent;
      busAck = postEnd | writeEnd | liveBeat;
      busErr = (writeEnd & waist.wrespErr) | (liveBeat & waist.rdataErr);
      busDataIn = waist.rdataData;
      Sequential(clk, [
        If(
          resetBranch(),
          then: [sent < 0, dataSent < 0, reading < 0, posted < 0],
          orElse: [
            If(reqFire, then: [sent < 1, reading < ~mmu.wbWe]),
            If(dataFire, then: [dataSent < 1]),
            If(readBeat & waist.rdataLast, then: [reading < 0]),
            If(
              ~stb | postEnd | writeEnd | (readBeat & waist.rdataLast),
              then: [sent < 0, dataSent < 0],
            ),
            If(
              postEnd & ~(respFire & ~drained),
              then: [posted < posted + 1],
              orElse: [
                If(~postEnd & respFire & ~drained, then: [posted < posted - 1]),
              ],
            ),
          ],
        ),
      ]);
      final exOkay = Logic(name: 'busExOkay');
      Sequential(clk, [
        If(
          resetBranch(),
          then: [exOkay < 0],
          orElse: [
            If(
              lock & (writeEnd | liveBeat),
              then: [
                exOkay <
                    mux(mmu.wbWe, waist.wrespExOkay, waist.rdataExOkay) &
                        ~busErr,
              ],
            ),
          ],
        ),
      ]);
      busExOkay = exOkay;
      if (hasDataSnoop && exclusiveBus) {
        // A snoop invalidate is a write of another master to the line.
        final lineBits = (config.l1cache!.d!.lineSize - 1).bitLength;
        Logic lineOf(Logic a) => a.getRange(lineBits);
        final reservedLine = Logic(
          name: 'reservedLine',
          width: wbConfig.addressWidth - lineBits,
        );
        final lost = Logic(name: 'reservationLost');
        Sequential(clk, [
          If(
            resetBranch(),
            then: [lost < 0, reservedLine < 0],
            orElse: [
              If(
                reqFire & lock & ~mmu.wbWe,
                then: [lost < 0, reservedLine < lineOf(mmu.wbAdr)],
                orElse: [
                  If(
                    input('inval_valid') &
                        lineOf(input('inval_addr')).eq(reservedLine),
                    then: [lost < 1],
                  ),
                ],
              ),
            ],
          ),
        ]);
        reservationLost = lost;
      }
    }
    wbAckExt <= busAck;
    wbErrExt <= (handleAccessFaults ? busErr : Const(0));
    wbDatMisoExt <= busDataIn;

    // Logic-analyzer bus taps: mirror the consumer-direction signals (ACK, read
    // data) to plain outputs for GPIO routing. These inputs cannot be read in
    // the parent without violating module hierarchy, so the core exposes them.
    if (busTap) {
      addOutput('bustap_ack') <= busAck;
      addOutput('bustap_datmiso', width: wbConfig.dataWidth) <= busDataIn;

      // Master-side control so a stuck transaction is visible: a hung load shows
      // cyc=stb=1, we=0, ack=0 held forever, with adr at the wedged address.
      addOutput('bustap_cyc') <= mmu.wbCyc;
      addOutput('bustap_stb') <= mmu.wbStb;
      addOutput('bustap_we') <= mmu.wbWe;
      addOutput('bustap_adr', width: wbConfig.addressWidth) <= mmu.wbAdr;
    }

    // Register file. Dual-commit (config.commitLanes > 1) adds a second write
    // port. Single-write-port storage can't take two writes/cycle, so the file
    // is split into one bank per write port; same-bank collisions are arbitrated
    // and back-pressured via the wr*_ready outputs.
    final numWritePorts = config.commitLanes;
    final dualCommit = numWritePorts > 1;
    String wrPort(int w, String s) =>
        numWritePorts == 1 ? 'wr_$s' : 'wr${w}_$s';

    final rs1Read = DataPortInterface(config.mxlen.size, 5);
    final rs2Read = DataPortInterface(config.mxlen.size, 5);
    final rdWrite = DataPortInterface(config.mxlen.size, 5);
    regWritePort = rdWrite;
    final rdWrite1 = dualCommit
        ? DataPortInterface(config.mxlen.size, 5)
        : null;

    regs = HarborRegisterFile(
      numEntries: 32,
      dataWidth: config.mxlen.size,
      // Dual-dispatch (4 read ports) is a follow-on; commit drives writes.
      numReadPorts: 2,
      numWritePorts: numWritePorts,
      numBanks: numWritePorts,
      writeBufferDepth: config.writeBufferDepth,
      target: target,
      forceReadLatency: config.regfileReadLatency,
      name: 'riscv_regfile',
    );
    addSubModule(regs);
    regs.input('clk').srcConnection! <= clk;
    regs.input('reset').srcConnection! <= resetBranch();
    // While halted, the Debug Module borrows read/write port 0 to service
    // abstract register-access commands (the pipeline is frozen).
    regs.input('rd0_addr').srcConnection! <=
        (withDebug
            ? mux<Logic>(dbgGprRead!, dbgGprIdx!, rs1Read.addr)
            : rs1Read.addr);
    regs.input('rd1_addr').srcConnection! <= rs2Read.addr;
    regs.input(wrPort(0, 'en')).srcConnection! <=
        (withDebug
            ? mux<Logic>(dbgGprWrite!, Const(1), rdWrite.en)
            : rdWrite.en);
    regs.input(wrPort(0, 'addr')).srcConnection! <=
        (withDebug
            ? mux<Logic>(dbgGprWrite!, dbgGprIdx!, rdWrite.addr)
            : rdWrite.addr);
    regs.input(wrPort(0, 'data')).srcConnection! <=
        (withDebug
            ? mux<Logic>(dbgGprWrite!, dbgRegWdata!, rdWrite.data)
            : rdWrite.data);
    Logic? wr0Ready;
    Logic? wr1Ready;
    if (dualCommit) {
      regs.input(wrPort(1, 'en')).srcConnection! <= rdWrite1!.en;
      regs.input(wrPort(1, 'addr')).srcConnection! <= rdWrite1.addr;
      regs.input(wrPort(1, 'data')).srcConnection! <= rdWrite1.data;
      wr0Ready = regs.writeReady(0);
      wr1Ready = regs.writeReady(1);
      rdWrite1.done <= rdWrite1.en;
      rdWrite1.valid <= rdWrite1.en;
    }
    // Preserve the rohd_hcl semantics: read data is zero when the port is
    // disabled (and x0 reads zero, handled inside HarborRegisterFile).
    rs1Read.data <=
        mux<Logic>(
          rs1Read.en,
          regs.rd0Data,
          Const(0, width: config.mxlen.size),
        );
    // Abstract-command read result: dcsr, dpc, misa, a general CSR (borrowed
    // read port), or the GPR on read port 0. dcsr/dpc/misa are special-cased so
    // they serve even when the CSR file does not implement them as readable CSRs.
    if (withDebug) {
      // For a GPR access read port 0; for a non-special CSR read the borrowed
      // CSR port (dbgCsrData, null when the core has no CSR file).
      final gprOrCsr = dbgCsrData == null
          ? regs.rd0Data
          : mux<Logic>(dbgIsGpr!, regs.rd0Data, dbgCsrData);
      // User-mode excursion probe, reported in dcsr's reserved field [26:20].
      // It is folded into the READ path only, never stored in debugDcsr, so a
      // debugger write to dcsr cannot clobber it and the existing write mask
      // (0x0FFFFE3F) needs no change. Bit map:
      //   [23:20] MMU probe: everUser, userWalk, latchMismatch, userFault
      //   [24]    an MRET restored MPP = user
      //   [25]    an SRET restored SPP = user
      //   [26]    a trap targeted user mode
      final dcsrRead = !userProbe
          ? debugDcsr!
          : (debugDcsr! |
                    (config.mmu.hasPaging
                        ? (mmu.probe.zeroExtend(32) << 20)
                        : Const(0, width: 32)) |
                    (probeUserFromMret!.zeroExtend(32) << 24) |
                    (probeUserFromSret!.zeroExtend(32) << 25) |
                    (probeUserFromTrap!.zeroExtend(32) << 26))
                .named('dcsrRead');
      final nonTrig = mux<Logic>(
        dbgIsDcsr!,
        dcsrRead.zeroExtend(config.mxlen.size),
        mux<Logic>(
          dbgIsMisa!,
          Const(config.isa.misaValue, width: config.mxlen.size),
          mux<Logic>(dbgIsDpc!, debugDpc!, gprOrCsr),
        ),
      );
      // Trigger CSRs (tselect/tdata1/tdata2/tinfo) win when addressed.
      output('debug_reg_rdata') <=
          (hasTriggers
              ? mux<Logic>(dbgIsTrigCsr!, dbgTrigRdata!, nonTrig)
              : nonTrig);
    }
    rs2Read.data <=
        mux<Logic>(
          rs2Read.en,
          regs.rd1Data,
          Const(0, width: config.mxlen.size),
        );
    // Read data is [regs.readLatency] cycles behind the address (0 for the
    // combinational/iCE40 negedge-EBR read, 1 for the ECP5 posedge-EBR read).
    // Delay done/valid by the same latency so the operand-read handshake latches
    // the data on the cycle it is valid. Writes are single-cycle, unaffected.
    Logic delayReadHandshake(Logic en, String name) {
      var s = en;
      for (var i = 0; i < regs.readLatency; i++) {
        final q = Logic(name: '${name}_q$i');
        Sequential(clk, [q < s]);
        s = q;
      }
      return s;
    }

    rs1Read.done <= delayReadHandshake(rs1Read.en, 'rs1RdDone');
    rs1Read.valid <= delayReadHandshake(rs1Read.en, 'rs1RdValid');
    rs2Read.done <= delayReadHandshake(rs2Read.en, 'rs2RdDone');
    rs2Read.valid <= delayReadHandshake(rs2Read.en, 'rs2RdValid');
    rdWrite.done <= rdWrite.en;
    rdWrite.valid <= rdWrite.en;

    // Floating-point register file (F/D). It lives here beside the integer file
    // so it sees the same device target and can use a BRAM backend instead of a
    // flop array. A 32x64 two-read-port flop file costs about 2048 flops plus
    // two 64-bit 32-to-1 read multiplexers, which is large and slow to place.
    // The exec unit gets the ports. A core with no FP operation gets neither.
    final hasFloat = microcode.execLookup.values.any(
      (op) => op.resources.any(
        (r) => r is RfResource && r.regfile is RiscVFloatRegFile,
      ),
    );
    DataPortInterface? fpRs1Port;
    DataPortInterface? fpRs2Port;
    DataPortInterface? fpRdPort;
    if (hasFloat) {
      final fp1 = DataPortInterface(64, 5);
      final fp2 = DataPortInterface(64, 5);
      final fpw = DataPortInterface(64, 5);
      final fpRegs = HarborRegisterFile(
        numEntries: 32,
        dataWidth: 64,
        // RISC-V has no hardwired-zero float register: f0/ft0 is a normal
        // storage entry, unlike integer x0.
        reservedZero: false,
        target: target,
        // The SAME knob the integer file gets. Without it the FP file always
        // built at latency 0 in simulation, while the shipping target gives it
        // latency 1 from the device default, so the hardware read latency of
        // the FP file was never exercised in a test.
        forceReadLatency: config.regfileReadLatency,
        name: 'fp_regfile',
      );
      // No addSubModule here. ROHD resolves the owning module by tracing
      // connectivity, and every FP port connects into the pipeline, so an
      // explicit core parent contradicts the resolved one. Hierarchy placement
      // does not change the synthesised result, and the file is still built
      // with the device target, which is the point of moving it here.
      fpRegs.input('clk').srcConnection! <= clk;
      fpRegs.input('reset').srcConnection! <= resetBranch();
      fpRegs.input('rd0_addr').srcConnection! <= fp1.addr;
      fpRegs.input('rd1_addr').srcConnection! <= fp2.addr;
      fpRegs.input('wr_en').srcConnection! <= fpw.en;
      fpRegs.input('wr_addr').srcConnection! <= fpw.addr;
      fpRegs.input('wr_data').srcConnection! <= fpw.data;
      fp1.data <= fpRegs.rd0Data;
      fp2.data <= fpRegs.rd1Data;
      // Read data is [fpRegs.readLatency] cycles behind the address, the same
      // as the integer file, so delay the handshake by the same amount.
      Logic delayFpRead(Logic en, String name) {
        var d = en;
        for (var i = 0; i < fpRegs.readLatency; i++) {
          final q = Logic(name: '${name}_q$i');
          Sequential(clk, [q < d]);
          d = q;
        }
        return d;
      }

      fp1.done <= delayFpRead(fp1.en, 'fpRs1RdDone');
      fp1.valid <= delayFpRead(fp1.en, 'fpRs1RdValid');
      fp2.done <= delayFpRead(fp2.en, 'fpRs2RdDone');
      fp2.valid <= delayFpRead(fp2.en, 'fpRs2RdValid');
      fpw.done <= fpw.en;
      fpw.valid <= fpw.en;
      fpRs1Port = fp1;
      fpRs2Port = fp2;
      fpRdPort = fpw;
    }

    // The Debug Module borrows read port 0 to service abstract register-access
    // commands. Its ready must lag reg_read by the regfile read latency (the same
    // delay the operand read applies), otherwise the DM latches stale read data on
    // a registered-BRAM regfile (readLatency >= 1, e.g. the Xilinx/ECP5 builds).
    // An AIA CSR waits for its IMSIC port op instead, and reports an illegal
    // access as an error.
    final dbgPortDone = dbgCsrPort == null ? null : Logic(name: 'dbgPortDone');
    final dbgPortError = dbgCsrPort == null
        ? null
        : Logic(name: 'dbgPortError');
    if (withDebug) {
      final ready = delayReadHandshake(
        input('debug_reg_read') | input('debug_reg_write'),
        'dbgRegReady',
      );
      output('debug_reg_ready') <=
          (dbgCsrPort == null
              ? ready
              : mux<Logic>(dbgCsrPort, dbgPortDone!, ready));
      if (config.hasSsaia) {
        output('debug_reg_error') <=
            (dbgCsrPort == null ? Const(0) : dbgCsrPort & dbgPortError!);
      }
    }

    // Interrupts.
    Logic externalPending = Const(0);
    for (final entry in srcIrqs.entries) {
      final sig = addInput(entry.key, entry.value);
      final anyFromThis = sig.or();
      externalPending = externalPending | anyFromThis;
    }
    // An external interrupt line comes from the priority compare of the
    // interrupt controller, which is a long path. One register here keeps
    // that path out of the sequencer. The line is a level, so the cycle of
    // delay changes nothing for software.
    if (srcIrqs.isNotEmpty) {
      externalPending = flop(clk, externalPending, reset: resetBranch());
    }
    // Supervisor external line -> mip.SEIP. Named `seiPending` at the module
    // boundary, the name the SoC and the CSR file both use for it.
    var seiPendingIn = supervisorExternalPending == null
        ? null
        : flop(
            clk,
            addInput('seiPending', supervisorExternalPending),
            reset: resetBranch(),
          );
    // The IMSIC interrupt files join the PLIC lines: meip into mip.MEIP and
    // seip into mip.SEIP. The CSR file uses the rest of the port.
    final RiverImsicCsrInterface? imsicPort;
    if (config.hasSsaia != config.hasSmaia) {
      throw ArgumentError('River builds Ssaia and Smaia together.');
    }
    if (config.hasSsaia) {
      if (!config.hasSupervisor ||
          config.executionMode == ExecutionMode.outOfOrder ||
          config.microcodeMode.onExec == MicrocodePipelineMode.none) {
        throw ArgumentError(
          'Ssaia needs supervisor mode and the in-order microcode executor.',
        );
      }
      final src = imsic ?? RiverImsicCsrInterface.tiedOff(config.mxlen.size);
      imsicPort = src.clone()
        ..connectIO(
          this,
          src,
          outputTags: {RiverImsicCsrGroup.request},
          inputTags: {RiverImsicCsrGroup.response, RiverImsicCsrGroup.pending},
          uniquify: (og) => 'imsic_$og',
        );
      externalPending =
          externalPending | flop(clk, imsicPort.meip, reset: resetBranch());
      final seip = flop(clk, imsicPort.seip, reset: resetBranch());
      seiPendingIn = seiPendingIn == null ? seip : seiPendingIn | seip;
    } else {
      if (imsic != null) {
        throw ArgumentError('An IMSIC port needs a core with Ssaia.');
      }
      imsicPort = null;
    }
    // Per-cause CLINT lines: timer -> mip.MTIP, software -> mip.MSIP. Kept
    // distinct from externalPending (MEIP) so the SBI timer and IPIs reach the
    // right mcause, not the external-interrupt handler.
    final timerPendingIn = timerPending == null
        ? null
        : addInput('timerPending', timerPending);
    final swPendingIn = swPending == null
        ? null
        : addInput('swPending', swPending);
    final timeInIn = timeIn == null
        ? null
        : addInput('timeIn', timeIn, width: timeIn.width);

    // CSR file.
    final csrRead = DataPortInterface(config.mxlen.size, 12);
    final csrWrite = DataPortInterface(config.mxlen.size, 12);

    // The pipeline's side of the CSR write port. While halted the Debug Module
    // takes the port for one cycle per abstract write. dcsr, dpc and the trigger
    // registers live in the core, so those addresses stay out of the CSR file.
    final DataPortInterface csrWritePipe;
    if (dbgCsrWrite != null) {
      csrWritePipe = DataPortInterface(config.mxlen.size, 12);
      final page = dbgRegAddr12!.getRange(4, 12);
      final request = (dbgCsrWrite & ~page.eq(0x7a) & ~page.eq(0x7b)).named(
        'dbgCsrWrReq',
      );
      final seen = Logic(name: 'dbgCsrWrSeen');
      Sequential(clk, reset: resetBranch(), [seen < request]);
      final pulse = (request & ~seen).named('dbgCsrWrPulse');
      csrWrite.en <= mux<Logic>(pulse, Const(1), csrWritePipe.en);
      csrWrite.addr <= mux<Logic>(pulse, dbgRegAddr12, csrWritePipe.addr);
      csrWrite.data <= mux<Logic>(pulse, dbgRegWdata!, csrWritePipe.data);
      csrWritePipe.done <= csrWrite.done;
      csrWritePipe.valid <= csrWrite.valid;
    } else {
      csrWritePipe = csrWrite;
    }

    // Interface handed to the CSR file. Normally the pipeline's csrRead, but
    // while halted the Debug Module borrows the frozen read port: it presents
    // the debug regno (the CSR address) and routes the result back.
    final DataPortInterface csrReadCsr;
    if (dbgCsrData != null) {
      csrReadCsr = DataPortInterface(config.mxlen.size, 12);
      csrReadCsr.addr <= mux<Logic>(dbgCsrSel!, dbgRegAddr12!, csrRead.addr);
      // An AIA port CSR is read once per abstract command, the others for the
      // whole halt.
      final dbgEn = dbgCsrPort == null
          ? Const(1)
          : (~dbgCsrPort | input('debug_reg_read') | input('debug_reg_write'));
      csrReadCsr.en <= mux<Logic>(dbgCsrSel, dbgEn, csrRead.en);
      if (dbgCsrPort != null) {
        dbgPortDone! <= csrReadCsr.done;
        dbgPortError! <= ~csrReadCsr.valid;
      }
      // Feed the CSR read result back to the pipeline and to the debugger.
      csrRead.data <= csrReadCsr.data;
      csrRead.done <= csrReadCsr.done;
      csrRead.valid <= csrReadCsr.valid;
      dbgCsrData <= csrReadCsr.data;
    } else {
      csrReadCsr = csrRead;
    }

    // satp shadow register. The CsrTop backdoor read (csrs.satp) only reflects
    // the register during a write and reads X otherwise, so snapshot the
    // architectural satp write into a stable register the MMU walks against.
    // (satp has a full WARL mask, so the raw write data is the value.)
    final satpShadow = Logic(name: 'satpShadow', width: config.mxlen.size);
    if (config.mmu.hasPaging) {
      Sequential(clk, [
        If(
          resetBranch(),
          then: [satpShadow < 0],
          orElse: [
            If(
              csrWrite.en &
                  csrWrite.addr
                      .slice(11, 0)
                      .eq(Const(CsrAddress.satp.address, width: 12)) &
                  (virt == null ? Const(1) : ~virt),
              then: [satpShadow < csrWrite.data],
            ),
          ],
        ),
      ]);
    } else {
      satpShadow <= Const(0, width: config.mxlen.size);
    }

    // VS-stage page-table root for guest (virt=1) data accesses. Snapshotted
    // from HS-mode writes to vsatp, same shadow trick as satpShadow.
    final vsatpShadow = Logic(name: 'vsatpShadow', width: config.mxlen.size);
    if (config.hasHypervisor && config.mmu.hasPaging) {
      Sequential(clk, [
        If(
          resetBranch(),
          then: [vsatpShadow < 0],
          orElse: [
            If(
              csrWrite.en &
                  (csrWrite.addr
                          .slice(11, 0)
                          .eq(Const(CsrAddress.vsatp.address, width: 12)) |
                      (csrWrite.addr
                              .slice(11, 0)
                              .eq(Const(CsrAddress.satp.address, width: 12)) &
                          (virt ?? Const(0)))),
              then: [vsatpShadow < csrWrite.data],
            ),
          ],
        ),
      ]);
    } else {
      vsatpShadow <= Const(0, width: config.mxlen.size);
    }

    // G-stage root (hgatp), snapshotted from HS-mode writes. Same MODE/PPN
    // layout as satp. Feeds the MMU's two-stage walk when virt=1.
    final hgatpShadow = Logic(name: 'hgatpShadow', width: config.mxlen.size);
    if (config.hasHypervisor && config.mmu.hasPaging) {
      Sequential(clk, [
        If(
          resetBranch(),
          then: [hgatpShadow < 0],
          orElse: [
            If(
              csrWrite.en &
                  csrWrite.addr
                      .slice(11, 0)
                      .eq(Const(CsrAddress.hgatp.address, width: 12)),
              then: [hgatpShadow < csrWrite.data],
            ),
          ],
        ),
      ]);
    } else {
      hgatpShadow <= Const(0, width: config.mxlen.size);
    }

    // Trap save-state / xRET restore controls, driven from the pipeline's
    // retire-cycle outputs below (forward-declared so they can feed the CSR file
    // which is built before the pipeline).
    final xlen = config.mxlen.size;
    final csrTrapActive = Logic(name: 'csrTrapActive');
    final csrTrapTargetIsM = Logic(name: 'csrTrapTargetIsM');
    final csrTrapPc = Logic(name: 'csrTrapPc', width: xlen);
    final csrTrapCauseVal = Logic(name: 'csrTrapCauseVal', width: xlen);
    final csrTrapTval = Logic(name: 'csrTrapTval', width: xlen);
    final csrReturnActive = Logic(name: 'csrReturnActive');
    final csrReturnFromM = Logic(name: 'csrReturnFromM');
    // A trap delegated to VS-mode (virt stays 1, target vstvec, save to vs*).
    final csrTrapToVS = config.hasHypervisor
        ? Logic(name: 'csrTrapToVS')
        : null;
    // The retire strobe for minstret: one pulse per instruction that COMMITS.
    // Driven from the same `committing` gate the trap/xRET controls use, so a
    // multi-cycle microcoded instruction counts once.
    final csrRetire = config.hasCsrs ? Logic(name: 'csrRetire') : null;
    final csrFpFlags = Logic(name: 'csrFpFlags', width: 5);
    // Decode and execute busy, for the event counters. Driven after the
    // pipeline exists.
    final perfDecode = Logic(name: 'perfDecode');
    final perfExecute = Logic(name: 'perfExecute');
    // What the write after a CSR read does, so that the IMSIC port can do the
    // whole read-modify-write in one op. Driven after the pipeline exists.
    final csrIntent = imsicPort != null;
    final csrWriteKind = csrIntent
        ? Logic(name: 'csrWriteKind', width: 2)
        : null;
    final csrOperand = csrIntent
        ? Logic(name: 'csrOperand', width: xlen)
        : null;
    // The five stage events. They exist only on the five stage build, so the
    // single stage CSR file keeps its ports.
    final fivePerf = <RiscVHpmEvent, Logic>{
      if (five)
        for (final e in InOrderPipeline.perfEvents.keys)
          e: Logic(name: 'fivePerf_${e.name}'),
    };

    final csrs = config.hasCsrs
        ? RiscVCsrFile(
            clk,
            resetBranch(),
            mode,
            mxlen: config.mxlen,
            misa: config.isa.misaValue,
            mvendorid: config.vendorId,
            marchid: config.archId,
            mimpid: config.impId,
            mhartid: config.hartId,
            rpipelineCap: config.rpipelineCap,
            externalPending: externalPending,
            supervisorExternalPending: seiPendingIn,
            // An FP register-file write makes the FP context dirty. The CSR
            // file keeps a sticky flop and shows FS=Dirty on every mstatus and
            // sstatus read while it is set.
            fpDirty: fpRdPort?.en,
            enableFcsr: config.executionMode != ExecutionMode.outOfOrder,
            fpFlagsValid: csrRetire,
            fpFlags: csrFpFlags,
            retire: csrRetire,
            timerPending: timerPendingIn,
            swPending: swPendingIn,
            timeIn: timeInIn,
            hasSupervisor: config.hasSupervisor,
            hasUser: config.hasUser,
            hasUserTraps: config.hasUserTraps,
            hasHypervisor: config.hasHypervisor,
            hasStateen: config.hasStateen,
            hasSstc: config.hasSstc,
            imsic: imsicPort,
            csrWriteKind: csrWriteKind,
            csrOperand: csrOperand,
            csrDebug: dbgCsrSel,
            hpmCounters: config.hpmCounters,
            // The events the core can count. A counter reads zero while its
            // mhpmevent names an event that is absent here, which is how
            // software finds out what this part counts.
            // The caches live either beside the core or inside the MMU, so the
            // events come from whichever path built them. With paging the MMU
            // owns them, which is the rc1-f case.
            hpmEvents: config.hpmCounters == 0
                ? null
                : {
                    if (icache != null) ...{
                      RiscVHpmEvent.icacheAccess: icache.perfAccess,
                      RiscVHpmEvent.icacheMiss: icache.perfMiss,
                      // Held high for the whole miss, so this counts the
                      // cycles the front end lost, not the misses.
                      RiscVHpmEvent.fetchStallCycle: icache.miss,
                    },
                    if (dcache != null) ...{
                      RiscVHpmEvent.dcacheAccess: dcache.perfAccess,
                      RiscVHpmEvent.dcacheMiss: dcache.perfMiss,
                      RiscVHpmEvent.memoryStallCycle: dcache.miss,
                    },
                    if (physicalCaches) ...{
                      RiscVHpmEvent.icacheAccess: mmu.perfEvent(
                        'perf_i_access',
                      ),
                      RiscVHpmEvent.icacheMiss: mmu.perfEvent('perf_i_miss'),
                      RiscVHpmEvent.fetchStallCycle: mmu.perfEvent(
                        'perf_i_stall',
                      ),
                      RiscVHpmEvent.dcacheAccess: mmu.perfEvent(
                        'perf_d_access',
                      ),
                      RiscVHpmEvent.dcacheMiss: mmu.perfEvent('perf_d_miss'),
                      RiscVHpmEvent.memoryStallCycle: mmu.perfEvent(
                        'perf_d_stall',
                      ),
                    },
                    if (csrTrapActive != null)
                      RiscVHpmEvent.trapTaken: csrTrapActive,
                    RiscVHpmEvent.decodeCycle: perfDecode,
                    RiscVHpmEvent.executeCycle: perfExecute,
                    ...fivePerf,
                  },
            hasPaging: config.mmu.hasPaging,
            hasMxr: config.mmu.hasMakeExecutableReadable,
            hasSum: config.mmu.hasSupervisorUserMemory,
            trapActive: csrTrapActive,
            trapTargetIsM: csrTrapTargetIsM,
            trapPc: csrTrapPc,
            trapCauseVal: csrTrapCauseVal,
            trapTval: csrTrapTval,
            returnActive: csrReturnActive,
            returnFromM: csrReturnFromM,
            virtInput: config.hasHypervisor ? virt : null,
            trapToVS: csrTrapToVS,
            csrRead: csrReadCsr,
            csrWrite: csrWrite,
          )
        : null;

    if (csrs != null && csrs.satp != null) {
      pagingMode <=
          (((csrs.satp! >>
                      Const(
                        config.mxlen.satpModeShift,
                        width: config.mxlen.size,
                      )) &
                  Const(config.mxlen.satpModeMask, width: config.mxlen.size)))
              .slice(pagingMode.width - 1, 0);
      pageTableAddress <=
          (csrs.satp! &
              Const(config.mxlen.satpPpnMask, width: config.mxlen.size));
    } else {
      pagingMode <= Const(0, width: pagingMode.width);
      pageTableAddress <= Const(0, width: config.mxlen.size);
    }

    // satp.MODE / root PPN for the MMU come from the stable shadow register.
    // In guest (virt=1) mode, data accesses translate through vsatp not HS satp.
    final effectiveSatp = guestAccessWire == null
        ? satpShadow
        : mux<Logic>(guestAccessWire, vsatpShadow, satpShadow);
    satpModeWire <=
        ((effectiveSatp >>
                    Const(
                      config.mxlen.satpModeShift,
                      width: config.mxlen.size,
                    )) &
                Const(config.mxlen.satpModeMask, width: config.mxlen.size))
            .slice(3, 0);
    satpRootWire <=
        (effectiveSatp &
            Const(config.mxlen.satpPpnMask, width: config.mxlen.size));
    if (satpAsidWire != null) {
      satpAsidWire <= effectiveSatp.getRange(44, 60);
    }

    if (gModeWire != null) {
      gModeWire <=
          ((hgatpShadow >>
                      Const(
                        config.mxlen.satpModeShift,
                        width: config.mxlen.size,
                      )) &
                  Const(config.mxlen.satpModeMask, width: config.mxlen.size))
              .slice(3, 0);
      gRootWire! <=
          (hgatpShadow &
              Const(config.mxlen.satpPpnMask, width: config.mxlen.size));
    }

    // MPRV is an access override, not an actual-M-mode-only permission bit.
    // H deliberately retains read-only-zero MPRV pending MPV/VS integration.
    effectiveDataPriv <=
        (csrs == null || config.hasHypervisor
            ? mode
            : mux<Logic>(
                csrs.mstatus[17],
                csrs.mstatus.slice(12, 11).zeroExtend(3),
                mode,
              ));
    if (csrs != null) {
      enableMxr <=
          ((csrs.mstatus >> 19) & Const(1, width: config.mxlen.size)).neq(0);
      enableSum <=
          ((csrs.mstatus >> 18) & Const(1, width: config.mxlen.size)).neq(0);
    } else {
      enableMxr <= Const(0);
      enableSum <= Const(0);
    }
    // DTLBFC bit (rpipelinectl[3]) -> MMU data-TLB priv-change flush.
    dtlbFlushOnPriv <= (csrs == null ? Const(0) : csrs.rpipelinectl[3]);

    // Microcode ROMs (optionally PATCHABLE at runtime via the rmicrocode* CSRs).
    // Parallel decode: the decode ROM packs `decodeLanes` pattern rows per word
    // (lane 0 in the low bits) so the dynamic decoder reads + compares that many
    // patterns per cycle, shortening its scan to ceil(patterns/lanes) cycles.
    // lanes==1 is the classic one-per-cycle ROM.
    final decodeLanes = config.microcodeDecodeLanes;
    final patternW = microcode.patternWidth;
    final decodeRowW = patternW * decodeLanes;
    // The patterns are grouped by decode key so the scan starts at the key's
    // bucket instead of row 0. A pattern that can match an instruction is
    // always in that instruction's bucket, and a bucket keeps map order, so the
    // first match in the bucket is the match the full scan would find. Grouping
    // repeats a pattern that belongs to several keys, so this list is longer
    // than the pattern count.
    final groupedPatterns = microcode.encodedGroupedPatterns(
      lanes: decodeLanes,
    );
    final decodeWords =
        (groupedPatterns.length + decodeLanes - 1) ~/ decodeLanes;
    // Match the original count.bitLength convention (the RegisterFile/ROM index).
    final decodeIdxW = decodeWords.bitLength;
    // Pack: word w = pattern[w*lanes + l] << (l*patternW), padding the tail with
    // the last real pattern (a never-false extra: if the instruction matched it
    // the real lane matches first by priority, so no spurious hit).
    final rawPatterns = groupedPatterns;
    final packedPatterns = <BigInt>[
      for (var w = 0; w < decodeWords; w++)
        [
          for (var l = 0; l < decodeLanes; l++)
            rawPatterns[(w * decodeLanes + l).clamp(
                  0,
                  rawPatterns.length - 1,
                )] <<
                (l * patternW),
        ].reduce((a, b) => a | b),
    ];

    final microcodeDecodeRead = DataPortInterface(decodeRowW, decodeIdxW);
    // Key ROM: decode key -> first pattern word of that key's bucket.
    final keyAddrW = (MicrocodeRom.decodeKeyCount - 1).bitLength;
    final microcodeKeyRead = DataPortInterface(decodeIdxW, keyAddrW);
    final microcodeExecRead = DataPortInterface(
      microcode.mopWidth(config.mxlen),
      microcode.mopIndexWidth(config.mxlen),
    );

    final execRowW = microcode.mopWidth(config.mxlen);
    final execIdxW = microcode.mopIndexWidth(config.mxlen);

    // Runtime microcode update: a ROM row can be wider than XLEN, so the CPU
    // shifts the row in over rmicrocodedata (XLEN bits per push) and commits it
    // into the selected ROM. The rmicrocodectl strobes come from the csrWrite
    // write-pulse for that address, so each fires for one cycle and never
    // re-triggers. Built only when the core has CSRs and a microcode ROM.
    DataPortInterface? decodeWrite;
    DataPortInterface? execWrite;
    if (csrs != null && config.microcodeMode != MicrocodeMode.none) {
      final xlen = config.mxlen.size;
      final stagingW = decodeRowW > execRowW ? decodeRowW : execRowW;
      final staging = Logic(name: 'microcodeStaging', width: stagingW);

      final isCtl = csrWrite.addr.eq(
        Const(CsrAddress.rmicrocodectl.address, width: csrWrite.addr.width),
      );
      final pulse = csrWrite.en & isCtl;
      final push = pulse & csrWrite.data[0];
      final commit = pulse & csrWrite.data[1];
      final clear = pulse & csrWrite.data[2];

      final patchAddr = csrs.rmicrocodeaddr;
      final patchData = csrs.rmicrocodedata;
      // bit[XLEN-1] of the address selects the decode ROM (1) vs exec ROM (0).
      final targetDecode = patchAddr[xlen - 1];

      Sequential(clk, reset: resetBranch(), [
        If(
          clear,
          then: [staging < 0],
          orElse: [
            If(
              push,
              then: [
                staging < ((staging << xlen) | patchData.zeroExtend(stagingW)),
              ],
            ),
          ],
        ),
      ]);

      if (config.microcodeMode.onDecoder != MicrocodePipelineMode.none) {
        decodeWrite = DataPortInterface(decodeRowW, decodeIdxW);
        decodeWrite.en <= commit & targetDecode;
        decodeWrite.addr <= patchAddr.slice(decodeIdxW - 1, 0);
        decodeWrite.data <= staging.slice(decodeRowW - 1, 0);
      }
      if (config.microcodeMode.onExec != MicrocodePipelineMode.none) {
        execWrite = DataPortInterface(execRowW, execIdxW);
        execWrite.en <= commit & ~targetDecode;
        execWrite.addr <= patchAddr.slice(execIdxW - 1, 0);
        execWrite.data <= staging.slice(execRowW - 1, 0);
      }
    }

    if (config.microcodeMode.onDecoder != MicrocodePipelineMode.none) {
      // Decode pattern ROM (microcode.map.length x decodeRowW ~= 18k FF as a
      // resetValue RegisterFile). On ECP5 a DP16KD ROM (registered read),
      // elsewhere a flop ROM with a pipeline register so both paths have read
      // latency 1. done/valid lag `en` by 1 to match; the decoder holds its
      // address until `done`, so the registered read costs one fill cycle/probe.
      final useEbrRom =
          target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5;
      final useXilinxRom =
          target is HarborFpgaTarget &&
          (target.vendor == HarborFpgaVendor.openXc7 ||
              target.vendor == HarborFpgaVendor.vivado ||
              target.vendor == HarborFpgaVendor.ice40);

      if (useEbrRom) {
        final rom = Ecp5InitRom(
          clk,
          contents: packedPatterns,
          width: decodeRowW,
          rdAddr: microcodeDecodeRead.addr,
          wrEn: decodeWrite?.en,
          wrAddr: decodeWrite?.addr,
          wrData: decodeWrite?.data,
          definitionName: 'RiverMicrocodeLookup',
        );
        microcodeDecodeRead.data <= rom.rdData;
      } else if (useXilinxRom) {
        // Xilinx: a behavioural BRAM-inferable ROM (synth_xilinx -> RAMB) so
        // the decode ROM does not explode into flops.
        final rom = InferredInitRom(
          clk,
          contents: packedPatterns,
          width: decodeRowW,
          rdAddr: microcodeDecodeRead.addr,
          wrEn: decodeWrite?.en,
          wrAddr: decodeWrite?.addr,
          wrData: decodeWrite?.data,
          definitionName: 'RiverMicrocodeLookup',
        );
        microcodeDecodeRead.data <= rom.rdData;
      } else {
        final decodeRaw = DataPortInterface(decodeRowW, decodeIdxW);
        decodeRaw.en <= microcodeDecodeRead.en;
        decodeRaw.addr <= microcodeDecodeRead.addr;
        RegisterFile<Logic>(
          clk,
          resetBranch(),
          decodeWrite != null ? [wrapWriteForRegisterFile(decodeWrite)] : [],
          [wrapReadForRegisterFile(decodeRaw)],
          numEntries: decodeWords,
          resetValue: packedPatterns,
          definitionName: 'RiverMicrocodeLookup',
        );
        final decodeDataReg = Logic(
          name: 'microcodeDecodeDataReg',
          width: decodeRowW,
        );
        Sequential(clk, [decodeDataReg < decodeRaw.data]);
        microcodeDecodeRead.data <= decodeDataReg;
      }

      final decodeHsReg = Logic(name: 'microcodeDecodeHsReg');
      Sequential(clk, reset: resetBranch(), [
        decodeHsReg < microcodeDecodeRead.en,
      ]);
      microcodeDecodeRead.done <= microcodeDecodeRead.en & decodeHsReg;
      microcodeDecodeRead.valid <= microcodeDecodeRead.en & decodeHsReg;

      // Key ROM: it holds one bucket base per decode key. It takes the same
      // memory kind as the pattern ROM, because a flop ROM here costs 512
      // registers and a 512-way read mux on a part where routing is the limit.
      final keyBases = microcode
          .decodeKeyBases(lanes: decodeLanes)
          .map(BigInt.from)
          .toList();
      if (useEbrRom) {
        final keyRom = Ecp5InitRom(
          clk,
          contents: keyBases,
          width: decodeIdxW,
          rdAddr: microcodeKeyRead.addr,
          definitionName: 'RiverMicrocodeKeys',
        );
        microcodeKeyRead.data <= keyRom.rdData;
      } else if (useXilinxRom) {
        final keyRom = InferredInitRom(
          clk,
          contents: keyBases,
          width: decodeIdxW,
          rdAddr: microcodeKeyRead.addr,
          definitionName: 'RiverMicrocodeKeys',
        );
        microcodeKeyRead.data <= keyRom.rdData;
      } else {
        final keyRaw = DataPortInterface(decodeIdxW, keyAddrW);
        keyRaw.en <= microcodeKeyRead.en;
        keyRaw.addr <= microcodeKeyRead.addr;
        RegisterFile<Logic>(
          clk,
          resetBranch(),
          [],
          [wrapReadForRegisterFile(keyRaw)],
          numEntries: MicrocodeRom.decodeKeyCount,
          resetValue: keyBases,
          definitionName: 'RiverMicrocodeKeys',
        );
        final keyDataReg = Logic(
          name: 'microcodeKeyDataReg',
          width: decodeIdxW,
        );
        Sequential(clk, [keyDataReg < keyRaw.data]);
        microcodeKeyRead.data <= keyDataReg;
      }
      final keyHsReg = Logic(name: 'microcodeKeyHsReg');
      Sequential(clk, reset: resetBranch(), [keyHsReg < microcodeKeyRead.en]);
      microcodeKeyRead.done <= microcodeKeyRead.en & keyHsReg;
      microcodeKeyRead.valid <= microcodeKeyRead.en & keyHsReg;
    }

    if (config.microcodeMode.onExec != MicrocodePipelineMode.none) {
      final mops = microcode.encodedMops(config.mxlen);

      // Pipeline the exec ROM read: the addr -> ROM -> funct-decode + ALU-tree
      // path is the microcode Fmax bottleneck. Register the ROM data so
      // addr->ROM and ROM-data->ALU are separate stages, and delay the read
      // handshake to match (one extra read-latency cycle; the exec FSM already
      // stalls on done/valid). valid is gated by `en` so the registered
      // handshake does not leave a stale valid high after en deasserts.
      // The exec ROM is the largest memory in the core (mops.length x execRowW):
      // as a flop RegisterFile ~94k FF, 4x the whole LFE5U-25F. On ECP5 it MUST
      // be EBR (DP16KD, contents baked in via INITVAL); port B's registered read
      // IS the pipeline stage (1-cycle, matching the sim combinational-ROM +
      // execDataReg), the update-CSR write goes to port A. Sim has no DP16KD
      // model, so non-ECP5 targets keep the flop ROM (microcode via resetValue).
      final useEbrRom =
          target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5;
      final useXilinxRom =
          target is HarborFpgaTarget &&
          (target.vendor == HarborFpgaVendor.openXc7 ||
              target.vendor == HarborFpgaVendor.vivado ||
              target.vendor == HarborFpgaVendor.ice40);

      if (useEbrRom) {
        final rom = Ecp5InitRom(
          clk,
          contents: mops,
          width: execRowW,
          rdAddr: microcodeExecRead.addr,
          wrEn: execWrite?.en,
          wrAddr: execWrite?.addr,
          wrData: execWrite?.data,
          definitionName: 'RiverMicrocodeOperations',
        );
        microcodeExecRead.data <= rom.rdData;
      } else if (useXilinxRom) {
        // Xilinx: BRAM-inferable ROM instead of the ~94k-FF flop RegisterFile.
        final rom = InferredInitRom(
          clk,
          contents: mops,
          width: execRowW,
          rdAddr: microcodeExecRead.addr,
          wrEn: execWrite?.en,
          wrAddr: execWrite?.addr,
          wrData: execWrite?.data,
          definitionName: 'RiverMicrocodeOperations',
        );
        microcodeExecRead.data <= rom.rdData;
      } else {
        final execRaw = DataPortInterface(execRowW, execIdxW);
        execRaw.en <= microcodeExecRead.en;
        execRaw.addr <= microcodeExecRead.addr;

        RegisterFile<Logic>(
          clk,
          resetBranch(),
          execWrite != null ? [wrapWriteForRegisterFile(execWrite)] : [],
          [wrapReadForRegisterFile(execRaw)],
          numEntries: mops.length,
          resetValue: mops,
          definitionName: 'RiverMicrocodeOperations',
        );

        final execDataReg = Logic(
          name: 'microcodeExecDataReg',
          width: execRowW,
        );
        Sequential(clk, [execDataReg < execRaw.data]);
        microcodeExecRead.data <= execDataReg;
      }

      final execHsReg = Logic(name: 'microcodeExecHsReg');
      Sequential(clk, reset: resetBranch(), [execHsReg < microcodeExecRead.en]);
      microcodeExecRead.done <= microcodeExecRead.en & execHsReg;
      microcodeExecRead.valid <= microcodeExecRead.en & execHsReg;
    }

    // Multiple-outstanding fetch port (decoupled, latency-agnostic). When
    // fetchOutstanding > 1, fetch runs over a decoupled request/response port
    // the PipelinedFetchUnit drives, keeping several reads in flight (the
    // unified bus/icache is single-outstanding). Exposed at the core boundary so
    // the system can attach any fetch memory (fixed-latency BRAM/TCM or a
    // variable-latency DRAM/cache/AXI source) driving rsp_valid/req_ready; the
    // core makes no latency assumption.
    FetchReadInterface? fetchReadPort;
    if (config.fetchOutstanding > 1) {
      // Instructions are 32-bit, so the fetch port carries a 32-bit word with an
      // mxlen-wide address (one instruction per fetch, no 64-bit packing).
      final aw = config.mxlen.size;
      addOutput('fetchReq_valid');
      addOutput('fetchReq_addr', width: aw);
      createPort('fetchReq_ready', PortDirection.input);
      createPort('fetchRsp_valid', PortDirection.input);
      createPort('fetchRsp_data', PortDirection.input, width: 32);

      fetchReadPort = FetchReadInterface(32, aw);
      output('fetchReq_valid') <= fetchReadPort.reqValid;
      output('fetchReq_addr') <= fetchReadPort.reqAddr;
      fetchReadPort.reqReady <= input('fetchReq_ready');
      fetchReadPort.rspValid <= input('fetchRsp_valid');
      fetchReadPort.rspData <= input('fetchRsp_data');
    }

    // Backdoor prf seed: when prfSeedMode is asserted (frozen seed window), an
    // architectural regWritePort write also seeds the OoO physical regfile at
    // the same (arch == phys under the reset-identity rename map) index.
    final prfSeedModeIn = prfSeedMode == null
        ? null
        : addInput('prfSeedMode', prfSeedMode);

    // Select an asynchronous interrupt candidate. The executor accepts it at
    // a clean instruction boundary and uses the ordinary trap-retirement path.
    Logic? interruptTake;
    Logic? interruptCause;
    Logic? chainHold;
    if (csrs != null &&
        !config.hasHypervisor &&
        config.executionMode != ExecutionMode.outOfOrder) {
      // All sources share mip/mie (including hardware OR software SEIP).
      // Source numbering does not determine the destination privilege.
      final pending = (csrs.mip & csrs.mie).named('enabledInterrupts');
      final delegated = config.hasSupervisor
          ? csrs.mideleg
          : Const(0, width: config.mxlen.size);
      final isM = mode.eq(Const(PrivilegeMode.machine.id, width: 3));
      final isS = mode.eq(Const(PrivilegeMode.supervisor.id, width: 3));
      final isU = mode.eq(Const(PrivilegeMode.user.id, width: 3));
      final mGlobal = ~isM | csrs.mstatus[3];
      final sGlobal = (isS & csrs.mstatus[1]) | isU;
      // Lowest priority first within each target. M-target interrupts must
      // outrank S-target interrupts, even if the M source has a lower cause.
      const order = [5, 1, 9, 7, 3, 11];
      Logic take = Const(0);
      Logic cause = Const(0, width: 6);
      for (final supervisor in [true, false]) {
        for (final bit in order) {
          final eligible =
              pending[bit] &
              (supervisor
                  ? delegated[bit] & sGlobal
                  : ~delegated[bit] & mGlobal);
          cause = mux<Logic>(eligible, Const(bit, width: 6), cause);
          take |= eligible;
        }
      }
      // Keep the registered candidate. It is selection, not acceptance: exec
      // accepts it only at a clean instruction boundary. Revalidate against
      // current CSR/pending/privilege state, including priority, so a CSR write
      // or xRET cannot deliver a stale candidate. An accepted trap completes
      // through the existing exec/retirement path without further cancellation.
      final candidateValid = Logic(name: 'interruptTakeReg');
      final candidateCause = Logic(name: 'interruptCauseReg', width: 6);
      Sequential(clk, [
        If(
          resetBranch(),
          then: [candidateValid < 0, candidateCause < 0],
          orElse: [candidateValid < take, candidateCause < cause],
        ),
      ]);
      interruptTake = (candidateValid & take & candidateCause.eq(cause)).named(
        'interruptTake',
      );
      // The chain holds on the registered take, so the privilege mode stays
      // off the fetch buffer load. A stale take only delays the interrupt.
      chainHold = candidateValid;
      interruptCause = candidateCause.named('interruptCause');
    } else if (csrs != null) {
      // Preserve the existing H/OoO delivery path; guest interrupt targeting
      // and precise OoO acceptance require their own coordinated integration.
      final xlen = config.mxlen.size;
      final isM = mode.eq(Const(PrivilegeMode.machine.id, width: 3));
      final isS = mode.eq(Const(PrivilegeMode.supervisor.id, width: 3));
      final isU = mode.eq(Const(PrivilegeMode.user.id, width: 3));
      final mMie = csrs.mstatus[3]; // mstatus.MIE
      final sSie = (csrs.sstatus ?? csrs.mstatus)[1]; // sstatus.SIE
      final mGlobal = ((isM & mMie) | ~isM).named('mIntGlobal');
      final sGlobal = ((isS & sSie) | isU).named('sIntGlobal');
      final mPend = (csrs.mip & csrs.mie).named('mIntPend');
      var sPend = config.hasSupervisor
          ? (csrs.sip! & csrs.sie!).named('sIntPend')
          : Const(0, width: xlen);
      // mip.SEIP(9) is the OR of the hardware supervisor-external line and the
      // software-writable bit, per the privileged spec. The CSR file holds only
      // the software bit today, so the hardware line joins the take decision
      // here, still gated by sie.SEIE. This stays correct after the CSR file
      // folds the line into its own sip view: OR is idempotent.
      if (seiPendingIn != null && config.hasSupervisor) {
        sPend = sPend
            .withSet(9, sPend[9] | (seiPendingIn & csrs.sie![9]))
            .named('sIntPendHw');
      }
      // (bit, isSupervisor), listed lowest priority first so the folds below let
      // the highest priority win.
      const order = [
        (5, true), (1, true), (9, true), // STI, SSI, SEI
        (7, false), (3, false), (11, false), // MTI, MSI, MEI
      ];
      Logic take = Const(0);
      Logic cause = Const(0, width: 6);
      for (final entry in order) {
        final bit = entry.$1;
        final isSup = entry.$2;
        final t =
            ((isSup ? sPend[bit] : mPend[bit]) & (isSup ? sGlobal : mGlobal))
                .named('intTake_$bit');
        cause = mux<Logic>(t, Const(bit, width: 6), cause);
        take = take | t;
      }
      // Register the interrupt-take decision. The mip/mie/mstatus/mode fold above
      // otherwise sits combinationally in series with the exec -> nextPc -> fetch
      // redirect (exec.dart:973 muxes the WHOLE exec output on interruptTake),
      // and its wide fanout congests the fabric. On the timing-marginal openXC7
      // delta build that combinational path costs ~7 MHz of core Fmax (measured:
      // 41 MHz interrupt-off vs 34 MHz interrupt-on), and openXC7 STA is
      // optimistic about the core clock, so that margin is load-bearing on
      // silicon (an async interrupt taken here intermittently wedged the fetch).
      // Delaying the take by one cycle is safe: the interrupt is async and
      // level-sensitive, and the readyExecution gate plus the post-redirect fetch
      // bubble let mstatus.MIE clear before the next instruction boundary, so a
      // just-taken interrupt cannot double-fire.
      final interruptTakeReg = Logic(name: 'interruptTakeReg');
      final interruptCauseReg = Logic(name: 'interruptCauseReg', width: 6);
      Sequential(clk, [
        If(
          resetBranch(),
          then: [interruptTakeReg < 0, interruptCauseReg < 0],
          orElse: [interruptTakeReg < take, interruptCauseReg < cause],
        ),
      ]);
      // Re-apply the global interrupt-enable COMBINATIONALLY. interruptTakeReg
      // reflects the enable state from one cycle ago; if software just cleared
      // SIE/MIE (csrrci sstatus/mstatus to enter a critical section) the stale
      // registered take must not fire a SPURIOUS interrupt into the now-disabled
      // section. The heavy mip&mie + priority fold stays registered (the timing
      // win); the global enable is a couple of mstatus bits, cheap and off the
      // critical path. The registered cause identifies the privilege: S-causes
      // are 1/5/9 (cause[1]=0), M-causes are 3/7/11 (cause[1]=1).
      final takeSup = (~interruptCauseReg[1]).named('intTakeSup');
      final curGlobal = mux<Logic>(
        takeSup,
        sGlobal,
        mGlobal,
      ).named('curIntGlobal');
      interruptTake = (interruptTakeReg & curGlobal).named('interruptTake');
      // The chain only needs a safe copy of the take. A one cycle old
      // enable only delays the take, and keeps the privilege mode off the
      // fetch buffer load.
      chainHold =
          (interruptTakeReg & flop(clk, curGlobal, reset: resetBranch())).named(
            'chainHold',
          );
      interruptCause = interruptCauseReg.named('interruptCause');
    }

    loadPageFault <= mmu.dportFault;

    // High in the cycle of a commit after which the next sequential
    // instruction runs with no restart of the pipeline. Driven after the
    // pipeline exists.
    final keepNext = config.decodedBuffer ? Logic(name: 'keepNext') : null;
    // High while nothing in the core stops a commit from keeping the next
    // instruction. Driven after the pipeline exists.
    final keepAllow = config.decodedBuffer ? Logic(name: 'keepAllow') : null;

    // Drops the fetch unit's buffered words. Driven after the pipeline exists.
    final fetchFlush = Logic(name: 'fetchFlush');

    // A fence ends only when the stores before it have left the core. The
    // flop keeps the bus out of the sequencer path.
    final memDrained = physicalCaches
        ? flop(
            clk,
            mmu.output('stores_idle') & busDrained,
            reset: resetBranch(),
          ).named('memDrained')
        : null;

    // Pipeline.
    if (five) {
      final fiveHalt = withDebug ? Logic(name: 'fiveHaltReq') : null;
      pipeline = InOrderPipeline(
        clk,
        resetBranch(),
        pipelineEnable,
        sp,
        pc,
        mode,
        config.hasCsrs ? csrRead : null,
        config.hasCsrs ? csrWritePipe : null,
        pipeFetchRead,
        pipeExecRead,
        pipeExecWrite,
        rs1Read,
        rs2Read,
        rdWrite,
        null,
        null,
        microcodeExecRead,
        microcode: microcode,
        mxlen: config.mxlen,
        stages: config.pipelineStages,
        regfileReadLatency: regs.readLatency,
        hasSupervisor: config.hasSupervisor,
        hasUser: config.hasUser,
        exactMemoryReads: physicalCaches,
        misalignedLoads: enableMisalignedLoads,
        satpWriteFence: !asidTlb,
        csrIntent: csrIntent,
        exclusiveAmo: exclusiveBus,
        microcodePrefetch: config.microcodePrefetch,
        // No line size, so IF asks for the next line before the queue is
        // empty. At a line end that saves two cycles.
        fetchLineBytes: null,
        branchTargetBuffer: config.branchTargetBuffer,
        returnAddressStack: config.returnAddressStack,
        staticInstructions: staticInstructions,
        mideleg: csrs?.mideleg,
        medeleg: csrs?.medeleg,
        mtvec: csrs?.mtvec,
        stvec: csrs?.stvec,
        mepc: csrs?.mepc,
        sepc: (csrs != null && config.hasSupervisor) ? csrs.sepc : null,
        interruptTake: interruptTake,
        interruptCause: interruptCause,
        memDoneReg: mmu.output('dport_done_reg'),
        memDrained: mmu.output('stores_idle') & busDrained,
        memExOkay: exclusiveBus ? busExOkay : null,
        reservationLost: exclusiveBus ? reservationLost : null,
        memAccessFault: !handleAccessFaults
            ? null
            : mmu.dportDone & ~mmu.dportValid & ~mmu.dportFault,
        ifetchFault: config.mmu.hasPaging ? mmu.ifetchFault : null,
        ifetchAccessFault: !handleAccessFaults
            ? null
            : mmu.ifetchDone & ~mmu.ifetchValid & ~mmu.ifetchFault,
        frm: csrs?.frm,
        tsr: csrs != null && config.hasSupervisor ? csrs.mstatus[22] : null,
        tvm: csrs != null && config.hasSupervisor ? csrs.mstatus[20] : null,
        tw: csrs != null && config.hasSupervisor ? csrs.mstatus[21] : null,
        seipSoftware: csrs?.seipSoftware,
        fpEnabled: csrs?.hasFcsr == true
            ? csrs!.mstatus.slice(14, 13).or()
            : null,
        microcodeInvalidate: execWrite?.en,
        fpRs1Port: fpRs1Port,
        fpRs2Port: fpRs2Port,
        fpRdPort: fpRdPort,
        haltReq: fiveHalt,
        resumeReq: withDebug ? debugHalted! & resumeReqIn! & ~haltReqIn! : null,
        resumePc: debugDpc,
        step: stepping,
        ebreakHalt: fiveEbreak,
      );
      memProbe! <= pipeline.output('memProbe');
      fiveEarlyLoadValid! <= pipeline.output('early_load_valid');
      fiveEarlyLoadAddr! <= pipeline.output('early_load_addr');
      fiveMemLoad! <= pipeline.output('mem_load');
      fiveIdPc! <= pipeline.output('id_pc');
      if (fiveTrigger != null) {
        fiveTrigger <= triggerMatch! & pipeline.output('id_valid');
      }
      if (fiveHalt != null) {
        fiveHalt <= boundaryHaltRequest! | (fiveTrigger ?? Const(0));
      }
    }
    if (!five) {
      pipeline = RiverPipeline(
        clk,
        resetBranch(),
        pipelineEnable,
        sp,
        pc,
        mode,
        config.hasCsrs ? csrRead : null,
        config.hasCsrs ? csrWritePipe : null,
        pipeFetchRead,
        pipeExecRead,
        pipeExecWrite,
        rs1Read,
        rs2Read,
        rdWrite,
        config.microcodeMode.onDecoder != MicrocodePipelineMode.none
            ? microcodeDecodeRead
            : null,
        config.microcodeMode.onDecoder != MicrocodePipelineMode.none
            ? microcodeKeyRead
            : null,
        config.microcodeMode.onExec != MicrocodePipelineMode.none
            ? microcodeExecRead
            : null,
        useOoO: config.executionMode == ExecutionMode.outOfOrder,
        useMixedDecoders:
            config.microcodeMode.onDecoder == MicrocodePipelineMode.inParallel,
        useMixedExecution:
            config.microcodeMode.onExec == MicrocodePipelineMode.inParallel,
        microcodePrefetch: config.microcodePrefetch,
        microcodeInvalidate: execWrite?.en,
        fetchAhead: config.fetchAhead,
        fastRestart: config.fastRestart,
        decodedBuffer: config.decodedBuffer,
        keep: config.decodedBuffer ? keepNext : null,
        keepAllow: keepAllow,
        fetchFlush: config.fetchAhead ? fetchFlush : null,
        microcode: microcode,
        mxlen: config.mxlen,
        vlen: config.vlen,
        hasSupervisor: config.hasSupervisor,
        hasUser: config.hasUser,
        hasCompressed: config.extensions.any((e) => e.name == 'C'),
        frm: csrs?.frm,
        // Undeclared mstatus bits read as X, so only take these where the
        // supervisor fields exist.
        tsr: csrs != null && config.hasSupervisor ? csrs.mstatus[22] : null,
        tvm: csrs != null && config.hasSupervisor ? csrs.mstatus[20] : null,
        tw: csrs != null && config.hasSupervisor ? csrs.mstatus[21] : null,
        seipSoftware: csrs?.seipSoftware,
        fpEnabled: csrs?.hasFcsr == true
            ? csrs!.mstatus.slice(14, 13).or()
            : null,
        mideleg: csrs?.mideleg,
        medeleg: csrs?.medeleg,
        mtvec: csrs?.mtvec,
        stvec: csrs?.stvec,
        interruptTake: interruptTake,
        interruptCause: interruptCause,
        chainHold: chainHold,
        memDoneReg: useDCache ? null : mmu.output('dport_done_reg'),
        memDrained: memDrained,
        memExOkay: exclusiveBus ? busExOkay : null,
        reservationLost: exclusiveBus ? reservationLost : null,
        exclusiveAmo: exclusiveBus,
        fpRs1Port: fpRs1Port,
        fpRs2Port: fpRs2Port,
        fpRdPort: fpRdPort,
        mepc: csrs?.mepc,
        sepc: (csrs != null && config.hasSupervisor) ? csrs.sepc : null,
        virt: virt,
        mstateen0Se0: csrs?.mstateen0Se0,
        hstateen0Se0: csrs?.hstateen0Se0,
        memFaultGuest: config.hasHypervisor ? mmu.dportFaultGuest : null,
        enableMisalignedLoads: enableMisalignedLoads,
        exactMemoryReads: physicalCaches,
        satpWriteFence: !asidTlb,
        csrIntent: csrIntent,
        loadFaultTval: loadUnit?.faultAddress,
        memAccessFault: !handleAccessFaults
            ? null
            : (useDCache
                  ? dcache!.respFaultIsAccess
                  : mux<Logic>(
                      loadMisaligned,
                      loadUnit?.accessFault ?? Const(0),
                      mmu.dportDone & ~mmu.dportValid & ~mmu.dportFault,
                    )),
        ifetchAccessFault: !handleAccessFaults
            ? null
            : (useICache
                  ? icache!.respFaultIsAccess
                  : mmu.ifetchDone & ~mmu.ifetchValid & ~mmu.ifetchFault),
        specCtl: csrs?.rpipelinectl.getRange(0, 4),
        prfSeedEn: prfSeedModeIn == null ? null : (prfSeedModeIn & rdWrite.en),
        prfSeedAddr: prfSeedModeIn == null ? null : rdWrite.addr,
        prfSeedData: prfSeedModeIn == null ? null : rdWrite.data,
        ifetchFault: config.mmu.hasPaging
            ? (useICache ? icache!.respFault : mmu.ifetchFault)
            : null,
        rdWrite1: rdWrite1,
        wr0Ready: wr0Ready,
        wr1Ready: wr1Ready,
        speculative: config.speculativeFetch,
        dualDispatch: dualDispatch,
        prefetchFetch: config.prefetchFetch,
        prefetchDepth: config.prefetchDepth,
        fetchOutstanding: config.fetchOutstanding,
        fetchReadPort: fetchReadPort,
        branchPredictor: config.branchPredictor,
        loadStoreQueue: config.loadStoreQueue,
        robDepth: config.robDepth,
        storeQueueDepth: config.storeQueueDepth,
        loadQueueDepth: config.loadQueueDepth,
        memFetchRead1: pipeFetchRead1,
        staticInstructions: staticInstructions,
        rvfi: config.rvfi,
      );
    }
    perfDecode <= (pipeline.tryOutput('perf_decode') ?? Const(0));
    perfExecute <= (pipeline.tryOutput('perf_execute') ?? Const(0));
    if (csrWriteKind != null) {
      // A Debug Module read of a CSR is a plain read and a write is a plain
      // write, so a debugger write to *topei claims.
      final kind = pipeline.output('csrWriteKind');
      final operand = pipeline.output('csrOperand');
      if (dbgCsrSel == null) {
        csrWriteKind <= kind;
        csrOperand! <= operand;
      } else {
        csrWriteKind <=
            mux<Logic>(dbgCsrSel, input('debug_reg_write').zeroExtend(2), kind);
        csrOperand! <= mux<Logic>(dbgCsrSel, dbgRegWdata!, operand);
      }
    }
    for (final e in fivePerf.entries) {
      e.value <= pipeline.output(InOrderPipeline.perfEvents[e.key]!);
    }

    // Legacy L1 caches sit in FRONT of the MMU, so they are indexed and tagged by
    // VIRTUAL address. FENCE.I, SFENCE.VMA and satp writes invalidate both cache
    // tags and the relevant TLBs. On RC1.f, ordinary FENCE retains a D-cache
    // invalidation (the Linux readl DMA-coherence workaround), but does not
    // discard unrelated I-cache lines or TLB entries.
    //
    // The satp case is not redundant. Software is not obliged to follow a satp
    // write with an sfence.vma: River's satp is a plain read/write register, so
    // Linux reads back a full 16-bit ASID, enables its ASID allocator, and from
    // then on switches address spaces with the satp write ALONE. The MMU already
    // self-invalidates its TLBs on that write. While the L1s did not, they kept
    // the outgoing address space's lines and served them to the incoming one, so
    // a process fetched another process's instructions. On creek this could not
    // show (bare mode, VA == PA, one address space); under Sv39 it corrupted the
    // machine at random.
    // Physical L1s use the same flush signal conservatively. Translation and
    // permission checks still precede every physical-cache lookup.
    final flushControl = RiverFenceFlushControl(
      allFlush: pipeline.fence | pipeline.xlateFence,
      dataOnlyFlush: pipeline.dataFence,
      isolateOrdinaryFence: config.isolateOrdinaryFence,
    );
    addSubModule(flushControl);
    icFlush <= flushControl.instructionFlush;
    physFlush <= icFlush & ~pipeline.xlateFence;
    if (storeDrain != null) {
      storeDrain <= pipeline.output('fenceWait');
    }
    if (memExclusive != null) memExclusive <= pipeline.memExclusive;
    // A trap or a return changes the privilege a buffered word was fetched
    // under, and a CSR write can change translation or protection. The flop
    // keeps the execute cone out of the fetch hit path. The next fetch starts
    // two or more cycles after any of these events.
    //
    // The CSRs at 0x140 to 0x147 and 0x340 to 0x347 are the scratch, epc,
    // cause, tval and ip registers of supervisor and machine mode. A write
    // to one of them changes no translation, protection or privilege, so
    // the buffered words stay.
    final csrFetchFlush = !config.hasCsrs
        ? Const(0)
        : !config.fetchAhead
        ? csrWrite.en
        : (csrWrite.en &
                  (csrWrite.addr & Const(0xDF8, width: 12)).neq(
                    Const(0x140, width: 12),
                  ))
              .named('csrFetchFlush');
    fetchFlush <=
        flop(
          clk,
          pipeline.fence |
              pipeline.xlateFence |
              pipeline.trap |
              pipeline.isReturn |
              csrFetchFlush |
              (debugHalted ?? Const(0)),
          reset: resetBranch(),
        );
    if (keepNext != null) {
      // A CSR write that drops the buffered words also stops the next
      // instruction from the decoded buffer. The write can be some cycles
      // before the commit, so a register holds it until then.
      final csrStop = Logic(name: 'csrStop');
      Sequential(clk, [
        If(
          reset | ~pipelineEnable | pipeline.done,
          then: [csrStop < 0],
          orElse: [
            If(csrFetchFlush, then: [csrStop < 1]),
          ],
        ),
      ]);
      // The debug logic acts between two instructions with the pipeline
      // off, so a request from it ends the run of sequential instructions.
      final debugStop =
          (debugHalted ?? Const(0)) |
          (stepping ?? Const(0)) |
          (haltReqIn ?? Const(0)) |
          (boundaryHaltRequest ?? Const(0));
      keepNext <=
          ~interruptHold &
              pipeline.done &
              pipelineEnable &
              pipeline.output('seqOk') &
              ~csrStop &
              ~csrFetchFlush &
              ~debugStop;
      keepAllow! <=
          ~interruptHold &
              pipelineEnable &
              ~csrStop &
              ~csrFetchFlush &
              ~debugStop;
    }
    mmuTlbFlush <= flushControl.translationFlush;
    debugResetHold?.idle.gets(~busStb & busDrained);
    loadMisaligned <= pipeline.output('misalignedLoad');
    loadSize <= pipeline.output('loadSize');
    if (useDCache) dFlush <= flushControl.dataFlush;

    // An access is guest-translated when the core is virtualized OR the current
    // access is an HLV/HSV (memGuest). Drives the MMU's VS/G-stage routing.
    if (guestAccessWire != null) {
      guestAccessWire <= virt! | pipeline.memGuest;
    }

    // One-shot commit: pipelineEnable is 1 only on the first done cycle.
    final committing = (csrs != null || withDebug)
        ? ~interruptHold & pipeline.done & pipelineEnable
        : Const(0);
    // An ebreak commits as a breakpoint trap (cause 3). If dcsr.ebreak* is set
    // for the current privilege, redirect it to Debug Mode: suppress the
    // architectural trap and let the halt FSM latch dpc/cause. A core with
    // no CSR file has dcsr too, so this does not depend on the CSR file.
    Logic trapSuppress = Const(0);
    if (withDebug) {
      final ebreakForMode =
          (mode.eq(Const(PrivilegeMode.machine.id, width: 3)) &
              debugDcsr![15]) |
          (mode.eq(Const(PrivilegeMode.supervisor.id, width: 3)) &
              debugDcsr[13]) |
          (mode.eq(Const(PrivilegeMode.user.id, width: 3)) & debugDcsr[12]);
      // On five the long-op unit decides an ebreak entry, so an interrupt
      // with cause 3 is not taken for one.
      ebreakDebug! <=
          (five
              ? committing & pipeline.output('ebreak_enter')
              : committing &
                    pipeline.trap &
                    pipeline.trapCause.eq(Const(3, width: 6)) &
                    ebreakForMode);
      trapSuppress = ebreakDebug;
      if (fiveEbreak != null) fiveEbreak <= ebreakForMode;
    }
    // Drive the CSR file trap and return controls from the pipeline retire outputs.
    if (csrs != null) {
      csrTrapActive <= committing & pipeline.trap & ~trapSuppress;
      csrTrapTargetIsM <=
          pipeline.nextMode.eq(Const(PrivilegeMode.machine.id, width: 3));
      csrTrapPc <= pipeline.trapEpc;
      // mcause = (interrupt << XLEN-1) | cause. trapCause carries only the low
      // cause code (also used for delegation); the interrupt bit rides the
      // separate trapInterrupt signal.
      csrTrapCauseVal <=
          (pipeline.trapInterrupt.zeroExtend(xlen) << (xlen - 1)) |
              pipeline.trapCause.zeroExtend(xlen);
      csrTrapTval <= pipeline.trapTval;
      csrFpFlags <= pipeline.fpFlags;
      csrReturnActive <= committing & pipeline.isReturn;
      csrReturnFromM <= pipeline.returnLevel.eq(Const(3, width: 3));
      // minstret counts instructions that RETIRE. An instruction that takes a
      // trap, or a cycle in which an asynchronous interrupt is taken, does not
      // retire: the instruction runs again after the handler returns.
      csrRetire! <= committing & ~pipeline.trap;
      if (csrTrapToVS != null) {
        // exec already routed this trap to S (medeleg-delegated); upgrade to VS
        // when virtualized and hedeleg further delegates this cause.
        csrTrapToVS <=
            committing &
                pipeline.trap &
                virt! &
                pipeline.nextMode.eq(
                  Const(PrivilegeMode.supervisor.id, width: 3),
                ) &
                csrs.hedeleg![pipeline.trapCause];
      }
    } else {
      csrTrapActive <= Const(0);
      csrTrapTargetIsM <= Const(0);
      csrTrapPc <= Const(0, width: xlen);
      csrTrapCauseVal <= Const(0, width: xlen);
      csrTrapTval <= Const(0, width: xlen);
      csrReturnActive <= Const(0);
      csrReturnFromM <= Const(0);
    }

    // xRET PC/mode restore values (read combinationally from the CSR backdoor).
    final retPc = csrs == null
        ? pipeline.nextPc
        : mux<Logic>(
            csrReturnFromM,
            csrs.mepc,
            config.hasSupervisor ? csrs.sepc : Const(0, width: xlen),
          );
    final retMode = csrs == null
        ? pipeline.nextMode
        : mux<Logic>(
            csrReturnFromM,
            // MPP = mstatus[12:11]
            csrs.mstatus.slice(12, 11).zeroExtend(3),
            // SPP = sstatus[8] ? supervisor : user
            config.hasSupervisor
                ? mux<Logic>(
                    csrs.sstatus![8],
                    Const(PrivilegeMode.supervisor.id, width: 3),
                    Const(PrivilegeMode.user.id, width: 3),
                  )
                : Const(PrivilegeMode.machine.id, width: 3),
          );

    // V-bit restore on xRET: MRET enters virt iff MPP!=M and mstatus.MPV; an
    // HS-mode SRET (virt=0) enters the guest iff hstatus.SPV (a guest-mode SRET
    // keeps virt=1). Trap entry clears virt.
    final retVirt = (csrs == null || !config.hasHypervisor)
        ? Const(0)
        : mux<Logic>(
            csrReturnFromM,
            retMode.neq(Const(PrivilegeMode.machine.id, width: 3)) &
                csrs.mstatus[39],
            mux<Logic>(virt!, Const(1), csrs.hstatus![7]),
          );

    // VS-delegated trap vector (vstvec base, direct mode). The trap stays in
    // VS-mode (virt=1) and saves to vs* (handled in the CSR file).
    final vsTrapPc = (csrTrapToVS == null)
        ? Const(0, width: xlen)
        : (csrs!.vstvec! & ~Const(0x3, width: xlen));

    // The PC the committing instruction advances to (xRET restores from *epc,
    // everything else takes the pipeline's next PC). Used as dpc for single-step.
    final committedNextPc = mux<Logic>(
      pipeline.isReturn,
      retPc,
      (csrTrapToVS == null
          ? pipeline.nextPc
          : mux<Logic>(csrTrapToVS, vsTrapPc, pipeline.nextPc)),
    );

    if (config.rvfi && config.executionMode != ExecutionMode.inOrder) {
      for (final name in RvfiPort.names) {
        addOutput(name, width: RvfiPort.width(name, nret: 2, xlen: xlen)) <=
            pipeline.output(name);
      }
    } else if (config.rvfi) {
      final commit = ~interruptHold & pipeline.done & pipelineEnable;
      final interrupted = pipeline.trap & pipeline.trapInterrupt;
      final trace = rvfiTrace(
        clk: clk,
        reset: resetBranch(),
        xlen: xlen,
        commit: commit,
        retire: csrRetire == null
            ? commit & ~interrupted
            : csrRetire | (csrTrapActive & ~interrupted),
        trap: pipeline.trap,
        insn: pipeline.output('rvfi_insn'),
        mode: mode,
        pcRdata: pc,
        pcWdata: committedNextPc,
        rs1Addr: pipeline.output('rvfi_rs1'),
        rs2Addr: pipeline.output('rvfi_rs2'),
        rs1Take: pipeline.output('rvfiRs1Take'),
        rs1Data: pipeline.output('rvfiRs1Data'),
        rs2Take: pipeline.output('rvfiRs2Take'),
        rs2Data: pipeline.output('rvfiRs2Data'),
        rdEn: rdWrite.en,
        rdAddr: rdWrite.addr,
        rdData: rdWrite.data,
        readDone: pipeExecRead.en & pipeExecRead.done & pipeExecRead.valid,
        readAddr: pipeExecRead.addr,
        readData: pipeExecRead.data,
        writeDone: pipeExecWrite.en & pipeExecWrite.done & pipeExecWrite.valid,
        writeAddr: pipeExecWrite.addr,
        writeData: writeValue,
        writeLog2: writeLog2Size,
        seed: prfSeedModeIn,
      );
      for (final name in RvfiPort.names) {
        addOutput(name, width: RvfiPort.width(name, nret: 1, xlen: xlen)) <=
            trace[name]!;
      }
    }

    // dcsr.prv: the privilege the hart held when it entered Debug Mode. The
    // RISC-V debug spec requires it; River never wrote it, so it read its reset
    // value (3, machine) whatever the core was doing. mode[1:0] is already the
    // spec encoding (M=3, S=1, U=0).
    final dcsrPrv = withDebug
        ? mode.getRange(0, 2).zeroExtend(32).named('dcsrPrv')
        : Const(0, width: 32);

    // Core state machine. The normal (non-halted) advance body, captured so
    // debug-halt can gate it.
    final coreBody = <Conditional>[
      If(
        interruptHold & externalPending,
        then: [interruptHold < 0, pipelineEnable < 1, fence < 0],
      ),
      If(
        ~interruptHold,
        then: [
          // Commit exactly once: pipeline.done can stay asserted for several
          // drain cycles, but pipelineEnable is 1 only on the first done cycle.
          // Critical for xRET/trap where the commit mutates CSR state (mstatus
          // pop); a second fire would read the popped value and corrupt the mode.
          If(
            pipeline.done & pipelineEnable,
            then: [
              // On xRET, restore PC/mode from {m,s}epc/{m,s}status; the CSR
              // file pops the status stack in parallel. Otherwise advance
              // normally (doTrap already redirected nextPc to tvec).
              If(
                pipeline.isReturn,
                then: [
                  pc < retPc,
                  mode < retMode,
                  if (virt != null) virt < retVirt,
                ],
                orElse: [
                  // A trap delegated to VS-mode targets vstvec and STAYS
                  // virtualized; all other traps go to HS/M and clear virt.
                  pc <
                      (csrTrapToVS == null
                          ? pipeline.nextPc
                          : mux<Logic>(csrTrapToVS, vsTrapPc, pipeline.nextPc)),
                  mode < pipeline.nextMode,
                  if (virt != null)
                    virt <
                        mux<Logic>(
                          pipeline.trap,
                          csrTrapToVS ?? Const(0),
                          virt,
                        ),
                ],
              ),
              sp < pipeline.nextSp,
              interruptHold < pipeline.interruptHold,
              fence < pipeline.fence | pipeline.xlateFence,
              // Lockstep commits once then drops enable to force a re-fetch.
              // Speculative fetch keeps the pipeline enabled and self-sequences,
              // so the commit fires every `done` cycle (distinct instructions).
              if (!config.speculativeFetch) pipelineEnable < (keepNext ?? 0),
              // Single-step: this commit is the one stepped instruction; re-enter
              // Debug Mode at the next PC (cause 4) and freeze the pipeline.
              if (withDebug)
                If(
                  boundaryDebug
                      ? (stepping! | boundaryHaltRequest!)
                      : stepping!,
                  then: [
                    debugHalted! < 1,
                    pipelineEnable < 0,
                    debugDpc! < committedNextPc,
                    debugDcsr! <
                        (debugDcsr! & Const(0xFFFFFE3C, width: 32)) |
                            ((boundaryDebug
                                    ? mux<Logic>(
                                        boundaryHaltRequest!,
                                        Const(3 << 6, width: 32),
                                        Const(4 << 6, width: 32),
                                      )
                                    : Const(4 << 6, width: 32)) |
                                (boundaryDebug
                                    ? mux<Logic>(
                                        pipeline.isReturn,
                                        retMode,
                                        pipeline.nextMode,
                                      ).getRange(0, 2).zeroExtend(32)
                                    : dcsrPrv)),
                    stepping! < Const(0),
                    if (boundaryDebug) interruptHold < 0,
                  ],
                ),
            ],
          ),
          // Re-enable the pipeline once `done` drops (the next fetch is
          // underway); do not re-enable during the drain cycles.
          If(~pipeline.done, then: [pipelineEnable < 1, fence < 0]),
        ],
        orElse: [pipelineEnable < 0, fence < 0],
      ),
    ];

    // The debugger writes of dpc, dcsr and the triggers while halted.
    final haltedWrites = !withDebug
        ? <Conditional>[]
        : <Conditional>[
            // A debugger may rewrite dpc to redirect where we resume.
            If(
              input('debug_reg_write') & dbgIsDpc!,
              then: [debugDpc! < dbgRegWdata],
            ),
            // A debugger may write dcsr (ebreak/step/prv bits). debugver
            // (31:28) is read-only and cause (8:6) is hardware-set, so
            // force the former and preserve the latter on every write.
            If(
              input('debug_reg_write') & dbgIsDcsr!,
              then: [
                debugDcsr! <
                    (dbgRegWdata!.getRange(0, 32) &
                            Const(0x0FFFFE3F, width: 32)) |
                        Const(0x40000000, width: 32) |
                        (debugDcsr & Const(0x000001C0, width: 32)),
              ],
            ),
            // A debugger programs the hardware triggers. tselect picks
            // one. tdata1 is the mcontrol config with type forced to 2.
            // tdata2 is the match address.
            if (hasTriggers) ...[
              If(
                dbgTselWrite!,
                then: [tselect! < dbgRegWdata!.getRange(0, tselectW)],
              ),
              If(
                dbgTdata1Write!,
                then: [
                  for (var i = 0; i < debugTriggers; i++)
                    If(
                      tselect!.eq(i),
                      then: [
                        tdata1[i] <
                            (dbgRegWdata!.getRange(0, 32) &
                                    Const(0x0FFFFFFF, width: 32)) |
                                Const(2 << 28, width: 32),
                      ],
                    ),
                ],
              ),
              If(
                dbgTdata2Write!,
                then: [
                  for (var i = 0; i < debugTriggers; i++)
                    If(tselect!.eq(i), then: [tdata2[i] < dbgRegWdata!]),
                ],
              ),
            ],
          ];

    // The five stage pipeline commits each retire and each long op. It runs
    // with no stop between two of them, so enable stays high.
    final ebreakNow = ebreakDebug ?? Const(0);
    final fiveBody = !five
        ? <Conditional>[]
        : <Conditional>[
            pipelineEnable < 1,
            If(
              pipeline.done & ~ebreakNow,
              then: [
                If(
                  pipeline.isReturn,
                  then: [pc < retPc, mode < retMode],
                  orElse: [pc < pipeline.nextPc, mode < pipeline.nextMode],
                ),
                fence < pipeline.fence | pipeline.xlateFence,
              ],
              orElse: [fence < 0],
            ),
          ];
    // The long-op unit takes a halt with the pipeline drained and gives the
    // pc of the next op as dpc. The cause is a trigger, a halt request or a
    // step, in that order.
    final fiveTop = !five
        ? <Conditional>[]
        : !withDebug
        ? fiveBody
        : <Conditional>[
            If(
              debugHalted!,
              then: [
                pipelineEnable < 0,
                fence < 0,
                ...haltedWrites,
                If(
                  resumeReqIn! & ~haltReqIn!,
                  then: [
                    debugHalted < 0,
                    pc < debugDpc!,
                    stepping! < debugDcsr![2],
                  ],
                ),
              ],
              orElse: [
                ...fiveBody,
                If(
                  ebreakNow,
                  then: [
                    debugHalted < 1,
                    pipelineEnable < 0,
                    debugDpc < pipeline.trapEpc,
                    debugDcsr <
                        (debugDcsr & Const(0xFFFFFE3C, width: 32)) |
                            (Const(1 << 6, width: 32) | dcsrPrv),
                    stepping < Const(0),
                  ],
                ),
                If(
                  pipeline.output('halt_take'),
                  then: [
                    debugHalted < 1,
                    pipelineEnable < 0,
                    debugDpc < pipeline.output('dpc'),
                    debugDcsr <
                        (debugDcsr & Const(0xFFFFFE3C, width: 32)) |
                            (mux<Logic>(
                                  fiveTrigger ?? Const(0),
                                  Const(2 << 6, width: 32),
                                  mux<Logic>(
                                    boundaryHaltRequest!,
                                    Const(3 << 6, width: 32),
                                    Const(4 << 6, width: 32),
                                  ),
                                ) |
                                dcsrPrv),
                    stepping < Const(0),
                  ],
                ),
              ],
            ),
          ];

    Sequential(clk, [
      If(
        resetBranch(),
        then: [
          pipelineEnable < 0,
          pc < config.resetVector,
          sp < 0,
          // RISC-V resets to machine mode (PrivilegeMode.machine == 3). Tests
          // may override this to pre-position the core in S/U (resetPrivilege).
          mode < (resetPrivilege ?? PrivilegeMode.machine.id),
          if (virt != null) virt < 0,
          fence < 0,
          interruptHold < 0,
          if (withDebug) debugHalted! < 0,
          if (withDebug) stepping! < Const(0),
          // Trigger reset: type=2 (mcontrol), no control bits, no match addr.
          if (hasTriggers) tselect! < Const(0, width: tselectW),
          if (hasTriggers)
            for (var i = 0; i < debugTriggers; i++) ...[
              tdata1[i] < Const(2 << 28, width: 32),
              tdata2[i] < Const(0, width: config.mxlen.size),
            ],
          if (withDebug) debugDpc! < config.resetVector,
          // dcsr reset: debugver=4 (0.13.2), prv=3 (machine), cause=0.
          if (withDebug) debugDcsr! < Const(0x40000003, width: 32),
        ],
        orElse: five
            ? fiveTop
            : withDebug
            ? [
                // While halted, freeze the pipeline and hold the PC; resume on
                // the debugger's request. Otherwise enter debug mode at the
                // next instruction boundary on haltreq, latching dpc.
                If(
                  debugHalted!,
                  then: [
                    pipelineEnable < 0,
                    ...haltedWrites,
                    If(
                      boundaryDebug
                          ? (resumeReqIn! & ~haltReqIn!)
                          : resumeReqIn!,
                      then: [
                        debugHalted < 0,
                        pc < debugDpc,
                        // Arm single-step for this resume if dcsr.step is set.
                        stepping! < debugDcsr![2],
                      ],
                    ),
                  ],
                  orElse: [
                    If(
                      boundaryDebug
                          ? (boundaryHaltRequest! &
                                (~pipelineEnable | interruptHold))
                          : haltReqIn!,
                      then: [
                        debugHalted < 1,
                        if (boundaryDebug) interruptHold < 0,
                        pipelineEnable < 0,
                        debugDpc! < pc,
                        // Halt cause = 3 (haltreq); keep the other dcsr bits.
                        debugDcsr <
                            (debugDcsr & Const(0xFFFFFE3C, width: 32)) |
                                (Const(3 << 6, width: 32) | dcsrPrv),
                      ],
                      orElse: [
                        // A hardware execute trigger fires BEFORE its matched
                        // instruction runs: freeze at pc, cause = 2 (trigger).
                        // The ternary keeps debugTriggers==0 byte-identical.
                        hasTriggers
                            ? If(
                                triggerMatch!,
                                then: [
                                  debugHalted < 1,
                                  pipelineEnable < 0,
                                  debugDpc! < pc,
                                  debugDcsr <
                                      (debugDcsr &
                                              Const(0xFFFFFE3C, width: 32)) |
                                          (Const(2 << 6, width: 32) | dcsrPrv),
                                ],
                                orElse: [
                                  If(
                                    ebreakDebug!,
                                    then: [
                                      debugHalted < 1,
                                      pipelineEnable < 0,
                                      debugDpc! < pipeline.trapEpc,
                                      debugDcsr <
                                          (debugDcsr &
                                                  Const(
                                                    0xFFFFFE3C,
                                                    width: 32,
                                                  )) |
                                              (Const(1 << 6, width: 32) |
                                                  dcsrPrv),
                                    ],
                                    orElse: coreBody,
                                  ),
                                ],
                              )
                            : If(
                                ebreakDebug!,
                                then: [
                                  // ebreak entered Debug Mode: freeze at the
                                  // ebreak, latch pc into dpc, cause = 1.
                                  debugHalted < 1,
                                  pipelineEnable < 0,
                                  debugDpc! < pipeline.trapEpc,
                                  debugDcsr <
                                      (debugDcsr &
                                              Const(0xFFFFFE3C, width: 32)) |
                                          (Const(1 << 6, width: 32) | dcsrPrv),
                                ],
                                orElse: coreBody,
                              ),
                      ],
                    ),
                  ],
                ),
              ]
            : coreBody,
      ),
    ]);

    // Sticky witnesses for HOW the core entered user mode, so the probe gives a
    // diagnosis rather than a yes or no. Each sets once and never clears.
    // A separate sequential block: it adds no input to the core state machine's
    // condition cone, so it cannot perturb the timing of what it measures.
    if (userProbe && withDebug) {
      final fromMret = probeUserFromMret!;
      final fromSret = probeUserFromSret!;
      final fromTrap = probeUserFromTrap!;
      final userId = Const(PrivilegeMode.user.id, width: 3);
      final committingNow = (~interruptHold & pipeline.done & pipelineEnable)
          .named('probeCommitting');
      final retToUser = (committingNow & pipeline.isReturn & retMode.eq(userId))
          .named('probeRetToUser');
      Sequential(clk, [
        If(
          resetBranch(),
          then: [fromMret < 0, fromSret < 0, fromTrap < 0],
          orElse: [
            If(retToUser & csrReturnFromM, then: [fromMret < 1]),
            If(retToUser & ~csrReturnFromM, then: [fromSret < 1]),
            If(
              committingNow & ~pipeline.isReturn & pipeline.nextMode.eq(userId),
              then: [fromTrap < 1],
            ),
          ],
        ),
      ]);
    }

    // Expose the V-bit for observability (no behavioral effect until VS-mode /
    // two-stage translation consume it).
    if (virt != null) {
      addOutput('virt') <= virt;
    }
  }
}

// A cache on the legacy path is virtually indexed, so one way must fit in a
// page. The profile can ask for more, because the physical caches use it.
HarborL1iCacheConfig _pageWayI(HarborL1iCacheConfig c) =>
    c.size ~/ c.ways <= 4096
    ? c
    : HarborL1iCacheConfig(
        size: 4096 * c.ways,
        lineSize: c.lineSize,
        ways: c.ways,
        replacementPolicy: c.replacementPolicy,
        mshrEntries: c.mshrEntries,
        latencyCycles: c.latencyCycles,
      );

HarborL1dCacheConfig _pageWayD(HarborL1dCacheConfig c) =>
    c.size ~/ c.ways <= 4096
    ? c
    : HarborL1dCacheConfig(
        size: 4096 * c.ways,
        lineSize: c.lineSize,
        ways: c.ways,
        replacementPolicy: c.replacementPolicy,
        writePolicy: c.writePolicy,
        writeMissPolicy: c.writeMissPolicy,
        mshrEntries: c.mshrEntries,
        writeBufferEntries: c.writeBufferEntries,
        latencyCycles: c.latencyCycles,
      );

/// Turns one burst request of a cache in front of the MMU into one MMU
/// request for each beat. The MMU side has no bursts.
///
/// After the first beat the request stays up until the last beat, also when
/// the cache drops it on a flush, so the cache always gets every beat.
class _CacheBeats {
  late final Logic en;
  late final Logic addr;
  late final Logic last;

  _CacheBeats(
    String name,
    Logic clk,
    Logic reset,
    Logic memEn,
    Logic memAddr,
    Logic memLen,
    Logic done, {
    required int wordBytes,
  }) {
    final beat = Logic(name: '${name}Beat', width: memLen.width);
    final open = Logic(name: '${name}BurstOpen');
    last = beat.eq(memLen).named('${name}BeatLast');
    en = memEn | open;
    addr =
        memAddr + (beat.zeroExtend(memAddr.width) << (wordBytes.bitLength - 1));
    Sequential(clk, [
      If(
        reset,
        then: [beat < 0, open < 0],
        orElse: [
          If(
            done,
            then: [
              If(
                last,
                then: [beat < 0, open < 0],
                orElse: [beat < beat + 1, open < 1],
              ),
            ],
          ),
        ],
      ),
    ]);
  }
}
