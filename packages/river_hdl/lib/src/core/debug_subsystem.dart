import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:river/river.dart';

import 'debug.dart';
import 'ecp5_user_chain.dart';
import 'sba_waist.dart';

/// SoC-level JTAG debug subsystem. On ECP5 it reaches the debugger over the FPGA
/// config JTAG (dirtyJtag) via the `JTAGG` ER1 user register + a SiFive bscan
/// tunnel, so no extra JTAG pads and no second probe. Wraps:
///   Ecp5Jtagg  (config-JTAG user register taps)
///     -> JtagBscanTunnel (frame decode -> inner TAP drive)
///       -> RiverDebugModule (TAP + DTM + DM + SBA, sim-proven)
///         -> SbaWaistAdapter (SBA -> master `bus`)
///
/// Exposes a master `bus` of the chosen fabric kind (second fabric master for
/// memory access) and the core-facing debug control ports. JTAG pins stay
/// internal to `JTAGG`. genip wires `bus` through `soc.addMaster` and the
/// control ports to a `RiverCore(withDebug: true)`.
///
/// OpenOCD reaches it with `riscv use_bscan_tunnel 6 1` over the ECP5 TAP.
/// HW-validation pending; the tunnel framing is the piece to confirm live.
///
/// On an ASIC target the TAP has four pins, `jtag_tck`, `jtag_tms`,
/// `jtag_tdi` and `jtag_tdo`, and no TRST. Two flops on `clk` sample the
/// inputs. Run TCK at `clk`/8 or slower, with each TCK phase at least 3 `clk`
/// cycles (1.5 MHz at a 12 MHz `clk`).
class RiverDebugSubsystem extends BridgeModule implements HarborJtagDebug {
  /// The instruction of the RCP chain on the ASIC TAP.
  static const rcpIr = 0x18;

  /// The ECP5 JTAGG instruction of ER2, which carries the RCP chain.
  static const ecp5RcpIr = 0x38;

  /// The debug module's JTAG IDCODE, advertised over the BSCAN tunnel.
  final int idcode;

  /// Puts the RCP chain on the ASIC TAP or the ECP5 JTAGG ER2 as `rcp_*`
  /// ports.
  final bool rcpChain;

  /// The instruction that selects the RCP chain. Null without [rcpChain].
  late final int? rcpChainIr;

  RiverDebugSubsystem(
    WishboneConfig config, {
    required int xlen,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    this.idcode = 0x10000001,
    // FPGA target: selects the config-JTAG primitive. Xilinx (openXC7/vivado)
    // taps the config TAP with BSCANE2 on USER1; everything else uses the ECP5
    // JTAGG. Null (no target) falls back to JTAGG.
    HarborDeviceTarget? target,
    // Add the reg_error input, for a core that can fail a register access.
    bool regError = false,
    this.rcpChain = false,
    bool resetHaltReq = false,
    String? name,
  }) : super('RiverDebugSubsystem', name: name ?? 'debug_jtag') {
    final useBscane2 =
        target is HarborFpgaTarget &&
        (target.vendor == HarborFpgaVendor.openXc7 ||
            target.vendor == HarborFpgaVendor.vivado);
    // Verilator has no config-JTAG primitive to tap, so there is no user
    // register to tunnel through and no tunnel at all: the TAP is exposed as
    // raw top-level pins for the harness to bit-bang. OpenOCD then talks to a
    // plain RISC-V TAP, WITHOUT `riscv use_bscan_tunnel`.
    final rawJtag = target is HarborSimTarget;
    final asicJtag = target is HarborAsicTarget;
    final pinJtag = rawJtag || asicJtag;
    final useJtagg = !pinJtag && !useBscane2;
    if (rcpChain && !asicJtag && !useJtagg) {
      throw ArgumentError.value(
        target?.name,
        'target',
        'has no ASIC TAP or ECP5 JTAGG for the RCP chain',
      );
    }
    rcpChainIr = !rcpChain
        ? null
        : asicJtag
        ? rcpIr
        : ecp5RcpIr;
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    if (pinJtag) {
      createPort('jtag_tck', PortDirection.input);
      createPort('jtag_tms', PortDirection.input);
      createPort('jtag_tdi', PortDirection.input);
      if (rawJtag) createPort('jtag_trst', PortDirection.input);
      addOutput('jtag_tdo');
    }
    if (rcpChain) {
      for (final p in ['tck', 'tdi', 'sel', 'shift', 'capture', 'update']) {
        addOutput('rcp_$p');
      }
      createPort('rcp_tdo', PortDirection.input);
    }
    // Core-facing: from the core.
    createPort('hart_halted', PortDirection.input);
    createPort('reg_rdata', PortDirection.input, width: xlen);
    createPort('reg_ready', PortDirection.input);
    if (regError) createPort('reg_error', PortDirection.input);
    if (resetHaltReq) createPort('hart_in_reset', PortDirection.input);
    // Core-facing: to the core.
    createPort('halt_req', PortDirection.output);
    createPort('resume_req', PortDirection.output);
    createPort('ndmreset', PortDirection.output);
    createPort('reg_read', PortDirection.output);
    createPort('reg_write', PortDirection.output);
    createPort('reg_addr', PortDirection.output, width: 16);
    createPort('reg_wdata', PortDirection.output, width: xlen);

    final bus = BusMasterPort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      addressWidth: config.addressWidth,
      dataWidth: config.dataWidth,
      clk: input('clk'),
      reset: input('reset'),
      useErr: config.useErr,
    );

    // Tunnel: framed config-JTAG DR scan -> inner TAP signals. Fed by the
    // vendor's config-JTAG user-register primitive below.
    JtagBscanTunnel? tunnel;
    if (!pinJtag) {
      tunnel = JtagBscanTunnel();
      tunnel.input('clk').srcConnection! <= input('clk');
      tunnel.input('reset').srcConnection! <= input('reset');
    }

    // The ASIC pins are not on clk. Bit 0 is TCK, bit 1 TMS and bit 2 TDI.
    Logic? pins;
    if (asicJtag) {
      final sync = HarborCdcSync(width: 3, name: 'jtag_sync');
      addSubModule(sync);
      sync.input('async_in').srcConnection! <=
          [input('jtag_tdi'), input('jtag_tms'), input('jtag_tck')].concat();
      sync.input('dst_clk').srcConnection! <= input('clk');
      sync.input('dst_reset').srcConnection! <= input('reset');
      pins = sync.syncOut;
    }

    if (pinJtag) {
      // Nothing between the pins and the TAP.
    } else if (useBscane2) {
      // Xilinx 7-series BSCANE2 on USER4 (JTAG_CHAIN=4, IR 0x23). riscv-openocd's
      // bscan tunnel HARDCODES USER4 for tunneled DMI scans (riscv.c select_user4
      // = 0x23), so the DM must ride USER4, not USER1, or SEL never asserts and
      // the tunnel returns zeros. Mapped onto the tunnel's JTAGG-style ports.
      // jtck = TCK, the RAW scan clock (the tunnel FSM matches JTAGG's raw JTCK
      // and is sim-validated against a continuously toggling clock, so DRCK, the
      // gated data-register clock, mis-frames it). The tunnel gates advance with
      // SEL & SHIFT; SEL = this user chain selected (the JCE1 equivalent); the
      // active-high RESET inverts to the tunnel's active-low jrstn.
      final t = tunnel!;
      final bscan = XilinxBscane2(jtagChain: 4);
      t.input('jtck').srcConnection! <= bscan.output('TCK');
      t.input('jtdi').srcConnection! <= bscan.output('TDI');
      t.input('jshift').srcConnection! <= bscan.output('SHIFT');
      t.input('jupdate').srcConnection! <= bscan.output('UPDATE');
      t.input('jce1').srcConnection! <= bscan.output('SEL');
      t.input('jrstn').srcConnection! <= ~bscan.output('RESET');
      bscan.input('TDO').srcConnection! <= t.output('jtdo1');
    } else {
      // ECP5 config-JTAG user register taps (ER1).
      final t = tunnel!;
      final jtagg = Ecp5Jtagg();
      t.input('jtck').srcConnection! <= jtagg.output('JTCK');
      t.input('jtdi').srcConnection! <= jtagg.output('JTDI');
      t.input('jshift').srcConnection! <= jtagg.output('JSHIFT');
      t.input('jupdate').srcConnection! <= jtagg.output('JUPDATE');
      t.input('jce1').srcConnection! <= jtagg.output('JCE1');
      t.input('jrstn').srcConnection! <= jtagg.output('JRSTN');
      jtagg.input('JTDO1').srcConnection! <= t.output('jtdo1');
      if (rcpChain) {
        final chain = RiverEcp5UserChain(
          jtagg.output('JTCK'),
          jtagg.output('JCE2'),
          jtagg.output('JSHIFT'),
          jtagg.output('JUPDATE'),
        );
        output('rcp_tck') <= jtagg.output('JTCK');
        output('rcp_tdi') <= jtagg.output('JTDI');
        output('rcp_sel') <= chain.sel;
        output('rcp_shift') <= chain.shift;
        output('rcp_capture') <= chain.capture;
        output('rcp_update') <= chain.update;
        jtagg.input('JTDO2').srcConnection! <= input('rcp_tdo');
      } else {
        jtagg.input('JTDO2').srcConnection! <= Const(0);
      }
    }

    // Nets feeding the DM's SBA response, driven by the adapter below.
    final sbaRdata = Logic(name: 'sba_rdata', width: xlen);
    final sbaAck = Logic(name: 'sba_ack');

    final dm = RiverDebugModule(
      input('clk'),
      input('reset'),
      rawJtag
          ? input('jtag_tck')
          : asicJtag
          ? pins![0]
          : tunnel!.output('inner_tck'),
      rawJtag
          ? input('jtag_tms')
          : asicJtag
          ? pins![1]
          : tunnel!.output('inner_tms'),
      rawJtag
          ? input('jtag_tdi')
          : asicJtag
          ? pins![2]
          : tunnel!.output('inner_tdi'),
      // The harness drives TRST active-high; the TAP wants active-low.
      rawJtag
          ? ~input('jtag_trst')
          : asicJtag
          ? Const(1)
          : tunnel!.output('inner_trst_n'),
      hartHalted: input('hart_halted'),
      regRdata: input('reg_rdata'),
      regReady: input('reg_ready'),
      regError: regError ? input('reg_error') : null,
      sbaRdata: sbaRdata,
      sbaAck: sbaAck,
      sbaErr: bus.err,
      xlen: xlen,
      idcode: idcode,
      userIr: rcpChain && asicJtag ? rcpIr : null,
      userTdo: rcpChain && asicJtag ? input('rcp_tdo') : null,
      resetHaltReq: resetHaltReq,
      hartInReset: resetHaltReq ? input('hart_in_reset') : null,
    );
    if (pinJtag) {
      output('jtag_tdo') <= dm.tdo;
    } else {
      tunnel!.input('inner_tdo').srcConnection! <= dm.tdo;
    }
    if (rcpChain && asicJtag) {
      // The RCP takes clk as its TCK and the strobes as clock enables.
      output('rcp_tck') <= input('clk');
      output('rcp_tdi') <= dm.userTdi;
      output('rcp_sel') <= dm.userSel;
      output('rcp_shift') <= dm.userShift;
      output('rcp_capture') <= dm.userCapture;
      output('rcp_update') <= dm.userUpdate;
    }

    // DM outputs to the core.
    output('halt_req') <= dm.haltReq;
    output('resume_req') <= dm.resumeReq;
    output('ndmreset') <= dm.ndmreset;
    output('reg_read') <= dm.regRead;
    output('reg_write') <= dm.regWrite;
    output('reg_addr') <= dm.regAddr;
    output('reg_wdata') <= dm.regWdata;

    final adapter = SbaWaistAdapter(
      dataWidth: config.dataWidth,
      addressWidth: config.addressWidth,
      xlen: xlen,
    );
    adapter.input('sba_req').srcConnection! <= dm.sbaReq;
    adapter.input('sba_we').srcConnection! <= dm.sbaWe;
    adapter.input('sba_addr').srcConnection! <= dm.sbaAddr;
    adapter.input('sba_wdata').srcConnection! <= dm.sbaWdata;
    adapter.input('sba_size').srcConnection! <= dm.sbaSize;
    adapter.input('ack').srcConnection! <= bus.ack;
    adapter.input('rdata').srcConnection! <= bus.dataIn;

    sbaRdata <= adapter.output('sba_rdata');
    sbaAck <= adapter.output('sba_ack');

    bus.stb <= adapter.output('stb');
    bus.we <= adapter.output('we');
    bus.addr <= adapter.output('addr');
    bus.dataOut <= adapter.output('wdata');
    bus.sel <= adapter.output('sel');
  }

  @override
  int get jtagInnerIrWidth => 5; // RISC-V DTM (dtmcs/dmi) IR width

  @override
  int? get jtagDmIdcode => idcode;
}
