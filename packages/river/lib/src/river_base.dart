import 'package:harbor/harbor.dart';

enum IcsVersion { v1 }

enum RiverCoreType {
  mcu(hasCsrs: true),
  general(hasCsrs: true);

  const RiverCoreType({required this.hasCsrs});

  final bool hasCsrs;
}

enum MicrocodePipelineMode { inParallel, standalone, none }

enum MicrocodeMode {
  none(),
  parallelDecode(
    onDecoder: MicrocodePipelineMode.inParallel,
    onExec: MicrocodePipelineMode.standalone,
  ),
  parallelExec(
    onDecoder: MicrocodePipelineMode.standalone,
    onExec: MicrocodePipelineMode.inParallel,
  ),
  fullParallel(
    onDecoder: MicrocodePipelineMode.inParallel,
    onExec: MicrocodePipelineMode.inParallel,
  ),
  full(
    onDecoder: MicrocodePipelineMode.standalone,
    onExec: MicrocodePipelineMode.standalone,
  ),

  /// Decode in logic in one step and execute from the microcode ROM.
  execOnly(onExec: MicrocodePipelineMode.standalone);

  const MicrocodeMode({
    this.onDecoder = MicrocodePipelineMode.none,
    this.onExec = MicrocodePipelineMode.none,
  });

  final MicrocodePipelineMode onDecoder;
  final MicrocodePipelineMode onExec;
}

enum ExecutionMode { inOrder, outOfOrder }

/// Depth of the integer pipeline. `single` is the microcoded path with no
/// overlap between instructions.
enum RiverPipelineStages { single, double, three, five }

/// Number of instructions the front-end issues per cycle. `dual` requires
/// [ExecutionMode.outOfOrder]: only the OoO backend's ROB and issue queue are
/// built 2-wide.
enum IssueWidth {
  single(1),
  dual(2);

  final int lanes;
  const IssueWidth(this.lanes);
}

/// Branch-prediction scheme for the speculative OoO front-end. A predicted-taken
/// branch redirects fetch at rename, so only a misprediction (caught at execute)
/// flushes. `none` is the baseline: predict not-taken, redirect at commit.
enum BranchPredictor {
  /// No prediction: every taken branch/jump redirects at commit (a full flush).
  none,

  /// Static backward-taken / forward-not-taken: conditional branches with a
  /// negative displacement (loop back-edges) are predicted taken; forward ones
  /// not-taken. JAL is always taken. No stored state. Cheap, good for loops.
  btfn,

  /// Bimodal: a table of 2-bit saturating counters indexed by branch PC,
  /// updated at branch resolution. Learns per-branch bias.
  bimodal,
}

/// Load-store queue scheme for the OoO core. `none` writes stores to the bus at
/// execute (out of program order, a memory-ordering gap). Each non-`none` level
/// buffers stores and drains them in program order at commit, adding more
/// aggressive load handling on top.
enum LoadStoreQueue {
  /// No queue: a store drives the bus as soon as it issues from the IQ (current
  /// behavior, kept for back-compat). Loads read the bus directly.
  none,

  /// Buffer stores; the architectural write happens at commit, in program order.
  /// A load that has any older store still in flight stalls until it drains, no
  /// forwarding. Fixes store ordering with the least machinery.
  storeQueue,

  /// As [storeQueue], plus store→load forwarding: a load takes its value from the
  /// youngest older store to the same address when that store's data is ready.
  /// Loads issue conservatively, they stall only when an older store's address
  /// is still unknown (can't be disambiguated), never speculating past it.
  forwarding,

  /// As [forwarding], but loads issue speculatively even past unknown-address
  /// stores. A load queue records executed loads; when an older store later
  /// resolves its address and aliases a younger already-executed load, that load
  /// (and everything younger) is squashed and replayed via the ROB redirect path.
  speculative,
}

enum PrivilegeMode {
  machine(3),
  supervisor(1),
  user(0);

  const PrivilegeMode(this.id);

  final int id;

  static PrivilegeMode? find(int id) {
    for (final mode in PrivilegeMode.values) {
      if (mode.id == id) return mode;
    }
    return null;
  }
}

enum Trap {
  instructionMisaligned(0, false),
  instructionAccessFault(1, false),
  illegal(2, false),
  breakpoint(3, false),
  misalignedLoad(4, false),
  loadAccess(5, false),
  misalignedStore(6, false),
  storeAccess(7, false),
  ecallU(8, false),
  ecallS(9, false),
  ecallVS(10, false),
  ecallM(11, false),
  instructionPageFault(12, false),
  loadPageFault(13, false),
  storePageFault(15, false),
  // Hypervisor (H) extension synchronous causes.
  instructionGuestPageFault(20, false),
  loadGuestPageFault(21, false),
  virtualInstruction(22, false),
  storeGuestPageFault(23, false),
  userSoftware(0, true),
  supervisorSoftware(1, true),
  machineSoftware(3, true),
  userTimer(4, true),
  supervisorTimer(5, true),
  machineTimer(7, true),
  userExternal(8, true),
  supervisorExternal(9, true),
  machineExternal(11, true);

  final int causeCode;
  final bool interrupt;

  const Trap(this.causeCode, this.interrupt);

  int cause(int xlen) => (interrupt ? (1 << (xlen - 1)) : 0) | causeCode;
}

class InterruptLine {
  final int irq;
  final String source;
  final String target;

  const InterruptLine({
    required this.irq,
    required this.source,
    required this.target,
  });

  @override
  String toString() =>
      'InterruptLine(irq: $irq, source: $source, target: $target)';
}

class InterruptController {
  final String name;
  final int baseAddr;
  final List<InterruptLine> lines;

  const InterruptController({
    required this.name,
    required this.baseAddr,
    required this.lines,
  });

  @override
  String toString() =>
      'InterruptController(name: $name, baseAddr: $baseAddr, lines: $lines)';
}

/// River's allocated RISC-V architecture ID (`marchid`), from the official
/// registry: https://github.com/riscv/riscv-isa-manual/blob/main/marchid.md
/// (River, entry 49). This is the default [RiverCoreConfig.archId].
const int riverArchId = 49;

/// The tiers of a River core version, in size order. A new tier goes at the
/// end, so the `mimpid` of each tier stays the same.
enum RiverCoreTier { nano, micro, small, full, macro }

/// The `mimpid` value of a River core: the core version in bits 23:16, the
/// tier in bits 15:8 and the revision in bits 7:0. RC1.f is 0x00010400.
int riverImpId(int version, RiverCoreTier tier, {int revision = 0}) {
  if (version < 1 || version > 0xFF) {
    throw ArgumentError.value(version, 'version', 'must be 1 to 255');
  }
  if (revision < 0 || revision > 0xFF) {
    throw ArgumentError.value(revision, 'revision', 'must be 0 to 255');
  }
  return version << 16 | (tier.index + 1) << 8 | revision;
}

class RiverCoreConfig {
  final int vendorId;

  /// RISC-V `marchid` value. Defaults to [riverArchId] (River's registered
  /// architecture ID); override only for a non-River derivative.
  final int archId;
  final int impId;
  final int hartId;
  final int resetVector;
  final RiscVMxlen mxlen;
  final HarborClockConfig clock;
  final List<RiscVExtension> extensions;
  final List<InterruptController> interrupts;
  final HarborMmuConfig mmu;
  final MicrocodeMode microcodeMode;

  /// Number of microcode-decode LANES: how many decode-pattern ROM entries the
  /// dynamic decoder reads + compares against the instruction PER CYCLE. The
  /// decoder's pattern search is O(patterns/lanes) cycles, so `lanes` trades a
  /// few comparators of area for a proportionally shorter decode (the pattern
  /// scan is the dominant per-instruction cost on the microcode datapath). 1 =
  /// the plain one-per-cycle linear scan. Larger cores set more lanes; the ROM
  /// stays ROM-driven and runtime-patchable either way. No effect unless
  /// [microcodeMode] uses a standalone (ROM-scanning) decoder.
  final int microcodeDecodeLanes;

  /// Read the exec microcode ROM a step ahead of the sequencer, so a micro-op
  /// executes in the cycle its row arrives instead of waiting a fresh request
  /// and handshake per step. Without it each step costs three cycles: one with
  /// the ROM enable low, one waiting for the row, one doing the work. No effect
  /// unless [microcodeMode] runs the exec unit from the ROM.
  final bool microcodePrefetch;

  /// The rows each operation has in the exec microcode ROM, a power of two,
  /// or null for a ROM with no gaps. With a value the row address is the
  /// operation index joined with the step, with no adder.
  final int? microcodeSlotRows;

  /// End an instruction in the step of its last microcode row, and give a
  /// step to the next sequential instruction no row. For the exec unit that
  /// runs from the ROM with [microcodePrefetch].
  final bool microcodeEndInRow;

  /// Give each microcode row bits that say what the row waits for, so the
  /// sequencer finds the end of a step from those bits and from ready
  /// flags. Needs [microcodeEndInRow].
  final bool microcodeStepBits;

  /// Give each Alu row of the microcode its own bits for the selects of the
  /// ALU, so the ALU does not decode the function field. Needs
  /// [microcodeStepBits].
  final bool microcodeAluBits;

  /// Hold the next sequential instruction, fetched and decoded, in registers
  /// while the current one executes. For the in-order core with
  /// [fetchAhead], [fastRestart] and [microcodeAluBits].
  final bool decodedBuffer;

  /// Keep the last fetched word and read the next word while the instruction
  /// executes, so a sequential fetch needs no memory read. For an in-order
  /// core without [speculativeFetch].
  final bool fetchAhead;

  /// Entries of the translation caches in the MMU for instruction fetches
  /// and for data. Each must be a power of two.
  final int fetchTlbEntries;
  final int dataTlbEntries;

  /// Tag each entry of the translation caches with the address space
  /// identifier of satp. A satp write that changes the identifier then keeps
  /// the entries. For RV64 with the caches behind the MMU.
  final bool tlbAsid;

  /// Let the page table walker read table entries through the data cache.
  /// For a core with the caches behind the MMU.
  final bool walkDataCache;

  /// Let a store to memory finish when it starts on the bus, so the core does
  /// not wait for the answer. For a core with the caches behind the MMU.
  final bool postedStores;

  /// Enable the next instruction one cycle after a commit. Without it the core
  /// waits two more cycles for the done flag of the pipeline to fall. For an
  /// in-order core without [speculativeFetch].
  final bool fastRestart;

  /// Look up the fetch address in a branch target buffer, so a predicted
  /// taken jump changes the next fetch with no bubble. For the five stage
  /// in-order pipeline.
  final bool branchTargetBuffer;

  /// Keep the return addresses of calls on a stack, for the returns that
  /// the [branchTargetBuffer] predicts.
  final bool returnAddressStack;

  final ExecutionMode executionMode;
  final IssueWidth issueWidth;
  final RiverPipelineStages pipelineStages;

  /// Number of instructions retired (committed) per cycle. Independent of
  /// [issueWidth] so a config can enable dual-commit (a second register write
  /// port draining backlog after a multi-cycle op) without dual-dispatch, or
  /// vice versa. Defaults to [issueWidth]. Dual commit requires OoO.
  final IssueWidth commitWidth;

  /// Depth of the per-bank register-file write buffer. 0 (the default) means no
  /// buffer: a same-bank commit collision stalls the younger write one cycle.
  /// A depth >0 absorbs collisions into a FIFO (drained one/cycle, with read
  /// bypass) so commit doesn't stall until the buffer fills. Only meaningful
  /// when [commitWidth] is dual (a single write port never collides).
  final int writeBufferDepth;

  /// Register-file read latency in cycles, or null to derive from the target
  /// (1 for an ECP5 posedge-EBR build, 0 otherwise). A registered full-cycle
  /// read keeps the regfile off the combinational ALU path so timing closes on
  /// FPGAs with block-RAM register files, at the cost of one cycle per operand
  /// read (the operand-read handshake absorbs it). Set explicitly to exercise
  /// the +1 read pipeline in simulation with the flop register file (the EBR is
  /// a blackbox with no sim model).
  final int? regfileReadLatency;

  /// Whether the OoO front-end fetches speculatively. False (default) is
  /// lockstep: the fetch PC advances only at commit, one instruction in flight
  /// end-to-end (no overlap, dual-issue cannot fire). True advances fetch every
  /// cycle, with ROB/IQ overlap and branch/exception redirect + flush. Requires
  /// the OoO backend.
  final bool speculativeFetch;

  /// Use the pipelined PREFETCH fetcher: fetches one instruction ahead into a
  /// buffer so fetch latency overlaps decode/rename/alloc. Single-issue,
  /// non-compressed, speculative OoO only for now. Default false (classic
  /// FetchUnit).
  final bool prefetchFetch;

  /// Prefetch instruction-FIFO depth (power of two >= 2). A deeper buffer hides
  /// longer/burstier fetch stalls (e.g. icache line-fill misses): the consumer
  /// drains the buffer while the next line fills. Only meaningful with
  /// prefetchFetch=true. Default 2 (prefetch-one-ahead).
  final int prefetchDepth;

  /// Maximum instruction-fetch reads kept in flight at once (>= 1). Hides fetch
  /// latency: responses arrive every cycle in steady state instead of every
  /// `latency` cycles, keeping the prefetch FIFO full. 1 (default) is classic
  /// single-outstanding. Only meaningful with prefetchFetch=true, and only speeds
  /// up when the downstream fetch port services multiple outstanding reads.
  final int fetchOutstanding;

  /// Branch-prediction scheme (speculative OoO front-end only). Cuts the
  /// per-branch redirect/flush penalty to just mispredictions.
  final BranchPredictor branchPredictor;

  /// Load-store queue scheme (OoO only). `none` (default) keeps the legacy
  /// store-at-execute path; the other levels buffer stores and drain them in
  /// program order at commit. See [LoadStoreQueue].
  final LoadStoreQueue loadStoreQueue;

  /// Reorder-buffer depth (entries). Must be a power of two. Defaults to 64.
  final int robDepth;

  /// Store-queue depth (entries), used when [loadStoreQueue] != none. Must be a
  /// power of two. Defaults to 8.
  final int storeQueueDepth;

  /// Load-queue depth (entries), used when [loadStoreQueue] == speculative. Must
  /// be a power of two. Defaults to 8.
  final int loadQueueDepth;

  final HarborL1CacheConfig? l1cache;
  final bool hasSupervisor;
  final bool hasUser;
  final RiverCoreType type;
  final IcsVersion? icsVersion;
  final int threads;

  /// Vector register width in bits (the V extension's VLEN). Only meaningful
  /// when the V extension is present; 128 is the RVA23 minimum.
  final int vlen;

  /// Keep the noncoherent-DMA D-cache flush for ordinary FENCE while avoiding
  /// unrelated I-cache/TLB invalidation. Enabled only by the Delta RC1.f tier.
  final bool isolateOrdinaryFence;

  /// How many performance counters to build, as mhpmcounter3 upwards.
  ///
  /// Counters above this many read as zero, so software can probe the whole
  /// mhpmcounter3 to mhpmcounter31 range without a trap. Each counter that
  /// exists selects its event through the matching mhpmevent CSR. See
  /// [RiscVHpmEvent] for the events.
  final int hpmCounters;

  /// Build the riscv-formal RVFI retire trace as outputs of the core. The
  /// in-order core reports one instruction a cycle, the out-of-order core two.
  final bool rvfi;

  RiverCoreConfig({
    this.vendorId = 0,
    this.archId = riverArchId,
    this.impId = 0,
    this.hartId = 0,
    this.resetVector = 0,
    required this.clock,
    required this.mxlen,
    required List<RiscVExtension> extensions,
    required this.interrupts,
    required this.mmu,
    this.microcodeMode = MicrocodeMode.none,
    this.microcodeDecodeLanes = 1,
    this.microcodePrefetch = false,
    this.microcodeSlotRows,
    this.microcodeEndInRow = false,
    this.microcodeStepBits = false,
    this.microcodeAluBits = false,
    this.decodedBuffer = false,
    this.fetchAhead = false,
    this.fetchTlbEntries = 1,
    this.dataTlbEntries = 1,
    this.tlbAsid = false,
    this.walkDataCache = false,
    this.postedStores = false,
    this.fastRestart = false,
    this.branchTargetBuffer = false,
    this.returnAddressStack = false,
    this.executionMode = ExecutionMode.inOrder,
    this.issueWidth = IssueWidth.single,
    this.pipelineStages = RiverPipelineStages.single,
    IssueWidth? commitWidth,
    this.writeBufferDepth = 0,
    this.regfileReadLatency,
    this.speculativeFetch = false,
    this.prefetchFetch = false,
    this.prefetchDepth = 2,
    this.fetchOutstanding = 1,
    this.branchPredictor = BranchPredictor.none,
    this.loadStoreQueue = LoadStoreQueue.none,
    this.robDepth = 64,
    this.storeQueueDepth = 8,
    this.loadQueueDepth = 8,
    this.l1cache,
    this.hasSupervisor = true,
    this.hasUser = true,
    required this.type,
    this.icsVersion,
    this.threads = 1,
    this.vlen = 128,
    this.isolateOrdinaryFence = false,
    this.hpmCounters = 0,
    this.rvfi = false,
  }) : commitWidth = commitWidth ?? issueWidth,
       extensions = _withZihpm(extensions, hpmCounters) {
    // Each counter costs a full xlen accumulator plus an event mux, so the
    // count is fixed per tier and the spec caps it at 29.
    if (hpmCounters < 0 || hpmCounters > 29) {
      throw ArgumentError(
        'hpmCounters must be between 0 and 29 (got $hpmCounters).',
      );
    }
    // VLEN must be a power of two and at least 128 (the RVA23 minimum) so that
    // configs always produce spec builds.
    if (vlen < 128 || (vlen & (vlen - 1)) != 0) {
      throw ArgumentError('vlen must be a power of two >= 128 (got $vlen).');
    }
    // Dual-issue requires the OoO backend (only the ROB / issue queue are
    // built 2-wide). An in-order dual-issue front-end is not supported.
    if (issueWidth == IssueWidth.dual &&
        executionMode != ExecutionMode.outOfOrder) {
      throw ArgumentError(
        'issueWidth=$issueWidth requires executionMode=outOfOrder '
        '(got executionMode=$executionMode).',
      );
    }
    // Dual-DISPATCH (two fetch/decode/rename lanes) needs the speculative
    // front-end (lane coordination relies on self-sequencing fetch + redirect).
    // Compressed instructions are supported: CompressedFetchBuffer aligns the
    // two lanes from one stream window (lane 1 at lane 0 + size0, not fixed +4).
    if (issueWidth == IssueWidth.dual && !speculativeFetch) {
      throw ArgumentError('issueWidth=dual requires speculativeFetch=true.');
    }
    // Dual dispatch cannot run a ROM-scanning decoder yet. Lane 1 is always a
    // static decoder, so a microcoded lane 0 takes many cycles per instruction
    // against lane 1's one, the lanes lose step, and the core decodes wrong
    // rather than failing: cjalr_link_test's rc1-ma case returns a link
    // register of 0 instead of 153. Lane 1 needs its own decode ROM port, or
    // the mixed-decoder path (plumbed as useMixedDecoders, never implemented).
    if (issueWidth == IssueWidth.dual &&
        microcodeMode.onDecoder != MicrocodePipelineMode.none) {
      throw ArgumentError(
        'issueWidth=dual cannot use a microcoded decoder yet '
        '(got microcodeMode=$microcodeMode).',
      );
    }
    // Branch prediction redirects the fetch stream speculatively. The
    // speculative front end supports it, and the decoded buffer supports BTFN.
    if (branchPredictor != BranchPredictor.none &&
        !speculativeFetch &&
        !(decodedBuffer && branchPredictor == BranchPredictor.btfn)) {
      throw ArgumentError(
        'branchPredictor=$branchPredictor requires speculativeFetch=true.',
      );
    }
    // The load-store queue (buffering stores until commit, forwarding, replay)
    // is built only on the OoO backend, and only the speculative front-end has
    // out-of-order memory to manage, lockstep executes one memory op at a time,
    // already in program order.
    if (loadStoreQueue != LoadStoreQueue.none &&
        executionMode != ExecutionMode.outOfOrder) {
      throw ArgumentError(
        'loadStoreQueue=$loadStoreQueue requires executionMode=outOfOrder '
        '(got executionMode=$executionMode).',
      );
    }
    if (loadStoreQueue != LoadStoreQueue.none && !speculativeFetch) {
      throw ArgumentError(
        'loadStoreQueue=$loadStoreQueue requires speculativeFetch=true.',
      );
    }
    // The prefetch fetcher self-sequences (needs the speculative front-end) and
    // currently supports only single-issue, fixed-width (non-compressed) fetch.
    if (fastRestart && speculativeFetch) {
      throw ArgumentError('fastRestart needs speculativeFetch=false.');
    }
    if (fetchAhead && speculativeFetch) {
      throw ArgumentError('fetchAhead needs speculativeFetch=false.');
    }
    if (prefetchFetch && !speculativeFetch) {
      throw ArgumentError('prefetchFetch=true requires speculativeFetch=true.');
    }
    if (prefetchFetch && issueWidth == IssueWidth.dual) {
      throw ArgumentError(
        'prefetchFetch=true does not yet support issueWidth=dual.',
      );
    }
    if (prefetchFetch && extensions.any((e) => e.name == 'C')) {
      throw ArgumentError(
        'prefetchFetch=true does not yet support the compressed (C) extension.',
      );
    }
    if (prefetchDepth < 2 || (prefetchDepth & (prefetchDepth - 1)) != 0) {
      throw ArgumentError(
        'prefetchDepth must be a power of two >= 2 (got $prefetchDepth).',
      );
    }
    if (fetchOutstanding < 1) {
      throw ArgumentError(
        'fetchOutstanding must be >= 1 (got $fetchOutstanding).',
      );
    }
    if (fetchOutstanding > 1 && !prefetchFetch) {
      throw ArgumentError('fetchOutstanding > 1 requires prefetchFetch=true.');
    }
    // The prefetch FIFO must hold every in-flight response plus one delivered
    // entry, so it cannot be smaller than fetchOutstanding + 1.
    if (fetchOutstanding > 1 && prefetchDepth < fetchOutstanding + 1) {
      throw ArgumentError(
        'prefetchDepth ($prefetchDepth) must be >= fetchOutstanding + 1 '
        '(${fetchOutstanding + 1}) when fetchOutstanding > 1, so every '
        'outstanding response can be buffered.',
      );
    }
    // Queue depths must be powers of two (the head/tail pointers wrap with a
    // simple mask).
    if (robDepth < 2 || (robDepth & (robDepth - 1)) != 0) {
      throw ArgumentError(
        'robDepth must be a power of two >= 2 (got $robDepth).',
      );
    }
    if (storeQueueDepth < 2 || (storeQueueDepth & (storeQueueDepth - 1)) != 0) {
      throw ArgumentError(
        'storeQueueDepth must be a power of two >= 2 (got $storeQueueDepth).',
      );
    }
    if (loadQueueDepth < 2 || (loadQueueDepth & (loadQueueDepth - 1)) != 0) {
      throw ArgumentError(
        'loadQueueDepth must be a power of two >= 2 (got $loadQueueDepth).',
      );
    }
    // Dual-commit (a second register write port + the OoO commit stage's
    // slot-1 path) is likewise only built for the OoO backend.
    if (commitWidth == IssueWidth.dual &&
        executionMode != ExecutionMode.outOfOrder) {
      throw ArgumentError(
        'commitWidth=$commitWidth requires executionMode=outOfOrder '
        '(got executionMode=$executionMode).',
      );
    }
    if (writeBufferDepth < 0) {
      throw ArgumentError(
        'writeBufferDepth must be >= 0 (got $writeBufferDepth).',
      );
    }
    if (speculativeFetch && executionMode != ExecutionMode.outOfOrder) {
      throw ArgumentError(
        'speculativeFetch requires executionMode=outOfOrder '
        '(got executionMode=$executionMode).',
      );
    }
    if (pipelineStages != RiverPipelineStages.single &&
        (executionMode != ExecutionMode.inOrder ||
            issueWidth != IssueWidth.single ||
            microcodeMode == MicrocodeMode.none)) {
      throw ArgumentError(
        'pipelineStages needs an in-order single-issue core with microcode',
      );
    }
    if (branchTargetBuffer && pipelineStages == RiverPipelineStages.single) {
      throw ArgumentError('branchTargetBuffer needs the five stage pipeline');
    }
    // No test covers a guest fetch with the predictor.
    if (branchTargetBuffer && hasHypervisor) {
      throw ArgumentError(
        'branchTargetBuffer does not support the H extension',
      );
    }
    if (returnAddressStack && !branchTargetBuffer) {
      throw ArgumentError('returnAddressStack needs branchTargetBuffer');
    }
    if (threads < 1) {
      throw ArgumentError('threads must be >= 1 (got $threads).');
    }
    // The Hypervisor extension virtualizes supervisor mode, so it cannot be
    // present without supervisor support.
    if (hasHypervisor && !hasSupervisor) {
      throw ArgumentError('the H extension requires hasSupervisor=true.');
    }
  }

  RiverCoreConfig copyWith({
    bool? rvfi,
    bool? decodedBuffer,
    BranchPredictor? branchPredictor,
    bool? branchTargetBuffer,
    bool? returnAddressStack,
  }) => RiverCoreConfig(
    vendorId: vendorId,
    archId: archId,
    impId: impId,
    hartId: hartId,
    resetVector: resetVector,
    clock: clock,
    mxlen: mxlen,
    extensions: extensions,
    interrupts: interrupts,
    mmu: mmu,
    microcodeMode: microcodeMode,
    microcodeDecodeLanes: microcodeDecodeLanes,
    microcodePrefetch: microcodePrefetch,
    microcodeSlotRows: microcodeSlotRows,
    microcodeEndInRow: microcodeEndInRow,
    microcodeStepBits: microcodeStepBits,
    microcodeAluBits: microcodeAluBits,
    decodedBuffer: decodedBuffer ?? this.decodedBuffer,
    fetchAhead: fetchAhead,
    fetchTlbEntries: fetchTlbEntries,
    dataTlbEntries: dataTlbEntries,
    tlbAsid: tlbAsid,
    walkDataCache: walkDataCache,
    postedStores: postedStores,
    fastRestart: fastRestart,
    executionMode: executionMode,
    issueWidth: issueWidth,
    commitWidth: commitWidth,
    writeBufferDepth: writeBufferDepth,
    regfileReadLatency: regfileReadLatency,
    speculativeFetch: speculativeFetch,
    prefetchFetch: prefetchFetch,
    prefetchDepth: prefetchDepth,
    fetchOutstanding: fetchOutstanding,
    branchPredictor: branchPredictor ?? this.branchPredictor,
    loadStoreQueue: loadStoreQueue,
    robDepth: robDepth,
    storeQueueDepth: storeQueueDepth,
    loadQueueDepth: loadQueueDepth,
    l1cache: l1cache,
    hasSupervisor: hasSupervisor,
    hasUser: hasUser,
    type: type,
    icsVersion: icsVersion,
    threads: threads,
    vlen: vlen,
    isolateOrdinaryFence: isolateOrdinaryFence,
    hpmCounters: hpmCounters,
    rvfi: rvfi ?? this.rvfi,
    pipelineStages: pipelineStages,
    branchTargetBuffer: branchTargetBuffer ?? this.branchTargetBuffer,
    returnAddressStack: returnAddressStack ?? this.returnAddressStack,
  );

  /// Adds Zihpm after Zicntr when the hart has performance counters, so the
  /// ISA report follows [hpmCounters].
  static List<RiscVExtension> _withZihpm(
    List<RiscVExtension> extensions,
    int hpmCounters,
  ) {
    if (hpmCounters == 0 || extensions.contains(rvZihpm)) return extensions;
    final at = extensions.indexOf(rvZicntr);
    return [...extensions]
      ..insert(at < 0 ? extensions.length : at + 1, rvZihpm);
  }

  /// Instructions dispatched (renamed/allocated) per cycle.
  int get dispatchLanes => issueWidth.lanes;

  /// Read-only value of the `rpipelinecap` vendor CSR (0x7C4): a feature-
  /// discovery bitmap derived purely from this config, so software can probe
  /// what the build contains before toggling [rpipelinectl]. Computed the same
  /// way in the emulator and the HDL (both read this getter) so it stays in
  /// parity. Bit layout:
  ///   [0] out-of-order   [1] dual-issue        [2] speculative fetch
  ///   [3] branch predictor present             [4] load-store queue present
  ///   [5] store->load forwarding               [6] speculative LSQ (v4 bypass)
  ///   [7] instruction cache                    [8] paging (MMU) present
  int get rpipelineCap {
    var v = 0;
    if (executionMode == ExecutionMode.outOfOrder) v |= 1 << 0;
    if (issueWidth == IssueWidth.dual) v |= 1 << 1;
    if (speculativeFetch) v |= 1 << 2;
    if (branchPredictor != BranchPredictor.none) v |= 1 << 3;
    if (loadStoreQueue != LoadStoreQueue.none) v |= 1 << 4;
    if (loadStoreQueue == LoadStoreQueue.forwarding ||
        loadStoreQueue == LoadStoreQueue.speculative) {
      v |= 1 << 5;
    }
    if (loadStoreQueue == LoadStoreQueue.speculative) v |= 1 << 6;
    if (l1cache != null) v |= 1 << 7;
    if (mmu.hasPaging) v |= 1 << 8;
    return v;
  }

  /// Instructions committed (retired) per cycle; drives the number of register
  /// write ports.
  int get commitLanes => commitWidth.lanes;

  /// Whether the Vector (V) extension is configured.
  bool get hasVector => extensions.any((e) => e.name == 'V');

  /// Whether the Hypervisor (H) extension is configured. Derived from the
  /// extension set so a config that omits [rvH] has zero hypervisor overhead.
  /// H builds on supervisor mode (validated in the constructor).
  bool get hasHypervisor => extensions.any((e) => e.name == 'H');

  /// Whether the machine-level state-enable extension (Smstateen) is configured,
  /// which provides the mstateen/sstateen/hstateen CSRs.
  bool get hasStateen => extensions.any((e) => e.name == 'Smstateen');

  /// Whether the supervisor timer-compare extension (Sstc) is configured, which
  /// provides stimecmp and lets the supervisor arm its own timer. Without it
  /// every supervisor tick costs a call into machine-mode firmware, which
  /// relays the machine timer back as a supervisor interrupt.
  bool get hasSstc => extensions.any((e) => e.name == 'Sstc');

  /// Whether the AIA CSRs for an IMSIC (Ssaia) are configured. The core then
  /// has an IMSIC CSR port, and a SoC with no IMSIC ties it off.
  bool get hasSsaia => extensions.any((e) => e.name == 'Ssaia');

  /// Whether the machine-level AIA CSRs (Smaia) are configured.
  bool get hasSmaia => extensions.any((e) => e.name == 'Smaia');

  /// Whether user-level trap handling (the N extension) is configured, which
  /// provides ustatus, uie, uip, utvec, uscratch, uepc, ucause and utval.
  /// The extension was withdrawn before ratification and Linux does not use it.
  bool get hasUserTraps => hasUser && extensions.any((e) => e.name == 'N');

  /// Whether the core carries CSR hardware. Derived from the ISA: the CSR
  /// file exists when Zicsr (or the privileged architecture, which implies
  /// it) is in the extension set, gated by the core type's capability. A
  /// tier without Zicsr (the nano) gets no CSR file at all, which is worth
  /// roughly an eighth of its area.
  bool get hasCsrs =>
      type.hasCsrs &&
      (extensions.contains(rvZicsr) || extensions.contains(rvPriv));

  RiscVIsaConfig get isa => RiscVIsaConfig(
    mxlen: mxlen,
    extensions: extensions,
    hasSupervisor: hasSupervisor,
    hasUser: hasUser,
    pagingModes: mmu.pagingModes,
  );

  @override
  String toString() =>
      'RiverCoreConfig(vendorId: $vendorId, archId: $archId, hartId: $hartId,'
      ' resetVector: $resetVector, clock: $clock, isa: ${isa.implementsString},'
      ' interrupts: $interrupts, mmu: $mmu, microcodeMode: $microcodeMode,'
      ' executionMode: $executionMode, issueWidth: $issueWidth,'
      ' pipelineStages: $pipelineStages,'
      ' commitWidth: $commitWidth,'
      ' l1Cache: $l1cache, type: $type,'
      ' icsVersion: $icsVersion, threads: $threads)';
}

class RiverPortMap {
  final String name;
  final List<int> pins;
  final Map<String, String> devices;
  final bool isOutput;

  int get width => pins.length.bitLength;

  const RiverPortMap(
    this.name,
    this.pins,
    this.devices, {
    this.isOutput = false,
  });

  @override
  String toString() =>
      'RiverPortMap($name, pins: $pins, devices: $devices, isOutput: $isOutput)';
}

class RiverDeviceField {
  final String name;
  final int width;

  const RiverDeviceField({required this.name, required this.width});
}

class RiverDeviceAccessor {
  final String path;
  final Map<String, RiverDeviceField> fields;
  final Map<String, int> _fieldOffsets;

  const RiverDeviceAccessor({
    required this.path,
    required this.fields,
    Map<String, int> fieldOffsets = const {},
  }) : _fieldOffsets = fieldOffsets;

  int? fieldAddress(String name) => _fieldOffsets[name];
}

class RiverDevice {
  final String name;
  final String compatible;
  final String module;
  final BusAddressRange? range;
  final List<int> interrupts;
  final int? clockFrequency;
  final HarborClockConfig? clock;
  final List<RiverPortMap> ports;
  final RiverDeviceAccessor? accessor;

  const RiverDevice({
    required this.name,
    required this.compatible,
    this.module = '',
    this.range,
    this.interrupts = const [],
    this.clockFrequency,
    this.clock,
    this.ports = const [],
    this.accessor,
  });

  @override
  String toString() =>
      'RiverDevice(name: $name, compatible: $compatible, range: $range,'
      ' interrupts: $interrupts)';
}

class RiverSoCConfig {
  final List<RiverDevice> devices;
  final List<RiverCoreConfig> cores;
  final WishboneConfig busConfig;
  final List<HarborClockConfig> clocks;
  final List<RiverPortMap> ports;

  const RiverSoCConfig({
    this.devices = const [],
    this.cores = const [],
    this.busConfig = const WishboneConfig(
      addressWidth: 32,
      dataWidth: 32,
      selWidth: 4,
    ),
    this.clocks = const [],
    this.ports = const [],
  });

  RiverCoreConfig? getCore(int hartId) {
    for (final core in cores) {
      if (core.hartId == hartId) return core;
    }
    return null;
  }

  RiverDevice? getDevice(String name) {
    for (final dev in devices) {
      if (dev.name == name) return dev;
    }
    return null;
  }

  @override
  String toString() =>
      'RiverSoCConfig(devices: $devices, cores: $cores, clocks: $clocks,'
      ' ports: $ports)';
}
