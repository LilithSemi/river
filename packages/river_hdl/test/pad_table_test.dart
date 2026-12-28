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
      for (final s in ['uart_tx', 'a:output:up:1', 'a:power:south:1', 'a:output:south:x', 'a:output:south:1:0']) {
        expect(() => RiverPad.parse(s), throwsFormatException, reason: s);
      }
    });
  });

  group('RiverPadTable.check', () {
    test('a clean table has no issues', () {
      final t = RiverPadTable.parse(['clk:clock:west:5', 'uart_tx:output:south:0', 'uart_rx:input:south:1']);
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
      expect(t.check(), contains(contains('led is 2 positions from the clock pad clk')));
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
    test('the ring pins each port at its site', () {
      final ring = RiverPadTable.parse(['uart_tx:output:south:3']).ring();
      expect(ring.pads.single.signalName, 'uart_tx');
      expect(ring.pads.single.edge, HarborIoPadEdge.south);
      expect(ring.pads.single.position, 3);
    });
  });

  group('RiverPadTable.checkTop', () {
    final t = RiverPadTable.parse(['clk:clock:west:5', 'spi_io:bidir:north:0:4']);
    test('every top port covered is clean', () {
      expect(t.checkTop(['clk', 'spi_io_out', 'spi_io_oe', 'spi_io_in']), isEmpty);
    });
    test('a top port with no pad is an issue', () {
      expect(t.checkTop(['clk', 'spi_io_out', 'spi_io_oe', 'spi_io_in', 'uart_tx']), contains(contains('uart_tx has no pad')));
    });
    test('a pad with no top port is an issue', () {
      expect(t.checkTop(['spi_io_out', 'spi_io_oe', 'spi_io_in']), contains(contains('clk is not a top port')));
    });
  });

  group('genip with a pad table', () {
    final pdk = Platform.environment['GF180_PDK_ROOT'];
    final skip = pdk == null ? 'GF180_PDK_ROOT is not set' : null;
    final asic = Target.parse('gf180mcu:3v3');

    test('an asic config with pads gives a target with a pad plan', () {
      final target = asic.toHarborTarget(
        topCell: 'stream_v1',
        frequency: 12000000,
        pdkRoot: pdk,
        pads: RiverPadTable.parse(['clk:clock:west:5', 'uart_tx:output:south:0']),
        fabSlot: '1x1',
      ) as HarborAsicTarget;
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
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message', startsWith('Pad table: '))),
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
  });
}
