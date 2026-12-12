import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _config({
  Map<String, int> clocks = const {},
  String uart = '',
  String clint = '',
  String sdio = '',
  String plic = '',
}) => RiverGenIpConfig(
  name: 'clock_soc',
  cores: const ['rc1-s'],
  clockFrequency: 50000000,
  oscFrequencyOverride: 50000000,
  clocks: clocks,
  devices: [
    Device.parse('sram:0x80000000:4K'),
    Device.parse('clint:0x02000000$clint'),
    Device.parse('plic:0x0C000000$plic'),
    Device.parse('uart:0x10000000:ns16550a$uart'),
    Device.parse('sdio:0x10001000:dma=true$sdio'),
  ],
);

/// The text of the device tree node that starts with [name].
String _node(String dts, String name) {
  final from = dts.substring(dts.indexOf(name));
  return from.substring(0, from.indexOf('};'));
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('--clock', () {
    test('gives sys and the other clocks', () {
      final c = RiverGenIpConfig.parseClocks([
        'sys=50000000',
        'periph=25000000',
        'slow_2=1000000',
      ]);
      expect(c.sys, 50000000);
      expect(c.clocks, {'periph': 25000000, 'slow_2': 1000000});
    });

    test('has no sys when the list does not set it', () {
      final c = RiverGenIpConfig.parseClocks(['periph=25000000']);
      expect(c.sys, isNull);
      expect(c.clocks, {'periph': 25000000});
    });

    test('rejects a bad form, a bad rate and a bad name', () {
      for (final spec in [
        'periph',
        'periph=',
        'periph=fast',
        'periph=0',
        'periph=-5',
        '=25000000',
        'Periph=25000000',
        '2x=25000000',
        'mem=25000000',
        'usb=48000000',
        'core=60000000',
        'bus=60000000',
      ]) {
        expect(
          () => RiverGenIpConfig.parseClocks([spec]),
          throwsFormatException,
          reason: spec,
        );
      }
    });

    test('rejects a clock that is defined twice', () {
      expect(
        () =>
            RiverGenIpConfig.parseClocks(['periph=1000000', 'periph=2000000']),
        throwsFormatException,
      );
      expect(
        () => RiverGenIpConfig.parseClocks(['sys=1000000', 'sys=2000000']),
        throwsFormatException,
      );
    });
  });

  group('clock= device param', () {
    test('parses in the params part', () {
      final d = Device.parse('uart:0x10000000:ns16550a:clock=periph');
      expect(d.compatible, 'ns16550a');
      expect(d.params?.clock, 'periph');
    });

    test('parses after a comma that follows the compatible word', () {
      final d = Device.parse('uart:0x10000000:ns16550a,clock=periph');
      expect(d.type, 'uart');
      expect(d.address, 0x10000000);
      expect(d.compatible, 'ns16550a');
      expect(d.params?.clock, 'periph');
    });

    test('keeps a compatible word that has a comma', () {
      final d = Device.parse('clint:0x02000000:riscv,clint0,clock=periph');
      expect(d.compatible, 'riscv,clint0');
      expect(d.params?.clock, 'periph');
      expect(
        Device.parse('clint:0x02000000:riscv,clint0').compatible,
        'riscv,clint0',
      );
    });

    test('parses with other params', () {
      final d = Device.parse('sdio:0x10001000:dma=true,clock=periph');
      expect(d.params?.dma, isTrue);
      expect(d.params?.clock, 'periph');
    });

    test('a params part with no leading word is not split', () {
      final d = Device.parse('dram:0x80000000:256M:train=hw,ctrlgear=1');
      expect(d.board, isNull);
      expect(d.params?.ctrlGear, 1);
    });

    test('rejects a name that is not a clock name', () {
      expect(
        () => Device.parse('uart:0x10000000:clock=Per iph'),
        throwsFormatException,
      );
    });

    test('is null with no param, and sys is the fabric clock', () {
      final config = _config(uart: ',clock=sys');
      expect(Device.parse('uart:0x10000000').params?.clock, isNull);
      expect(config.clockDomainOf(config.devices[3].params), isNull);
      expect(config.uartClockFrequency, 50000000);
    });
  });

  group('device clocks in the SoC', () {
    test('a clock that is not defined is an error with the names', () async {
      await expectLater(
        _config(uart: ',clock=periph').buildSoC(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Device "uart"'),
              contains('clock "periph" is not defined'),
              contains('Defined clocks: sys'),
              contains('--clock periph=<Hz>'),
            ),
          ),
        ),
      );
      await expectLater(
        _config(
          clocks: const {'periph': 25000000},
          clint: ':clock=perip',
        ).buildSoC(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('Defined clocks: sys, periph'),
          ),
        ),
      );
    });

    test('a device type without the option is an error', () async {
      await expectLater(
        _config(
          clocks: const {'periph': 25000000},
          plic: ':clock=periph',
        ).buildSoC(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('type "plic" does not take clock='),
          ),
        ),
      );
    });

    test('a reserved clock name in the config is an error', () async {
      await expectLater(
        _config(clocks: const {'sys': 25000000}).buildSoC(),
        throwsArgumentError,
      );
      await expectLater(
        _config(clocks: const {'mem': 25000000}).buildSoC(),
        throwsArgumentError,
      );
    });

    test('with no device on it, a clock makes no domain', () async {
      final config = _config(clocks: const {'periph': 25000000});
      expect(config.usedClocks, isEmpty);
      final soc = await config.buildSoC();
      expect(soc.clockDomain('periph'), isNull);
      expect(config.uartClockFrequency, 50000000);
      expect(config.timebaseFrequency, 50000000);
    });

    test('each device reports the rate of its own clock', () async {
      final config = _config(
        clocks: const {'periph': 25000000},
        uart: ',clock=periph',
        clint: ':clock=periph',
        sdio: ',clock=periph',
      );
      expect(config.usedClocks, ['periph']);
      expect(config.uartClockFrequency, 25000000);
      expect(config.timebaseFrequency, 25000000);

      final soc = await config.buildSoC();
      expect(soc.clockDomain('periph')!.config.frequency, 25000000);
      expect(soc.inputClockHzFor('periph'), 25000000);
      expect(soc.inputClockHzFor(null), 50000000);

      final dts = soc.generateDts();
      expect(dts, contains('timebase-frequency = <25000000>;'));
      expect(
        _node(dts, 'cpu@0'),
        allOf(
          contains('clock-frequency = <50000000>;'),
          contains('timebase-frequency = <25000000>;'),
        ),
      );
      expect(
        _node(dts, 'ns16550a@10000000'),
        contains('clock-frequency = <25000000>;'),
      );
      expect(
        _node(dts, 'sdhci@10001000'),
        contains('clock-frequency = <25000000>;'),
      );
    });

    test('devices can use different clocks', () async {
      final config = _config(
        clocks: const {'periph': 25000000, 'tick': 10000000},
        uart: ',clock=periph',
        clint: ':clock=tick',
      );
      expect(config.usedClocks, ['periph', 'tick']);
      final dts = (await config.buildSoC()).generateDts();
      expect(dts, contains('timebase-frequency = <10000000>;'));
      expect(
        _node(dts, 'ns16550a@10000000'),
        contains('clock-frequency = <25000000>;'),
      );
      expect(
        _node(dts, 'sdhci@10001000'),
        contains('clock-frequency = <50000000>;'),
      );
    });

    test('a level from another clock goes through a synchroniser', () async {
      final soc = await _config(
        clocks: const {'periph': 25000000},
        uart: ',clock=periph',
        clint: ':clock=periph',
        sdio: ',clock=periph',
      ).buildSoC();
      final names = soc.subModules.map((m) => m.name).toSet();
      expect(
        names,
        containsAll([
          'timer_irq_0_core_sync',
          'sw_irq_0_core_sync',
          'uart_irq_sync',
          'sdio_irq_sync',
          'mtime_cross',
        ]),
      );
    });

    test('with each device on sys there is no synchroniser', () async {
      final soc = await _config(clocks: const {'periph': 25000000}).buildSoC();
      final names = soc.subModules.map((m) => m.name);
      expect(names.where((n) => n.endsWith('_sync')), isEmpty);
      expect(names, isNot(contains('mtime_cross')));
    });
  });
}
