import 'dart:io';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _devices = [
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
];

// The estuary-v1-kc705 build of devices.nix with the reset devices.
RiverGenIpConfig _estuary([List<String> devices = _devices]) =>
    RiverGenIpConfig(
      name: 'estuary_v1',
      cores: const ['rc1-f'],
      interconnect: 'axi',
      clockFrequency: 75000000,
      oscFrequencyOverride: 200000000,
      target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
      boardName: 'kc705',
      bootProgram: 'xipboot',
      devices: [for (final spec in devices) Device.parse(spec)],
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

Matcher _argError(String text) => throwsA(
  isA<ArgumentError>().having((e) => '${e.message}', 'message', contains(text)),
);

void main() {
  group('the reset and watchdog device specs', () {
    test('need an address', () {
      for (final type in const ['reset', 'watchdog']) {
        expect(
          () => Device.parse(type),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('$type:addr'),
            ),
          ),
          reason: type,
        );
      }
    });

    test('a watchdog needs a reset device', () {
      final cfg = _estuary([
        for (final d in _devices)
          if (!d.startsWith('reset:')) d,
      ]);
      expect(cfg.buildSoC, _argError('needs a reset device'));
    });

    test('a board reset_n pin stays the SoC reset pin', () async {
      // The ax7203 catalog has a reset_n pin.
      final cfg = RiverGenIpConfig(
        name: 'ax7203_reset',
        cores: const ['rc1-s'],
        boardName: 'ax7203',
        devices: [
          for (final spec in const [
            'uart:0x10000000:ns16550a',
            'reset:0x10003000',
          ])
            Device.parse(spec),
        ],
      );
      final pin = cfg.effectivePins.firstWhere(
        (p) => p.externalName == 'reset_n',
      );
      expect(pin.isDevicePin, isFalse);
      expect(pin.fpgaPin, startsWith('T6'));
      await cfg.buildSoC();
      await Simulator.reset();
    });

    test('a SoC takes one reset device', () {
      final cfg = _estuary([..._devices, 'reset2=reset:0x10005000']);
      expect(cfg.buildSoC, _argError('one reset device'));
    });
  });

  group('estuary v1 on the kc705 with the reset devices', () {
    late Directory dir;
    late String dts;
    late String asl;
    late String rtl;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_kc705_reset_');
      final soc = await _estuary().buildSoC();
      await soc.generateAll(dir);
      dts = File('${dir.path}/estuary_v1.dts').readAsStringSync();
      asl = File('${dir.path}/estuary_v1.asl').readAsStringSync();
      rtl = Directory('${dir.path}/rtl')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.sv'))
          .map((f) => f.readAsStringSync())
          .join('\n');
    });

    tearDownAll(() async {
      dir.deleteSync(recursive: true);
      await Simulator.reset();
    });

    test('the device tree has the controller with a reboot node', () {
      expect(
        dts,
        contains(
          RegExp(
            r'\S+@10003000 \{\s*compatible = "harbor,reset-controller", '
            r'"syscon", "simple-mfd";',
          ),
        ),
      );
      expect(dts, contains('compatible = "syscon-reboot"'));
      expect(dts, contains('offset = <0x30>'));
      expect(dts, contains('value = <0xdead>'));
    });

    test('the device tree has the watchdog on the bus clock', () {
      expect(
        dts,
        contains(
          RegExp(
            r'\S+@10004000 \{\s*compatible = "harbor,watchdog";'
            r'[^}]*clock-frequency = <75000000>;',
          ),
        ),
      );
    });

    test('the ACPI table has both devices', () {
      // The window and the compatible must be in one Device block.
      RegExp device(String window, String compatible) => RegExp(
        'Memory32Fixed \\(ReadWrite, $window, 0x00001000\\)'
        '(?:(?!Device \\().)*'
        '"compatible", Package \\(\\) \\{ "$compatible" \\}',
        dotAll: true,
      );
      expect(asl, contains(device('0x10004000', 'harbor,watchdog')));
      expect(asl, contains(device('0x10003000', 'harbor,reset-controller')));
    });

    test('the watchdog reset drives the controller', () {
      // The SoC wires the watchdog wdt_reset port to a net of the same name.
      expect(
        rtl,
        contains(
          RegExp(
            r'^HarborWatchdog\S*\s+watchdog\(.*\.wdt_reset\(wdt_reset\)',
            multiLine: true,
          ),
        ),
      );
      expect(
        rtl,
        contains(
          RegExp(
            r'^HarborResetController\S*\s+reset\(.*\.wdog_reset\(wdt_reset\)',
            multiLine: true,
          ),
        ),
      );
    });
  }, timeout: const Timeout(Duration(minutes: 60)));
}
