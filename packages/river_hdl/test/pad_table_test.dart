import 'dart:io' show Platform;

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

void main() {
  group('RiverPad.parse', () {
    test('reads a one bit pad', () {
      final p = RiverPad.parse('uart_tx:output:south:3');
      expect(p.name, 'uart_tx');
      expect(p.kind, HarborPadKind.output);
      expect(p.edge, HarborIoPadEdge.south);
      expect(p.position, 3);
      expect(p.width, 1);
    });
    test('reads a clock and a width', () {
      expect(RiverPad.parse('clk:clock:west:5').kind, HarborPadKind.clockInput);
      expect(RiverPad.parse('gpio:bidir:east:0:32').width, 32);
    });
    test('rejects a bad spec', () {
      for (final s in [
        'uart_tx',
        'a:output:up:1',
        'a:power:south:1',
        'a:output:south:x',
        'a:output:south:1:0',
        'a:output:south:1:1:dir',
        'a:bidir:south:1:1:',
        'a[x]:output:south:1',
        'a[]:output:south:1',
      ]) {
        expect(() => RiverPad.parse(s), throwsFormatException, reason: s);
      }
    });
  });

  group('RiverPadTable.check', () {
    test('a clean table has no issues', () {
      final t = RiverPadTable.parse([
        'clk:clock:west:5',
        'uart_tx:output:south:0',
        'uart_rx:input:south:1',
      ]);
      expect(t.check(), isEmpty);
    });
    test('a name twice is an issue', () {
      final t = RiverPadTable.parse(['a:output:south:0', 'a:output:south:4']);
      expect(t.check(), contains(contains('a is in the pad table twice')));
    });
    test('two pads on one site is an issue', () {
      final t = RiverPadTable.parse(['a:output:south:0:4', 'b:input:south:3']);
      expect(t.check(), contains(contains('south position 3')));
    });
    test('an output next to a clock is an issue', () {
      final t = RiverPadTable.parse(['clk:clock:west:5', 'led:output:west:7']);
      expect(
        t.check(),
        contains(contains('led is 2 positions from the clock pad clk')),
      );
    });
    test('an input next to a clock is fine', () {
      final t = RiverPadTable.parse(['clk:clock:west:5', 'reset:input:west:6']);
      expect(t.check(), isEmpty);
    });
  });

  group('RiverPadTable ports and ring', () {
    test('a bidir pad names its tristate ports', () {
      final ports = RiverPadTable.parse(['spi_io:bidir:north:0:4']).ports();
      expect(ports.single.outputName, 'spi_io_out');
      expect(ports.single.outputEnable, 'spi_io_oe');
      expect(ports.single.inputName, 'spi_io_in');
      expect(ports.single.width, 4);
    });
    test('a bidir pad can name its enable port', () {
      final p = RiverPad.parse('gpio_gpio:bidir:east:0:32:dir');
      expect(p.corePorts, ['gpio_gpio_out', 'gpio_gpio_dir', 'gpio_gpio_in']);
      expect(RiverPadTable([p]).ports().single.outputEnable, 'gpio_gpio_dir');
    });
    test('slices of one port join into one pad port', () {
      final t = RiverPadTable.parse([
        'gpio_gpio[0]:bidir:east:0:20:dir',
        'gpio_gpio[20]:bidir:north:5:12:dir',
      ]);
      expect(t.check(), isEmpty);
      final port = t.ports().single;
      expect(port.name, 'gpio_gpio');
      expect(port.width, 32);
      expect(port.outputEnable, 'gpio_gpio_dir');
      expect(t.ring().pads.map((p) => p.signalName), [
        for (var b = 0; b < 32; b++) 'gpio_gpio[$b]',
      ]);
      expect(t.ring().pads[20].edge, HarborIoPadEdge.north);
      expect(t.ring().pads[20].position, 5);
      expect(
        t.checkTop(['gpio_gpio_out', 'gpio_gpio_dir', 'gpio_gpio_in']),
        isEmpty,
      );
    });
    test('slices with a gap or an overlap are an issue', () {
      expect(
        RiverPadTable.parse([
          'g[0]:output:east:0:4',
          'g[5]:output:east:8:2',
        ]).check(),
        contains(contains('g bits 4 to 4 have no pad')),
      );
      expect(
        RiverPadTable.parse([
          'g[0]:output:east:0:4',
          'g[3]:output:east:8:2',
        ]).check(),
        contains(contains('g bit 3 is in the pad table twice')),
      );
    });
    test('slices of one port must agree on the kind', () {
      expect(
        RiverPadTable.parse([
          'g[0]:output:east:0:4',
          'g[4]:input:east:8:2',
        ]).check(),
        contains(contains('g slices differ in kind or enable')),
      );
    });
    test('the power rule takes the io pair spacing', () {
      expect(
        RiverPadTable.parse([
          'clk:clock:west:5',
        ], ioPairSignals: 16).powerRule.signalPadsPerExtraIoPair,
        16,
      );
      expect(
        RiverPadTable.parse([
          'clk:clock:west:5',
        ]).powerRule.signalPadsPerExtraIoPair,
        8,
      );
    });
    test('the ring pins each port at its site', () {
      final ring = RiverPadTable.parse(['uart_tx:output:south:3']).ring();
      expect(ring.pads.single.signalName, 'uart_tx');
      expect(ring.pads.single.edge, HarborIoPadEdge.south);
      expect(ring.pads.single.position, 3);
    });
  });

  group('RiverPadTable.checkTop', () {
    final t = RiverPadTable.parse([
      'clk:clock:west:5',
      'spi_io:bidir:north:0:4',
    ]);
    test('every top port covered is clean', () {
      expect(
        t.checkTop(['clk', 'spi_io_out', 'spi_io_oe', 'spi_io_in']),
        isEmpty,
      );
    });
    test('a top port with no pad is an issue', () {
      expect(
        t.checkTop(['clk', 'spi_io_out', 'spi_io_oe', 'spi_io_in', 'uart_tx']),
        contains(contains('uart_tx has no pad')),
      );
    });
    test('a pad with no top port is an issue', () {
      expect(
        t.checkTop(['spi_io_out', 'spi_io_oe', 'spi_io_in']),
        contains(contains('clk is not a top port')),
      );
    });
  });

  group('genip with a pad table', () {
    final pdk = Platform.environment['GF180_PDK_ROOT'];
    final skip = pdk == null ? 'GF180_PDK_ROOT is not set' : null;
    final asic = Target.parse('gf180mcu:3v3');

    test('an asic config with pads gives a target with a pad plan', () {
      final target =
          asic.toHarborTarget(
                topCell: 'stream_v1',
                frequency: 12000000,
                pdkRoot: pdk,
                pads: RiverPadTable.parse([
                  'clk:clock:west:5',
                  'uart_tx:output:south:0',
                ]),
                fabSlot: '1x1',
              )
              as HarborAsicTarget;
      expect(target.padPlan, isNotNull);
      expect(target.flowTop, 'chip_top');
    }, skip: skip);

    test('an unknown slot is an error', () {
      expect(
        () => asic.toHarborTarget(
          topCell: 't',
          frequency: 1,
          pdkRoot: '/x',
          pads: RiverPadTable.parse(['clk:clock:west:5']),
          fabSlot: '9x9',
        ),
        throwsArgumentError,
      );
    });

    test('a pad past the end of a slot side names the pad table', () {
      expect(
        () => asic.toHarborTarget(
          topCell: 't',
          frequency: 1,
          pdkRoot: pdk,
          pads: RiverPadTable.parse(['clk:clock:west:1000']),
          fabSlot: '1x1',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            startsWith('Pad table: '),
          ),
        ),
      );
    }, skip: skip);

    test('an fpga target ignores the pad table', () {
      final target = Target.parse('ecp5:lfe5u-45f:CABGA381').toHarborTarget(
        topCell: 't',
        frequency: 1,
        pads: RiverPadTable.parse(['clk:clock:west:5']),
        fabSlot: '1x1',
      );
      expect(target, isA<HarborFpgaTarget>());
    });

    test('a bad pad table is an error from toHarborTarget', () {
      expect(
        () => asic.toHarborTarget(
          topCell: 't',
          frequency: 1,
          pdkRoot: pdk,
          pads: RiverPadTable.parse(['a:output:south:0', 'a:output:south:4']),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('a is in the pad table twice'),
          ),
        ),
      );
    }, skip: skip);

    test('a fab slot without a pad table is an error', () {
      expect(
        () => asic.toHarborTarget(
          topCell: 't',
          frequency: 1,
          pdkRoot: pdk,
          fabSlot: '1x1',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('fab slot needs a pad table'),
          ),
        ),
      );
    }, skip: skip);

    test('a non asic target ignores a malformed pad and a fab slot', () {
      final config = _config(
        Target.parse('ecp5:lfe5u-45f:CABGA381'),
        pads: ['junk'],
        fabSlot: '9x9',
      );
      expect(config.buildTarget(), isA<HarborFpgaTarget>());
    });

    test('an asic config builds a SoC', () async {
      final config = _config(asic, pdkRoot: pdk);
      await config.buildSoC();
    }, skip: skip);

    test('a non asic build skips the top port check', () async {
      final config = _config(
        Target.parse('ecp5:lfe5u-45f:CABGA381'),
        pads: ['clk:clock:west:5'],
      );
      await config.buildSoC();
    });

    test('the top port check fails when a top port has no pad', () {
      final config = _config(asic, pads: ['clk:clock:west:5'], pdkRoot: pdk);
      expect(
        () => config.checkPadTable(['clk', 'uart_tx']),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(startsWith('Pad table: '), contains('uart_tx has no pad')),
          ),
        ),
      );
    });

    test('the top port check fails when a pad names a missing port', () {
      final config = _config(
        asic,
        pads: ['clk:clock:west:5', 'nope:output:south:0'],
        pdkRoot: pdk,
      );
      expect(
        () => config.checkPadTable(['clk']),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('nope is not a top port'),
          ),
        ),
      );
    });

    test('the top port check passes when the table covers every top port', () {
      final config = _config(asic, pads: ['clk:clock:west:5'], pdkRoot: pdk);
      config.checkPadTable(['clk']);
    });

    test('the top port check is skipped on a non asic target', () {
      final config = _config(
        Target.parse('ecp5:lfe5u-45f:CABGA381'),
        pads: ['clk:clock:west:5'],
      );
      config.checkPadTable(['uart_tx']);
    });
  });
}

RiverGenIpConfig _config(
  Target target, {
  List<String> pads = const [],
  String? fabSlot,
  String? pdkRoot,
}) => RiverGenIpConfig(
  name: 'pad_soc',
  cores: ['rc1-n'],
  interconnect: 'wishbone',
  clockFrequency: 12000000,
  target: target,
  pdkRoot: pdkRoot,
  pads: pads,
  fabSlot: fabSlot,
  devices: parseRiverDevices([
    'sram_1=sram:0x80000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
  ]),
);
