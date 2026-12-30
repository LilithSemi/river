import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _chipId = 0x00010103;
const _rcpBase = 0x10010000;
final _asic = HarborAsicTarget(
  provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
  topCell: 'top',
);
final _bus = WishboneConfig(addressWidth: 32, dataWidth: 32, selWidth: 4);

/// Drives the four ASIC JTAG pins. Each TCK level holds for [_hold] clk
/// cycles, so the two sync flops see every edge.
class _PinHost {
  static const _hold = 4;
  final Logic clk, tck, tms, tdi, tdo;

  _PinHost(this.clk, this.tck, this.tms, this.tdi, this.tdo);

  Future<void> _cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  /// One TCK period. Gives TDO as it was before the rising edge.
  Future<int> _clk(int tmsv, [int tdiv = 0]) async {
    tck.inject(0);
    tms.inject(tmsv);
    tdi.inject(tdiv);
    await _cycles(_hold);
    final out = tdo.value.toInt();
    tck.inject(1);
    await _cycles(_hold);
    return out;
  }

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await _clk(0);
    }
  }

  Future<void> resetTap() async {
    for (var i = 0; i < 5; i++) {
      await _clk(1);
    }
    await _clk(0);
  }

  Future<int> _shift(int bits, int value) async {
    var captured = 0;
    for (var i = 0; i < bits; i++) {
      captured |= await _clk(i == bits - 1 ? 1 : 0, (value >> i) & 1) << i;
    }
    await _clk(1);
    await _clk(0);
    return captured;
  }

  Future<int> scanIr(int value) async {
    await _clk(1);
    await _clk(1);
    await _clk(0);
    await _clk(0);
    return _shift(5, value);
  }

  Future<int> scanDr(int bits, int value) async {
    await _clk(1);
    await _clk(0);
    await _clk(0);
    return _shift(bits, value);
  }

  Future<void> dmWrite(int addr, int data) =>
      scanDr(41, (addr << 34) | ((data & 0xFFFFFFFF) << 2) | 2);

  Future<int> dmRead(int addr) async {
    await scanDr(41, (addr << 34) | 1);
    return (await scanDr(41, 0) >> 2) & 0xFFFFFFFF;
  }

  Future<int> sbaRead(int addr) async {
    await dmWrite(0x38, (2 << 17) | (1 << 20));
    await dmWrite(0x39, addr);
    await idle(4);
    return dmRead(0x3c);
  }
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  Future<_PinHost> start() async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset_tb')..inject(1);
    final tck = Logic(name: 'tck_tb')..inject(0);
    final tms = Logic(name: 'tms_tb')..inject(0);
    final tdi = Logic(name: 'tdi_tb')..inject(0);
    final dbg = RiverDebugSubsystem(
      _bus,
      xlen: 32,
      target: _asic,
      rcpChain: true,
    );
    final rcp = RiverCtrlProto(
      baseAddress: _rcpBase,
      socName: 'stream-v1',
      coreType: 0,
      hartCount: 1,
      fabricKind: HarborFabricKind.wishbone,
      busAddressWidth: 32,
      busDataWidth: 32,
      fifoDepth: 16,
      chipId: _chipId,
      jtagIr: RiverDebugSubsystem.rcpIr,
      target: _asic,
    );
    dbg.input('clk').srcConnection! <= clk;
    dbg.input('reset').srcConnection! <= reset;
    dbg.input('jtag_tck').srcConnection! <= tck;
    dbg.input('jtag_tms').srcConnection! <= tms;
    dbg.input('jtag_tdi').srcConnection! <= tdi;
    dbg.input('hart_halted').srcConnection! <= Const(1);
    dbg.input('reg_rdata').srcConnection! <= Const(0, width: 32);
    dbg.input('reg_ready').srcConnection! <= Const(1);
    rcp.input('clk').srcConnection! <= clk;
    rcp.input('reset').srcConnection! <= reset;
    rcp.input('por').srcConnection! <= reset;
    for (final p in ['tck', 'tdi', 'sel', 'shift', 'capture', 'update']) {
      rcp.input('bscan_$p').srcConnection! <= dbg.output('rcp_$p');
    }
    dbg.input('rcp_tdo').srcConnection! <= rcp.output('bscan_tdo');
    for (final name in dbg.outputs.keys.where((n) => n.startsWith('bus_'))) {
      rcp.input(name).srcConnection! <= dbg.output(name);
    }
    for (final name in rcp.outputs.keys.where((n) => n.startsWith('bus_'))) {
      dbg.input(name).srcConnection! <= rcp.output(name);
    }
    await dbg.build();
    await rcp.build();
    Simulator.setMaxSimTime(200000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }
    final host = _PinHost(clk, tck, tms, tdi, dbg.output('jtag_tdo'));
    await host.resetTap();
    return host;
  }

  test('the ASIC TAP has four pins and no vendor primitive', () async {
    final dbg = RiverDebugSubsystem(_bus, xlen: 32, target: _asic);
    await dbg.build();
    for (final p in ['jtag_tck', 'jtag_tms', 'jtag_tdi']) {
      expect(dbg.tryInput(p), isNotNull, reason: p);
    }
    expect(dbg.tryInput('jtag_trst'), isNull);
    expect(dbg.tryOutput('jtag_tdo'), isNotNull);
    final sv = dbg.dumpSystemVerilog();
    expect(sv, isNot(contains('JTAGG')));
    expect(sv, isNot(contains('BSCANE2')));
    expect(sv, isNot(contains('JtagBscanTunnel')));
    expect(sv, contains('HarborCdcSync'));
    unawaited(Simulator.run());
  });

  test('the RCP chain needs an ASIC target', () {
    expect(
      () => RiverDebugSubsystem(
        _bus,
        xlen: 32,
        target: const HarborSimTarget(),
        rcpChain: true,
      ),
      throwsArgumentError,
    );
    unawaited(Simulator.run());
  });

  test('IDCODE reads on the pins', () async {
    final host = await start();
    expect(await host.scanDr(32, 0), 0x10000001);
  });

  test('SBA reads the chip ID word while the hart is halted', () async {
    final host = await start();
    await host.scanIr(0x11);
    await host.dmWrite(0x10, 1);
    expect((await host.dmRead(0x11) >> 9) & 1, 1, reason: 'allhalted');
    expect(await host.sbaRead(_rcpBase + RiverCtrlProto.regChipId), _chipId);
    expect(
      await host.sbaRead(_rcpBase + RiverCtrlProto.regMagic),
      RiverCtrlProto.magic,
    );
  });

  test('the RCP chain moves a byte to RXDATA', () async {
    final host = await start();
    await host.scanIr(RiverDebugSubsystem.rcpIr);
    final first = await host.scanDr(32, 0);
    expect(first >> 20, RiverCtrlProto.captureMagic);
    expect((first >> 9) & 0x3FF, 16, reason: 'host FIFO free count');
    await host.scanDr(32, 1 | 0x5A << 1);
    await host.idle(8);
    await host.scanIr(0x11);
    await host.dmWrite(0x10, 1);
    expect(await host.sbaRead(_rcpBase + RiverCtrlProto.regRxData), 0x15A);
  });

  test('the RCP chain sends a TXDATA byte to the host', () async {
    final host = await start();
    await host.scanIr(0x11);
    await host.dmWrite(0x10, 1);
    await host.dmWrite(0x38, 2 << 17);
    await host.dmWrite(0x39, _rcpBase + RiverCtrlProto.regTxData);
    await host.dmWrite(0x3c, 0xA5);
    await host.idle(8);
    await host.scanIr(RiverDebugSubsystem.rcpIr);
    final word = await host.scanDr(32, 0);
    expect(word & 1, 1);
    expect((word >> 1) & 0xFF, 0xA5);
  });
}
