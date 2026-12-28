import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/src/dma_snoop_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Drives the AXI4 ports of a [RiverSnoopStage] from the test and records
/// the lines that each target gets.
class _Bench {
  _Bench(this.stage, this.targetCount);

  final RiverSnoopStage stage;
  final int targetCount;
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset')..put(1);
  final _in = <String, Logic>{};
  late final lines = [for (var t = 0; t < targetCount; t++) <int>[]];

  Future<void> start() async {
    stage.input('clk').srcConnection! <= clk;
    stage.input('reset').srcConnection! <= reset;
    for (final MapEntry(key: name, value: port) in stage.inputs.entries) {
      if (name == 'clk' || name == 'reset') continue;
      port.srcConnection! <=
          (_in[name] = Logic(name: 'tb_$name', width: port.width)..put(0));
    }
    await stage.build();
    clk.negedge.listen((_) {
      for (var t = 0; t < targetCount; t++) {
        if (stage.output('inval_valid_$t').value == LogicValue.one) {
          lines[t].add(stage.output('inval_addr_$t').value.toInt());
        }
      }
    });
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    await steps(2);
    reset.inject(0);
    await steps(1);
  }

  void drive(String name, int value) => _in[name]!.inject(value);

  bool high(String name) => stage.output(name).value.toBool();

  Future<void> steps(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  /// Sends one AW of a single 8 byte beat with its W, and waits until the
  /// stage takes the AW.
  Future<void> write(String port, int addr) async {
    drive('${port}_down_AWREADY', 1);
    drive('${port}_down_WREADY', 1);
    drive('${port}_up_AWVALID', 1);
    drive('${port}_up_AWADDR', addr);
    drive('${port}_up_AWSIZE', 3);
    drive('${port}_up_AWBURST', 1);
    drive('${port}_up_WVALID', 1);
    drive('${port}_up_WLAST', 1);
    drive('${port}_up_BREADY', 1);
    while (true) {
      await clk.nextNegedge;
      final taken = high('${port}_up_AWREADY');
      await clk.nextPosedge;
      if (taken) break;
    }
    drive('${port}_up_AWVALID', 0);
    drive('${port}_up_WVALID', 0);
  }
}

Axi4Interface _axi() =>
    Axi4Interface(addressWidth: 32, dataWidth: 64, idWidth: 2);

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.reset();
  });

  RiverSnoopStage make() => RiverSnoopStage(
    ports: {'core0': _axi(), 'dma': _axi()},
    targets: {
      'core0': {1},
      'dma': {0, 1},
    },
    targetCount: 2,
    lineSize: 32,
    addressWidth: 32,
  );

  test('a core bus invalidates only the other cache', () async {
    final b = _Bench(make(), 2);
    await b.start();
    await b.write('core0', 0x1048);
    b.drive('core0_down_BVALID', 1);
    var seen = false;
    for (var c = 0; c < 20 && !seen; c++) {
      await b.clk.nextNegedge;
      seen = b.high('core0_up_BVALID');
      await b.clk.nextPosedge;
    }
    b.drive('core0_down_BVALID', 0);
    await b.steps(4);
    expect(seen, isTrue, reason: 'B reached the core');
    expect(b.lines[1], [0x1040]);
    expect(b.lines[0], isEmpty);
  });

  for (final last in [0, 1]) {
    test(
      'a DMA bus invalidates both caches and B waits for cache $last',
      () async {
        final b = _Bench(make(), 2);
        await b.start();
        b
          ..drive('inval_busy_0', 1)
          ..drive('inval_busy_1', 1);
        await b.write('dma', 0x2010);
        b.drive('dma_down_BVALID', 1);
        var shownAt = -1;
        for (var c = 0; c < 40 && shownAt < 0; c++) {
          if (c == 10) b.drive('inval_busy_${1 - last}', 0);
          if (c == 20) b.drive('inval_busy_$last', 0);
          await b.clk.nextNegedge;
          if (b.high('dma_up_BVALID')) shownAt = c;
          await b.clk.nextPosedge;
        }
        b.drive('dma_down_BVALID', 0);
        expect(shownAt, greaterThanOrEqualTo(20), reason: 'B waits for both');
        expect(b.lines[0], [0x2000]);
        expect(b.lines[1], [0x2000]);
      },
    );
  }

  test('a target with no tap stays idle', () async {
    final b = _Bench(
      RiverSnoopStage(
        ports: {'dma': _axi()},
        targets: {
          'dma': {1},
        },
        targetCount: 2,
        lineSize: 32,
        addressWidth: 32,
      ),
      2,
    );
    await b.start();
    await b.write('dma', 0x3000);
    await b.steps(6);
    expect(b.lines[1], [0x3000]);
    expect(b.lines[0], isEmpty);
    expect(b.high('inval_hold_0'), isFalse);
  });
}
