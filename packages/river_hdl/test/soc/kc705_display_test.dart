import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix with the ADV7511 display.
// [dram] replaces the SPD DDR. [extra] adds device specs.
RiverGenIpConfig _estuary({
  String dram = 'dram:0x80000000:1G:kc705:train=hw',
  List<String> extra = const [],
}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: 'kc705',
  bootProgram: 'xipboot',
  devices: [
    for (final spec in [
      'flash:0x20000000:16M:kc705',
      'sram:0x08000000:64K',
      dram,
      'clint:0x02000000',
      'plic:0x04000000',
      'uart:0x10000000:ns16550a',
      'reset:0x10003000',
      'watchdog:0x10004000',
      'sdio:0x10001000:dma=true,samplefall=false,cd-inverted=true',
      'debug-jtag:triggers=4,rcp=true',
      'ethernet:0x10002000:phy=gmii',
      'display:0x10006000:out=adv7511',
      ...extra,
    ])
      Device.parse(spec),
  ],
  pins: [
    for (final spec in const [
      'clk=AD12 DIFF_SSTL15',
      'clk_n=AD11 DIFF_SSTL15',
      'uart_tx=uart@tx:K24 LVCMOS25',
      'uart_rx=uart@rx:M19 LVCMOS25',
      'sdio_sd_clk=AB23 LVCMOS25',
      'sdio_sd_cmd=AB22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat0=AC20 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat1=AA23 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat2=AA22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat3=AC21 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_cd=AA21 LVCMOS25 PULLTYPE=PULLUP',
    ])
      PinAssignment.parse(spec),
  ],
);

void main() {
  tearDownAll(Simulator.reset);

  group('the display device spec', () {
    test('takes out=adv7511', () {
      final d = Device.parse('display:0x10006000:out=adv7511');
      expect(d.type, 'display');
      expect(d.address, 0x10006000);
      expect(d.params?.out, 'adv7511');
    });

    test('rejects another output', () {
      expect(
        () => Device.parse('display:0x10006000:out=bad'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('adv7511'),
          ),
        ),
      );
    });

    test('rejects out= on another device type', () {
      expect(
        () => Device.parse('uart:0x10000000:out=adv7511'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Only display'),
          ),
        ),
      );
    });

    test('rejects out=adv7511 with no address', () {
      expect(
        () => Device.parse('display:out=adv7511'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('with out=adv7511 needs an address'),
          ),
        ),
      );
    });
  });

  group('a kc705 build with the spd dram', () {
    late Directory dir;
    late HarborSoC soc;
    late String xdc;
    late String dts;
    late String top;
    late HarborI2cArbiter arbiter;
    late HarborScanoutDisplay display;
    late HarborDdr3 ddr;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_kc705_spd_display_');
      soc = await _estuary().buildSoC();
      await soc.generateAll(dir);
      xdc = File('${dir.path}/estuary_v1.xdc').readAsStringSync();
      dts = File('${dir.path}/estuary_v1.dts').readAsStringSync();
      top = File('${dir.path}/rtl/estuary_v1.sv').readAsStringSync();
      arbiter = soc.subModules.whereType<HarborI2cArbiter>().single;
      display = soc.subModules.whereType<HarborScanoutDisplay>().single;
      ddr = soc.subModules.whereType<HarborDdr3>().single;
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    Logic source(Module m, String port) =>
        m.input(port).srcConnection!.srcConnection!;

    HarborCdcSync sync(String name) => soc.subModules
        .whereType<HarborCdcSync>()
        .singleWhere((m) => m.name == name);

    test('the spd reader is master 0 of the arbiter', () {
      for (final line in ['scl', 'sda']) {
        final s = sync('spd_${line}_oe_sync');
        expect(source(arbiter, 'm0_${line}_oe'), same(s.syncOut));
        expect(source(s, 'async_in'), same(ddr.output('i2c_${line}_oe')));
        expect(
          source(ddr, 'i2c_${line}_in'),
          same(arbiter.output('${line}_in')),
        );
      }
      final done = sync('spd_done_sync');
      expect(source(done, 'async_in'), same(ddr.output('spd_done')));
      final doneNet = _syncOut(top, 'spd_done_sync');
      expect(top, contains('.m0_request((~$doneNet))'));
    });

    test('the display is master 1 and asks only after the spd read', () {
      for (final line in ['scl', 'sda']) {
        expect(
          source(arbiter, 'm1_${line}_oe'),
          same(display.output('adv_${line}_oe')),
        );
        expect(
          source(display, 'adv_${line}_in'),
          same(arbiter.output('${line}_in')),
        );
      }
      expect(source(display, 'adv_i2c_grant'), same(arbiter.grantOf(1)));
      final done = _syncOut(top, 'spd_done_sync');
      expect(top, contains('.m1_request((adv_i2c_request & $done))'));
    });

    test('only the arbiter drives i2c_scl, i2c_sda and i2c_mux_reset_n', () {
      for (final (port, pin) in [
        ('scl', 'i2c_scl'),
        ('sda', 'i2c_sda'),
        ('mux_reset_n', 'i2c_mux_reset_n'),
      ]) {
        expect(RegExp('\\($pin\\)').allMatches(top).length, 1, reason: pin);
        expect(top, contains('.$port($pin)'), reason: pin);
        expect(xdc, contains('[get_ports $pin]'), reason: pin);
      }
      expect(top, contains('.mux_reset_n(),'));
    });

    test('the dts has the i2c controller and the pca9548 at 0x10007000', () {
      expect(dts, contains('i2c@10007000 {'));
      expect(dts, contains('reg = <0x10007000 0x1000>;'));
      expect(dts, contains('compatible = "nxp,pca9548";'));
    });
  });

  test('a device on the shared i2c controller window throws', () async {
    await expectLater(
      _estuary(extra: ['gpio:0x10007800']).buildSoC(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message.toString(),
          'message',
          allOf(contains('gpio'), contains('0x10007000')),
        ),
      ),
    );
  });

  test('the display gets the bus only after spd_done', () async {
    await Simulator.reset();
    final gate = _SpdGate();
    await gate.build();
    final clk = gate.input('clk');
    final reset = gate.input('reset');
    final spdDone = gate.input('spd_done');
    final adv = gate.input('adv_request');
    final seen = <String, int>{};
    void at(int t, void Function() f) => Simulator.registerAction(t, f);
    void sample(int t, String port) =>
        at(t, () => seen['$port@$t'] = gate.output(port).value.toInt());

    at(0, () {
      clk.inject(0);
      reset.inject(1);
      spdDone.inject(0);
      adv.inject(1);
    });
    for (var t = 10; t <= 300; t += 10) {
      at(t, () => clk.inject(1));
      at(t + 5, () => clk.inject(0));
    }
    at(27, () => reset.inject(0));
    for (final port in ['m0_grant', 'm1_request', 'm1_grant']) {
      sample(102, port);
    }
    at(104, () => spdDone.inject(1));
    sample(117, 'm1_request');
    sample(127, 'm1_request');
    sample(167, 'm0_grant');
    sample(167, 'm1_grant');
    at(173, () => adv.inject(0));
    sample(177, 'm1_request');
    sample(207, 'm1_grant');
    at(213, () => adv.inject(1));
    sample(217, 'm1_request');
    Simulator.setMaxSimTime(320);
    await Simulator.run();

    expect(seen['m0_grant@102'], 1, reason: 'the spd reader has the bus');
    expect(seen['m1_request@102'], 0, reason: 'spd_done is low');
    expect(seen['m1_grant@102'], 0);
    expect(seen['m1_request@117'], 0, reason: 'one sync flop after spd_done');
    expect(seen['m1_request@127'], 1, reason: 'two sync flops after');
    expect(seen['m0_grant@167'], 0);
    expect(seen['m1_grant@167'], 1, reason: 'the display has the bus');
    expect(seen['m1_request@177'], 0, reason: 'the initializer request');
    expect(seen['m1_grant@207'], 0);
    expect(seen['m1_request@217'], 1, reason: 'the initializer request');
  });

  group('a kc705 build with no spd dram', () {
    late Directory dir;
    late HarborSoC soc;
    late String xdc;
    late String dts;
    late String top;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_kc705_display_');
      // A small on-chip dram, so the build does not need the SPD DDR.
      soc = await _estuary(dram: 'dram:0x80000000:64K').buildSoC();
      await soc.generateAll(dir);
      xdc = File('${dir.path}/estuary_v1.xdc').readAsStringSync();
      dts = File('${dir.path}/estuary_v1.dts').readAsStringSync();
      top = File('${dir.path}/rtl/estuary_v1.sv').readAsStringSync();
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    test('the dts has the 1024x768 rgb565 display', () {
      final node = RegExp(
        r'compatible = "harbor,display";\s*reg = <0x10006000 ',
      );
      expect(dts, matches(node));
      expect(dts, contains('harbor,hactive = <1024>;'));
      expect(dts, contains('harbor,vactive = <768>;'));
      expect(dts, contains('harbor,pixel-clock-hz = <65000000>;'));
      expect(dts, contains('harbor,formats = "r5g6b5";'));
    });

    test('the hdmi and i2c pins are on the board sites', () {
      final pins = HarborBoard.get('kc705').pins;
      for (final pin in [
        for (var i = 0; i < 16; i++) 'hdmi_d[$i]',
        'hdmi_de',
        'hdmi_clk',
        'hdmi_hsync',
        'hdmi_vsync',
        'i2c_scl',
        'i2c_sda',
        'i2c_mux_reset_n',
      ]) {
        final site = pins[pin]!.split(' ').first;
        expect(
          xdc,
          contains('{PACKAGE_PIN $site IOSTANDARD LVCMOS25} [get_ports $pin]'),
          reason: pin,
        );
      }
    });

    test('the display reads the fabric with 2 outstanding reads', () {
      final masters = [
        for (final f in soc.fabrics)
          if (f is HarborAxi4Fabric) ...f.masters,
      ];
      expect(masters.singleWhere((m) => m.name == 'display_fb').outstanding, 2);
    });

    test('led[0] shows the adv7511 ready bit', () {
      expect(top, contains('output logic [7:0] led,'));
      expect(top, contains('.adv7511_ready(led[0])'));
      expect(top, contains("assign led[7:1] = 7'h0;"));
      expect(xdc, contains('[get_ports led[0]]'));
    });

    test('the 8 bit adv7511 status is not on the pins', () {
      expect(top, contains('.adv7511_status()'));
      expect(top, isNot(contains('adv7511_status,')));
      expect(xdc, isNot(contains('adv7511_status')));
    });
  });
}

/// The net on the sync_out port of the [instance] in [top].
String _syncOut(String top, String instance) => RegExp(
  '$instance\\(.*?\\.sync_out\\(([^)]+)\\)\\)',
).firstMatch(top)!.group(1)!;

/// The boot order gate of genip on the shared kc705 i2c bus: `spd_done`
/// goes through two flops, then holds the display request low.
class _SpdGate extends BridgeModule {
  _SpdGate() : super('SpdGate') {
    for (final port in ['clk', 'reset', 'spd_done', 'adv_request']) {
      createPort(port, PortDirection.input);
    }
    final sync = addSubModule(HarborCdcSync(name: 'spd_done_sync'));
    sync.input('async_in').srcConnection! <= input('spd_done');
    sync.input('dst_clk').srcConnection! <= input('clk');
    sync.input('dst_reset').srcConnection! <= input('reset');
    final arbiter = addSubModule(
      HarborI2cArbiter(
        masterCount: 3,
        clockFrequency: 1000000,
        busFreeCycles: 1,
        pads: false,
      ),
    );
    arbiter.input('clk').srcConnection! <= input('clk');
    arbiter.input('reset').srcConnection! <= input('reset');
    final request = input('adv_request') & sync.syncOut;
    for (final (i, req) in [(0, ~sync.syncOut), (1, request), (2, Const(0))]) {
      arbiter.input('m${i}_request').srcConnection! <= req;
      arbiter.input('m${i}_scl_oe').srcConnection! <= Const(0);
      arbiter.input('m${i}_sda_oe').srcConnection! <= Const(0);
    }
    for (final line in ['scl', 'sda']) {
      arbiter.input('bus_${line}_in').srcConnection! <= Const(1);
    }
    addOutput('m1_request') <= request;
    addOutput('m0_grant') <= arbiter.grantOf(0);
    addOutput('m1_grant') <= arbiter.grantOf(1);
  }
}
