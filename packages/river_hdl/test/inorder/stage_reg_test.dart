import 'dart:async';

import 'package:river_hdl/src/core/inorder/stage_reg.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

LogicStructure _payload() => LogicStructure([
  Logic(name: 'pc', width: 32),
  Logic(name: 'rd', width: 5),
  Logic(name: 'is_load'),
], name: 'payload');

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('registered', () {
    late Logic clk, reset, inValid, stall, flush;
    late LogicStructure payload;
    late InOrderStageReg reg;

    Future<void> start() async {
      clk = SimpleClockGenerator(10).clk;
      reset = Logic()..inject(1);
      inValid = Logic()..inject(0);
      stall = Logic()..inject(0);
      flush = Logic()..inject(0);
      payload = _payload();
      for (final e in payload.elements) {
        e.inject(0);
      }
      reg = InOrderStageReg(
        clk,
        reset,
        inValid: inValid,
        stall: stall,
        flush: flush,
        payload: payload,
      );
      await reg.build();
      Simulator.setMaxSimTime(10000);
      unawaited(Simulator.run());
      await clk.nextNegedge;
      await clk.nextNegedge;
      reset.inject(0);
    }

    void drive(bool valid, int pc, int rd, bool load) {
      inValid.inject(valid ? 1 : 0);
      payload.elements[0].inject(pc);
      payload.elements[1].inject(rd);
      payload.elements[2].inject(load ? 1 : 0);
    }

    test(
      'loads, holds on stall, flush clears valid, flush beats stall',
      () async {
        await start();
        expect(reg.outValid.value.toInt(), 0);

        drive(true, 0x100, 7, true);
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 1);
        expect(reg.field('pc').value.toInt(), 0x100);
        expect(reg.field('rd').value.toInt(), 7);
        expect(reg.field('is_load').value.toInt(), 1);
        expect(reg.outPayload.value.width, 38);

        stall.inject(1);
        drive(false, 0x200, 9, false);
        await clk.nextNegedge;
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 1);
        expect(reg.field('pc').value.toInt(), 0x100);
        expect(reg.field('rd').value.toInt(), 7);
        expect(reg.field('is_load').value.toInt(), 1);

        flush.inject(1);
        drive(true, 0x300, 3, false);
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 0, reason: 'flush beats stall');

        stall.inject(0);
        flush.inject(1);
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 0, reason: 'flush clears valid');

        flush.inject(0);
        drive(true, 0x400, 4, false);
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 1);
        expect(reg.field('pc').value.toInt(), 0x400);

        reset.inject(1);
        await clk.nextNegedge;
        expect(reg.outValid.value.toInt(), 0, reason: 'reset clears valid');

        await Simulator.endSimulation();
        await Simulator.simulationEnded;
      },
    );
  });

  test('passThrough has no register and flush still kills valid', () async {
    final inValid = Logic()..put(0);
    final flush = Logic()..put(0);
    final payload = _payload();
    for (final e in payload.elements) {
      e.put(0);
    }
    final reg = InOrderStageReg(
      Logic()..put(0),
      Logic()..put(0),
      inValid: inValid,
      stall: Logic()..put(0),
      flush: flush,
      payload: payload,
      passThrough: true,
    );
    await reg.build();
    expect(reg.passThrough, isTrue);

    inValid.put(1);
    payload.elements[0].put(0xABC);
    payload.elements[1].put(31);
    expect(reg.outValid.value.toInt(), 1);
    expect(reg.field('pc').value.toInt(), 0xABC);
    expect(reg.field('rd').value.toInt(), 31);
    flush.put(1);
    expect(reg.outValid.value.toInt(), 0);
    flush.put(0);
    inValid.put(0);
    expect(reg.outValid.value.toInt(), 0);

    expect(
      () => reg.field('nope'),
      throwsA(predicate((e) => e.toString().contains('nope'))),
    );
    final sv = SynthBuilder(reg, SystemVerilogSynthesizer()).synthesisResults
        .expand((r) => r.toSynthFileContents())
        .map((r) => r.contents)
        .join('\n');
    expect(sv, isNot(contains('always_ff')));
  });
}
