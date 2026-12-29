import 'package:harbor/harbor.dart';
import '../../profiles.dart';
import '../../river_base.dart';

/// V1 core tier definitions.
///
/// Each tier fixes its ISA, supervisor/user support, pipeline personality
/// (execution mode + issue width), and cache geometry. These properties are not
/// overridable. To experiment with a different pipeline configuration, define
/// a new tier rather than punching a hole through an existing one.
class RiverCoreConfigV1 extends RiverCoreConfig {
  /// Fixed split L1 for the cache-bearing RC1 tiers: direct-mapped with
  /// single-word lines, so each miss is one paced memory read rather than a
  /// burst. Cache geometry is part of the core profile, not a board override.
  static HarborL1CacheConfig _rc1L1() =>
      HarborL1CacheConfig.split(iSize: 64, dSize: 256, ways: 1, lineSize: 8);

  /// Application-tier caches: 32 KiB of instructions and 32 KiB of data in
  /// block RAM, with 32 byte lines. A miss fills its line with one burst of
  /// four words.
  static HarborL1CacheConfig _rc1ApplicationL1() => HarborL1CacheConfig.split(
    iSize: 32768,
    dSize: 32768,
    ways: 1,
    lineSize: 32,
  );

  /// RC1.n - River Core V1 nano (RV32IC), in-order single-issue, MCU tier
  /// (e.g. iCESugar up5k). Lean and FPGA-friendly.
  RiverCoreConfigV1.nano({
    super.vendorId = 0,
    super.archId = riverArchId,
    super.hartId = 0,
    super.resetVector = 0,
    required super.mmu,
    required super.interrupts,
    required super.clock,
    int revision = 0,
  }) : super(
         impId: riverImpId(1, RiverCoreTier.nano, revision: revision),
         mxlen: RiscVMxlen.rv32,
         extensions: [rvC, rv32i],
         hasSupervisor: false,
         hasUser: false,
         type: RiverCoreType.mcu,
         executionMode: ExecutionMode.inOrder,
         issueWidth: IssueWidth.single,
         // MCU tier: no L1 cache, area-first. Microcode datapath (ROM + one
         // shared ALU) instead of the static per-instruction fabric: smaller
         // area, slower per instruction.
         microcodeMode: MicrocodeMode.full,
       );

  /// RC1.mi - River Core V1 micro (RV32IMAC_Zicsr_Zifencei), in-order
  /// single-issue, embedded general-purpose tier.
  RiverCoreConfigV1.micro({
    super.vendorId = 0,
    super.archId = riverArchId,
    super.hartId = 0,
    super.resetVector = 0,
    required super.mmu,
    required super.interrupts,
    required super.clock,
  }) : super(
         impId: riverImpId(1, RiverCoreTier.micro),
         mxlen: RiscVMxlen.rv32,
         extensions: [
           rvC,
           rvZicsr,
           rvZicntr,
           rvZifencei,
           rvM,
           rvA,
           rvPriv,
           rv32i,
         ],
         type: RiverCoreType.general,
         executionMode: ExecutionMode.inOrder,
         issueWidth: IssueWidth.single,
       );

  /// RC1.s - River Core V1 small (RV64IMAC_Zicsr_Zifencei), in-order
  /// single-issue, RV64 general-purpose tier.
  RiverCoreConfigV1.small({
    super.vendorId = 0,
    super.archId = riverArchId,
    super.hartId = 0,
    super.resetVector = 0,
    required super.mmu,
    required super.interrupts,
    required super.clock,
    super.regfileReadLatency,
  }) : super(
         impId: riverImpId(1, RiverCoreTier.small),
         l1cache: _rc1L1(),
         mxlen: RiscVMxlen.rv64,
         extensions: [
           rvC,
           rvZicsr,
           rvZicntr,
           rvZifencei,
           rvM,
           rvA,
           rvPriv,
           rv64i,
           rv32i,
         ],
         type: RiverCoreType.general,
         executionMode: ExecutionMode.inOrder,
         issueWidth: IssueWidth.single,
         // Split L1 (see [_rc1L1]) is part of this tier: single-word fills mean
         // DRAM sees only paced reads, a correctness lever on creek's DDR PHY,
         // not just a perf choice. Microcode datapath (shared ALU) over the
         // static fabric: ~12k vs ~21k LUT on small FPGAs.
         microcodeMode: MicrocodeMode.full,
         // Decode 2 pattern-ROM entries/cycle: halves the decode pattern-scan
         // (the biggest per-instruction cost) for a couple of comparators of
         // area, staying fully microcoded + patchable. Bigger tiers scale up.
         microcodeDecodeLanes: 2,
       );

  /// RC1.f - River Core V1 full (RV64GC_Zicsr_Zifencei), in-order single-issue,
  /// the RV64 application tier with hardware floating point (G = IMAFD). It has
  /// the same scalar personality as [small] and adds F/D. See docs/core/design.md.
  RiverCoreConfigV1.full({
    int vendorId = 0,
    int archId = riverArchId,
    int hartId = 0,
    int resetVector = 0,
    required HarborMmuConfig mmu,
    required List<InterruptController> interrupts,
    required HarborClockConfig clock,
    int? regfileReadLatency,
    bool aia = false,
  }) : this._full(
         vendorId: vendorId,
         archId: archId,
         hartId: hartId,
         resetVector: resetVector,
         mmu: mmu,
         interrupts: interrupts,
         clock: clock,
         regfileReadLatency: regfileReadLatency,
         aia: aia,
         stages: RiverPipelineStages.single,
         branchTargetBuffer: false,
         returnAddressStack: false,
       );

  /// rc1-f with a pipelined integer path. The rc1-f preset of genip uses
  /// [RiverPipelineStages.five]. [full] is the serial microcode form.
  RiverCoreConfigV1.fullPipelined({
    int vendorId = 0,
    int archId = riverArchId,
    int hartId = 0,
    int resetVector = 0,
    required HarborMmuConfig mmu,
    required List<InterruptController> interrupts,
    required HarborClockConfig clock,
    int? regfileReadLatency,
    RiverPipelineStages stages = RiverPipelineStages.five,
    bool aia = false,
    bool branchTargetBuffer = true,
    bool returnAddressStack = true,
  }) : this._full(
         vendorId: vendorId,
         archId: archId,
         hartId: hartId,
         resetVector: resetVector,
         mmu: mmu,
         interrupts: interrupts,
         clock: clock,
         regfileReadLatency: regfileReadLatency,
         aia: aia,
         stages: stages,
         branchTargetBuffer: branchTargetBuffer,
         returnAddressStack: returnAddressStack,
       );

  RiverCoreConfigV1._full({
    super.vendorId = 0,
    super.archId = riverArchId,
    super.hartId = 0,
    super.resetVector = 0,
    required super.mmu,
    required super.interrupts,
    required super.clock,
    super.regfileReadLatency,
    required RiverPipelineStages stages,
    // Add the AIA CSRs for an IMSIC (Smaia and Ssaia). They use the IMSIC CSR
    // port of the core, which a SoC with no IMSIC ties off so that the
    // accesses trap.
    bool aia = false,
    required super.branchTargetBuffer,
    required super.returnAddressStack,
  }) : super(
         pipelineStages: stages,
         impId: riverImpId(1, RiverCoreTier.full),
         l1cache: _rc1ApplicationL1(),
         mxlen: RiscVMxlen.rv64,
         extensions: [
           rvC,
           rvZicsr,
           // cycle, time and instret all exist, so the hart has Zicntr.
           // Under ACPI an OS implies nothing, so a counter the device tree
           // does not name is a counter userspace cannot use.
           rvZicntr,
           rvZifencei,
           rvM,
           rvA,
           rvF,
           rvD,
           // c.fld/c.fsd/c.fldsp/c.fsdsp. They belong to C only when D is
           // present, so they are a separate extension (see rvZcd).
           rvZcd,
           rvPriv,
           // Supervisor timer compare. Without it every supervisor tick is an
           // SBI call into firmware plus a relay trap back, which costs more
           // than the tick period on this core and starves forward progress.
           rvSstc,
           if (aia) ...[rvSmaia, rvSsaia],
           rv64i,
           rv32i,
         ],
         type: RiverCoreType.general,
         executionMode: ExecutionMode.inOrder,
         issueWidth: IssueWidth.single,
         // Four performance counters on rc1-f, which is enough to watch the
         // instruction and data cache misses next to the cycles each one
         // costs. The five stage build has eight, so two runs give all the
         // pipeline events.
         hpmCounters: stages == RiverPipelineStages.single ? 4 : 8,
         // Same scalar personality as [small] (+ F/D), with larger fixed
         // L1 caches and the same microcode datapath: the shared
         // ALU keeps area near ~12k (+ FPU) instead of the ~21k-LUT static
         // fabric, and it lets yosys synthesize (the static exec unit's giant
         // FSM does not converge). The decoder is logic, which takes two cycles
         // where the ROM search takes five.
         microcodeMode: MicrocodeMode.execOnly,
         // Read the next micro-op row while the current one executes. Each
         // step otherwise costs three cycles (enable low, wait, work), which
         // measures as 15 of the 31 cycles an addi takes.
         microcodePrefetch: true,
         // No operation has more than 10 rows.
         microcodeSlotRows: 16,
         microcodeEndInRow: true,
         microcodeStepBits: true,
         microcodeAluBits: true,
         decodedBuffer: true,
         branchPredictor: BranchPredictor.btfn,
         fetchAhead: true,
         fastRestart: true,
         // Linux user programs touch many pages. With one entry, most cache
         // misses also walk the page table.
         fetchTlbEntries: 8,
         dataTlbEntries: 16,
         // Linux gives each process an address space identifier. With the
         // tags a process switch keeps the translations.
         tlbAsid: true,
         walkDataCache: true,
         postedStores: true,
         isolateOrdinaryFence: true,
       );

  /// RC1.ma - River Core V1 macro (RV64GC_Zba_Zbb_Zbs): out-of-order,
  /// dual-issue RV64GC, the big-chip superscalar tier (docs/core/design.md).
  /// Uses backward-taken/forward-not-taken branch prediction.
  /// The CompressedFetchBuffer + InstructionAligner co-dispatch two
  /// variable-length instructions per cycle; the static decoder handles RVC.
  RiverCoreConfigV1.macro({
    super.vendorId = 0,
    super.archId = riverArchId,
    super.hartId = 0,
    super.resetVector = 0,
    required super.mmu,
    required super.interrupts,
    required super.clock,
  }) : super(
         impId: riverImpId(1, RiverCoreTier.macro),
         l1cache: _rc1ApplicationL1(),
         mxlen: RiscVMxlen.rv64,
         // Base ISA first: the OoO static decoder takes the first matching
         // pattern, and Zba/Zbb/Zbs share OP-IMM/OP opcodes with the base ALU
         // ops, so base-first gives plain add/addi decode priority.
         extensions: [
           rv64i,
           rv32i,
           rvC,
           rvZicsr,
           rvZicntr,
           rvZifencei,
           rvM,
           rvA,
           rvPriv,
           rvF,
           rvD,
           // c.fld/c.fsd/c.fldsp/c.fsdsp (see rvZcd).
           rvZcd,
           rvZba,
           rvZbb,
           rvZbs,
         ],
         type: RiverCoreType.general,
         // This tier is meant to be microcoded like [full], differing only by
         // being superscalar and out of order. It is not yet: adding
         // `microcodeMode: MicrocodeMode.full` here elaborates but decodes
         // wrong, and cjalr_link_test's rc1-ma case returns a link register of
         // 0 instead of 153. pipeline.dart also consumes the exec ROM port
         // only under `if (!useOoO)`, so out-of-order issue has no microcoded
         // execution path at all. Both need building before this tier can
         // carry the ROM.
         executionMode: ExecutionMode.outOfOrder,
         speculativeFetch: true,
         branchPredictor: BranchPredictor.btfn,
         issueWidth: IssueWidth.dual,
         // The fixed application-tier I-cache runs dual-port (both fetch
         // lanes), wired from issueWidth.
       );
}
