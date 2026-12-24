import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix with the ADV7511 display.
// [dram] replaces the SPD DDR, which cannot share the i2c pads yet.
RiverGenIpConfig _estuary({
  String dram = 'dram:0x80000000:1G:kc705:train=hw',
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

  test('the spd dram and the adv7511 cannot share the i2c pads', () async {
    await expectLater(
      _estuary().buildSoC(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message.toString(),
          'message',
          allOf(contains('i2c'), contains('spd')),
        ),
      ),
    );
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
