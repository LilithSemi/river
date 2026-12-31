import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The JTAGG strobes of one TAP state, before its rising JTCK edge.
typedef _State = ({int ce, int shift, int update});

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  Future<List<String>> run(List<_State> states) async {
    final tck = SimpleClockGenerator(10).clk;
    final ce = Logic(name: 'ce');
    final jshift = Logic(name: 'jshift');
    final jupdate = Logic(name: 'jupdate');
    final chain = RiverEcp5UserChain(tck, ce, jshift, jupdate);
    await chain.build();
    ce.inject(0);
    jshift.inject(0);
    jupdate.inject(0);
    Simulator.setMaxSimTime(10000);
    unawaited(Simulator.run());
    await tck.nextPosedge;
    final seen = <String>[];
    for (final s in states) {
      await tck.nextNegedge;
      ce.inject(s.ce);
      jshift.inject(s.shift);
      jupdate.inject(s.update);
      final settled = Completer<void>();
      Simulator.registerAction(Simulator.time + 1, settled.complete);
      await settled.future;
      seen.add(
        [
          if (chain.sel.value.toBool()) 'sel',
          if (chain.capture.value.toBool()) 'capture',
          if (chain.shift.value.toBool()) 'shift',
          if (chain.update.value.toBool()) 'update',
        ].join(' '),
      );
      await tck.nextPosedge;
    }
    await Simulator.endSimulation();
    return seen;
  }

  test('a scan of the user register gives the bscan strobes', () async {
    expect(
      await run([
        (ce: 1, shift: 0, update: 0),
        (ce: 1, shift: 1, update: 0),
        (ce: 1, shift: 1, update: 0),
        (ce: 0, shift: 0, update: 0),
        (ce: 0, shift: 0, update: 1),
        (ce: 0, shift: 0, update: 0),
      ]),
      ['sel capture', 'sel shift', 'sel shift', 'sel', 'sel update', ''],
    );
  });

  test('a scan of another register leaves sel low', () async {
    final seen = await run([
      (ce: 1, shift: 0, update: 0),
      (ce: 1, shift: 1, update: 0),
      (ce: 0, shift: 0, update: 1),
      (ce: 0, shift: 0, update: 0),
      (ce: 0, shift: 1, update: 0),
      (ce: 0, shift: 0, update: 1),
    ]);
    expect(seen.skip(3), ['', '', 'update']);
  });
}
