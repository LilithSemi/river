import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Runs a counter on a source clock of [srcPeriod] through the crossing to a
/// clock of [dstPeriod]. Returns the largest lag in source ticks.
Future<int> _run({required int srcPeriod, required int dstPeriod}) async {
  final srcClk = SimpleClockGenerator(srcPeriod).clk;
  final dstClk = SimpleClockGenerator(dstPeriod).clk;
  final reset = Logic(name: 'reset');
  final time = Logic(name: 'time', width: 64);
  Sequential(srcClk, [
    If(reset, then: [time < Const(0, width: 64)], orElse: [time < time + 1]),
  ]);

  final dut = RiverTimeCrossing();
  dut.input('src_clk').srcConnection! <= srcClk;
  dut.input('src_reset').srcConnection! <= reset;
  dut.input('src_time').srcConnection! <= time;
  dut.input('dst_clk').srcConnection! <= dstClk;
  dut.input('dst_reset').srcConnection! <= reset;
  await dut.build();
  final out = dut.output('dst_time');

  reset.inject(1);
  Simulator.setMaxSimTime(4000 * (srcPeriod + dstPeriod));
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await srcClk.nextPosedge;
    await dstClk.nextPosedge;
  }
  reset.inject(0);

  var last = 0;
  var maxLag = 0;
  var steps = 0;
  for (var i = 0; i < 1500; i++) {
    await dstClk.nextPosedge;
    final now = time.value.toInt();
    final seen = out.value.toInt();
    expect(seen, greaterThanOrEqualTo(last), reason: 'time went back');
    expect(seen, lessThanOrEqualTo(now), reason: 'time is in the future');
    if (seen != last) steps++;
    last = seen;
    if (i > 20 && now - seen > maxLag) maxLag = now - seen;
  }
  await Simulator.endSimulation();
  expect(steps, greaterThan(100), reason: 'the value does not move');
  return maxLag;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  // Periods in simulator time units, source then destination.
  for (final (src, dst) in [(40, 20), (20, 40), (50, 20), (34, 20), (20, 20)]) {
    test('counter crosses from period $src to period $dst', () async {
      final lag = await _run(srcPeriod: src, dstPeriod: dst);
      // One transfer is at most 3 cycles of each clock, and the value is at
      // most two transfers old.
      final bound = 2 * (3 + (3 * dst / src).ceil()) + 1;
      // ignore: avoid_print
      print('src $src dst $dst: largest lag $lag source ticks');
      expect(lag, lessThanOrEqualTo(bound));
    });
  }
}
