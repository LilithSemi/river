import 'dart:convert';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import 'core/debug_subsystem.dart';
import 'ctrl_proto_registers.dart';

/// The River control protocol device: a byte FIFO pair between a JTAG user
/// chain and an MMIO page.
///
/// Each DR scan of the chain moves 32 bits each way. The host word has a
/// byte in bits 8 to 1 when bit 0 is set, and command bits 9 (mode set),
/// 10 (mode clear), 11 (core reset request) and 12 (SoC reset request). The
/// captured word has a board byte in bits 8 to 1 when bit 0 is set, the
/// free space of the host FIFO in bits 18 to 9, the mode bit in bit 19 and
/// [captureMagic] in bits 31 to 20. A board byte that a capture shows leaves
/// the FIFO at the update of the same scan.
///
/// A core reset request sets STAGE to 0, because the firmware starts again.
/// It does not empty the FIFOs, because the device is on the bus side and a
/// core reset does not reset the bus. A SoC reset empties both FIFOs.
///
/// On a Xilinx target a BSCANE2 on [jtagChain] drives the chain. On other
/// targets the BSCANE2 signals are `bscan_*` ports.
///
/// After a reset, the FIFOs stay empty and refuse data until TCK runs for
/// some cycles. The MODE bit survives every reset except `por`.
class RiverCtrlProto extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider {
  static const compatible = 'river,ctrl-proto';

  /// MAGIC reads "RCP1" in little endian.
  static const magic = 0x31504352;
  static const version = 1;

  /// Bits 31 to 20 of each captured word.
  static const captureMagic = 0xC7A;

  static const regMagic = 0x000;
  static const regVersion = 0x004;
  static const regChipId = 0x008;
  static const regRxData = 0x010;
  static const regTxData = 0x014;
  static const regLevels = 0x018;
  static const regIrqEn = 0x01C;
  static const regIrqSt = 0x020;
  static const regStage = 0x100;
  static const regMemSizeLo = 0x104;
  static const regMemSizeHi = 0x108;
  static const regMode = 0x10C;
  static const regSocName = 0x200;
  static const regCore = 0x220;
  static const regTransports = 0x224;

  static const socNameBytes = 32;
  static const windowBytes = 0x1000;

  final int baseAddress;
  final String socName;
  final int coreType;
  final int hartCount;
  final int jtagChain;
  final int fifoDepth;

  /// The chip ID word at [regChipId], 24 bits, or null for no chip ID word.
  final int? chipId;

  /// The JTAG instruction of the chain on an ASIC TAP, or null when a
  /// BSCANE2 user chain carries it.
  final int? jtagIr;

  late final BusSlavePort bus;

  Logic get irq => output('interrupt');
  Logic get coreResetReq => output('core_reset_req');
  Logic get socResetReq => output('soc_reset_req');

  RiverCtrlProto({
    required this.baseAddress,
    required this.socName,
    required this.coreType,
    required this.hartCount,
    required HarborFabricKind fabricKind,
    required int busAddressWidth,
    required int busDataWidth,
    this.jtagChain = 3,
    int? fifoDepth,
    this.chipId,
    this.jtagIr,
    HarborDeviceTarget? target,
    String name = 'rcp',
  }) : fifoDepth = fifoDepth ?? (target is HarborAsicTarget ? 32 : 512),
       super('RiverCtrlProto', name: name) {
    if (target is HarborAsicTarget && this.fifoDepth > 64) {
      throw ArgumentError.value(
        this.fifoDepth,
        'fifoDepth',
        'must be 64 or less on an ASIC because the FIFOs are flops',
      );
    }
    if (this.fifoDepth < 2 ||
        this.fifoDepth > 512 ||
        this.fifoDepth & (this.fifoDepth - 1) != 0) {
      throw ArgumentError.value(
        this.fifoDepth,
        'fifoDepth',
        'must be a power of two in 2..512',
      );
    }
    if (busDataWidth != 32 && busDataWidth != 64) {
      throw ArgumentError.value(
        busDataWidth,
        'busDataWidth',
        'must be 32 or 64',
      );
    }
    final nameBytes = ascii.encode(socName);
    if (nameBytes.length >= socNameBytes) {
      throw ArgumentError.value(
        socName,
        'socName',
        'must be shorter than $socNameBytes bytes',
      );
    }
    final id = chipId;
    if (id != null && (id < 0 || id > 0xFFFFFF)) {
      throw ArgumentError.value(id, 'chipId', 'must fit in 24 bits');
    }
    if (coreType < 0 || coreType > 0xFF) {
      throw ArgumentError.value(coreType, 'coreType', 'must fit in 8 bits');
    }
    if (hartCount < 1 || hartCount > 0xFF) {
      throw ArgumentError.value(hartCount, 'hartCount', 'must be in 1..255');
    }
    final useBscane2 =
        target is HarborFpgaTarget &&
        (target.vendor == HarborFpgaVendor.openXc7 ||
            target.vendor == HarborFpgaVendor.vivado);
    // On ECP5 the chain is the JTAGG ER2 of the debug TAP.
    final ecp5Chain =
        target is HarborFpgaTarget &&
        target.vendor == HarborFpgaVendor.ecp5 &&
        jtagIr != null;
    if (target is HarborFpgaTarget && !useBscane2 && !ecp5Chain) {
      throw ArgumentError.value(
        target.name,
        'target',
        'has no JTAG user chain for the control protocol',
      );
    }

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('por', PortDirection.input);
    addOutput('interrupt');
    addOutput('core_reset_req');
    addOutput('soc_reset_req');

    final clk = input('clk');
    final por = input('por');
    final anyReset = (input('reset') | por).named('any_reset');

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: clk,
      reset: anyReset,
      addressWidth: busAddressWidth,
      dataWidth: busDataWidth,
    );

    late final Logic tck, tdi, sel, shift, capture, update;
    final tdo = Logic(name: 'tdo');
    if (useBscane2) {
      final bscan = XilinxBscane2(jtagChain: jtagChain);
      addSubModule(bscan);
      tck = bscan.output('TCK');
      tdi = bscan.output('TDI');
      sel = bscan.output('SEL');
      shift = bscan.output('SHIFT');
      capture = bscan.output('CAPTURE');
      update = bscan.output('UPDATE');
      bscan.input('TDO').srcConnection! <= tdo;
    } else {
      for (final p in ['tck', 'tdi', 'sel', 'shift', 'capture', 'update']) {
        createPort('bscan_$p', PortDirection.input);
      }
      tck = input('bscan_tck');
      tdi = input('bscan_tdi');
      sel = input('bscan_sel');
      shift = input('bscan_shift');
      capture = input('bscan_capture');
      update = input('bscan_update');
      addOutput('bscan_tdo') <= tdo;
    }

    // The TCK side resets at once on a clk reset and releases after two TCK
    // edges. The clk side stays in reset until then, so both sides of each
    // FIFO leave reset with the same pointers.
    final tckReset = harborCdcJoinReset(
      tck,
      anyReset,
      Const(0),
      name: 'tck_reset',
    );
    final clkReset = harborCdcJoinReset(
      clk,
      anyReset,
      tckReset,
      name: 'clk_reset',
    );

    final ptrWidth = this.fifoDepth.bitLength;
    const countWidth = 10;

    HarborCdcFifo makeFifo(String fifoName) {
      final f = HarborCdcFifo(
        dataWidth: 8,
        depth: this.fifoDepth,
        target: target,
        // An ASIC FIFO is flops. Its SRAM macros need a clock of their own.
        blockRam: target is! HarborAsicTarget,
        name: fifoName,
      );
      addSubModule(f);
      return f;
    }

    final rx = makeFifo('rx_fifo');
    final tx = makeFifo('tx_fifo');
    rx.input('wr_clk').srcConnection! <= tck;
    rx.input('wr_reset').srcConnection! <= tckReset;
    rx.input('rd_clk').srcConnection! <= clk;
    rx.input('rd_reset').srcConnection! <= clkReset;
    tx.input('wr_clk').srcConnection! <= clk;
    tx.input('wr_reset').srcConnection! <= clkReset;
    tx.input('rd_clk').srcConnection! <= tck;
    tx.input('rd_reset').srcConnection! <= tckReset;

    // Gray count of [step] events on [domain], and its copy on the other
    // clock after two flops.
    (Logic, Logic) counter(
      String id,
      Logic domain,
      Logic domainReset,
      Logic step,
      Logic other,
      Logic otherReset,
    ) {
      final count = Logic(name: '${id}_count', width: ptrWidth);
      final gray = Logic(name: '${id}_gray', width: ptrWidth);
      final next = mux(step, count + 1, count);
      Sequential(domain, [
        If(
          domainReset,
          then: [count < 0, gray < 0],
          orElse: [count < next, gray < harborGray(next)],
        ),
      ]);
      final sync0 = Logic(name: '${id}_sync0', width: ptrWidth);
      final sync1 = Logic(name: '${id}_sync1', width: ptrWidth);
      Sequential(other, [
        If(
          otherReset,
          then: [sync0 < 0, sync1 < 0],
          orElse: [sync0 < gray, sync1 < sync0],
        ),
      ]);
      return (count, harborGrayToBin(sync1).named('${id}_seen'));
    }

    Logic freeOf(Logic pushed, Logic popped, Logic inReset) => mux(
      inReset,
      Const(0, width: countWidth),
      (Const(this.fifoDepth, width: ptrWidth) - (pushed - popped)).zeroExtend(
        countWidth,
      ),
    );

    // TCK side.
    final sr = Logic(name: 'shift_reg', width: 32);
    final capturedValid = Logic(name: 'captured_valid');
    final hostUpdate = (sel & update).named('host_update');

    final rxPushEn = Logic(name: 'rx_push_en');
    final rxPopEn = Logic(name: 'rx_pop_en');
    final txPushEn = Logic(name: 'tx_push_en');
    final txPopEn = (hostUpdate & capturedValid & ~tckReset).named('tx_pop_en');

    final rxPush = (rxPushEn & ~rx.output('wr_full')).named('rx_push');
    final rxPop = (rxPopEn & ~rx.output('rd_empty')).named('rx_pop');
    final txPush = (txPushEn & ~tx.output('wr_full')).named('tx_push');
    final txPop = (txPopEn & ~tx.output('rd_empty')).named('tx_pop');

    final (rxPushed, rxPushedSeen) = counter(
      'rx_push',
      tck,
      tckReset,
      rxPush,
      clk,
      clkReset,
    );
    final (rxPopped, rxPoppedSeen) = counter(
      'rx_pop',
      clk,
      clkReset,
      rxPop,
      tck,
      tckReset,
    );
    final (txPushed, txPushedSeen) = counter(
      'tx_push',
      clk,
      clkReset,
      txPush,
      tck,
      tckReset,
    );
    final (txPopped, txPoppedSeen) = counter(
      'tx_pop',
      tck,
      tckReset,
      txPop,
      clk,
      clkReset,
    );

    final rxFreeTck = freeOf(
      rxPushed,
      rxPoppedSeen,
      tckReset,
    ).named('rx_free_tck');
    rxPushEn <= hostUpdate & sr[0] & rxFreeTck.neq(0) & ~tckReset;
    rx.input('wr_en').srcConnection! <= rxPush;
    rx.input('wr_data').srcConnection! <= sr.getRange(1, 9);
    tx.input('rd_en').srcConnection! <= txPop;

    final mode = Logic(name: 'mode');
    final modeTck0 = Logic(name: 'mode_tck0');
    final modeTck1 = Logic(name: 'mode_tck1');
    final modeSetTog = Logic(name: 'mode_set_tog');
    final modeClearTog = Logic(name: 'mode_clear_tog');
    final coreResetTog = Logic(name: 'core_reset_tog');
    final socResetTog = Logic(name: 'soc_reset_tog');

    final txValid = (~tx.output('rd_empty') & ~tckReset).named('tx_valid');
    final captureWord = [
      Const(captureMagic, width: 12),
      modeTck1,
      rxFreeTck,
      mux(txValid, tx.output('rd_data'), Const(0, width: 8)),
      txValid,
    ].concat().named('capture_word');

    Sequential(tck, [
      modeTck0 < mode,
      modeTck1 < modeTck0,
      If.block([
        Iff(sel & capture, [sr < captureWord, capturedValid < captureWord[0]]),
        ElseIf(sel & shift, [
          sr < [tdi, sr.getRange(1)].concat(),
        ]),
        ElseIf(hostUpdate, [capturedValid < 0]),
      ]),
      If(tckReset, then: [capturedValid < 0]),
      // In reset a command is dropped. The gate never makes a toggle edge.
      If(
        hostUpdate & ~tckReset,
        then: [
          If(sr[9], then: [modeSetTog < ~modeSetTog]),
          If(sr[10], then: [modeClearTog < ~modeClearTog]),
          If(sr[11], then: [coreResetTog < ~coreResetTog]),
          If(sr[12], then: [socResetTog < ~socResetTog]),
        ],
      ),
    ]);
    // The toggles have no reset. A reset that changed a toggle would look
    // like a command. They start at 0, as the FPGA loads its flops.
    harborSimPowerUp(tck, [
      modeSetTog,
      modeClearTog,
      coreResetTog,
      socResetTog,
    ]);
    tdo <= sr[0];

    // A toggle that changes is one event on clk. The sync flops have no
    // reset either, so a toggle that holds its value gives no event.
    Logic event(String id, Logic tog) {
      final s0 = Logic(name: '${id}_sync0');
      final s1 = Logic(name: '${id}_sync1');
      final last = Logic(name: '${id}_last');
      Sequential(clk, [s0 < tog, s1 < s0, last < s1]);
      harborSimPowerUp(clk, [s0, s1, last]);
      return ((s1 ^ last) & ~clkReset).named('${id}_event');
    }

    final modeSet = event('mode_set', modeSetTog);
    final modeClear = event('mode_clear', modeClearTog);
    final coreReset = event('core_reset_cmd', coreResetTog);
    output('core_reset_req') <= coreReset;
    output('soc_reset_req') <= event('soc_reset_cmd', socResetTog);

    // Clk side.
    final rxLevel = mux(
      clkReset,
      Const(0, width: countWidth),
      (rxPushedSeen - rxPopped).zeroExtend(countWidth),
    ).named('rx_level');
    final txFree = freeOf(txPushed, txPoppedSeen, clkReset).named('tx_free');
    final rxNotEmpty = (~rx.output('rd_empty') & ~clkReset).named(
      'rx_not_empty',
    );
    final txHalfEmpty = (txFree.gte(
      this.fifoDepth ~/ 2,
    )).named('tx_half_empty');
    final irqSt = [txHalfEmpty, rxNotEmpty].concat().named('irq_st');

    final irqEn = Logic(name: 'irq_en', width: 2);
    final stage = Logic(name: 'stage', width: 32);
    final memSizeLo = Logic(name: 'mem_size_lo', width: 32);
    final memSizeHi = Logic(name: 'mem_size_hi', width: 32);

    output('interrupt') <= (irqSt & irqEn).or();

    final wordBytes = busDataWidth ~/ 8;
    final offset = bus.windowAddr(windowBytes);
    final access = (bus.stb & ~bus.ack).named('access');
    Logic hits(int reg, int bytes) =>
        offset.eq(reg & ~(wordBytes - 1)) & bus.selAny(reg, bytes);
    Logic writes(int reg, int bytes) => (access & bus.we & hits(reg, bytes))
        .named('wr_${reg.toRadixString(16)}');

    rxPopEn <= access & ~bus.we & hits(regRxData, 1);
    txPushEn <= writes(regTxData, 1) & txFree.neq(0);
    final txLane = regTxData % wordBytes;
    tx.input('wr_data').srcConnection! <=
        bus.dataIn.getRange(txLane * 8, txLane * 8 + 8);
    tx.input('wr_en').srcConnection! <= txPush;
    rx.input('rd_en').srcConnection! <= rxPop;

    final nameWords = List<int>.filled(socNameBytes ~/ 4, 0);
    for (var i = 0; i < nameBytes.length; i++) {
      nameWords[i ~/ 4] |= nameBytes[i] << (8 * (i % 4));
    }
    Logic c32(int v) => Const(v, width: 32);
    final regs = <int, Logic>{
      regMagic: c32(magic),
      regVersion: c32(version),
      if (chipId != null) regChipId: c32(chipId!),
      regRxData: [
        rxNotEmpty,
        mux(rxNotEmpty, rx.output('rd_data'), Const(0, width: 8)),
      ].concat().zeroExtend(32),
      regLevels: [txFree, Const(0, width: 6), rxLevel].concat().zeroExtend(32),
      regIrqEn: irqEn.zeroExtend(32),
      regIrqSt: irqSt.zeroExtend(32),
      regStage: stage,
      regMemSizeLo: memSizeLo,
      regMemSizeHi: memSizeHi,
      regMode: mode.zeroExtend(32),
      for (var i = 0; i < nameWords.length; i++)
        regSocName + 4 * i: c32(nameWords[i]),
      regCore: c32(coreType | hartCount << 8),
      regTransports: c32(1),
    };
    final words = {for (final r in regs.keys) r & ~(wordBytes - 1)}.toList()
      ..sort();
    final readWord = Logic(name: 'read_word', width: busDataWidth);
    Combinational([
      Case(
        offset,
        [
          for (final w in words)
            CaseItem(Const(w, width: offset.width), [
              readWord <
                  [
                    for (var l = 0; l < wordBytes ~/ 4; l++)
                      regs[w + 4 * l] ?? c32(0),
                  ].rconcat(),
            ]),
        ],
        defaultItem: [readWord < 0],
      ),
    ]);

    Sequential(clk, [
      If(
        anyReset,
        then: [
          bus.ack < 0,
          bus.dataOut < 0,
          irqEn < 0,
          stage < 0,
          memSizeLo < 0,
          memSizeHi < 0,
        ],
        orElse: [
          bus.ack < access,
          bus.dataOut <
              mux(access & ~bus.we, readWord, Const(0, width: busDataWidth)),
          If(
            writes(regIrqEn, 1),
            then: [irqEn < bus.selMerge(irqEn, regIrqEn)],
          ),
          If.block([
            Iff(coreReset, [stage < 0]),
            ElseIf(writes(regStage, 4), [
              stage < bus.selMerge(stage, regStage),
            ]),
          ]),
          If(
            writes(regMemSizeLo, 4),
            then: [memSizeLo < bus.selMerge(memSizeLo, regMemSizeLo)],
          ),
          If(
            writes(regMemSizeHi, 4),
            then: [memSizeHi < bus.selMerge(memSizeHi, regMemSizeHi)],
          ),
        ],
      ),
    ]);

    final modeWrite = writes(regMode, 1);
    Sequential(clk, [
      If.block([
        Iff(por, [mode < 0]),
        ElseIf(modeWrite, [mode < bus.selMerge(mode, regMode)]),
        ElseIf(modeSet, [mode < 1]),
        ElseIf(modeClear, [mode < 0]),
      ]),
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: [compatible],
    reg: BusAddressRange(baseAddress, windowBytes),
    properties: {
      'river,fifo-depth': fifoDepth,
      if (jtagIr == null)
        'river,jtag-chain': jtagChain
      else
        'river,jtag-ir': jtagIr!,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'RCP',
    baseAddress: baseAddress,
    size: windowBytes,
    description: 'River control protocol',
    registers: riverCtrlProtoRegisters(
      coreType: coreType,
      hartCount: hartCount,
      fifoDepth: fifoDepth,
      chipId: chipId,
    ),
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    memory: [BusAddressRange(baseAddress, windowBytes)],
    properties: {
      'compatible': compatible,
      'river,fifo-depth': fifoDepth,
      if (jtagIr == null)
        'river,jtag-chain': jtagChain
      else
        'river,jtag-ir': jtagIr!,
    },
  );
}

/// The resets of a [RiverCtrlProto] in a SoC, on the bus clock `clk`.
///
/// `por` is high for the first four `clk` cycles after power-on. With
/// [initPowerOn] the flops start at their power-up value of zero, as the
/// flops of an FPGA do after configuration. Otherwise `cold_reset` clears
/// them.
///
/// `reset_request` goes high on a `reset_req` pulse and stays high until
/// `reset` clears it. A slower clock thus sees the request.
class RiverCtrlProtoReset extends BridgeModule {
  static const porCycles = 4;

  final bool initPowerOn;

  RiverCtrlProtoReset({required this.initPowerOn, String name = 'rcp_resets'})
    : super('RiverCtrlProtoReset', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('reset_req', PortDirection.input);
    if (!initPowerOn) createPort('cold_reset', PortDirection.input);
    addOutput('por');
    addOutput('reset_request');

    final clk = input('clk');
    final seen = Logic(name: 'por_seen', width: porCycles);
    final next = [seen.getRange(0, porCycles - 1), Const(1)].concat();
    if (initPowerOn) {
      Sequential(clk, [seen < next]);
      harborSimPowerUp(clk, [seen]);
    } else {
      Sequential(
        clk,
        [seen < next],
        reset: input('cold_reset'),
        asyncReset: true,
      );
    }
    output('por') <= ~seen[porCycles - 1];

    final held = Logic(name: 'reset_held');
    Sequential(clk, reset: input('reset'), [
      If(input('reset_req'), then: [held < 1]),
    ]);
    output('reset_request') <= held;
  }
}

/// Adds [rcp] to [soc] on the fabric clock. A [RiverCtrlProtoReset] drives
/// its `por` and turns its `soc_reset_req` into [resetRequest], the reset
/// request of [soc]. With [jtag] the chain is on the ASIC TAP of [jtag].
/// Otherwise, without BSCANE2, the `bscan_*` ports become `rcp_bscan_*` pins.
RiverCtrlProtoReset addRiverCtrlProto(
  HarborSoC soc,
  RiverCtrlProto rcp,
  Logic resetRequest, {
  RiverDebugSubsystem? jtag,
}) {
  if (jtag != null) {
    if (!jtag.rcpChain) {
      throw ArgumentError.value(jtag, 'jtag', 'has no RCP chain');
    }
    if (rcp.jtagIr != jtag.rcpChainIr) {
      throw ArgumentError.value(
        rcp.jtagIr,
        'jtagIr',
        'must be ${jtag.rcpChainIr} to match the TAP',
      );
    }
  }
  soc.addPeripheral(rcp);

  final (clk, reset) = soc.defaultClock;
  final fpga = soc.target is HarborFpgaTarget;
  final resets = soc.addSubModule(
    RiverCtrlProtoReset(initPowerOn: fpga, name: 'rcp_resets'),
  );
  resets.input('clk').srcConnection! <= clk;
  resets.input('reset').srcConnection! <= reset;
  resets.input('reset_req').srcConnection! <= rcp.socResetReq;
  // Without an FPGA there is no power-up value, so the reset pin is the
  // power-on reset.
  if (!fpga) resets.input('cold_reset').srcConnection! <= soc.hardReset;
  rcp.input('por').srcConnection! <= resets.output('por');
  resetRequest <= resets.output('reset_request');

  if (jtag != null) {
    for (final p in const ['tck', 'tdi', 'sel', 'shift', 'capture', 'update']) {
      rcp.input('bscan_$p').srcConnection! <= jtag.output('rcp_$p');
    }
    jtag.input('rcp_tdo').srcConnection! <= rcp.output('bscan_tdo');
  } else if (rcp.tryInput('bscan_tck') != null) {
    for (final p in const [
      'tck',
      'tdi',
      'sel',
      'shift',
      'capture',
      'update',
      'tdo',
    ]) {
      soc.exposePin(rcp, 'bscan_$p', externalName: 'rcp_bscan_$p');
    }
  }
  return resets;
}
