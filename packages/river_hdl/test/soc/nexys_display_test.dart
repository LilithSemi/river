import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The delta-v1-nexys-video build of devices.nix with a DVI display. A small
// on-chip sram takes the place of the DDR3, so the build is fast.
RiverGenIpConfig _nexys(String display, {List<String> extra = const []}) =>
    RiverGenIpConfig(
      name: 'delta_v1',
      cores: const ['rc1-f'],
      clockFrequency: 50000000,
      oscFrequencyOverride: 100000000,
      target: Target.parse('spartan7:xc7a200t:sbg484:speed=1:nofsm'),
      boardName: 'nexys-video',
      bootProgram: 'xipboot',
      devices: parseRiverDevices([
        'flash=flash:0x20000000:32M',
        'sram=sram:0x08000000:64K',
        'sram_2=sram:0x80000000:64K',
        'clint=clint:0x02000000',
        'plic=plic:0x04000000',
        'uart=uart:0x10000000',
        display,
        ...extra,
      ], board: 'nexys-video'),
    );

void main() {
  tearDownAll(Simulator.reset);

  group('a nexys-video build with out=dvi on a fabric memory', () {
    late Directory dir;
    late HarborSoC soc;
    late String xdc;
    late String dts;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_nexys_display_');
      soc = await _nexys(
        'display=display:0x10006000:out=dvi,memory=sram_2',
      ).buildSoC();
      await soc.generateAll(dir);
      xdc = File('${dir.path}/delta_v1.xdc').readAsStringSync();
      dts = File('${dir.path}/delta_v1.dts').readAsStringSync();
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    test('the display scans the fabric', () {
      expect(soc.subModules.whereType<HarborScanoutDisplay>(), hasLength(1));
    });

    test('the dts has the 640x480 rgb565 display', () {
      expect(
        dts,
        matches(RegExp(r'compatible = "harbor,display";\s*reg = <0x10006000 ')),
      );
      expect(dts, contains('harbor,hactive = <640>;'));
      expect(dts, contains('harbor,vactive = <480>;'));
      // The PLL gives 25.2 MHz for the 640x480 mode.
      expect(dts, contains('harbor,pixel-clock-hz = <25200000>;'));
      expect(dts, contains('harbor,formats = "r5g6b5";'));
    });

    test('the tmds pins are on the board sites', () {
      final pins = HarborBoard.get('nexys-video').pins;
      for (var i = 0; i < 4; i++) {
        for (final pin in ['gpdi_dp[$i]', 'gpdi_dn[$i]']) {
          final site = pins[pin]!.split(' ').first;
          expect(xdc, contains('PACKAGE_PIN $site'), reason: pin);
          expect(xdc, contains(pin), reason: pin);
        }
      }
    });
  }, timeout: const Timeout(Duration(minutes: 30)));

  group('a nexys-video build with a ps2 host', () {
    late Directory dir;
    late String xdc;
    late String dts;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_nexys_ps2_');
      final soc = await _nexys(
        'display=display:0x10006000:out=dvi,memory=sram_2',
        extra: ['ps2=ps2:0x10005000'],
      ).buildSoC();
      await soc.generateAll(dir);
      xdc = File('${dir.path}/delta_v1.xdc').readAsStringSync();
      dts = File('${dir.path}/delta_v1.dts').readAsStringSync();
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    test('the dts has the ps2 host', () {
      expect(
        dts,
        matches(RegExp(r'compatible = "harbor,ps2";\s*reg = <0x10005000 ')),
      );
    });

    test('the ps2 pins are on the board sites', () {
      for (final (pin, site) in const [
        ('ps2_clk', 'W17'),
        ('ps2_data', 'N13'),
      ]) {
        expect(xdc, contains('PACKAGE_PIN $site'), reason: pin);
        expect(xdc, contains(pin), reason: pin);
      }
    });
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('the ethernet mac takes rgmii with the phy delays', () async {
    final dir = Directory.systemTemp.createTempSync('river_nexys_eth_');
    final soc = await _nexys(
      'display=display:0x10006000:out=dvi,memory=sram_2',
      extra: ['eth0=ethernet:0x10002000:phy=rgmii,tx-clock=eth_tx'],
    ).buildSoC();
    await soc.generateAll(dir);
    final dts = File('${dir.path}/delta_v1.dts').readAsStringSync();
    final xdc = File('${dir.path}/delta_v1.xdc').readAsStringSync();
    dir.deleteSync(recursive: true);
    expect(dts, contains('phy-mode = "rgmii-id";'));
    for (final site in const ['AA14', 'V13', 'Y12', 'AB16']) {
      expect(xdc, contains('PACKAGE_PIN $site'), reason: site);
    }
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('out=dvi on a fabric memory runs at 640x480 only', () {
    expect(
      () => _nexys(
        'display=display:0x10006000:out=dvi,memory=sram_2,res=1024x768',
      ).buildSoC(),
      throwsA(predicate((e) => e.toString().contains('runs at 640x480'))),
    );
  });
}
