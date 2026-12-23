import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix with the ethernet device.
RiverGenIpConfig _estuary() => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: 'kc705',
  bootProgram: 'xipboot',
  devices: [
    for (final spec in const [
      'flash:0x20000000:16M:kc705',
      'sram:0x08000000:64K',
      'dram:0x80000000:1G:kc705:train=hw',
      'clint:0x02000000',
      'plic:0x04000000',
      'uart:0x10000000:ns16550a',
      'reset:0x10003000',
      'watchdog:0x10004000',
      'sdio:0x10001000:dma=true,samplefall=false,cd-inverted=true',
      'debug-jtag:triggers=4,rcp=true',
      'ethernet:0x10002000:phy=gmii',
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

final _xdcLine = RegExp(
  r'^set_property -dict \{PACKAGE_PIN (\S+) IOSTANDARD (\S+)(.*)\} '
  r'\[get_ports (\S+)\]$',
);

void main() {
  group('the ethernet device spec', () {
    test('takes phy=gmii and names the first MAC eth0', () {
      final d = Device.parse('ethernet:0x10002000:phy=gmii');
      expect(d.name, 'eth0');
      expect(d.type, 'ethernet');
      expect(d.address, 0x10002000);
      expect(d.params?.phy, 'gmii');
    });

    test('rejects another phy', () {
      for (final spec in const [
        'ethernet:0x10002000:phy=rgmii',
        'ethernet:0x10002000:phy=bad',
        'ethernet:0x10002000',
      ]) {
        expect(
          () => Device.parse(spec),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('phy=gmii'),
            ),
          ),
          reason: spec,
        );
      }
    });

    test('rejects phy= on another device type', () {
      expect(
        () => Device.parse('uart:0x10000000:phy=gmii'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('estuary v1 on the kc705 with ethernet', () {
    final board = HarborBoard.get('kc705');
    late Directory dir;
    late String xdc;
    late String dts;
    late String asl;
    late String rtl;
    late Map<String, String> sites;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_kc705_eth_');
      final soc = await _estuary().buildSoC();
      await soc.generateAll(dir);
      xdc = File('${dir.path}/estuary_v1.xdc').readAsStringSync();
      dts = File('${dir.path}/estuary_v1.dts').readAsStringSync();
      asl = File('${dir.path}/estuary_v1.asl').readAsStringSync();
      rtl = Directory('${dir.path}/rtl')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.sv'))
          .map((f) => f.readAsStringSync())
          .join('\n');
      sites = {
        for (final line in xdc.split('\n'))
          if (_xdcLine.firstMatch(line) case final m?)
            m.group(4)!: '${m.group(1)} ${m.group(2)}',
      };
    });

    tearDownAll(() async {
      dir.deleteSync(recursive: true);
      await Simulator.reset();
    });

    test('the device tree has the MAC in gmii mode with the PHY', () {
      final node = RegExp(
        r'\S+@10002000 \{\s*compatible = "harbor,ethernet-1";'
        r'\s*reg = <0x10002000 0x1000>;\s*interrupts = <0x4>;',
      );
      expect(dts, contains(node));
      expect(dts, contains('phy-mode = "gmii"'));
      expect(dts, contains('phy-handle = <&eth0_phy>;'));
      expect(
        dts,
        contains(
          RegExp(
            r'mdio \{\s*#address-cells = <1>;\s*#size-cells = <0>;'
            r'\s*eth0_phy: ethernet-phy@7 \{\s*reg = <7>;',
          ),
        ),
      );
    });

    test('the ACPI device has the window, the IRQ and the PHY', () {
      expect(
        asl,
        contains(
          RegExp(
            r'Memory32Fixed \(ReadWrite, 0x10002000, 0x00001000\)'
            r'\s*Interrupt \([^)]*\)\s*\{\s*0x4\s*\}',
          ),
        ),
      );
      expect(asl, contains('"harbor,ethernet-1"'));
      expect(asl, contains(RegExp(r'"phy-handle", \\_SB\.D\w+\.MDIO\.PH07')));
      expect(
        asl,
        contains(RegExp(r'Device \(PH07\)\s*\{\s*Name \(_ADR, 0x7\)')),
      );
    });

    test('the xdc binds every MAC pin to the board preset site', () {
      final want = {
        for (final e in board.pins.entries)
          if (e.key.startsWith('eth0_gmii_') ||
              const ['eth0_mdc', 'eth0_mdio', 'eth0_rst_n'].contains(e.key))
            e.key: e.value,
      };
      expect(want, hasLength(28));
      expect(want['eth0_rst_n'], 'L20 LVCMOS25');
      for (final e in want.entries) {
        expect(sites[e.key], e.value, reason: e.key);
      }
    });

    test('the MAC DMA has the fabric width and the PHY reset hold', () {
      final mac = RegExp(
        r'^HarborEthernetMac_\S*_md64_\S*_h20_f75000000\s+eth0\(',
        multiLine: true,
      );
      expect(rtl, contains(mac));
      expect(rtl, contains('.phy_rst_n(eth0_rst_n)'));
      expect(rtl, contains('.interrupt(src_irq_4)'));
    });

    test('the 125 MHz and 200 MHz clocks exist', () {
      expect(xdc, contains('create_clock -period 8.000 [get_nets eth_tx_clk]'));
      // The IDELAYCTRL reference is the buffered 200 MHz oscillator.
      expect(xdc, contains('create_clock -period 5.000 [get_nets sysosc_clk]'));
      expect(rtl, contains('.clk125(eth_tx_clk)'));
      expect(rtl, contains('.clk200(sysosc_clk)'));
      expect(rtl, contains(RegExp(r'^\s*IDELAYCTRL\s', multiLine: true)));
    });
  }, timeout: const Timeout(Duration(minutes: 60)));
}
