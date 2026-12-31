import 'package:harbor/src/bus/port/reg_fifo.dart' show HarborFifoRam;
import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'physical_l1.dart';

/// River MMU with Wishbone bus master downstream.
///
/// Upstream: ifetch (en/addr → done/valid/rdata) and dport (en/addr/we/wdata/size → done/valid/rdata)
/// Downstream: Wishbone master (CYC/STB/WE/ADR/DAT_MOSI/SEL → ACK/DAT_MISO)
///
/// Internally: priority arbiter (dport > ifetch), Wishbone master FSM.
class RiverMmu extends Module {
  final HarborMmuConfig mmuConfig;
  final WishboneConfig busConfig;

  /// Cache performance event ports, in the order the physical L1 drives them.
  /// An access and a miss are one-cycle pulses, a stall is held for the whole
  /// miss.
  static const List<String> _perfEventNames = [
    'perf_i_access',
    'perf_i_miss',
    'perf_i_stall',
    'perf_d_access',
    'perf_d_miss',
    'perf_d_stall',
  ];

  /// The cache performance event pulses, for the mhpmcounter CSRs.
  Logic perfEvent(String name) => output(name);

  // Upstream response outputs
  Logic get ifetchDone => output('ifetch_done');
  Logic get ifetchValid => output('ifetch_valid');
  Logic get ifetchRdata => output('ifetch_rdata');
  Logic get dportDone => output('dport_done');
  Logic get dportValid => output('dport_valid');
  Logic get dportRdata => output('dport_rdata');
  Logic get dportFault => output('dport_fault');
  Logic get dportFaultGuest => output('dport_fault_guest');
  Logic get ifetchFault => output('ifetch_fault');

  /// Sticky user-mode excursion probe, present only when `userProbe` is set.
  /// See the probe block in the constructor for the bit map.
  Logic get probe => output('probe');
  // Downstream bus master outputs
  Logic get wbCyc => output('dataBus_CYC');
  Logic get wbStb => output('dataBus_STB');
  Logic get wbWe => output('dataBus_WE');
  Logic get wbAdr => output('dataBus_ADR');
  Logic get wbDatMosi => output('dataBus_DAT_MOSI');
  Logic get wbSel => output('dataBus_SEL');

  /// Beats of the request minus one. [wbCyc] stays high for the request and
  /// [wbAdr] moves to the next word after each beat.
  Logic get wbLen => output('dataBus_LEN');

  /// High when the beat on the bus is the last of the request.
  Logic get wbLast => output('dataBus_LAST');

  /// High for an exclusive access on the bus. Only a physical L1 sends one.
  Logic get wbLock => output('dataBus_LOCK');

  /// The byte offset of the access in the word at [wbAdr], for an access to
  /// a device region of the PMA. It is 0 for every other access. A bus with
  /// no read strobes needs it in the address. See [riverDeviceAddress].
  Logic get wbLane => output('dataBus_LANE');

  RiverMmu(
    Logic clk,
    Logic reset,
    Logic ifetchEn,
    Logic ifetchAddr,
    Logic dportEn,
    Logic dportAddr,
    Logic dportWe,
    Logic dportWdata,
    Logic dportSize,
    Logic wbAck,
    Logic wbDatMiso, {
    required this.mmuConfig,
    required this.busConfig,
    Logic? wbErr,
    // Opt-in full-beat reads from the misaligned integer-load sequencer.
    // Check the translated physical beat against explicit safe RAM PMAs.
    Logic? restrictedRead,
    Logic? satpMode,
    Logic? satpRoot,
    // The address space identifier of satp. With it each entry of the
    // translation caches has an identifier tag, and a satp write to a new
    // identifier keeps the entries.
    Logic? satpAsid,
    // Hypervisor two-stage: when [virtIn]=1 and [gMode]!=0, the (VS-stage)
    // page-table walk addresses, every PTE pointer and the final leaf, are
    // themselves G-translated through the hgatp table ([gMode]/[gRoot]) before
    // the host bus access. satpMode/satpRoot already carry vsatp when virt=1.
    Logic? virtIn,
    Logic? gMode,
    Logic? gRoot,
    Logic? privMode, // actual instruction-fetch privilege
    Logic? dataPrivMode, // effective data privilege; defaults to privMode
    Logic? sum, // mstatus.SUM (supervisor may access user pages)
    Logic? mxr, // mstatus.MXR (loads may read execute-only pages)
    // When true, instruction fetches below machine mode are translated through
    // the page table (X-permission + U-bit fetch rule, faulting to ifetch_fault).
    // Defaults off until the fetch consumer wires ifetch_fault to cause 12.
    bool translateFetch = false,
    // Checks the physical address of each fetch against the PMA execute
    // attribute. An empty PMA list means no check.
    bool checkFetchExecute = false,
    // Pulsed when the core executes sfence.vma (or fence.i, which over-flushes
    // harmlessly): invalidates the single-entry fetch TLB so a page-table edit
    // that does not change satp is observed by the next fetch.
    Logic? tlbFlush,
    // Sticky user-mode excursion probe (see the `probe` output). Off by
    // default: when false NOTHING below elaborates, so the emitted RTL is byte
    // identical to a build that never had the option. Turn it on only to answer
    // "does this core ever enter user mode" on real hardware.
    bool userProbe = false,
    // DTLBFC (rpipelinectl[3]): when high, also flush the data TLB on every
    // privilege-mode change (satp changes already flush). Closes the data-TLB
    // residue channel across context switches for paranoid configs.
    Logic? dtlbFlushOnPrivChange,
    // Entries of the fetch and data translation caches. Each is direct mapped
    // on the low bits of the page number and must be a power of two.
    int fetchTlbEntries = 1,
    int dataTlbEntries = 1,
    // Optional post-translation caches; explicit PMAs govern line allocation.
    HarborL1CacheConfig? physicalL1,
    // The walker reads table entries through the physical data cache.
    bool walkDataCache = false,
    bool postStores = false,
    bool earlyDataDone = false,
    HarborDeviceTarget? cacheTarget,
    Logic? cacheFlush,
    // Sends the store slot of the physical data cache to the bus. With a
    // physical L1 the MMU has the output `stores_idle`.
    Logic? storeDrain,
    // High for an exclusive data access, held with the request.
    Logic? exclusive,
    // Line invalidates for the physical data cache from a DMA snoop. With
    // them the MMU has the outputs `inval_busy` and `fill_line`.
    Logic? invalValid,
    Logic? invalAddr,
    Logic? invalHold,
    // High with a dport write request that only checks the store. The
    // answer comes with no bus access.
    Logic? dportProbe,
    // The address of a load in the stage before the data request. The
    // caches read their RAMs at it, so a hit can answer in its request cycle.
    Logic? earlyLoadValid,
    Logic? earlyLoadAddr,
    // High while the stage of the data request holds a load, also when the
    // store buffer answers it. It selects the data cache address.
    Logic? memLoad,
    super.name = 'river_mmu',
  }) {
    final xlen = mmuConfig.mxlen.size;
    final checkMisaligned = restrictedRead != null;
    final restrictedIn = restrictedRead == null
        ? Const(0)
        : addInput('restrictedRead', restrictedRead);
    final restrictedR = checkMisaligned
        ? Logic(name: 'restrictedReadR')
        : Const(0);

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    ifetchEn = addInput('ifetch_en', ifetchEn);
    ifetchAddr = addInput('ifetch_addr', ifetchAddr, width: xlen);
    dportEn = addInput('dport_en', dportEn);
    dportAddr = addInput('dport_addr', dportAddr, width: xlen);
    dportWe = addInput('dport_we', dportWe);
    dportWdata = addInput('dport_wdata', dportWdata, width: xlen);
    dportSize = addInput('dport_size', dportSize, width: 3);
    wbAck = addInput('dataBus_ACK', wbAck);
    wbErr = addInput('dataBus_ERR', wbErr ?? Const(0));
    wbDatMiso = addInput(
      'dataBus_DAT_MISO',
      wbDatMiso,
      width: busConfig.dataWidth,
    );

    final externalAck = wbAck;
    final externalErr = wbErr;
    final externalData = wbDatMiso;
    if (physicalL1 != null) {
      if (busConfig.dataWidth != xlen ||
          busConfig.addressWidth > xlen ||
          busConfig.effectiveSelWidth != xlen ~/ 8 ||
          mmuConfig.pmp.entries != 0 ||
          mmuConfig.hasPageBasedMemoryTypes ||
          virtIn != null ||
          gMode != null ||
          gRoot != null ||
          !mmuConfig.pagingModes.every(
            (m) =>
                m == RiscVPagingMode.bare ||
                (xlen == 64 && m == RiscVPagingMode.sv39),
          )) {
        throw ArgumentError(
          'Physical L1 requires scalar Bare/Sv39, XLEN bus, no PMP/PBMT/H',
        );
      }
      wbAck = Logic(name: 'physicalAck');
      wbErr = Logic(name: 'physicalError');
      wbDatMiso = Logic(name: 'physicalData', width: xlen);
    }

    // satp.MODE (0=bare, 8=Sv39, 9=Sv48) and root PPN. When wired and MODE!=0,
    // data accesses are translated by walking the page table over the bus.
    final hasPaging = satpMode != null && satpRoot != null;
    satpMode = hasPaging ? addInput('satp_mode', satpMode, width: 4) : null;
    satpRoot = hasPaging ? addInput('satp_root', satpRoot, width: xlen) : null;
    final hasAsid = hasPaging && satpAsid != null;
    if (hasAsid && virtIn != null) {
      throw ArgumentError('Identifier tags need single-stage translation');
    }
    final asidIn = hasAsid
        ? addInput('satp_asid', satpAsid, width: satpAsid.width)
        : null;
    // High in a cycle that moves satp or flushes the translation caches. A
    // walk that ends in or after such a cycle fills no entry.
    final tlbDrop = hasAsid ? Logic(name: 'tlbDrop') : null;
    final walkStale = hasAsid ? Logic(name: 'walkStale') : null;

    // Two-stage (hypervisor G-stage) wiring is present only when all three are
    // provided AND single-stage paging exists to build on.
    final hasTwoStage =
        hasPaging && virtIn != null && gMode != null && gRoot != null;
    virtIn = hasTwoStage ? addInput('virt', virtIn) : null;
    gMode = hasTwoStage ? addInput('g_mode', gMode, width: 4) : null;
    gRoot = hasTwoStage ? addInput('g_root', gRoot, width: xlen) : null;

    // Privilege/permission inputs for leaf checks (U-bit, SUM, MXR). When not
    // wired, the leaf check falls back to R/W only (the pre-existing behavior).
    final privLive = privMode == null
        ? null
        : addInput('priv', privMode, width: 3);
    final dataPrivLive = dataPrivMode == null
        ? null
        : addInput('dataPriv', dataPrivMode, width: 3);
    final sumLive = sum == null ? null : addInput('sum', sum);
    final mxrLive = mxr == null ? null : addInput('mxr', mxr);
    // The translation uses registered copies of the privilege inputs, so they
    // stay off the address path. A new access waits while a copy is a cycle
    // behind its input.
    // The privilege copies reset to machine mode, the mode out of reset.
    Logic? held(Logic? live, String name, {int resetValue = 0}) => live == null
        ? null
        : flop(clk, live, reset: reset, resetValue: resetValue).named(name);
    final machine = PrivilegeMode.machine.id;
    final priv = held(privLive, 'privR', resetValue: machine);
    final dataPriv = dataPrivLive == null
        ? priv
        : held(dataPrivLive, 'dataPrivR', resetValue: machine);
    final sumIn = held(sumLive, 'sumR');
    final mxrIn = held(mxrLive, 'mxrR');
    Logic privStale = Const(0);
    for (final (live, copy) in [
      (privLive, priv),
      (dataPrivLive, dataPriv),
      (sumLive, sumIn),
      (mxrLive, mxrIn),
    ]) {
      if (live != null) privStale |= live.neq(copy!);
    }
    privStale = privStale.named('privStale');
    final tlbFlushIn = tlbFlush == null
        ? Const(0)
        : addInput('tlbFlush', tlbFlush);
    final dtlbFlushOnPrivIn = dtlbFlushOnPrivChange == null
        ? Const(0)
        : addInput('dtlbFlushOnPriv', dtlbFlushOnPrivChange);

    addOutput('ifetch_done');
    addOutput('ifetch_valid');
    addOutput('ifetch_rdata', width: xlen);
    addOutput('dport_done');
    addOutput('dport_valid');
    addOutput('dport_rdata', width: xlen);
    addOutput('dport_fault');
    // 1 when the dport fault occurred in the G-stage (second-stage) walk, so the
    // consumer can raise a *guest* page-fault cause (20/21/23) vs the regular
    // VS-stage cause (12/13/15).
    addOutput('dport_fault_guest');
    // Asserted with ifetch_done & ~ifetch_valid when an instruction-fetch walk
    // faults (invalid PTE, no X permission, or a U-bit violation). Lets the
    // fetch consumer raise an instruction page fault (cause 12).
    addOutput('ifetch_fault');
    addOutput('dataBus_CYC');
    addOutput('dataBus_STB');
    addOutput('dataBus_WE');
    addOutput('dataBus_ADR', width: busConfig.addressWidth);
    addOutput('dataBus_DAT_MOSI', width: busConfig.dataWidth);
    addOutput('dataBus_SEL', width: busConfig.effectiveSelWidth);
    addOutput('dataBus_LEN', width: harborL1MemLenWidth);
    addOutput('dataBus_LAST');
    addOutput('dataBus_LOCK');
    final laneWidth = (busConfig.effectiveSelWidth - 1).bitLength;
    addOutput('dataBus_LANE', width: laneWidth == 0 ? 1 : laneWidth);

    // Cache performance events for the mhpmcounter CSRs. They stay zero when
    // the caches sit outside the MMU, where core.dart reads them directly.
    for (final name in _perfEventNames) {
      addOutput(name);
    }

    // Internal registers
    final arbState = Logic(name: 'arbState', width: 2);
    final busActive = Logic(name: 'busActive');

    final ifDoneR = Logic(name: 'ifDoneR');
    final ifValidR = Logic(name: 'ifValidR');
    final ifRdataR = Logic(name: 'ifRdataR', width: xlen);
    final dpDoneR = Logic(name: 'dpDoneR');
    final dpValidR = Logic(name: 'dpValidR');
    final dpRdataR = Logic(name: 'dpRdataR', width: xlen);
    // Asserted with dpDone & ~dpValid when a page-table walk faults (invalid PTE
    // or leaf-permission violation). Lets the dport consumer raise a *page*
    // fault rather than the generic access fault.
    final dpFaultR = Logic(name: 'dpFaultR');
    final dpFaultGuestR = Logic(name: 'dpFaultGuestR');
    // Asserted when a walk faults for an instruction fetch (routes the fault to
    // ifetch_fault instead of dport_fault).
    final ifFaultR = Logic(name: 'ifFaultR');
    final cycR = Logic(name: 'cycR');
    final stbR = Logic(name: 'stbR');
    final weR = Logic(name: 'weR');
    final adrR = Logic(name: 'adrR', width: busConfig.addressWidth);
    final datMosiR = Logic(name: 'datMosiR', width: busConfig.dataWidth);
    final selR = Logic(name: 'selR', width: busConfig.effectiveSelWidth);

    final selW = busConfig.effectiveSelWidth;

    // Page-table-walk state (only used when hasPaging). `walking` = the bus is
    // fetching PTEs (vs the final translated access); walkLevel counts down from
    // levels-1; the original dport request is held in req*.
    final walking = Logic(name: 'walking');
    final walkLevel = Logic(name: 'walkLevel', width: 3);
    final reqAddr = Logic(name: 'reqAddr', width: xlen);
    final reqWe = Logic(name: 'reqWe');
    final reqWdata = Logic(name: 'reqWdata', width: xlen);
    final reqSize = Logic(name: 'reqSize', width: 3);
    // Privilege state LATCHED with the walk request. The leaf permission check
    // at the end of a walk must judge the access by the privilege the requester
    // held when the MMU accepted the request, not by the privilege in effect
    // many cycles later when the leaf comes back. A trap or an xRET between the
    // two moved the mode under the walk, and the U-bit rule then denied a
    // supervisor page to the new (user) mode: a valid, executable page raised an
    // instruction page fault. SUM and MXR move with the same commit, so latch
    // them together.
    final reqPriv = Logic(name: 'reqPriv', width: 3);
    final reqSum = Logic(name: 'reqSum');
    final reqMxr = Logic(name: 'reqMxr');
    // Each bus access of the walk is its own Wishbone transaction (cyc/stb drop
    // between accesses, mirroring the single-access path). walkArmed = an access
    // address is queued; walkAddr = that address; armed accesses are launched by
    // a dedicated branch once the bus has gone idle.
    final walkArmed = Logic(name: 'walkArmed');
    final walkAddr = Logic(name: 'walkAddr', width: busConfig.addressWidth);
    // 1 while the active walk is for an instruction fetch (access type = instr),
    // so leaf-permission checks use the X bit and the fetch U-bit rule, and a
    // fault/result routes to the ifetch ports rather than the dport ports.
    final isFetchWalk = Logic(name: 'isFetchWalk');
    // What the armed access of a walk is: 0 a read of the next table entry,
    // 1 the access of the request. The launch sets the bus controls from it,
    // so the controls do not wait for the acknowledge of the entry before.
    final lateLaunch = hasPaging && !hasTwoStage;
    final openCapture = lateLaunch;
    final launchKind = Logic(name: 'launchKind');

    // A bus narrower than a physical address. An access with an address bit
    // set above the bus has no target. The flop adrHigh keeps its request off
    // the bus and ends it as a bus error.
    final busBits = busConfig.addressWidth;
    final narrow = busBits < xlen;
    if (narrow && hasTwoStage) {
      throw ArgumentError(
        'Two-stage translation needs a bus address of XLEN bits',
      );
    }
    final adrHigh = narrow ? Logic(name: 'adrHigh') : null;
    final walkHigh = narrow ? Logic(name: 'walkHigh') : null;
    Logic lowOf(Logic a) => narrow ? a.getRange(0, busBits) : a;
    Logic highOf(Logic a) => a.getRange(busBits).or();
    List<Conditional> setAdr(Logic a) => [
      adrR < lowOf(a),
      if (narrow) adrHigh! < highOf(a),
    ];
    // [base] has the high bits of [a] when [a] is a table base plus an index.
    List<Conditional> setWalk(Logic a, {Logic Function()? base}) => [
      walkAddr < lowOf(a),
      if (narrow) walkHigh! < highOf(base == null ? a : base()),
    ];

    // Single-entry instruction-fetch TLB. Caches the last walked fetch
    // translation so the lockstep front-end (which re-presents the same
    // instruction each cycle) does not re-walk per fetch and starve the data
    // port. `ftlbPte` holds the leaf so the permission check re-runs per access
    // (priv may change). Invalidated on satp change.
    final ftlb = _TlbEntries(
      'ftlb',
      fetchTlbEntries,
      xlen,
      clk,
      ifetchAddr,
      asid: asidIn,
      drop: tlbDrop,
    );
    final ftlbValid = ftlb.valid;
    final ftlbVpn = ftlb.vpn;
    final ftlbPte = ftlb.pte;
    // Leaf level of the cached fetch translation, so a hit composes the physical
    // address with the right superpage offset.
    final ftlbLevel = ftlb.level;
    // Single-entry data TLB (mirrors the fetch TLB). `dtlbPte` holds the leaf so
    // R/W/U re-checks per access. Single-stage only: guest (two-stage) accesses
    // always walk (the cached leaf would be guest-physical). Flushed with ftlb.
    final dtlb = _TlbEntries(
      'dtlb',
      dataTlbEntries,
      xlen,
      clk,
      dportAddr,
      asid: asidIn,
      drop: tlbDrop,
    );
    final dtlbValid = dtlb.valid;
    final dtlbVpn = dtlb.vpn;
    final dtlbPte = dtlb.pte;
    // Leaf level of the cached data translation (see ftlbLevel).
    final dtlbLevel = dtlb.level;
    final satpShadowMode = Logic(name: 'satpShadowMode', width: 4);
    final satpShadowRoot = Logic(name: 'satpShadowRoot', width: xlen);
    final satpShadowAsid = hasAsid
        ? Logic(name: 'satpShadowAsid', width: asidIn!.width)
        : null;
    // Preserve DTLBFC's actual-mode switch policy. MPRV/MPP changes need no
    // flush: each data-TLB hit rechecks permissions with effective privilege.
    final privShadow = Logic(name: 'privShadow', width: 3);
    final privChanged = priv == null
        ? Const(0)
        : priv.neq(privShadow).named('privChanged');

    // G-stage (hypervisor second-stage) walk state. Under two-stage, every
    // VS-stage bus address (`walkAddr`) is guest-physical and must be G-walked
    // through hgatp before launch. `gTranslated` marks `walkAddr` as already
    // host-physical (launch directly). `gWalking`/`gWalkLevel`/`gWalkArmed`/
    // `gWalkAddr` mirror the VS-walk state for the inner G walk; `gReqAddr` holds
    // the guest-physical being translated; `gSave*` preserve the VS access's
    // we/data/sel across the G sub-walk so the final store re-launches.
    final gWalking = Logic(name: 'gWalking');
    final gWalkLevel = Logic(name: 'gWalkLevel', width: 3);
    final gWalkArmed = Logic(name: 'gWalkArmed');
    final gWalkAddr = Logic(name: 'gWalkAddr', width: busConfig.addressWidth);
    final gReqAddr = Logic(name: 'gReqAddr', width: xlen);
    final gTranslated = Logic(name: 'gTranslated');
    final gSaveWe = Logic(name: 'gSaveWe');
    final gSaveData = Logic(name: 'gSaveData', width: xlen);
    final gSaveSel = Logic(name: 'gSaveSel', width: selW);

    // VPN[level] (9 bits): bits [12 + 9*level +: 9]. Each level's field is a
    // fixed slice (L0=[20:12], L1=[29:21], L2=[38:30], L3=[47:39]), so select
    // with a small 4:1 mux instead of a 64-bit variable barrel shift (big LUT
    // saving).
    Logic vpnOf(Logic addr, Logic level) {
      Logic field(int lvl) => addr.slice(12 + 9 * lvl + 8, 12 + 9 * lvl);
      return mux(
        level.eq(0),
        field(0),
        mux(level.eq(1), field(1), mux(level.eq(2), field(2), field(3))),
      );
    }

    // PTE fields (Sv39/Sv48, 8-byte PTE in the low bus word): V=bit0, R=bit1,
    // X=bit3, PPN=bits 53:10. Next page-table base = PPN<<12.
    Logic pteLeaf(Logic pte) => pte[1] | pte[3];
    // Page-fault conditions (V=bit0, R=bit1, W=bit2). A PTE is invalid if V=0
    // or the reserved encoding W&&!R. At a leaf, the access is denied if a write
    // (reqWe) hits a non-writable page or a read hits a non-readable one.
    Logic pteInvalid(Logic pte) => ~pte[0] | (~pte[1] & pte[2]);
    // Leaf permission fault: the requested access must be allowed by the PTE.
    // A fetch (isFetch) needs the X bit; a write needs W; a read needs R, or X
    // when MXR lets a load read an execute-only page. The U bit must also fit the
    // privilege: a user access needs U=1, and a supervisor access to a user page
    // needs SUM, except a supervisor FETCH from a user page is never allowed
    // (SUM does not cover instruction fetch). M-mode and unwired priv fall back
    // to the R/W/X check only.
    // [atPriv]/[atSum]/[atMxr] name the privilege state the access was MADE at.
    // A TLB hit is checked at the cycle the request is granted, so it leaves
    // them null and the live inputs apply. A walk finishes cycles later, so it
    // passes the values latched with the request.
    Logic leafPermFault(
      Logic pte,
      Logic isFetch,
      Logic we, {
      Logic? atPriv,
      Logic? atSum,
      Logic? atMxr,
    }) {
      final mxrEff = atMxr ?? mxrIn ?? Const(0);
      final dataPerm = mux(
        we,
        pte[2], // write -> W
        pte[1] | (mxrEff & pte[3]), // read -> R | (MXR & X)
      );
      final permOk = mux(isFetch, pte[3], dataPerm); // fetch -> X
      final privEff =
          atPriv ??
          (priv == null && dataPriv == null
              ? null
              : mux(
                  isFetch,
                  priv ?? Const(3, width: 3),
                  dataPriv ?? Const(3, width: 3),
                ));
      if (privEff == null) return ~permOk;
      final isUser = privEff.eq(Const(PrivilegeMode.user.id, width: 3));
      final isSup = privEff.eq(Const(PrivilegeMode.supervisor.id, width: 3));
      final u = pte[4];
      // SUM only relaxes supervisor data access to user pages, not fetches.
      final supUserOk = (atSum ?? sumIn ?? Const(0)) & ~isFetch;
      final uFault = (isUser & ~u) | (isSup & u & ~supUserOk);
      return ~permOk | uFault;
    }

    Logic pteNextBase(Logic pte) => (pte.slice(53, 10) << 12).zeroExtend(xlen);
    // Translated physical address for a leaf at `level`. A leaf above level 0 is
    // a superpage, so the low VPN fields come from the virtual address, not the
    // PTE PPN: level 1 (2MB) keeps vaddr[20:0], level 2 (1GB) vaddr[29:0], level
    // 3 (512GB, Sv48) vaddr[38:0]. Taking only vaddr[11:0] for every level would
    // alias all sub-pages of a superpage to its base.
    Logic leafPa(Logic pte, Logic vaddr, Logic level) {
      final ppn = pte.slice(53, 10); // 44-bit PPN
      // {ppn[43:hi], vaddr[lo:0]}: hi is the first PPN bit kept from the PTE, lo
      // is the top virtual bit taken from vaddr. Each pairing sums to 56 bits.
      Logic compose(int hi, int lo) =>
          [ppn.slice(43, hi), vaddr.slice(lo, 0)].swizzle().zeroExtend(xlen);
      return mux(
        level.eq(0),
        compose(0, 11),
        mux(
          level.eq(1),
          compose(9, 20),
          mux(level.eq(2), compose(18, 29), compose(27, 38)),
        ),
      );
    }

    // First-level (root) PTE byte address.
    Logic ptePtr(Logic base, Logic vpn) => base + (vpn.zeroExtend(xlen) << 3);
    final fullSel = Const((1 << selW) - 1, width: selW);
    // Byte-enable mask for a log2-sized access, unshifted (lane 0); the lane
    // shift happens at the bus boundary. Mask covers (1 << size) bytes:
    // byte=0b1, half=0b11, word=0b1111.
    Logic sizeSel(Logic log2Size) => mux(
      log2Size.eq(0),
      Const(0x1, width: selW),
      mux(
        log2Size.eq(1),
        Const(0x3, width: selW),
        mux(log2Size.eq(2), Const(0xF, width: selW), fullSel),
      ),
    );
    // Levels-1 start index: Sv48 (MODE 9) = 3, else (Sv39) = 2. When the MMU has
    // no Sv48, satp.MODE can never be 9, so pin startLevel to 2 and drop the
    // satpMode==9 compare + Sv48 level (shrinks Sv39-only cores).
    final hasSv48 = mmuConfig.pagingModes.contains(RiscVPagingMode.sv48);
    final startLevel = (hasPaging && hasSv48)
        ? mux<Logic>(satpMode!.eq(9), Const(3, width: 3), Const(2, width: 3))
        : Const(2, width: 3);
    final rootBase = hasPaging
        ? (satpRoot! << 12).zeroExtend(xlen)
        : Const(0, width: xlen);
    final pagingOn = hasPaging ? satpMode!.neq(0) : Const(0);
    // Fetch is translated only when paging is on AND below machine mode (MPRV
    // only affects loads/stores, never fetch). When priv is unwired, fall back
    // to pagingOn. Also bypassed in virtualized mode: a guest fetch needs
    // two-stage (VS + G) translation, which the fetch path does not do yet.
    final fetchPagingOn = priv == null
        ? pagingOn
        : (pagingOn &
              priv.neq(Const(PrivilegeMode.machine.id, width: 3)) &
              (virtIn == null ? Const(1) : ~virtIn));

    // MPRV can select S/U data translation while fetch remains physical in M.
    // Retain the existing HLV/HSV override for callers using guest accesses.
    final dataPagingOn = dataPriv == null
        ? pagingOn
        : (pagingOn &
              (dataPriv.neq(Const(PrivilegeMode.machine.id, width: 3)) |
                  (virtIn ?? Const(0))));

    // Fetch-TLB lookup for the requested fetch address.
    final satpChanged = hasPaging
        ? (satpMode!.neq(satpShadowMode) | satpRoot!.neq(satpShadowRoot))
        : Const(0);
    // An entry with a tag stays correct when satp gets a new identifier. A
    // new mode, or a new root for the same identifier, gives the tags of the
    // entries a new meaning, so those writes flush.
    final satpFlush = hasAsid
        ? (satpMode!.neq(satpShadowMode) |
                  (satpRoot!.neq(satpShadowRoot) & asidIn!.eq(satpShadowAsid!)))
              .named('satpFlush')
        : satpChanged;
    if (hasAsid) {
      tlbDrop! <= satpChanged | asidIn!.neq(satpShadowAsid!) | tlbFlushIn;
    }
    // Gated on hasPaging: leafPa/leafPermFault assume an Sv39/Sv48 (64-bit) PTE
    // layout, so they must not elaborate for non-paging (e.g. RV32) configs.
    final ftlbHit = hasPaging
        ? ftlb.tagged(
            ftlbValid & ~satpFlush & ifetchAddr.slice(xlen - 1, 12).eq(ftlbVpn),
          )
        : Const(0);
    // Re-run the fetch permission check on the cached leaf (priv may have moved)
    // and compute the translated physical address from the cached PTE.
    final ftlbPermFault = hasPaging
        ? leafPermFault(ftlbPte, Const(1), Const(0))
        : Const(0);
    final ftlbPa = hasPaging
        ? leafPa(ftlbPte, ifetchAddr, ftlbLevel)
        : Const(0, width: xlen);

    // G-stage derived signals. twoStage = guest mode with a non-bare G-stage.
    // gRootBase/gStartLevel = hgatp root and top level. NOTE: the Sv39x4 "+2
    // bits at the root index" widening is not applied yet, fine while
    // guest-physical addresses stay in the low 2^(9*levels+12) range.
    final twoStage = hasTwoStage ? (virtIn! & gMode!.neq(0)) : Const(0);
    final gRootBase = hasTwoStage
        ? (gRoot! << 12).zeroExtend(xlen)
        : Const(0, width: xlen);
    final gStartLevel = hasTwoStage
        ? mux<Logic>(gMode!.eq(9), Const(3, width: 3), Const(2, width: 3))
        : Const(2, width: 3);

    // Data-TLB lookup for the requested data address. Disabled under two-stage
    // (guest) translation: the cached leaf would be guest-physical, so always
    // walk in that case. Mirrors the fetch-TLB combinational lookup above.
    final dtlbUsable = hasTwoStage ? ~twoStage : Const(1);
    final dtlbHit = hasPaging
        ? dtlb.tagged(
            dtlbValid &
                ~satpFlush &
                dtlbUsable &
                // A write to a cached leaf with D clear walks again, and the
                // walk gives the store page fault.
                ~(dportWe & ~dtlbPte[7]) &
                dportAddr.slice(xlen - 1, 12).eq(dtlbVpn),
          )
        : Const(0);
    final dtlbPermFault = hasPaging
        ? leafPermFault(dtlbPte, Const(0), dportWe)
        : Const(0);
    // Svade: the walker does not write A or D. A leaf with A clear, or D clear
    // for a store, gives a page fault, and software sets the bits.
    final adFault = hasPaging
        ? ((~wbDatMiso[6] | (reqWe & ~wbDatMiso[7])) & dtlbUsable)
        : Const(0);
    final dtlbPa = hasPaging
        ? leafPa(dtlbPte, dportAddr, dtlbLevel)
        : Const(0, width: xlen);

    // A transfer ends on ONE acknowledge. Every branch below that consumes an
    // ACK is qualified by cycR, the registered CYC the MMU is driving, so an
    // acknowledge that arrives when the MMU owns no transaction is ignored.
    // Without this, a slave that held ACK for a second cycle (after the MMU had
    // already dropped CYC) was read as the NEXT page-table entry: the walk
    // descended a level on a PTE it had already consumed, read a table entry
    // that belongs to no part of the translation, found it empty, and raised an
    // instruction page fault on a valid executable page. The Harbor register
    // slice pulses ACK for one cycle, so the shipped fabric never did this, but
    // the FSM must not depend on that. cycR and stbR are always written
    // together, so cycR alone names a live transaction and costs one AND term.
    // ERR is terminal even for slaves that assert ACK and ERR together.
    final ackLive = (cycR & wbAck & ~wbErr).named('ackLive');
    final errLive = (narrow ? cycR & (wbErr | adrHigh!) : cycR & wbErr).named(
      'errLive',
    );

    // A data store to idempotent memory is done one cycle after it starts on
    // the bus. A bus error of such a store is lost.
    final posted = Logic(name: 'posted');
    final storeTaken = Logic(name: 'storeTaken');
    // An exclusive store needs its write response, so it is never posted.
    final exclusiveIn = exclusive == null
        ? Const(0)
        : addInput('exclusive', exclusive);
    Logic postNow = Const(0);
    Logic inMemoryOf(Logic a) {
      Logic hit = Const(0);
      for (final region in mmuConfig.pma.regions) {
        if (region.memoryType == HarborPmaMemoryType.memory &&
            region.idempotent) {
          hit |= riverAddressInRange(a, region.start, region.size);
        }
      }
      return hit;
    }

    // A probe is a data request that only checks a store. It translates and
    // checks the permission like a write and then ends with no bus access.
    // Valid is low for an address above the bus. Data bit 0 is high when the
    // address is not in idempotent memory.
    final probeIn = dportProbe == null
        ? null
        : addInput('dport_probe', dportProbe);
    final reqProbe = probeIn == null ? null : Logic(name: 'reqProbe');
    if (probeIn != null && hasPaging && !lateLaunch) {
      throw ArgumentError('dportProbe needs single-stage translation');
    }
    List<Conditional> probeEnd(Logic pa, Logic high) => [
      busActive < 0,
      dpDoneR < 1,
      dpValidR < ~high,
      dpRdataR < (~inMemoryOf(pa)).zeroExtend(dpRdataR.width),
      arbState < 0,
    ];
    Logic highBit(Logic a) => narrow ? highOf(a) : Const(0);
    // The data access at [pa], or the end of a probe in its place.
    List<Conditional> access(Logic pa, List<Conditional> normal) =>
        probeIn == null
        ? normal
        : [If(probeIn, then: probeEnd(lowOf(pa), highBit(pa)), orElse: normal)];
    // The launch of an armed walk access. The request access of a probe
    // ends the probe in its place.
    List<Conditional> launchOrProbe(List<Conditional> normal) =>
        reqProbe == null
        ? normal
        : [
            If(
              reqProbe & arbState.eq(1) & launchKind.eq(1),
              then: probeEnd(walkAddr, narrow ? walkHigh! : Const(0)),
              orElse: normal,
            ),
          ];

    if (postStores) {
      if (hasTwoStage) {
        throw ArgumentError('postStores does not support two-stage paging');
      }
      final inMemory = inMemoryOf(adrR);
      postNow =
          (cycR &
                  weR &
                  arbState.eq(1) &
                  ~walking &
                  ~posted &
                  ~wbAck &
                  ~wbErr &
                  ~exclusiveIn &
                  (narrow ? ~adrHigh! : Const(1)) &
                  inMemory)
              .named('postNow');
    }

    // A store to memory is done in its first bus cycle. Only registers
    // control this done, so it adds no long path to the requester. If the
    // bus answers in the same cycle, that answer gives no second done.
    final dataNow = earlyDataDone && postStores
        ? (cycR &
                  weR &
                  arbState.eq(1) &
                  ~walking &
                  ~posted &
                  ~exclusiveIn &
                  (narrow ? ~adrHigh! : Const(1)) &
                  inMemoryOf(adrR))
              .named('dataNow')
        : Const(0);

    Logic blockedRead = Const(0);
    Logic invalidLoadVa = Const(0);
    if (checkMisaligned) {
      if (mmuConfig.pmp.entries != 0 ||
          mmuConfig.hasPageBasedMemoryTypes ||
          hasTwoStage) {
        throw ArgumentError(
          'Restricted loads require non-H, no PMP and no PBMT',
        );
      }
      final limit = BigInt.one << busConfig.addressWidth;
      Logic permitted = Const(0);
      for (var i = 0; i < mmuConfig.pma.regions.length; i++) {
        final region = mmuConfig.pma.regions[i];
        final start = BigInt.from(region.start);
        final end = start + BigInt.from(region.size);
        if (start < BigInt.zero || region.size <= 0 || end > limit) {
          throw ArgumentError('Invalid physical PMA range');
        }
        // Use mathematical addresses: signed host-int overflow must not hide
        // an overlap between a RAM permission and a device region.
        for (var j = 0; j < i; j++) {
          final other = mmuConfig.pma.regions[j];
          final otherStart = BigInt.from(other.start);
          final otherEnd = otherStart + BigInt.from(other.size);
          if (start < otherEnd && otherStart < end) {
            throw ArgumentError('Overlapping physical PMA regions');
          }
        }
        if (region.memoryType != HarborPmaMemoryType.memory ||
            !region.readable ||
            !region.idempotent ||
            !region.misalignedSupport ||
            !region.accessWidths.contains(busConfig.dataWidth ~/ 8)) {
          continue;
        }
        // The entire overfetched beat must be safe, not merely its first byte.
        final beat = busConfig.dataWidth ~/ 8;
        if (region.start % beat == 0 && region.size % beat == 0) {
          // Only in the last beat of the region can the access run past the
          // end, and there only an aligned address is safe.
          final lastBeat = riverAddressInRange(
            adrR,
            region.start + region.size - beat,
            beat,
          );
          permitted |=
              riverAddressInRange(adrR, region.start, region.size) &
              ~(lastBeat & adrR.getRange(0, beat.bitLength - 1).or());
        } else {
          final last =
              adrR.zeroExtend(busConfig.addressWidth + 1) +
              Const(beat - 1, width: busConfig.addressWidth + 1);
          permitted |=
              adrR.gte(Const(start, width: busConfig.addressWidth)) &
              last.lt(Const(end, width: busConfig.addressWidth + 1));
        }
      }
      blockedRead =
          cycR &
          restrictedR &
          arbState.eq(1) &
          ~weR &
          ~permitted &
          (hasPaging ? ~walking : Const(1));
      if (hasPaging && xlen == 64) {
        for (final entry in [(8, 39), (9, 48), (10, 57)]) {
          invalidLoadVa |=
              satpMode!.eq(entry.$1) &
              dportAddr.neq(dportAddr.getRange(0, entry.$2).signExtend(xlen));
        }
      }
    }

    // A fetch from a region that is not executable, or from no region, ends
    // as an access fault with no bus access. A config with no PMA regions
    // has no check.
    Logic? blockedFetch;
    if (checkFetchExecute && mmuConfig.pma.regions.isNotEmpty) {
      Logic executable = Const(0);
      for (final region in mmuConfig.pma.regions) {
        if (region.executable && region.size > 0) {
          executable |= riverAddressInRange(adrR, region.start, region.size);
        }
      }
      blockedFetch =
          (cycR &
                  arbState.eq(2) &
                  ~executable &
                  (hasPaging ? ~walking : Const(1)))
              .named('blockedFetch');
      blockedRead = blockedRead | blockedFetch;
    }

    // Each table entry of a walk loads the fill fields. The last load is the
    // leaf, so these enables do not wait for the leaf checks or the arbiter.
    if (hasPaging) {
      final entryBack =
          busActive & ackLive & walking & ~(hasTwoStage ? gWalking : Const(0));
      ftlb.loadFillOn(clk, entryBack, reqAddr, wbDatMiso, walkLevel);
      dtlb.loadFillOn(clk, entryBack, reqAddr, wbDatMiso, walkLevel);
    }

    // Stores the leaf of a walk in the cache of its port.
    final Conditional tlbFillOf = If(
      isFetchWalk,
      then: ftlb.fill(reqAddr, wbDatMiso, walkLevel),
      orElse: [If(dtlbUsable, then: dtlb.fill(reqAddr, wbDatMiso, walkLevel))],
    );
    final tlbFill = hasAsid
        ? If(~walkStale! & ~tlbDrop!, then: [tlbFillOf])
        : tlbFillOf;

    // A fetch that needs no walk goes straight to the instruction cache on
    // its own port, so it does not wait for a data access. A fetch that the
    // cache cannot hold, or that needs a walk, uses the arbiter.
    final fastFetch = physicalL1?.i != null;
    final fastAck = Logic(name: 'fastFetchAck');
    final fastErr = Logic(name: 'fastFetchErr');
    final fastData = Logic(name: 'fastFetchData', width: xlen);
    final fastCacheable = Logic(name: 'fastFetchCacheable');
    var fastXlate = Const(1) as Logic;
    var fastPa = ifetchAddr;
    if (hasPaging && translateFetch) {
      fastXlate = mux(fetchPagingOn, ftlbHit & ~ftlbPermFault, Const(1));
      fastPa = mux(fetchPagingOn & ftlbHit, ftlbPa, ifetchAddr);
    }
    if (narrow) fastXlate = fastXlate & ~highOf(fastPa);
    final fastOk = fastFetch
        ? (fastXlate & fastCacheable).named('fastFetchOk')
        : Const(0);
    // The arbiter takes a fetch only when the fast path could not take the
    // same address in the cycle before, so the check of the fast path is not
    // in front of the arbiter. When it takes one, the fast path waits.
    // A fetch walk that ends on a line the fast path can take stops after
    // the fill of the fetch TLB, and the fast path does the fetch from the
    // instruction cache. The arbiter waits two cycles so the fill is seen.
    final retryCacheable = Logic(name: 'fetchRetryCacheable');
    final fetchRetry = fastFetch && lateLaunch
        ? (isFetchWalk & ~walking & retryCacheable).named('fetchRetry')
        : Const(0);
    final retryNow = busActive & walkArmed & ~cycR & fetchRetry;
    final retryR1 = flop(clk, retryNow, reset: reset);
    final retryR2 = flop(clk, retryR1, reset: reset);
    final slowEligR = fastFetch
        ? flop(clk, ifetchEn & ~fastOk, reset: reset).named('slowFetchEligR')
        : Const(1);
    final slowGrant =
        (~busActive &
                ~ifDoneR &
                ~(dportEn & ~dpDoneR) &
                ifetchEn &
                ~privStale &
                ~retryR1 &
                ~retryR2 &
                slowEligR)
            .named('slowFetchGrant');
    final fastWant =
        (ifetchEn &
                ~ifDoneR &
                ~privStale &
                ~(busActive & arbState.eq(2)) &
                ~slowGrant &
                fastOk)
            .named('fastFetchWant');

    // A cacheable load that needs no walk goes to the data cache on its own
    // port. The arbiter takes a data read only when this port could not take
    // it in the cycle before. It needs the fetch port, see l1Addr below.
    final fastLoadOn = earlyLoadValid != null && fastFetch && earlyDataDone;
    final earlyValidIn = fastLoadOn
        ? addInput('early_load_valid', earlyLoadValid)
        : null;
    final earlyAddrIn = fastLoadOn
        ? addInput('early_load_addr', earlyLoadAddr!, width: xlen)
        : null;
    final memLoadIn = fastLoadOn && memLoad != null
        ? addInput('mem_load', memLoad)
        : dportEn;
    final fastLoadCacheable = Logic(name: 'fastLoadCacheable');
    final fastLoadAck = Logic(name: 'fastLoadAck');
    final fastLoadErr = Logic(name: 'fastLoadErr');
    final fastLoadData = Logic(name: 'fastLoadData', width: xlen);
    Logic? fastLoadPa;
    Logic? fastLoadTry;
    Logic? slowDataEligR;
    if (fastLoadOn) {
      Logic xlate = Const(1);
      fastLoadPa = dportAddr;
      if (hasPaging) {
        xlate = mux(dataPagingOn, dtlbHit & ~dtlbPermFault, Const(1));
        fastLoadPa = mux(dataPagingOn, dtlbPa, dportAddr);
      }
      if (narrow) xlate = xlate & ~highOf(fastLoadPa);
      // Only the address sets the flop. Thus a busy bus does not send the
      // loads after it to the arbiter.
      final fastLoadOk =
          (~exclusiveIn &
                  (probeIn == null ? Const(1) : ~probeIn) &
                  (checkMisaligned ? ~restrictedIn : Const(1)) &
                  xlate &
                  fastLoadCacheable)
              .named('fastLoadOk');
      slowDataEligR = flop(
        clk,
        dportEn & ~dportWe & ~fastLoadOk,
        reset: reset,
      ).named('slowDataEligR');
      final slowRead =
          (~busActive & ~dpDoneR & dportEn & ~privStale & slowDataEligR).named(
            'slowDataGrant',
          );
      fastLoadTry = Logic(name: 'fastLoadTry');
      fastLoadTry <=
          (dportEn &
              ~dportWe &
              ~dpDoneR &
              ~busActive &
              ~cycR &
              ~privStale &
              ~slowRead &
              fastLoadOk);
    }
    // A write never uses the fast port, so it does not wait for it.
    Logic dataGrant(Logic c) =>
        slowDataEligR == null ? c : c & (slowDataEligR | dportWe);

    Sequential(clk, [
      If(
        reset,
        then: [
          arbState < 0,
          busActive < 0,
          ifDoneR < 0,
          ifValidR < 0,
          ifRdataR < 0,
          dpDoneR < 0,
          dpValidR < 0,
          dpRdataR < 0,
          dpFaultR < 0,
          dpFaultGuestR < 0,
          ifFaultR < 0,
          isFetchWalk < 0,
          posted < 0,
          launchKind < 0,
          if (narrow) ...[adrHigh! < 0, walkHigh! < 0],
          ...ftlb.reset(),
          ...dtlb.reset(),
          satpShadowMode < 0,
          satpShadowRoot < 0,
          if (hasAsid) ...[satpShadowAsid! < 0, walkStale! < 0],
          privShadow < 0,
          cycR < 0,
          stbR < 0,
          weR < 0,
          adrR < 0,
          datMosiR < 0,
          selR < 0,
          if (checkMisaligned) restrictedR < 0,
          walking < 0,
          walkArmed < 0,
          walkAddr < 0,
          walkLevel < 0,
          reqAddr < 0,
          reqWe < 0,
          reqWdata < 0,
          reqSize < 0,
          reqPriv < 0,
          reqSum < 0,
          reqMxr < 0,
          if (reqProbe != null) reqProbe < 0,
          if (hasTwoStage) ...[
            gWalking < 0,
            gWalkArmed < 0,
            gWalkAddr < 0,
            gWalkLevel < 0,
            gReqAddr < 0,
            gTranslated < 0,
            gSaveWe < 0,
            gSaveData < 0,
            gSaveSel < 0,
          ],
        ],
        orElse: [
          ifDoneR < 0,
          ifValidR < 0,
          dpDoneR < 0,
          dpValidR < 0,
          dpFaultR < 0,
          dpFaultGuestR < 0,
          ifFaultR < 0,
          If(
            postNow,
            then: [
              if (!earlyDataDone) ...[dpDoneR < 1, dpValidR < 1],
              posted < 1,
            ],
          ),
          privShadow < (priv ?? Const(0, width: 3)),
          // Track satp so the fetch-TLB self-invalidates when it changes, and
          // flush it on sfence.vma (tlbFlushIn).
          if (hasPaging) ...[
            satpShadowMode < satpMode!,
            satpShadowRoot < satpRoot!,
            if (hasAsid) ...[
              satpShadowAsid! < asidIn!,
              If(tlbDrop!, then: [walkStale! < 1]),
            ],
            ...ftlb.commit(),
            ...dtlb.commit(),
            If(
              satpFlush | tlbFlushIn,
              then: [...ftlb.flush(), ...dtlb.flush()],
            ),
            // DTLBFC: also drop the data TLB on a privilege-mode change (satp
            // changes already flushed above) so a cached translation never
            // survives a context switch on a paranoid config.
            If(dtlbFlushOnPrivIn & privChanged, then: dtlb.flush()),
          ],

          // The read data registers take the bus data in each cycle of an
          // open access, so their enable is not the acknowledge. The done
          // flags say when the value is the answer.
          if (openCapture) ...[
            If(
              cycR & arbState.eq(1) & ~walking,
              then: [
                dpRdataR <
                    (wbDatMiso >>
                        [
                          adrR.getRange(
                            0,
                            (busConfig.effectiveSelWidth - 1).bitLength,
                          ),
                          Const(0, width: 3),
                        ].swizzle()),
              ],
            ),
            If(cycR & arbState.eq(2) & ~walking, then: [ifRdataR < wbDatMiso]),
          ],
          if (fastFetch)
            If(
              fastAck | fastErr,
              then: [ifDoneR < 1, ifValidR < fastAck, ifRdataR < fastData],
            ),
          // A response can come only while a transaction is on the bus, and a
          // launch only while none is. The two groups are apart so a launch
          // does not wait for the response logic.
          If(
            busActive & cycR,
            then: [
              If.block([
                // The data cache took the posted store, so the arbiter is free.
                // The cache holds each later data access until the store ends.
                Iff(posted & storeTaken, [
                  cycR < 0,
                  stbR < 0,
                  busActive < 0,
                  posted < 0,
                  arbState < 0,
                ]),
                // A physical bus error terminates the ORIGINAL access, including
                // errors reading PTEs. Leave the page/guest fault flags clear: done &
                // !valid & !fault denotes an access fault.
                Iff(busActive & (errLive | blockedRead), [
                  cycR < 0,
                  stbR < 0,
                  busActive < 0,
                  dpDoneR < arbState.eq(1) & ~posted,
                  posted < 0,
                  ifDoneR < arbState.eq(2),
                  if (!openCapture) ...[dpRdataR < 0, ifRdataR < 0],
                  arbState < 0,
                  if (hasPaging) ...[
                    walking < 0,
                    walkArmed < 0,
                    // A wrong-path prediction can cause a blocked fetch, so
                    // only a bus error empties the TLBs.
                    if (blockedFetch == null) ...[
                      ...ftlb.flush(),
                      ...dtlb.flush(),
                    ] else
                      If(errLive, then: [...ftlb.flush(), ...dtlb.flush()]),
                  ],
                  if (hasTwoStage) ...[
                    gWalking < 0,
                    gWalkArmed < 0,
                    gTranslated < 0,
                  ],
                ]),
                // G-stage (second-stage) PTE returned. (checked first: during a
                // G sub-walk both gWalking and walking may be set). Resolves the
                // host-physical address for the pending VS access, then resumes it.
                if (hasTwoStage)
                  Iff(busActive & ackLive & gWalking, [
                    cycR < 0,
                    stbR < 0,
                    If.block([
                      // Invalid G-PTE -> guest page fault.
                      Iff(pteInvalid(wbDatMiso), [
                        gWalking < 0,
                        gWalkArmed < 0,
                        walking < 0,
                        walkArmed < 0,
                        busActive < 0,
                        dpDoneR < 1,
                        dpValidR < 0,
                        dpFaultR < 1,
                        dpFaultGuestR < 1,
                        arbState < 0,
                      ]),
                      // G leaf. Every G-stage leaf page must be user-accessible
                      // (PTE.U=bit4), a non-U G-leaf is a guest page fault. When
                      // OK, walkAddr is now host-physical; re-arm the VS access
                      // (gTranslated=1 makes the launch fire directly) and restore
                      // its original write controls.
                      Iff(pteLeaf(wbDatMiso), [
                        If(
                          ~wbDatMiso[4],
                          then: [
                            gWalking < 0,
                            gWalkArmed < 0,
                            walking < 0,
                            walkArmed < 0,
                            busActive < 0,
                            dpDoneR < 1,
                            dpValidR < 0,
                            dpFaultR < 1,
                            dpFaultGuestR < 1,
                            arbState < 0,
                          ],
                          orElse: [
                            gWalking < 0,
                            gTranslated < 1,
                            walkArmed < 1,
                            walkAddr < leafPa(wbDatMiso, gReqAddr, gWalkLevel),
                            weR < gSaveWe,
                            datMosiR < gSaveData,
                            selR < gSaveSel,
                          ],
                        ),
                      ]),
                      // No leaf at the last level -> guest page fault.
                      Iff(~gWalkLevel.or(), [
                        gWalking < 0,
                        gWalkArmed < 0,
                        walking < 0,
                        walkArmed < 0,
                        busActive < 0,
                        dpDoneR < 1,
                        dpValidR < 0,
                        dpFaultR < 1,
                        dpFaultGuestR < 1,
                        arbState < 0,
                      ]),
                      // Pointer G-PTE -> descend.
                      Iff(Const(1), [
                        gWalkLevel < (gWalkLevel - 1),
                        gWalkArmed < 1,
                        gWalkAddr <
                            ptePtr(
                              pteNextBase(wbDatMiso),
                              vpnOf(gReqAddr, gWalkLevel - 1),
                            ),
                      ]),
                    ]),
                  ]),

                // Page-table walk: a PTE just came back.
                if (hasPaging)
                  Iff(
                    busActive &
                        ackLive &
                        walking &
                        ~(hasTwoStage ? gWalking : Const(0)),
                    [
                      // End this PTE's transaction.
                      cycR < 0,
                      stbR < 0,
                      If.block([
                        // Invalid PTE (V=0 or reserved W&&!R) -> page fault.
                        Iff(pteInvalid(wbDatMiso), [
                          walking < 0,
                          walkArmed < 0,
                          busActive < 0,
                          dpDoneR < ~isFetchWalk,
                          dpValidR < 0,
                          dpFaultR < ~isFetchWalk,
                          ifDoneR < isFetchWalk,
                          ifValidR < 0,
                          ifFaultR < isFetchWalk,
                          arbState < 0,
                        ]),
                        // Leaf PTE.
                        Iff(pteLeaf(wbDatMiso), [
                          If(
                            leafPermFault(
                                  wbDatMiso,
                                  isFetchWalk,
                                  reqWe,
                                  atPriv: priv == null && dataPriv == null
                                      ? null
                                      : reqPriv,
                                  atSum: sumIn == null ? null : reqSum,
                                  atMxr: mxrIn == null ? null : reqMxr,
                                ) |
                                adFault,
                            then: [
                              // Permission violation -> page fault.
                              walking < 0,
                              walkArmed < 0,
                              busActive < 0,
                              dpDoneR < ~isFetchWalk,
                              dpValidR < 0,
                              dpFaultR < ~isFetchWalk,
                              ifDoneR < isFetchWalk,
                              ifValidR < 0,
                              ifFaultR < isFetchWalk,
                              arbState < 0,
                            ],
                            orElse: [
                              // Arm the final translated access (guest-physical when
                              // two-stage: gTranslated<0 makes it G-translate first).
                              // Cache the walked leaf so a same-page re-access skips
                              // the walk (4KB leaves only). Fetch leaf -> ftlb, data
                              // leaf -> dtlb (single-stage only, dtlbUsable gates out
                              // guest leaves).
                              tlbFill,
                              walking < 0,
                              walkArmed < 1,
                              ...setWalk(leafPa(wbDatMiso, reqAddr, walkLevel)),
                              if (lateLaunch)
                                launchKind < 1
                              else ...[
                                weR < reqWe,
                                datMosiR < reqWdata,
                                // A fetch reads a full word; a dport uses its size.
                                selR <
                                    mux(isFetchWalk, fullSel, sizeSel(reqSize)),
                              ],
                              if (hasTwoStage) gTranslated < 0,
                            ],
                          ),
                        ]),
                        // Non-leaf at the last level (no leaf found) -> page fault.
                        Iff(~walkLevel.or(), [
                          walking < 0,
                          walkArmed < 0,
                          busActive < 0,
                          dpDoneR < ~isFetchWalk,
                          dpValidR < 0,
                          dpFaultR < ~isFetchWalk,
                          ifDoneR < isFetchWalk,
                          ifValidR < 0,
                          ifFaultR < isFetchWalk,
                          arbState < 0,
                        ]),
                        // Pointer PTE, descend to the next level.
                        Iff(Const(1), [
                          walkLevel < (walkLevel - 1),
                          walkArmed < 1,
                          ...setWalk(
                            ptePtr(
                              pteNextBase(wbDatMiso),
                              vpnOf(reqAddr, walkLevel - 1),
                            ),
                            base: () => pteNextBase(wbDatMiso),
                          ),
                          if (lateLaunch)
                            launchKind < 0
                          else ...[
                            weR < 0,
                            datMosiR < 0,
                            selR < fullSel,
                          ],
                          if (hasTwoStage) gTranslated < 0,
                        ]),
                      ]),
                    ],
                  ),

                // ACK received, complete the (non-walk) transaction.
                if (hasPaging)
                  Iff(busActive & ackLive & ~walking, [
                    cycR < 0,
                    stbR < 0,
                    busActive < 0,
                    If(
                      arbState.eq(1),
                      then: [
                        // Wishbone byte-lane convention: a sub-word load reads an
                        // aligned word with the addressed byte in its lane, so shift
                        // it back to lane 0 (mirrors the write path's lane shift);
                        // else e.g. `lbu` at byte offset 5 reads the wrong byte.
                        // Ifetch stays unshifted (the fetch unit extracts its own).
                        if (!openCapture)
                          dpRdataR <
                              (wbDatMiso >>
                                  [
                                    adrR.getRange(
                                      0,
                                      (busConfig.effectiveSelWidth - 1)
                                          .bitLength,
                                    ),
                                    Const(0, width: 3),
                                  ].swizzle()),
                        dpDoneR < ~posted & ~dataNow,
                        dpValidR < ~posted & ~dataNow,
                        posted < 0,
                      ],
                    ),
                    If(
                      arbState.eq(2),
                      then: [
                        if (!openCapture) ifRdataR < wbDatMiso,
                        ifDoneR < 1,
                        ifValidR < 1,
                      ],
                    ),
                    arbState < 0,
                  ])
                else
                  Iff(busActive & ackLive, [
                    cycR < 0,
                    stbR < 0,
                    busActive < 0,
                    If(
                      arbState.eq(1),
                      then: [
                        // Wishbone byte-lane convention: a sub-word load reads an
                        // aligned word with the addressed byte in its lane, so shift
                        // it back to lane 0 (mirrors the write path's lane shift);
                        // else e.g. `lbu` at byte offset 5 reads the wrong byte.
                        // Ifetch stays unshifted (the fetch unit extracts its own).
                        dpRdataR <
                            (wbDatMiso >>
                                [
                                  adrR.getRange(
                                    0,
                                    (busConfig.effectiveSelWidth - 1).bitLength,
                                  ),
                                  Const(0, width: 3),
                                ].swizzle()),
                        dpDoneR < ~posted & ~dataNow,
                        dpValidR < ~posted & ~dataNow,
                        posted < 0,
                      ],
                    ),
                    If(
                      arbState.eq(2),
                      then: [ifRdataR < wbDatMiso, ifDoneR < 1, ifValidR < 1],
                    ),
                    arbState < 0,
                  ]),
              ]),
            ],
            orElse: [
              If.block([
                // Launch an armed walk access once the bus is idle.
                // With two-stage active, the armed (guest-physical) address is first
                // diverted through a G-stage sub-walk; once gTranslated, it launches.
                if (hasPaging && hasTwoStage)
                  Iff(busActive & walkArmed & ~cycR, [
                    walkArmed < 0,
                    If(
                      twoStage & ~gTranslated,
                      then: [
                        gSaveWe < weR,
                        gSaveData < datMosiR,
                        gSaveSel < selR,
                        gWalking < 1,
                        gWalkLevel < gStartLevel,
                        gReqAddr < walkAddr,
                        gWalkArmed < 1,
                        gWalkAddr <
                            ptePtr(gRootBase, vpnOf(walkAddr, gStartLevel)),
                        weR < 0,
                        datMosiR < 0,
                        selR < fullSel,
                      ],
                      orElse: [cycR < 1, stbR < 1, adrR < walkAddr],
                    ),
                  ])
                else if (hasPaging)
                  Iff(busActive & walkArmed & ~cycR, [
                    walkArmed < 0,
                    If(
                      fetchRetry,
                      then: [busActive < 0, arbState < 0],
                      orElse: launchOrProbe([
                        cycR < 1,
                        stbR < 1,
                        adrR < walkAddr,
                        if (narrow) adrHigh! < walkHigh!,
                        weR < launchKind & reqWe,
                        datMosiR <
                            mux(launchKind, reqWdata, Const(0, width: xlen)),
                        selR <
                            mux(
                              launchKind & ~isFetchWalk,
                              sizeSel(reqSize),
                              fullSel,
                            ),
                      ]),
                    ),
                  ]),

                // Launch an armed G-stage (second-stage) walk access.
                if (hasTwoStage)
                  Iff(busActive & gWalkArmed & ~cycR, [
                    gWalkArmed < 0,
                    cycR < 1,
                    stbR < 1,
                    adrR < gWalkAddr,
                    weR < 0,
                    datMosiR < 0,
                    selR < fullSel,
                  ]),

                // Bus active, waiting
                Iff(busActive, []),

                // Idle, arbitrate (dport > ifetch). A requester is not granted
                // in the cycle of its own answer, so it can show its next
                // address first. The other requester can start in that cycle.
                if (checkMisaligned && hasPaging)
                  Iff(
                    dataGrant(
                      ~busActive &
                          ~dpDoneR &
                          dportEn &
                          ~privStale &
                          restrictedIn &
                          dataPagingOn &
                          invalidLoadVa,
                    ),
                    [dpDoneR < 1, dpValidR < 0, dpFaultR < 1, arbState < 0],
                  ),
                Iff(dataGrant(~busActive & ~dpDoneR & dportEn & ~privStale), [
                  if (checkMisaligned) restrictedR < restrictedIn,
                  if (reqProbe != null) reqProbe < probeIn!,
                  arbState < 1,
                  busActive < 1,
                  isFetchWalk < 0,
                  if (hasPaging)
                    If(
                      dataPagingOn,
                      then: [
                        If(
                          dtlbHit,
                          then: [
                            // Data-TLB hit: skip the walk. Re-check the permission on
                            // the cached leaf (priv/we may differ from when cached).
                            walking < 0,
                            If(
                              dtlbPermFault,
                              then: [
                                // Permission violation -> page fault.
                                busActive < 0,
                                dpDoneR < 1,
                                dpValidR < 0,
                                dpFaultR < 1,
                                arbState < 0,
                              ],
                              orElse: access(dtlbPa, [
                                // Direct translated access at the cached PA.
                                cycR < 1,
                                stbR < 1,
                                ...setAdr(dtlbPa),
                                weR < dportWe,
                                datMosiR < dportWdata,
                                selR < sizeSel(dportSize),
                              ]),
                            ),
                          ],
                          orElse: [
                            // TLB miss: start the page-table walk. Latch the request
                            // and arm the root PTE fetch (launched next cycle).
                            walking < 1,
                            if (hasAsid) walkStale! < 0,
                            walkLevel < startLevel,
                            reqAddr < dportAddr,
                            reqWe < dportWe,
                            reqWdata < dportWdata,
                            reqSize < dportSize,
                            // Freeze the privilege state this access was made at,
                            // so the leaf check at the end of the walk judges the
                            // requester and not whoever is running by then.
                            reqPriv < (dataPriv ?? Const(3, width: 3)),
                            reqSum < (sumIn ?? Const(0)),
                            reqMxr < (mxrIn ?? Const(0)),
                            walkArmed < 1,
                            ...setWalk(
                              ptePtr(rootBase, vpnOf(dportAddr, startLevel)),
                              base: () => rootBase,
                            ),
                            if (lateLaunch) launchKind < 0,
                            weR < 0,
                            datMosiR < 0,
                            selR < fullSel,
                            // The VS root pointer is guest-physical under two-stage.
                            if (hasTwoStage) gTranslated < 0,
                          ],
                        ),
                      ],
                      orElse: [
                        walking < 0,
                        ...access(dportAddr, [
                          cycR < 1,
                          stbR < 1,
                          ...setAdr(dportAddr),
                          weR < dportWe,
                          datMosiR < dportWdata,
                          selR < sizeSel(dportSize),
                        ]),
                      ],
                    )
                  else
                    ...access(dportAddr, [
                      cycR < 1,
                      stbR < 1,
                      ...setAdr(dportAddr),
                      weR < dportWe,
                      datMosiR < dportWdata,
                      selR < sizeSel(dportSize),
                    ]),
                ]),

                Iff(
                  ~busActive &
                      ~ifDoneR &
                      ~(dportEn & ~dpDoneR) &
                      ifetchEn &
                      ~privStale &
                      ~retryR1 &
                      ~retryR2 &
                      slowEligR,
                  [
                    arbState < 2,
                    busActive < 1,
                    if (hasPaging && translateFetch)
                      If(
                        fetchPagingOn,
                        then: [
                          If(
                            ftlbHit,
                            then: [
                              // Fetch-TLB hit: skip the walk. Re-check the fetch
                              // permission on the cached leaf (priv may have changed).
                              If(
                                ftlbPermFault,
                                then: [
                                  // Not fetchable now -> instruction page fault.
                                  isFetchWalk < 0,
                                  walking < 0,
                                  busActive < 0,
                                  ifDoneR < 1,
                                  ifValidR < 0,
                                  ifFaultR < 1,
                                  arbState < 0,
                                ],
                                orElse: [
                                  // Direct fetch at the cached physical address.
                                  isFetchWalk < 0,
                                  walking < 0,
                                  cycR < 1,
                                  stbR < 1,
                                  ...setAdr(ftlbPa),
                                  weR < 0,
                                  datMosiR < 0,
                                  selR < fullSel,
                                ],
                              ),
                            ],
                            orElse: [
                              // TLB miss: walk the page table for ifetchAddr as an
                              // instruction access. isFetchWalk routes the X-permission
                              // check, the fault, and the result to the ifetch ports,
                              // and the leaf is cached for subsequent re-fetches.
                              isFetchWalk < 1,
                              walking < 1,
                              if (hasAsid) walkStale! < 0,
                              walkLevel < startLevel,
                              reqAddr < ifetchAddr,
                              reqWe < 0,
                              reqWdata < 0,
                              reqSize < Const(3, width: 3),
                              // See the data port above: the fetch is judged by the
                              // privilege it was requested at.
                              reqPriv < (priv ?? Const(3, width: 3)),
                              reqSum < (sumIn ?? Const(0)),
                              reqMxr < (mxrIn ?? Const(0)),
                              walkArmed < 1,
                              ...setWalk(
                                ptePtr(rootBase, vpnOf(ifetchAddr, startLevel)),
                                base: () => rootBase,
                              ),
                              if (lateLaunch) launchKind < 0,
                              weR < 0,
                              datMosiR < 0,
                              selR < fullSel,
                              if (hasTwoStage) gTranslated < 0,
                            ],
                          ),
                        ],
                        orElse: [
                          isFetchWalk < 0,
                          walking < 0,
                          cycR < 1,
                          stbR < 1,
                          ...setAdr(ifetchAddr),
                          weR < 0,
                          datMosiR < 0,
                          selR < fullSel,
                        ],
                      )
                    else ...[
                      cycR < 1,
                      stbR < 1,
                      ...setAdr(ifetchAddr),
                      weR < 0,
                      datMosiR < 0,
                      selR < fullSel,
                    ],
                  ],
                ),
              ]),
            ],
          ),
        ],
      ),
    ]);

    // Sticky user-mode excursion probe.
    //
    // A privilege excursion into user mode is invisible after the fact: any
    // trap taken later is taken FROM supervisor, so sstatus.SPP reads 1 and the
    // excursion leaves no trace. It has to be caught while it happens. These
    // four bits set once and never clear, so a debugger can read them long
    // afterwards and learn what the core did.
    //
    //   bit 0  everUser       the core was in user mode at all
    //   bit 1  userWalk       it was in user mode while a page-table walk ran
    //   bit 2  latchMismatch  a walk accepted at effective U privilege returned
    //                         its leaf while the live access privilege was no
    //                         longer U (including MPRV/MPP changes).
    //   bit 3  userFault      an effective-U walk raised a page fault
    // Bits 0/1 track actual execution mode, not MPRV data privilege.
    //
    // It is a SEPARATE sequential block on purpose: it adds no input to the
    // walk FSM's condition cone, so it cannot slow down the logic it measures.
    if (userProbe && hasPaging && priv != null) {
      final userId = Const(PrivilegeMode.user.id, width: 3);
      final everUser = Logic(name: 'probeEverUser');
      final userWalk = Logic(name: 'probeUserWalk');
      final latchMismatch = Logic(name: 'probeLatchMismatch');
      final userFault = Logic(name: 'probeUserFault');

      final leafNow = (busActive & ackLive & walking & pteLeaf(wbDatMiso))
          .named('probeLeafNow');
      final acceptedInUser = (leafNow & reqPriv.eq(userId)).named(
        'probeAcceptedInUser',
      );

      addOutput('probe', width: 4);
      Sequential(clk, [
        If(
          reset,
          then: [everUser < 0, userWalk < 0, latchMismatch < 0, userFault < 0],
          orElse: [
            If(priv.eq(userId), then: [everUser < 1]),
            If(priv.eq(userId) & walking, then: [userWalk < 1]),
            If(
              acceptedInUser &
                  mux(isFetchWalk, priv, dataPriv ?? priv).neq(userId),
              then: [latchMismatch < 1],
            ),
            If(
              acceptedInUser &
                  leafPermFault(
                    wbDatMiso,
                    isFetchWalk,
                    reqWe,
                    atPriv: reqPriv,
                    atSum: reqSum,
                    atMxr: reqMxr,
                  ),
              then: [userFault < 1],
            ),
          ],
        ),
      ]);
      output('probe') <=
          [userFault, latchMismatch, userWalk, everUser].swizzle();
    }

    // Drive outputs from registers
    ifetchDone <= ifDoneR;
    ifetchValid <= ifValidR;
    ifetchRdata <= ifRdataR;
    // A fast load error is done with valid low and no page fault, so the
    // requester sees an access fault.
    if (fastLoadOn) {
      dportDone <= dpDoneR | dataNow | fastLoadAck | fastLoadErr;
      dportValid <= dpValidR | dataNow | fastLoadAck;
      dportRdata <= mux(fastLoadTry!, fastLoadData, dpRdataR);
    } else {
      dportDone <= dpDoneR | dataNow;
      dportValid <= dpValidR | dataNow;
      dportRdata <= dpRdataR;
    }
    // The registered part of the done, for a requester that must not wait
    // on the early store done.
    addOutput('dport_done_reg') <= dpDoneR & dpValidR;
    dportFault <= dpFaultR;
    ifetchFault <= ifFaultR;
    dportFaultGuest <= dpFaultGuestR;
    if (physicalL1 != null) {
      // The caches read their RAMs at the address of the last cycle and
      // answer when the address stays the same. In the grant cycle they get
      // the address that the grant will start, so a hit comes one cycle
      // earlier. A wrong address only costs that cycle.
      var l1Addr = adrR;
      if (earlyDataDone) {
        // With paging on, the guess keeps the page of the last access of
        // that port. The RAM index is in the page offset, so the TLB is not
        // in this path.
        const pageBits = 12;
        final dataPage = Logic(name: 'dataPage', width: adrR.width - pageBits);
        final fetchPage = Logic(
          name: 'fetchPage',
          width: adrR.width - pageBits,
        );
        Sequential(clk, [
          If(
            cycR & ~walking,
            then: [
              If(arbState.eq(1), then: [dataPage < adrR.getRange(pageBits)]),
              If(arbState.eq(2), then: [fetchPage < adrR.getRange(pageBits)]),
            ],
          ),
          if (fastLoadOn)
            If(
              fastLoadTry!,
              then: [dataPage < lowOf(fastLoadPa!).getRange(pageBits)],
            ),
        ], reset: reset);
        Logic guess(Logic paging, Logic page, Logic va) =>
            mux(paging, [page, va.getRange(0, pageBits)].swizzle(), lowOf(va));
        final dataNext = hasPaging
            ? guess(dataPagingOn, dataPage, dportAddr)
            : lowOf(dportAddr);
        Logic fetchNext() => hasPaging && translateFetch
            ? guess(fetchPagingOn, fetchPage, ifetchAddr)
            : lowOf(ifetchAddr);
        final earlyNext = fastLoadOn
            ? (hasPaging
                  ? guess(dataPagingOn, dataPage, earlyAddrIn!)
                  : lowOf(earlyAddrIn!))
            : null;
        // A fast load answers in its request cycle, and the fetch address can
        // depend on that answer. So the fetch address must not get to the
        // data cache. With the fetch port it has no use here.
        final idleNext = earlyNext == null
            ? fetchNext()
            : mux(earlyValidIn!, earlyNext, dataNext);
        l1Addr = mux(
          cycR,
          adrR,
          mux(memLoadIn & ~dpDoneR, dataNext, idleNext),
        ).named('l1Addr');
      }
      final physical = RiverPhysicalL1(
        clk,
        reset,
        narrow
            ? cycR & stbR & ~blockedRead & ~adrHigh!
            : cycR & stbR & ~blockedRead,
        l1Addr,
        weR,
        datMosiR,
        mux(
          selR.eq(1),
          Const(0, width: 3),
          mux(
            selR.eq(3),
            Const(1, width: 3),
            mux<Logic>(selR.eq(15), Const(2, width: 3), Const(3, width: 3)),
          ),
        ),
        arbState.eq(2),
        walking,
        cacheFlush == null ? Const(0) : addInput('cache_flush', cacheFlush),
        externalAck,
        externalErr,
        externalData,
        config: physicalL1,
        walkCache: walkDataCache,
        fetchValid: fastFetch ? fastWant : null,
        fetchAddr: fastFetch ? lowOf(fastPa) : null,
        retryAddr: fastFetch && lateLaunch ? lowOf(walkAddr) : null,
        loadValid: fastLoadTry,
        loadAddr: fastLoadOn ? lowOf(fastLoadPa!) : null,
        loadSelect: fastLoadOn ? ~cycR & memLoadIn & ~dpDoneR : null,
        storeDrain: storeDrain == null
            ? null
            : addInput('store_drain', storeDrain),
        exclusive: exclusive == null
            ? null
            : exclusiveIn & arbState.eq(1) & ~walking,
        pma: mmuConfig.pma,
        target: cacheTarget,
        invalValid: invalValid == null
            ? null
            : addInput('inval_valid', invalValid),
        invalAddr: invalValid == null
            ? null
            : addInput('inval_addr', invalAddr!, width: busBits),
        invalHold: invalValid == null
            ? null
            : addInput('inval_hold', invalHold!),
      );
      if (invalValid != null) {
        addOutput('inval_busy') <= physical.output('inval_busy');
        addOutput('fill_line', width: busBits) <= physical.output('fill_line');
      }

      if (fastLoadOn) {
        fastLoadCacheable <= physical.output('load_cacheable');
        fastLoadAck <= physical.output('load_ack');
        fastLoadErr <= physical.output('load_error');
        fastLoadData <= physical.output('load_data');
      }
      storeTaken <= physical.output('store_taken');
      addOutput('stores_idle') <= physical.output('stores_idle');
      if (fastFetch) {
        fastAck <= physical.output('fetch_ack');
        fastErr <= physical.output('fetch_error');
        fastData <= physical.output('fetch_data');
        fastCacheable <= physical.output('fetch_cacheable');
        if (lateLaunch) {
          retryCacheable <= physical.output('retry_cacheable');
        }
      }
      wbAck <= physical.output('response_ack');
      wbErr <= physical.output('response_error');
      wbDatMiso <= physical.output('response_data');
      wbCyc <= physical.output('cyc');
      wbStb <= physical.output('cyc');
      wbWe <= physical.output('we');
      wbAdr <= physical.output('addr');
      wbDatMosi <= physical.output('data');
      wbSel <= physical.output('sel');
      output('dataBus_LEN') <= physical.output('len');
      output('dataBus_LAST') <= physical.output('last');
      output('dataBus_LOCK') <= physical.output('lock');
      output('dataBus_LANE') <= physical.output('lane');
      for (final name in _perfEventNames) {
        output(name) <= physical.output(name);
      }
    } else {
      storeTaken <= Const(0);
      // The caches sit outside the MMU on this path, so core.dart reads their
      // events straight from them and these outputs stay quiet.
      for (final name in _perfEventNames) {
        output(name) <= Const(0);
      }
      // A rejected data beat never reaches the external bus. Page-table traffic
      // retains the existing translation path and fault handling.
      output('dataBus_LEN') <= Const(0, width: harborL1MemLenWidth);
      output('dataBus_LAST') <= Const(1);
      output('dataBus_LOCK') <= Const(0);
      final offBus = narrow ? blockedRead | adrHigh! : blockedRead;
      wbCyc <= cycR & ~offBus;
      wbStb <= stbR & ~offBus;

      wbWe <= weR;
      // Wishbone byte-lane convention at the bus boundary. The FSM tracks exact
      // byte addresses, lane-0 write data, and an unshifted size mask in selR; the
      // bus carries a word-aligned address with the byte position in SEL and the
      // data shifted into its lane. Walk accesses are word-aligned with fullSel,
      // so this is the identity for them.
      final laneBits = (busConfig.effectiveSelWidth - 1).bitLength;
      final busLane = adrR.getRange(0, laneBits).named('busLane');
      wbAdr <=
          [
            adrR.getRange(laneBits, busConfig.addressWidth),
            Const(0, width: laneBits),
          ].swizzle();
      wbDatMosi <= datMosiR << [busLane, Const(0, width: 3)].swizzle();
      wbSel <= selR << busLane;
      output('dataBus_LANE') <=
          (laneBits == 0
              ? Const(0)
              : mux(
                  riverDeviceAddress(adrR, mmuConfig.pma),
                  busLane,
                  Const(0, width: laneBits),
                ));
    }
  }
}

/// One translation cache and the entry that the lookup address selects.
///
/// With one entry the fields are registers. With more, the fields are in a
/// RAM with a combinational read, because a register for each field of each
/// entry does not route on a small FPGA. A fill then reaches the RAM one
/// cycle after the walk ends.
class _TlbEntries {
  final int xlen;
  final int _entries;
  final Logic _index;
  final List<Logic> _valid;

  /// Fields of the selected entry.
  late final Logic valid;
  late final Logic vpn;
  late final Logic pte;
  late final Logic level;

  /// The live address space identifier, and the tag of the selected entry.
  final Logic? _asid;
  late final Logic? _tag;
  // High when a pending fill must not become valid.
  final Logic? _drop;

  // A fill that waits for its write to the RAM.
  late final Logic _pending;
  late final Logic _fillVpn;
  late final Logic _fillPte;
  late final Logic _fillLevel;

  _TlbEntries(
    String name,
    int entries,
    this.xlen,
    Logic clk,
    Logic address, {
    Logic? asid,
    Logic? drop,
  }) : _entries = entries,
       _asid = asid,
       _drop = drop,
       _index = address.getRange(12, 12 + _indexBits(entries)),
       _valid = [
         for (var i = 0; i < entries; i++)
           Logic(name: entries == 1 ? '${name}Valid' : '${name}Valid_$i'),
       ] {
    final vpnWidth = xlen - 12;
    if (entries == 1) {
      valid = _valid[0];
      vpn = Logic(name: '${name}Vpn', width: vpnWidth);
      pte = Logic(name: '${name}Pte', width: xlen);
      level = Logic(name: '${name}Level', width: 3);
      _tag = asid == null
          ? null
          : Logic(name: '${name}Asid', width: asid.width);
      return;
    }
    _pending = Logic(name: '${name}FillPending');
    _fillVpn = Logic(name: '${name}FillVpn', width: vpnWidth);
    _fillPte = Logic(name: '${name}FillPte', width: xlen);
    _fillLevel = Logic(name: '${name}FillLevel', width: 3);
    final ram = HarborFifoRam(
      name: '${name}_ram',
      clk: clk,
      wrEn: _pending,
      wrAddr: _fillVpn.getRange(0, _indexBits(entries)),
      // The tag is the identifier in the cycle of the write. The fill is
      // dropped when the identifier moved after the walk started.
      wrData: [?asid, _fillLevel, _fillPte, _fillVpn].swizzle(),
      rdAddr: _index,
      depth: entries,
      zeroInit: true,
    );
    vpn = ram.rdData.getRange(0, vpnWidth);
    pte = ram.rdData.getRange(vpnWidth, vpnWidth + xlen);
    level = ram.rdData.getRange(vpnWidth + xlen, vpnWidth + xlen + 3);
    _tag = asid == null ? null : ram.rdData.getRange(vpnWidth + xlen + 3);
    var picked = _valid;
    for (var bit = 0; picked.length > 1; bit++) {
      picked = [
        for (var i = 0; i < picked.length; i += 2)
          mux(_index[bit], picked[i + 1], picked[i]),
      ];
    }
    valid = picked[0];
  }

  static int _indexBits(int entries) {
    if (entries < 1 || entries & (entries - 1) != 0) {
      throw ArgumentError.value(entries, 'entries', 'must be a power of two');
    }
    return entries == 1 ? 1 : entries.bitLength - 1;
  }

  Conditional? get _tagReset => _tag == null ? null : _tag < 0;

  /// Adds the tag test to the [hit] of the selected entry. A global leaf
  /// (bit 5 of the entry) is in each address space.
  Logic tagged(Logic hit) =>
      _tag == null ? hit : hit & (pte[5] | _tag.eq(_asid!));

  // High when the fill fields load in their own block.
  var _loadsAlone = false;

  /// Loads the fill fields on each [enable], away from the block that sets
  /// the fill. The fill must then come in a cycle where [enable] is high.
  void loadFillOn(
    Logic clk,
    Logic enable,
    Logic address,
    Logic pte,
    Logic level,
  ) {
    if (_entries == 1) return;
    _loadsAlone = true;
    Sequential(clk, [
      If(
        enable,
        then: [
          _fillVpn < address.slice(xlen - 1, 12),
          _fillPte < pte,
          _fillLevel < level,
        ],
      ),
    ]);
  }

  List<Conditional> reset() => [
    for (final entry in _valid) entry < 0,
    if (_entries == 1) ...[vpn < 0, pte < 0, level < 0, ?_tagReset],
    if (_entries > 1) _pending < 0,
    if (_entries > 1 && !_loadsAlone) ...[
      _fillVpn < 0,
      _fillPte < 0,
      _fillLevel < 0,
    ],
  ];

  List<Conditional> flush() => [
    for (final entry in _valid) entry < 0,
    if (_entries > 1) _pending < 0,
  ];

  /// Marks the entry of a pending fill valid as the RAM takes its fields.
  /// This must come before each flush and each fill in the same block.
  List<Conditional> commit() {
    if (_entries == 1) return [];
    final index = _fillVpn.getRange(0, _indexBits(_entries));
    return [
      _pending < 0,
      for (var i = 0; i < _entries; i++)
        If(
          _pending & index.eq(i),
          then: [_drop == null ? _valid[i] < 1 : _valid[i] < ~_drop],
        ),
    ];
  }

  /// Stores a translation in the entry that [address] maps to.
  List<Conditional> fill(Logic address, Logic pte, Logic level) {
    final vpn = address.slice(xlen - 1, 12);
    if (_entries == 1) {
      return [
        valid < 1,
        this.vpn < vpn,
        this.pte < pte,
        this.level < level,
        if (_tag != null) _tag < _asid!,
      ];
    }
    if (_loadsAlone) return [_pending < 1];
    return [_pending < 1, _fillVpn < vpn, _fillPte < pte, _fillLevel < level];
  }
}
