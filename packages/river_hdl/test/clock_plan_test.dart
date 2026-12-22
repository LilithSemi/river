import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

RiverClockPlan plan(List<String> specs) =>
    RiverClockPlan(specs.map(RiverClockSpec.parse));

List<Device> devices(List<String> specs) => specs.map(Device.parse).toList();

void main() {
  group('RiverClockSpec.parse', () {
    test('an independent clock', () {
      final s = RiverClockSpec.parse('bus:freq=60000000,gate');
      expect(s.name, 'bus');
      expect(s.freq, 60000000);
      expect(s.from, isNull);
      expect(s.gate, isTrue);
    });

    test('a related clock', () {
      final s = RiverClockSpec.parse('periph:from=bus,div=2,always-on');
      expect(s.from, 'bus');
      expect(s.div, 2);
      expect(s.mul, 1);
      expect(s.alwaysOn, isTrue);
    });

    test('the old name=hz form is rejected', () {
      expect(
        () => RiverClockSpec.parse('periph=25000000'),
        throwsFormatException,
      );
    });

    test('freq and from together are rejected', () {
      expect(
        () => RiverClockSpec.parse('a:freq=1,from=bus'),
        throwsFormatException,
      );
    });

    test('an unknown key is rejected', () {
      expect(
        () => RiverClockSpec.parse('a:freq=1,fast'),
        throwsFormatException,
      );
    });
  });

  group('RiverClockPlan', () {
    test('needs a bus clock', () {
      expect(() => plan(['core:freq=60000000']), throwsArgumentError);
    });

    test('derives rates and roots', () {
      final p = plan([
        'bus:freq=80000000',
        'core:from=bus,mul=3,div=2',
        'periph:freq=50000000',
      ]);
      expect(p.hz('core'), 120000000);
      expect(p.related('core', 'bus'), isTrue);
      expect(p.related('periph', 'bus'), isFalse);
    });

    test('a rate that is not whole is rejected', () {
      expect(
        () => plan(['bus:freq=100000001', 'x:from=bus,div=2']),
        throwsArgumentError,
      );
    });

    test('a loop is rejected', () {
      expect(
        () => plan(['bus:freq=1', 'a:from=b', 'b:from=a']),
        throwsArgumentError,
      );
    });

    test('scale is rejected until frequency scaling exists', () {
      expect(
        () => plan(['bus:freq=1', 'core:from=bus,scale=1/2/4']),
        throwsArgumentError,
      );
    });

    test('a reserved name is rejected', () {
      expect(() => plan(['bus:freq=1', 'fabric:freq=2']), throwsArgumentError);
    });
  });

  group('RiverClockPlan.lower', () {
    test('core and bus on one source build no fabric clock', () {
      final l = plan([
        'bus:freq=60000000',
        'core:from=bus',
      ]).lower(coreClock: 'core', devices: devices(['uart:0x10000000']));
      expect(l.coreHz, 60000000);
      expect(l.clocks, isEmpty);
      expect(l.devices.single.params?.clock, isNull);
    });

    test('a core on its own clock splits the fabric', () {
      final l = plan([
        'bus:freq=50000000',
        'core:freq=60000000',
      ]).lower(coreClock: 'core', devices: const []);
      expect(l.coreHz, 60000000);
      expect(l.clocks, {'fabric': 50000000});
    });

    test('devices default to periph, a clint to the always-on clock', () {
      final l =
          plan([
            'bus:freq=60000000',
            'periph:freq=50000000',
            'aon:freq=12000000,always-on',
          ]).lower(
            coreClock: 'bus',
            devices: devices([
              'uart:0x10000000',
              'clint:0x02000000',
              'plic:0x04000000',
            ]),
          );
      final byType = {for (final d in l.devices) d.type: d.params?.clock};
      expect(byType['uart'], 'periph');
      expect(byType['clint'], 'aon');
      expect(byType['plic'], isNull);
      expect(l.clocks, {'periph': 50000000, 'aon': 12000000});
    });

    test('a related clock at the bus rate joins the bus', () {
      final l = plan([
        'bus:freq=60000000',
        'periph:from=bus',
      ]).lower(coreClock: 'bus', devices: devices(['uart:0x10000000']));
      expect(l.devices.single.params?.clock, isNull);
      expect(l.clocks, isEmpty);
    });

    test('a related clock at another rate gets a note', () {
      final l = plan([
        'bus:freq=60000000',
        'periph:from=bus,div=2',
      ]).lower(coreClock: 'bus', devices: devices(['uart:0x10000000']));
      expect(l.clocks, {'periph': 30000000});
      expect(l.notes.single, contains('"periph"'));
    });

    test('a gated clock is listed', () {
      final l = plan(
        ['bus:freq=60000000', 'sd:freq=100000000,gate'],
      ).lower(coreClock: 'bus', devices: devices(['sdio:0x10001000:clock=sd']));
      expect(l.gated, {'sd'});
    });

    test('a memory takes its rate from its clock', () {
      final l = plan(['bus:freq=60000000', 'mem:freq=333333333']).lower(
        coreClock: 'bus',
        devices: devices(['dram:0x80000000:256M:arty-s7:clock=mem']),
      );
      expect(l.devices.single.params?.clockFreq, 333333333);
      expect(l.devices.single.params?.clock, isNull);
      expect(l.clocks, isEmpty);
    });

    test('a device on the core clock in a split is rejected', () {
      expect(
        () => plan(['bus:freq=50000000', 'core:freq=60000000']).lower(
          coreClock: 'core',
          devices: devices(['uart:0x10000000:clock=core']),
        ),
        throwsArgumentError,
      );
    });

    test('clock= on a type that has no clock is rejected', () {
      expect(
        () => plan(['bus:freq=1', 'x:freq=2']).lower(
          coreClock: 'bus',
          devices: devices(['plic:0x04000000:clock=x']),
        ),
        throwsArgumentError,
      );
    });
  });
}
