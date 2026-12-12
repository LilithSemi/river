import 'dart:collection';
import 'dart:math';

import 'package:river_hdl/src/core/in_order_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  test(
    'stage preserves ordered payloads through stalls and squashes',
    () async {
      final clk = Logic()..put(0);
      final reset = Logic()..put(1);
      final flush = Logic()..put(0);
      final valid = Logic()..put(0);
      final data = Logic(width: 96)..put(0);
      final ready = Logic()..put(0);
      final stage = InOrderStage(clk, reset, flush, valid, data, ready);
      await stage.build();
      final expected = Queue<BigInt>();
      final random = Random(117);
      var transferred = 0;
      var simultaneous = 0;
      var fullStalls = 0;
      Simulator.registerAction(1, () => clk.put(1));
      Simulator.registerAction(2, () => clk.put(0));

      for (var cycle = 0; cycle < 1000; cycle++) {
        final time = 10 + cycle * 10;
        final clearing = cycle > 100 && cycle % 47 == 0;
        final resetting = cycle > 100 && cycle % 113 == 0;
        final sending = cycle < 100 || random.nextBool();
        final receiving = cycle < 100 || random.nextBool();
        final payload =
            (BigInt.from(cycle + 1) << 64) |
            BigInt.from(random.nextInt(1 << 30));
        Simulator.registerAction(time, () {
          reset.put(resetting);
          flush.put(clearing);
          valid.put(sending);
          data.put(payload);
          ready.put(!receiving);
        });
        Simulator.registerAction(time + 1, () {
          expect(
            stage.inputReady.value.toBool(),
            !clearing && !resetting && expected.length < 2,
          );
          ready.put(receiving);
        });
        Simulator.registerAction(time + 2, () {
          final active = !clearing && !resetting;
          final canPush = active && expected.length < 2;
          final canPop = active && expected.isNotEmpty;
          // The execution lookahead ignores reset, but must retain flush and
          // queue semantics even when reset and a transfer coincide.
          final lookExpected = Queue<BigInt>.from(expected);
          if (clearing) {
            lookExpected.clear();
          } else {
            final lookCanPush = lookExpected.length < 2;
            if (lookExpected.isNotEmpty && receiving) {
              lookExpected.removeFirst();
            }
            if (lookCanPush && sending) lookExpected.addLast(payload);
          }
          expect(
            stage.outputDataNextUnreset.value.toBigInt(),
            lookExpected.isEmpty ? BigInt.zero : lookExpected.first,
          );
          expect(stage.inputReady.value.toBool(), canPush);
          expect(stage.outputValid.value.toBool(), canPop);
          if (canPop) {
            expect(stage.outputData.value.toBigInt(), expected.first);
          }
          if (!active) {
            expected.clear();
            expect(stage.outputPresentNext.value.toBool(), isFalse);
            expect(stage.outputDataNext.value.toBigInt(), BigInt.zero);
            return;
          }
          if (expected.length == 2 && !receiving) fullStalls++;
          if (canPop && receiving) {
            expected.removeFirst();
            transferred++;
            if (canPush && sending) simultaneous++;
          }
          if (canPush && sending) expected.addLast(payload);
          expect(stage.outputPresentNext.value.toBool(), expected.isNotEmpty);
          expect(
            stage.outputDataNext.value.toBigInt(),
            expected.isEmpty ? BigInt.zero : expected.first,
          );
          if (cycle == 99) expect(transferred, 99);
        });
        Simulator.registerAction(time + 3, () => clk.put(1));
        Simulator.registerAction(time + 4, () => clk.put(0));
      }
      await Simulator.run();
      expect(transferred, greaterThan(300));
      expect(simultaneous, greaterThan(100));
      expect(fullStalls, greaterThan(10));
    },
  );
}
