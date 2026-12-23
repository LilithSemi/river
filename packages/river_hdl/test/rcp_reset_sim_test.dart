import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

var _running = false;

Future<void> _start() async {
  Simulator.setMaxSimTime(100000000);
  unawaited(Simulator.run());
  _running = true;
}

Future<void> _cycles(Logic clk, int n) async {
  for (var i = 0; i < n; i++) {
    await clk.nextPosedge;
  }
}

// A clock of an even [period] that is 0 at time 0, with its first rising
// edge at [period] / 2.
Logic _clock(int period, {String name = 'clk_gen'}) {
  final c = Logic(name: name)..put(0);
  void edge(int t, int v) => Simulator.registerAction(t, () {
    c.put(v);
    edge(t + period ~/ 2, 1 - v);
  });
  edge(period ~/ 2, 1);
  return c;
}

/// Returns the number of the rising edge of [clk] after which [por] goes
/// low, counted from the next edge. Fails on an X, and when [por] goes high
/// again in the 16 edges after that.
Future<int> _porDropEdge(Logic clk, Logic por) async {
  int? drop;
  for (var edge = 1; drop == null || edge <= drop + 16; edge++) {
    await clk.nextNegedge;
    expect(por.value.isValid, isTrue, reason: 'por is X at edge $edge');
    final high = por.value.toBool();
    if (drop == null && !high) drop = edge;
    if (drop != null) expect(high, isFalse, reason: 'por again at $edge');
    expect(edge, lessThan(64), reason: 'por stays high');
  }
  return drop;
}

RiverCtrlProtoReset _resets(
  bool initPowerOn,
  Logic clk,
  Logic reset,
  Logic req, {
  Logic? cold,
}) {
  final m = RiverCtrlProtoReset(initPowerOn: initPowerOn);
  m.input('clk').srcConnection! <= clk;
  m.input('reset').srcConnection! <= reset;
  m.input('reset_req').srcConnection! <= req;
  if (cold != null) m.input('cold_reset').srcConnection! <= cold;
  return m;
}

void main() {
  tearDown(() async {
    if (_running) await Simulator.endSimulation();
    _running = false;
    await Simulator.reset();
  });

  group('RiverCtrlProtoReset', () {
    test('the fpga path drops por with no X', () async {
      final clk = _clock(10);
      final m = _resets(true, clk, Const(0), Const(0));
      await m.build();
      expect(m.output('por').value.toInt(), 1);
      await _start();
      // In a ROHD sim the flops go X at the first edge and the power-up
      // value comes back, so that edge does not count.
      expect(await _porDropEdge(clk, m.output('por')), 5);
    });

    test('the cold reset path drops por at the fourth edge after it', () async {
      final clk = _clock(10);
      final cold = Logic(name: 'cold')..inject(1);
      final m = _resets(false, clk, Const(0), Const(0), cold: cold);
      await m.build();
      await _start();
      await _cycles(clk, 6);
      expect(m.output('por').value.toInt(), 1);
      await clk.nextNegedge;
      cold.inject(0);
      expect(await _porDropEdge(clk, m.output('por')), 4);
    });

    test('the request holds until the bus reset clears it', () async {
      final clk = _clock(10);
      final reset = Logic(name: 'reset')..inject(1);
      final req = Logic(name: 'req')..inject(0);
      final m = _resets(true, clk, reset, req);
      final out = m.output('reset_request');
      await m.build();
      await _start();
      await _cycles(clk, 4);
      reset.inject(0);
      await _cycles(clk, 4);
      expect(out.value.toInt(), 0);

      await clk.nextNegedge;
      req.inject(1);
      await clk.nextNegedge;
      req.inject(0);
      for (var i = 0; i < 50; i++) {
        await clk.nextNegedge;
        expect(out.value.toInt(), 1, reason: 'cycle $i');
      }
      reset.inject(1);
      await clk.nextNegedge;
      expect(out.value.toInt(), 0);
      reset.inject(0);
      await _cycles(clk, 8);
      expect(out.value.toInt(), 0);
    });
  });
}
