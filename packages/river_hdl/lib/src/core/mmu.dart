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
    Logic? nextFetchOnDone,
    Logic? wbErr,
    // Opt-in full-beat reads from the misaligned integer-load sequencer.
    // Check the translated physical beat against explicit safe RAM PMAs.
    Logic? restrictedRead,
    Logic? satpMode,
    Logic? satpRoot,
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
    HarborDeviceTarget? cacheTarget,
    Logic? cacheFlush,
    // Line invalidates for the physical data cache from a DMA snoop. With
    // them the MMU has the outputs `inval_busy` and `fill_line`.
    Logic? invalValid,
    Logic? invalAddr,
    Logic? invalHold,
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
          busConfig.addressWidth != xlen ||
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

    // Two-stage (hypervisor G-stage) wiring is present only when all three are
    // provided AND single-stage paging exists to build on.
    final hasTwoStage =
        hasPaging && virtIn != null && gMode != null && gRoot != null;
    virtIn = hasTwoStage ? addInput('virt', virtIn) : null;
    gMode = hasTwoStage ? addInput('g_mode', gMode, width: 4) : null;
    gRoot = hasTwoStage ? addInput('g_root', gRoot, width: xlen) : null;

    // Privilege/permission inputs for leaf checks (U-bit, SUM, MXR). When not
    // wired, the leaf check falls back to R/W only (the pre-existing behavior).
    final priv = privMode == null ? null : addInput('priv', privMode, width: 3);
    final dataPriv = dataPrivMode == null
        ? priv
        : addInput('dataPriv', dataPrivMode, width: 3);
    final sumIn = sum == null ? null : addInput('sum', sum);
    final mxrIn = mxr == null ? null : addInput('mxr', mxr);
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
    final laneWidth = (busConfig.effectiveSelWidth - 1).bitLength;
    addOutput('dataBus_LANE', width: laneWidth == 0 ? 1 : laneWidth);

    // Cache performance events for the mhpmcounter CSRs. They stay zero when
    // the caches sit outside the MMU, where core.dart reads them directly.
    for (final name in _perfEventNames) {
      addOutput(name);
    }

    // Internal registers
    final arbState = Logic(name: 'arbState', width: 2);
    final busActiveState = Logic(name: 'busActiveState');
    final busActive = Logic(name: 'busActive');
    final ifDoneR = Logic(name: 'ifDoneR');
    final ifDone = Logic(name: 'ifDone');
    final ifRdataR = Logic(name: 'ifRdataR', width: xlen);
    // Retiming the capture enable keeps a late cache-hit ACK off the wide
    // payload register. Sample data every cycle, then select it with the
    // registered capture pulse. The held copy preserves the idle output too.
    final ifResponseCapture = physicalL1 == null
        ? null
        : Logic(name: 'ifResponseCapture');
    final ifResponseZero = physicalL1 == null
        ? null
        : Logic(name: 'ifResponseZero');
    if (ifResponseCapture != null) {
      final sample = Logic(name: 'ifResponseSample', width: xlen);
      final held = Logic(name: 'ifResponseHeld', width: xlen);
      final capturedData = mux(ifResponseZero!, Const(0, width: xlen), sample);
      Sequential(clk, [sample < wbDatMiso]);
      Sequential(clk, [
        If(
          reset,
          then: [held < 0],
          orElse: [
            If(ifResponseCapture, then: [held < capturedData]),
          ],
        ),
      ]);
      ifRdataR <= mux(ifResponseCapture, capturedData, held);
    }
    List<Conditional> captureFetchData({bool zero = false}) =>
        ifResponseCapture == null
        ? [ifRdataR < (zero ? Const(0, width: xlen) : wbDatMiso)]
        : [ifResponseCapture < 1, if (zero) ifResponseZero! < 1];

    final adrR = Logic(name: 'adrR', width: busConfig.addressWidth);
    final dpDoneR = Logic(name: 'dpDoneR');
    // A completing port holds its old address until it sees done. The other
    // port can use the idle bus during that response cycle.
    final dataReady = dportEn & ~dpDoneR;
    // Buffered fetch can present the next address on the response cycle.
    final advanceFetch = nextFetchOnDone == null
        ? Const(0)
        : addInput('next_fetch_on_done', nextFetchOnDone);
    final fetchReady = ifetchEn & (~ifDone | advanceFetch);
    final dpValidR = Logic(name: 'dpValidR');
    final dpRdataR = Logic(name: 'dpRdataR', width: xlen);
    // Sample the response and byte lane together before aligning the data.
    // The held copy keeps the data stable between responses.
    final dpResponseCapture = physicalL1 == null
        ? null
        : Logic(name: 'dpResponseCapture');
    final dpResponseZero = physicalL1 == null
        ? null
        : Logic(name: 'dpResponseZero');
    final alignedResponse = Logic(name: 'alignedResponse', width: xlen);
    if (dpResponseCapture != null) {
      final sample = Logic(name: 'dpResponseSample', width: xlen);
      final laneWidth = (busConfig.effectiveSelWidth - 1).bitLength;
      final lane = Logic(name: 'dpResponseLane', width: laneWidth);
      final held = Logic(name: 'dpResponseHeld', width: xlen);
      // Join successful reads and zero responses after their capture flops.
      final responseZero = dpResponseZero!;
      final responseReady = dpResponseCapture | responseZero;
      final capturedData = mux(
        responseZero,
        Const(0, width: xlen),
        sample >> [lane, Const(0, width: 3)].swizzle(),
      );
      Sequential(clk, [sample < wbDatMiso, lane < adrR.getRange(0, laneWidth)]);
      Sequential(clk, [
        If(
          reset,
          then: [held < 0],
          orElse: [
            If(responseReady, then: [held < capturedData]),
          ],
        ),
      ]);
      dpRdataR <= mux(responseReady, capturedData, held);
    }
    List<Conditional> captureData({bool zero = false}) =>
        dpResponseCapture == null
        ? [dpRdataR < (zero ? Const(0, width: xlen) : alignedResponse)]
        : [if (zero) dpResponseZero! < 1 else dpResponseCapture < 1];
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
    // Svadu hardware A/D update: after a leaf read whose A (or, for a write, D)
    // bit needs setting, the walk writes the updated PTE back to memory (an extra
    // bus transaction) before the translated access. `adWrite` is 1 while that
    // writeback is in flight; `adTransPa` stashes the translated PA to resume.
    final adWrite = Logic(name: 'adWrite');
    // What the armed access of a walk is: 0 a read of the next table entry,
    // 1 the access of the request, 2 the write of an updated entry. The
    // launch sets the bus controls from it, so the controls do not wait for
    // the acknowledge of the entry before.
    final lateLaunch = hasPaging && !hasTwoStage;
    // A physical-cache PTE response gets a register boundary before permission
    // and fault decoding. The active walk retains its owner and request state
    // until this response is consumed; ordinary data responses bypass it.
    final bufferWalkResponses = lateLaunch && physicalL1 != null;
    final ifValidR = bufferWalkResponses ? null : Logic(name: 'ifValidR');
    final physicalFetchAck = bufferWalkResponses
        ? Logic(name: 'physicalFetchAck')
        : null;
    final physicalDataAck = bufferWalkResponses
        ? Logic(name: 'physicalDataAck')
        : null;
    final walkBypassAck = bufferWalkResponses
        ? Logic(name: 'walkBypassAck')
        : null;
    final walkBypassDone = bufferWalkResponses
        ? Logic(name: 'walkBypassDone')
        : null;
    final walkBypassData = bufferWalkResponses
        ? Logic(name: 'walkBypassData', width: xlen)
        : null;
    final walkResponsePending = bufferWalkResponses
        ? Logic(name: 'walkResponsePending')
        : Const(0);
    final pteData = bufferWalkResponses
        ? Logic(name: 'walkResponseData', width: busConfig.dataWidth)
        : wbDatMiso;
    // Ownership only has meaning while a transaction is active. Keep the
    // stored owner across completion so cache responses do not drive its D
    // input; every accepted request supplies a fresh owner.
    final activeOwner = lateLaunch
        ? mux<Logic>(busActive, arbState, Const(0, width: 2))
        : arbState;
    final launchKind = Logic(name: 'launchKind', width: 2);
    final adPte = Logic(name: 'adPte', width: xlen);
    final adTransPa = Logic(name: 'adTransPa', width: busConfig.addressWidth);

    // Single-entry instruction-fetch TLB. Caches the last walked fetch
    // translation so the lockstep front-end (which re-presents the same
    // instruction each cycle) does not re-walk per fetch and starve the data
    // port. `ftlbPte` holds the leaf so the permission check re-runs per access
    // (priv may change). Invalidated on satp change.
    final ftlb = _TlbEntries('ftlb', fetchTlbEntries, xlen, clk, ifetchAddr);
    final ftlbValid = ftlb.valid;
    final ftlbVpn = ftlb.vpn;
    final ftlbPte = ftlb.pte;
    // Leaf level of the cached fetch translation, so a hit composes the physical
    // address with the right superpage offset.
    final ftlbLevel = ftlb.level;
    // Single-entry data TLB (mirrors the fetch TLB). `dtlbPte` holds the leaf so
    // R/W/U re-checks per access. Single-stage only: guest (two-stage) accesses
    // always walk (the cached leaf would be guest-physical). Flushed with ftlb.
    final dtlb = _TlbEntries('dtlb', dataTlbEntries, xlen, clk, dportAddr);
    final dtlbValid = dtlb.valid;
    final dtlbVpn = dtlb.vpn;
    final dtlbPte = dtlb.pte;
    // Leaf level of the cached data translation (see ftlbLevel).
    final dtlbLevel = dtlb.level;
    final satpShadowMode = Logic(name: 'satpShadowMode', width: 4);
    final satpShadowRoot = Logic(name: 'satpShadowRoot', width: xlen);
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

    // PTE byte address. Every base is page aligned and vpn * 8 fits in the
    // page offset, so the address is a concatenation and needs no adder.
    Logic ptePtr(Logic base, Logic vpn) =>
        [base.getRange(12), vpn, Const(0, width: 3)].swizzle();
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
    // Gated on hasPaging: leafPa/leafPermFault assume an Sv39/Sv48 (64-bit) PTE
    // layout, so they must not elaborate for non-paging (e.g. RV32) configs.
    final ftlbHit = hasPaging
        ? (ftlbValid &
              ~satpChanged &
              ifetchAddr.slice(xlen - 1, 12).eq(ftlbVpn))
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
        ? (dtlbValid &
              ~satpChanged &
              dtlbUsable &
              // A write to a page cached not-yet-dirty (D=0, bit 7) must re-walk
              // so the Svadu writeback sets the D bit; reads always hit (A is
              // already set on the cached leaf).
              ~(dportWe & ~dtlbPte[7]) &
              dportAddr.slice(xlen - 1, 12).eq(dtlbVpn))
        : Const(0);
    final dtlbPermFault = hasPaging
        ? leafPermFault(dtlbPte, Const(0), dportWe)
        : Const(0);
    // Svadu hardware A/D update (single-stage only; two-stage A/D is deferred).
    // After a leaf read, set A (bit 6) and, for a write, D (bit 7); if the bit
    // was not already set, write the updated PTE back before the access.
    final adABit = Const(1, width: xlen) << 6;
    final adDBit = Const(1, width: xlen) << 7;
    final pteWithAd = hasPaging
        ? pteData | adABit | mux(reqWe, adDBit, Const(0, width: xlen))
        : Const(0, width: xlen);
    final adDoWrite = hasPaging
        ? ((~pteData[6] | (reqWe & ~pteData[7])) & dtlbUsable)
        : Const(0);
    final walkLeafFault = hasPaging
        ? leafPermFault(
            pteData,
            isFetchWalk,
            reqWe,
            atPriv: priv == null && dataPriv == null ? null : reqPriv,
            atSum: sumIn == null ? null : reqSum,
            atMxr: mxrIn == null ? null : reqMxr,
          )
        : Const(0);
    final bufferedWalkDecode = busActive & walking & walkResponsePending;
    final dtlbPa = hasPaging
        ? leafPa(dtlbPte, dportAddr, dtlbLevel)
        : Const(0, width: xlen);

    // A transfer ends on ONE acknowledge. Raw ACK acceptance is qualified by
    // cycR, the registered CYC the MMU is driving, so an acknowledge that arrives
    // when the MMU owns no transaction is ignored. Buffered PTE reads turn that
    // accepted ACK into one pending pulse for the following decode cycle.
    // Without this, a slave that held ACK for a second cycle (after the MMU had
    // already dropped CYC) was read as the NEXT page-table entry: the walk
    // descended a level on a PTE it had already consumed, read a table entry
    // that belongs to no part of the translation, found it empty, and raised an
    // instruction page fault on a valid executable page. The Harbor register
    // slice pulses ACK for one cycle, so the shipped fabric never did this, but
    // the FSM must not depend on that. cycR and stbR are always written
    // together, so cycR alone names a live transaction and costs one AND term.
    // ERR is terminal even for slaves that assert ACK and ERR together.
    final rawAck = (cycR & wbAck & ~wbErr).named('rawAck');
    final captureWalkResponse = bufferWalkResponses
        ? (busActive & walking & walkBypassAck!)
        : Const(0);
    final ackLive =
        (bufferWalkResponses
                ? ((rawAck & ~walking) | walkResponsePending)
                : rawAck)
            .named('ackLive');
    final errLive = (cycR & wbErr).named('errLive');
    if (bufferWalkResponses) {
      Sequential(clk, reset: reset, [
        walkResponsePending < captureWalkResponse,
      ]);
      // Pending is resettable; an unoccupied payload has no architectural use.
      Sequential(clk, [
        If(~reset & captureWalkResponse, then: [pteData < walkBypassData!]),
      ]);
    }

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
          activeOwner.eq(1) &
          ~weR &
          ~permitted &
          (hasPaging ? ~walking & ~adWrite : Const(1));
      if (hasPaging && xlen == 64) {
        for (final entry in [(8, 39), (9, 48), (10, 57)]) {
          invalidLoadVa |=
              satpMode!.eq(entry.$1) &
              dportAddr.neq(dportAddr.getRange(0, entry.$2).signExtend(xlen));
        }
      }
    }

    alignedResponse <=
        wbDatMiso >>
            [
              adrR.getRange(0, (busConfig.effectiveSelWidth - 1).bitLength),
              Const(0, width: 3),
            ].swizzle();

    final responseError = (busActive & (errLive | blockedRead)).named(
      'responseError',
    );
    final accessAck = (busActive & rawAck & ~walking & ~adWrite).named(
      'accessAck',
    );
    final accessComplete = (busActive & ackLive & ~walking & ~adWrite).named(
      'accessComplete',
    );
    if (bufferWalkResponses) {
      // Retire a terminal response at the same edge as ownership updates,
      // without feeding the cache response through the ownership state mux.
      final completed = Logic(name: 'busAccessCompleted');
      final failed = Logic(name: 'busAccessFailed');
      Sequential(clk, reset: reset, [
        completed < accessComplete,
        failed < responseError,
      ]);
      busActive <= busActiveState & ~completed & ~failed;
    } else {
      busActive <= busActiveState;
    }
    if (bufferWalkResponses) {
      // The single-stage buffered path can complete a fetch independently
      // of the page-walk fault mux. Fetch ACK bypasses the shared data response.
      // A saved walk retains the existing error priority.
      final accessDone = Logic(name: 'ifAccessDoneR');
      Sequential(clk, [
        accessDone <
            (~reset &
                busActive &
                activeOwner.eq(2) &
                ~walking &
                ~adWrite &
                ((cycR & physicalFetchAck!) |
                    (walkResponsePending & ~responseError))),
      ]);
      ifDone <= ifDoneR | accessDone;
      ifetchValid <= accessDone;
    } else {
      ifDone <= ifDoneR;
      ifetchValid <= ifValidR!;
    }
    Sequential(clk, [
      If(
        reset,
        then: [
          arbState < 0,
          busActiveState < 0,
          ifDoneR < 0,
          if (ifValidR != null) ifValidR < 0,
          if (ifResponseCapture == null) ifRdataR < 0,
          if (ifResponseCapture != null) ...[
            ifResponseCapture < 0,
            ifResponseZero! < 0,
          ],
          dpDoneR < 0,
          dpValidR < 0,
          if (dpResponseCapture == null) dpRdataR < 0,
          if (dpResponseCapture != null) ...[
            dpResponseCapture < 0,
            dpResponseZero! < 0,
          ],
          dpFaultR < 0,
          dpFaultGuestR < 0,
          ifFaultR < 0,
          isFetchWalk < 0,
          adWrite < 0,
          launchKind < 0,
          adPte < 0,
          adTransPa < 0,
          ...ftlb.reset(),
          ...dtlb.reset(),
          satpShadowMode < 0,
          satpShadowRoot < 0,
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
          if (bufferWalkResponses) busActiveState < busActive,
          if (ifResponseCapture != null) ...[
            ifResponseCapture < 0,
            ifResponseZero! < 0,
          ],
          if (dpResponseCapture != null) ...[
            dpResponseCapture < 0,
            dpResponseZero! < 0,
          ],
          ifDoneR < 0,
          if (ifValidR != null) ifValidR < 0,
          dpDoneR < 0,
          dpValidR < 0,
          dpFaultR < 0,
          dpFaultGuestR < 0,
          ifFaultR < 0,
          privShadow < (priv ?? Const(0, width: 3)),
          // Track satp so the fetch-TLB self-invalidates when it changes, and
          // flush it on sfence.vma (tlbFlushIn).
          if (hasPaging) ...[
            satpShadowMode < satpMode!,
            satpShadowRoot < satpRoot!,
            ...ftlb.commit(),
            ...dtlb.commit(),
            If(
              satpChanged | tlbFlushIn,
              then: [...ftlb.flush(), ...dtlb.flush()],
            ),
            // DTLBFC: also drop the data TLB on a privilege-mode change (satp
            // changes already flushed above) so a cached translation never
            // survives a context switch on a paranoid config.
            If(dtlbFlushOnPrivIn & privChanged, then: dtlb.flush()),
          ],

          // Prepare the initial root pointer while idle. Acceptance can wait
          // for cache/TLB checks without putting those checks on walkAddr's
          // enable. An active or armed walk retains its address; data keeps
          // priority over fetch. Two-stage walks retain their original path.
          if (lateLaunch)
            If(
              ~busActive & ~walkArmed,
              then: [
                launchKind < 0,
                walkAddr <
                    ptePtr(
                      rootBase,
                      vpnOf(mux(dataReady, dportAddr, ifetchAddr), startLevel),
                    ),
              ],
            ),

          // In a single-stage walk, prepare the translated address before
          // cache and permission checks settle. The accepted value is held
          // throughout A/D writeback, which is the only phase that consumes it.
          if (lateLaunch)
            If(
              ~adWrite,
              then: [adTransPa < leafPa(pteData, reqAddr, walkLevel)],
            ),

          // Prepare the following address while the PTE read is in flight.
          // adrR retains the current pointer for an A/D writeback.
          if (lateLaunch) ...[
            If(
              (cycR & walking) | walkResponsePending,
              then: [
                launchKind <
                    mux(
                      pteLeaf(pteData),
                      mux<Logic>(
                        adDoWrite,
                        Const(2, width: 2),
                        Const(1, width: 2),
                      ),
                      Const(0, width: 2),
                    ),
                walkAddr <
                    mux(
                      pteLeaf(pteData),
                      leafPa(pteData, reqAddr, walkLevel),
                      ptePtr(
                        pteNextBase(pteData),
                        vpnOf(reqAddr, walkLevel - 1),
                      ),
                    ),
              ],
            ),
            If(adWrite, then: [walkAddr < adTransPa, launchKind < 1]),
          ],

          // An entry that the walker reads is held for its write back.
          if (lateLaunch)
            If(
              (cycR & walking) | walkResponsePending,
              then: [adPte < pteWithAd],
            ),

          // End a live bus cycle independently of response dispatch.
          if (bufferWalkResponses)
            If(
              busActive &
                  (captureWalkResponse |
                      errLive |
                      blockedRead |
                      (~walking & mux(adWrite, walkBypassAck!, rawAck))),
              then: [cycR < 0, stbR < 0],
            ),

          // A saved PTE has no live bus response. Its A/D decision can bypass
          // the arbitration for cache responses.
          if (bufferWalkResponses) ...[
            If(busActive & adWrite & walkBypassDone!, then: [adWrite < 0]),
            If(
              bufferedWalkDecode,
              then: [
                ...ftlb.captureFill(reqAddr, pteWithAd, walkLevel),
                ...dtlb.captureFill(reqAddr, pteWithAd, walkLevel),
              ],
            ),
            If(
              bufferedWalkDecode &
                  ~pteInvalid(pteData) &
                  pteLeaf(pteData) &
                  ~walkLeafFault &
                  adDoWrite,
              then: [adWrite < 1],
            ),
          ],

          if (bufferWalkResponses) ...[
            // The registered zero response takes priority on an error.
            If(
              busActive &
                  cycR &
                  physicalDataAck! &
                  ~walking &
                  ~adWrite &
                  activeOwner.eq(1),
              then: captureData(),
            ),
            If(
              responseError,
              then: [
                ...captureData(zero: true),
                ...captureFetchData(zero: true),
              ],
              orElse: [
                If(accessAck & activeOwner.eq(2), then: captureFetchData()),
              ],
            ),
          ],

          // A response belongs to a live bus transaction or a saved PTE.
          // Keep both apart from launching the following access, so a launch
          // does not wait for the response logic.
          If(
            busActive & (cycR | walkResponsePending),
            then: [
              If.block([
                // A physical bus error terminates the ORIGINAL access, including
                // errors reading PTEs or writing A/D bits. Leave the page/guest
                // fault flags clear: done & !valid & !fault denotes an access fault.
                Iff(responseError, [
                  if (!bufferWalkResponses) ...[cycR < 0, stbR < 0],
                  if (!bufferWalkResponses) busActiveState < 0,
                  dpDoneR < activeOwner.eq(1),
                  ifDoneR < activeOwner.eq(2),
                  if (!bufferWalkResponses) ...[
                    ...captureData(zero: true),
                    ...captureFetchData(zero: true),
                  ],
                  if (!lateLaunch) arbState < 0,
                  if (hasPaging) ...[
                    walking < 0,
                    walkArmed < 0,
                    if (!bufferWalkResponses) adWrite < 0,
                    ...ftlb.flush(),
                    ...dtlb.flush(),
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
                      Iff(pteInvalid(pteData), [
                        gWalking < 0,
                        gWalkArmed < 0,
                        walking < 0,
                        walkArmed < 0,
                        busActiveState < 0,
                        dpDoneR < 1,
                        dpValidR < 0,
                        dpFaultR < 1,
                        dpFaultGuestR < 1,
                        if (!lateLaunch) arbState < 0,
                      ]),
                      // G leaf. Every G-stage leaf page must be user-accessible
                      // (PTE.U=bit4), a non-U G-leaf is a guest page fault. When
                      // OK, walkAddr is now host-physical; re-arm the VS access
                      // (gTranslated=1 makes the launch fire directly) and restore
                      // its original write controls.
                      Iff(pteLeaf(pteData), [
                        If(
                          ~pteData[4],
                          then: [
                            gWalking < 0,
                            gWalkArmed < 0,
                            walking < 0,
                            walkArmed < 0,
                            busActiveState < 0,
                            dpDoneR < 1,
                            dpValidR < 0,
                            dpFaultR < 1,
                            dpFaultGuestR < 1,
                            if (!lateLaunch) arbState < 0,
                          ],
                          orElse: [
                            gWalking < 0,
                            gTranslated < 1,
                            walkArmed < 1,
                            walkAddr < leafPa(pteData, gReqAddr, gWalkLevel),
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
                        busActiveState < 0,
                        dpDoneR < 1,
                        dpValidR < 0,
                        dpFaultR < 1,
                        dpFaultGuestR < 1,
                        if (!lateLaunch) arbState < 0,
                      ]),
                      // Pointer G-PTE -> descend.
                      Iff(Const(1), [
                        gWalkLevel < (gWalkLevel - 1),
                        gWalkArmed < 1,
                        gWalkAddr <
                            ptePtr(
                              pteNextBase(pteData),
                              vpnOf(gReqAddr, gWalkLevel - 1),
                            ),
                      ]),
                    ]),
                  ]),

                // Page-table walk: a PTE just came back.
                if (hasPaging)
                  Iff(
                    bufferWalkResponses
                        ? bufferedWalkDecode
                        : busActive &
                              ackLive &
                              walking &
                              ~(hasTwoStage ? gWalking : Const(0)),
                    [
                      // Prepare the next address before validity/permission
                      // checks finish. A fault discards it. An A/D writeback
                      // still needs the current PTE pointer, so retain that.
                      if (!lateLaunch)
                        If(
                          ~pteLeaf(pteData) | ~adDoWrite,
                          then: [
                            walkAddr <
                                mux(
                                  pteLeaf(pteData),
                                  leafPa(pteData, reqAddr, walkLevel),
                                  ptePtr(
                                    pteNextBase(pteData),
                                    vpnOf(reqAddr, walkLevel - 1),
                                  ),
                                ),
                          ],
                        ),
                      if (!bufferWalkResponses) ...[
                        ...ftlb.captureFill(reqAddr, pteWithAd, walkLevel),
                        ...dtlb.captureFill(reqAddr, pteWithAd, walkLevel),
                      ],
                      if (!bufferWalkResponses) ...[cycR < 0, stbR < 0],
                      If.block([
                        // Invalid PTE (V=0 or reserved W&&!R) -> page fault.
                        Iff(pteInvalid(pteData), [
                          walking < 0,
                          walkArmed < 0,
                          busActiveState < 0,
                          dpDoneR < ~isFetchWalk,
                          dpValidR < 0,
                          dpFaultR < ~isFetchWalk,
                          ifDoneR < isFetchWalk,
                          if (ifValidR != null) ifValidR < 0,
                          ifFaultR < isFetchWalk,
                          if (!lateLaunch) arbState < 0,
                        ]),
                        // Leaf PTE.
                        Iff(pteLeaf(pteData), [
                          If(
                            walkLeafFault,
                            then: [
                              // Permission violation -> page fault.
                              walking < 0,
                              walkArmed < 0,
                              busActiveState < 0,
                              dpDoneR < ~isFetchWalk,
                              dpValidR < 0,
                              dpFaultR < ~isFetchWalk,
                              ifDoneR < isFetchWalk,
                              if (ifValidR != null) ifValidR < 0,
                              ifFaultR < isFetchWalk,
                              if (!lateLaunch) arbState < 0,
                            ],
                            orElse: [
                              // Arm the final translated access (guest-physical when
                              // two-stage: gTranslated<0 makes it G-translate first).
                              // Cache the walked leaf so a same-page re-access skips
                              // the walk (4KB leaves only). Fetch leaf -> ftlb, data
                              // leaf -> dtlb (single-stage only, dtlbUsable gates out
                              // guest leaves). Cache the A/D-updated leaf so a hit
                              // reflects the post-Svadu state.
                              If(
                                isFetchWalk,
                                then: ftlb.fill(reqAddr, pteWithAd, walkLevel),
                                orElse: [
                                  If(
                                    dtlbUsable,
                                    then: dtlb.fill(
                                      reqAddr,
                                      pteWithAd,
                                      walkLevel,
                                    ),
                                  ),
                                ],
                              ),
                              walking < 0,
                              If(
                                adDoWrite,
                                then: [
                                  // Write the updated PTE back to its address,
                                  // then resume the translated access.
                                  if (!bufferWalkResponses) adWrite < 1,
                                  if (!lateLaunch)
                                    adTransPa <
                                        leafPa(pteData, reqAddr, walkLevel),
                                  walkArmed < 1,
                                  if (!lateLaunch) ...[
                                    weR < 1,
                                    datMosiR < pteWithAd,
                                    selR < fullSel,
                                  ],
                                ],
                                orElse: [
                                  // A/D already set: arm the translated access directly.
                                  walkArmed < 1,
                                  if (!lateLaunch) ...[
                                    weR < reqWe,
                                    datMosiR < reqWdata,
                                    // A fetch reads a full word; a dport uses its size.
                                    selR <
                                        mux(
                                          isFetchWalk,
                                          fullSel,
                                          sizeSel(reqSize),
                                        ),
                                  ],
                                  if (hasTwoStage) gTranslated < 0,
                                ],
                              ),
                            ],
                          ),
                        ]),
                        // Non-leaf at the last level (no leaf found) -> page fault.
                        Iff(~walkLevel.or(), [
                          walking < 0,
                          walkArmed < 0,
                          busActiveState < 0,
                          dpDoneR < ~isFetchWalk,
                          dpValidR < 0,
                          dpFaultR < ~isFetchWalk,
                          ifDoneR < isFetchWalk,
                          if (ifValidR != null) ifValidR < 0,
                          ifFaultR < isFetchWalk,
                          if (!lateLaunch) arbState < 0,
                        ]),
                        // Pointer PTE, descend to the next level.
                        Iff(Const(1), [
                          walkLevel < (walkLevel - 1),
                          walkArmed < 1,
                          if (!lateLaunch) ...[
                            weR < 0,
                            datMosiR < 0,
                            selR < fullSel,
                          ],
                          if (hasTwoStage) gTranslated < 0,
                        ]),
                      ]),
                    ],
                  ),

                // Svadu A/D PTE writeback completed: resume with the access.
                if (hasPaging)
                  Iff(
                    busActive &
                        (bufferWalkResponses ? walkBypassAck! : ackLive) &
                        adWrite,
                    [
                      if (!bufferWalkResponses) ...[cycR < 0, stbR < 0],
                      if (!bufferWalkResponses) adWrite < 0,
                      walkArmed < 1,
                      if (!lateLaunch) walkAddr < adTransPa,
                      if (!lateLaunch) ...[
                        weR < reqWe,
                        datMosiR < reqWdata,
                        selR < mux(isFetchWalk, fullSel, sizeSel(reqSize)),
                      ],
                      if (hasTwoStage) gTranslated < 0,
                    ],
                  ),

                // ACK received, complete the (non-walk) transaction.
                if (hasPaging)
                  Iff(accessComplete, [
                    if (!bufferWalkResponses) ...[cycR < 0, stbR < 0],
                    if (!bufferWalkResponses) busActiveState < 0,
                    If(
                      activeOwner.eq(1),
                      then: [
                        // Wishbone byte-lane convention: a sub-word load reads an
                        // aligned word with the addressed byte in its lane, so shift
                        // it back to lane 0 (mirrors the write path's lane shift);
                        // else e.g. `lbu` at byte offset 5 reads the wrong byte.
                        // Ifetch stays unshifted (the fetch unit extracts its own).
                        if (!bufferWalkResponses) ...captureData(),
                        dpDoneR < 1,
                        dpValidR < 1,
                      ],
                    ),
                    If(
                      activeOwner.eq(2),
                      then: [
                        if (!bufferWalkResponses) ...captureFetchData(),
                        if (!bufferWalkResponses) ifDoneR < 1,
                        if (ifValidR != null) ifValidR < 1,
                      ],
                    ),
                    if (!lateLaunch) arbState < 0,
                  ])
                else
                  Iff(busActive & ackLive, [
                    cycR < 0,
                    stbR < 0,
                    busActiveState < 0,
                    If(
                      activeOwner.eq(1),
                      then: [
                        // Wishbone byte-lane convention: a sub-word load reads an
                        // aligned word with the addressed byte in its lane, so shift
                        // it back to lane 0 (mirrors the write path's lane shift);
                        // else e.g. `lbu` at byte offset 5 reads the wrong byte.
                        // Ifetch stays unshifted (the fetch unit extracts its own).
                        ...captureData(),
                        dpDoneR < 1,
                        dpValidR < 1,
                      ],
                    ),
                    If(
                      activeOwner.eq(2),
                      then: [...captureFetchData(), ifDoneR < 1, ifValidR! < 1],
                    ),
                    if (!lateLaunch) arbState < 0,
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
                    cycR < 1,
                    stbR < 1,
                    // A/D writeback uses the address of the accepted read.
                    If(~launchKind[1], then: [adrR < walkAddr]),
                    weR < mux(launchKind[1], Const(1), launchKind[0] & reqWe),
                    datMosiR <
                        mux(
                          launchKind[1],
                          adPte,
                          mux(launchKind[0], reqWdata, Const(0, width: xlen)),
                        ),
                    selR <
                        mux(
                          launchKind[0] & ~isFetchWalk,
                          sizeSel(reqSize),
                          fullSel,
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

                // Idle, arbitrate among eligible ports (dport > ifetch).
                if (checkMisaligned && hasPaging)
                  Iff(
                    ~busActive &
                        dataReady &
                        restrictedIn &
                        dataPagingOn &
                        invalidLoadVa,
                    [
                      dpDoneR < 1,
                      dpValidR < 0,
                      dpFaultR < 1,
                      if (!lateLaunch) arbState < 0,
                    ],
                  ),
                Iff(~busActive & dataReady, [
                  // Prepare the root pointer without waiting for the TLB
                  // comparison. It is consumed only after a miss arms a walk;
                  // an already armed address must remain intact.
                  if (hasPaging && !lateLaunch)
                    If(
                      dataPagingOn & ~walkArmed,
                      then: [
                        walkAddr <
                            ptePtr(rootBase, vpnOf(dportAddr, startLevel)),
                      ],
                    ),
                  if (checkMisaligned) restrictedR < restrictedIn,
                  arbState < 1,
                  busActiveState < 1,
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
                                busActiveState < 0,
                                dpDoneR < 1,
                                dpValidR < 0,
                                dpFaultR < 1,
                                if (!lateLaunch) arbState < 0,
                              ],
                              orElse: [
                                // Direct translated access at the cached PA.
                                cycR < 1,
                                stbR < 1,
                                adrR < dtlbPa,
                                weR < dportWe,
                                datMosiR < dportWdata,
                                selR < sizeSel(dportSize),
                              ],
                            ),
                          ],
                          orElse: [
                            // TLB miss: start the page-table walk. Latch the request
                            // and arm the root PTE fetch (launched next cycle).
                            walking < 1,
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
                            if (!lateLaunch)
                              walkAddr <
                                  ptePtr(
                                    rootBase,
                                    vpnOf(dportAddr, startLevel),
                                  ),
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
                        cycR < 1,
                        stbR < 1,
                        adrR < dportAddr,
                        weR < dportWe,
                        datMosiR < dportWdata,
                        selR < sizeSel(dportSize),
                      ],
                    )
                  else ...[
                    cycR < 1,
                    stbR < 1,
                    adrR < dportAddr,
                    weR < dportWe,
                    datMosiR < dportWdata,
                    selR < sizeSel(dportSize),
                  ],
                ]),

                Iff(~busActive & ~dataReady & fetchReady, [
                  if (hasPaging && translateFetch && !lateLaunch)
                    If(
                      fetchPagingOn & ~walkArmed,
                      then: [
                        walkAddr <
                            ptePtr(rootBase, vpnOf(ifetchAddr, startLevel)),
                      ],
                    ),
                  arbState < 2,
                  busActiveState < 1,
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
                                busActiveState < 0,
                                ifDoneR < 1,
                                if (ifValidR != null) ifValidR < 0,
                                ifFaultR < 1,
                                if (!lateLaunch) arbState < 0,
                              ],
                              orElse: [
                                // Direct fetch at the cached physical address.
                                isFetchWalk < 0,
                                walking < 0,
                                cycR < 1,
                                stbR < 1,
                                adrR < ftlbPa,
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
                            if (!lateLaunch)
                              walkAddr <
                                  ptePtr(
                                    rootBase,
                                    vpnOf(ifetchAddr, startLevel),
                                  ),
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
                        adrR < ifetchAddr,
                        weR < 0,
                        datMosiR < 0,
                        selR < fullSel,
                      ],
                    )
                  else ...[
                    cycR < 1,
                    stbR < 1,
                    adrR < ifetchAddr,
                    weR < 0,
                    datMosiR < 0,
                    selR < fullSel,
                  ],
                ]),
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

      final leafNow = (busActive & ackLive & walking & pteLeaf(pteData)).named(
        'probeLeafNow',
      );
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
                    pteData,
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
    ifetchDone <= ifDone;
    ifetchRdata <= ifRdataR;
    dportDone <= dpDoneR;
    dportValid <= dpValidR;
    dportRdata <= dpRdataR;
    dportFault <= dpFaultR;
    ifetchFault <= ifFaultR;
    dportFaultGuest <= dpFaultGuestR;
    if (physicalL1 != null) {
      final physical = RiverPhysicalL1(
        clk,
        reset,
        cycR & stbR & ~blockedRead,
        adrR,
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
        activeOwner.eq(2),
        walking | adWrite,
        cacheFlush == null ? Const(0) : addInput('cache_flush', cacheFlush),
        externalAck,
        externalErr,
        externalData,
        config: physicalL1,
        pma: mmuConfig.pma,
        target: cacheTarget,
        invalValid: invalValid == null
            ? null
            : addInput('inval_valid', invalValid),
        invalAddr: invalValid == null
            ? null
            : addInput('inval_addr', invalAddr!, width: xlen),
        invalHold: invalValid == null
            ? null
            : addInput('inval_hold', invalHold!),
      );
      if (invalValid != null) {
        addOutput('inval_busy') <= physical.output('inval_busy');
        addOutput('fill_line', width: xlen) <= physical.output('fill_line');
      }

      wbAck <= physical.output('response_ack');
      wbErr <= physical.output('response_error');
      wbDatMiso <= physical.output('response_data');
      if (bufferWalkResponses) {
        physicalFetchAck! <= physical.output('fetch_ack');
        physicalDataAck! <= physical.output('data_ack');
        walkBypassAck! <= physical.output('bypass_ack');
        walkBypassDone! <= physical.output('bypass_done');
        walkBypassData! <= physical.output('bypass_data');
      }
      wbCyc <= physical.output('cyc');
      wbStb <= physical.output('cyc');
      wbWe <= physical.output('we');
      wbAdr <= physical.output('addr');
      wbDatMosi <= physical.output('data');
      wbSel <= physical.output('sel');
      output('dataBus_LEN') <= physical.output('len');
      output('dataBus_LAST') <= physical.output('last');
      output('dataBus_LANE') <= physical.output('lane');
      for (final name in _perfEventNames) {
        output(name) <= physical.output(name);
      }
    } else {
      // The caches sit outside the MMU on this path, so core.dart reads their
      // events straight from them and these outputs stay quiet.
      for (final name in _perfEventNames) {
        output(name) <= Const(0);
      }
      // A rejected data beat never reaches the external bus. Page-table traffic
      // retains the existing translation path and fault handling.
      output('dataBus_LEN') <= Const(0, width: harborL1MemLenWidth);
      output('dataBus_LAST') <= Const(1);
      wbCyc <= cycR & ~blockedRead;
      wbStb <= stbR & ~blockedRead;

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

  // A fill that waits for its write to the RAM.
  late final Logic _pending;
  late final Logic _fillVpn;
  late final Logic _fillPte;
  late final Logic _fillLevel;

  _TlbEntries(String name, int entries, this.xlen, Logic clk, Logic address)
    : _entries = entries,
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
      return;
    }
    _pending = Logic(name: '${name}FillPending');
    _fillVpn = Logic(name: '${name}FillVpn', width: vpnWidth);
    _fillPte = Logic(name: '${name}FillPte', width: xlen);
    _fillLevel = Logic(name: '${name}FillLevel', width: 3);
    final indexWidth = _index.width;
    final tagWidth = vpnWidth - indexWidth;
    // The selected slot supplies the low bits of its virtual page number.
    final ram = HarborFifoRam(
      name: '${name}_ram',
      clk: clk,
      wrEn: _pending,
      wrAddr: _fillVpn.getRange(0, indexWidth),
      wrData: [
        _fillLevel,
        _fillPte,
        _fillVpn.getRange(indexWidth, vpnWidth),
      ].swizzle(),
      rdAddr: _index,
      depth: entries,
      zeroInit: true,
    );
    vpn = [ram.rdData.getRange(0, tagWidth), _index].swizzle();
    pte = ram.rdData.getRange(tagWidth, tagWidth + xlen);
    level = ram.rdData.getRange(tagWidth + xlen, tagWidth + xlen + 3);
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

  List<Conditional> reset() => [
    for (final entry in _valid) entry < 0,
    if (_entries == 1) ...[vpn < 0, pte < 0, level < 0],
    if (_entries > 1) ...[
      _pending < 0,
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
        If(_pending & index.eq(i), then: [_valid[i] < 1]),
    ];
  }

  // Capture the fields before the fill decision. A pending fill uses them.
  List<Conditional> captureFill(Logic address, Logic pte, Logic level) => [
    if (_entries > 1) ...[
      _fillVpn < address.slice(xlen - 1, 12),
      _fillPte < pte,
      _fillLevel < level,
    ],
  ];

  /// Stores a translation in the entry that [address] maps to.
  List<Conditional> fill(Logic address, Logic pte, Logic level) {
    final vpn = address.slice(xlen - 1, 12);
    if (_entries == 1) {
      return [valid < 1, this.vpn < vpn, this.pte < pte, this.level < level];
    }
    return [_pending < 1];
  }
}
