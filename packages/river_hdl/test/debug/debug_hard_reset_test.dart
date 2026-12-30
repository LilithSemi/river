@Timeout(Duration(minutes: 10))
library;

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

const _echo = 0x10006000;
const _slow = 0x10007000;
const _sbcs = (2 << 17) | (1 << 20);
const _bus = WishboneConfig(
  addressWidth: 32,
  dataWidth: 32,
  selWidth: 4,
  useErr: true,
);
final _asic = HarborAsicTarget(
  provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
  topCell: 'top',
);

/// A slave that reads back the address after [delay] clocks. `count` runs
/// on the slave reset, so it shows a SoC reset.
class _Slave extends BridgeModule with HarborDeviceTreeNodeProvider {
  final int base;

  _Slave(this.base, int delay, String name)
    : super('DbgHardResetSlave_$delay', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: HarborFabricKind.wishbone,
      addressWidth: 32,
      dataWidth: 32,
      clk: input('clk'),
      reset: input('reset'),
    );
    final wait = Logic(name: 'wait', width: 12);
    final busy = bus.stb & ~bus.ack;
    final count = Logic(name: 'count_r', width: 16);
    Sequential(input('clk'), reset: bus.reset, [
      wait < mux(busy, wait + 1, Const(0, width: 12)),
      bus.ack < (busy & wait.gte(delay)),
      bus.dataOut < bus.addr,
      count < count + 1,
    ]);
    addOutput('count', width: 16) <= count;
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,dbg-hard-reset-slave'],
    reg: BusAddressRange(base, 0x1000),
  );
}

/// Drives the ASIC JTAG pins. Each TCK level holds for four clk cycles.
class _PinHost {
  final Logic clk, tck, tms, tdi, tdo;

  _PinHost(this.clk, this.tck, this.tms, this.tdi, this.tdo);

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<int> _clk(int tmsv, [int tdiv = 0]) async {
    tck.inject(0);
    tms.inject(tmsv);
    tdi.inject(tdiv);
    await cycles(4);
    final out = tdo.value.toInt();
    tck.inject(1);
    await cycles(4);
    return out;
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
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  // Starts an SBA read of the slow slave, pulses the SoC reset request while
  // the read is open and gives the host after the SoC reset.
  Future<_PinHost> resetMidRead(HarborMasterResetSource source) async {
    final request = Logic(name: 'request');
    final soc = HarborSoC(
      name: 'DbgHardResetSoc',
      compatible: 'test,dbg-hard-reset',
      resetRequest: request,
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    soc.createPort('soc_reset_req', PortDirection.input);
    request <= soc.input('soc_reset_req');
    final dbg = RiverDebugSubsystem(_bus, xlen: 32, target: _asic);
    soc.addMaster(dbg, busInterfaceName: 'bus', resetSource: source);
    for (final p in ['jtag_tck', 'jtag_tms', 'jtag_tdi', 'jtag_tdo']) {
      soc.exposePin(dbg, p, externalName: p);
    }
    dbg.input('hart_halted').srcConnection! <= Const(1);
    dbg.input('reg_rdata').srcConnection! <= Const(0, width: 32);
    dbg.input('reg_ready').srcConnection! <= Const(1);
    soc.addPeripheral(_Slave(_echo, 0, 'echo'));
    final slow = soc.addPeripheral(_Slave(_slow, 3000, 'slow'));
    soc.buildFabric();
    expect(
      soc.subModules.map((m) => m.name).contains('debug_jtag_reset_guard'),
      source == HarborMasterResetSource.hard,
    );

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset_tb')..inject(1);
    final go = Logic(name: 'go')..inject(0);
    final tck = Logic(name: 'tck_tb')..inject(0);
    final tms = Logic(name: 'tms_tb')..inject(0);
    final tdi = Logic(name: 'tdi_tb')..inject(0);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    soc.input('soc_reset_req').srcConnection! <= go;
    soc.input('jtag_tck').srcConnection! <= tck;
    soc.input('jtag_tms').srcConnection! <= tms;
    soc.input('jtag_tdi').srcConnection! <= tdi;
    await soc.build();
    Simulator.setMaxSimTime(40000000);
    unawaited(Simulator.run());

    final host = _PinHost(clk, tck, tms, tdi, soc.output('jtag_tdo'));
    await host.cycles(8);
    reset.inject(0);
    await host.cycles(300);
    await host.resetTap();
    await host.scanIr(0x11);
    await host.dmWrite(0x10, 1);
    await host.dmWrite(0x38, _sbcs);
    await host.dmWrite(0x39, _slow + 0x10);

    await host.cycles(20);
    expect((await host.dmRead(0x38) >> 21) & 1, 1, reason: 'sbbusy');
    var last = slow.output('count').value.toInt();
    var slaveReset = false;
    final watch = clk.posedge.listen((_) {
      final now = slow.output('count').value.toInt();
      if (now < last) slaveReset = true;
      last = now;
    });
    await clk.nextNegedge;
    go.inject(1);
    await host.cycles(4);
    await clk.nextNegedge;
    go.inject(0);
    await host.cycles(4000);
    await watch.cancel();
    expect(slaveReset, isTrue, reason: 'the SoC reset reset the slave');
    return host;
  }

  test(
    'the DM and the TAP IR survive a SoC reset request mid SBA read',
    () async {
      final host = await resetMidRead(HarborMasterResetSource.hard);
      // No new IR scan: the TAP still selects DMI.
      expect(await host.dmRead(0x10) & 1, 1, reason: 'dmactive');
      final cs = await host.dmRead(0x38);
      expect((cs >> 17) & 7, 2, reason: 'sbaccess');
      expect((cs >> 20) & 1, 1, reason: 'sbreadonaddr');
      expect((cs >> 21) & 1, 0, reason: 'sbbusy');
      expect(await host.dmRead(0x39), _slow + 0x10, reason: 'sbaddress0');

      await host.dmWrite(0x39, _echo + 0x44);
      await host.cycles(16);
      // The slave gives back the address offset in its window.
      expect(await host.dmRead(0x3c), 0x44);
    },
  );

  test('on the system reset the same pulse clears dmactive', () async {
    final host = await resetMidRead(HarborMasterResetSource.system);
    await host.scanIr(0x11);
    expect(await host.dmRead(0x10) & 1, 0, reason: 'dmactive');
    expect((await host.dmRead(0x38) >> 20) & 1, 0, reason: 'sbreadonaddr');
    expect(await host.dmRead(0x39), 0, reason: 'sbaddress0');
  });
}
