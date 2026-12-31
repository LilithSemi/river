import 'package:river_hdl/src/status_uart.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async => Simulator.reset());

  test('sends the value as hex lines', () async {
    final clk = SimpleClockGenerator(10).clk;
    final data = Const(
      BigInt.parse('00123456789ABCDEF0FEDCBA987', radix: 16),
      width: 100,
    );
    final reset = Logic();
    final u = StatusUart(clk, reset, Const(1), data, divisor: 16);
    await u.build();
    final samples = <int>[];
    reset.put(1);
    Simulator.registerAction(1, () => reset.put(1));
    Simulator.registerAction(61, () => reset.put(0));
    clk.posedge.listen(
      (_) => samples.add(u.tx.value.isValid ? u.tx.value.toInt() : 1),
    );
    Simulator.setMaxSimTime(10 * 16 * 10 * 60);
    await Simulator.run();

    // Decode 8N1 from the per-clock samples.
    final out = StringBuffer();
    var i = 0;
    while (i < samples.length - 160) {
      if (samples[i] == 0) {
        var b = 0;
        for (var k = 0; k < 8; k++) {
          b |= samples[i + 12 + 16 * k + 8] << k;
        }
        out.writeCharCode(b);
        i += 156;
      } else {
        i++;
      }
    }
    expect(
      out.toString(),
      contains('123456789ABCDEF0FEDCBA987\r\n123456789ABCDEF0FEDCBA987\r\n'),
    );
  });

  test('the gate sends a set number of lines after done', () async {
    final clk = SimpleClockGenerator(10).clk;
    final done = Logic();
    final u = StatusUartGate(
      clk,
      done,
      Const(0),
      Const(1),
      Const(0x2b, width: 8),
      divisor: 16,
      idle: 8,
      lines: 2,
    );
    await u.build();
    final samples = <int>[];
    done.put(0);
    Simulator.registerAction(101, () => done.put(1));
    clk.posedge.listen(
      (_) => samples.add(u.tx.value.isValid ? u.tx.value.toInt() : 1),
    );
    Simulator.setMaxSimTime(10 * 16 * 10 * 40);
    await Simulator.run();
    final out = StringBuffer();
    var i = 0;
    while (i < samples.length - 160) {
      if (samples[i] == 0) {
        var b = 0;
        for (var k = 0; k < 8; k++) {
          b |= samples[i + 12 + 16 * k + 8] << k;
        }
        out.writeCharCode(b);
        i += 156;
      } else {
        i++;
      }
    }
    expect(out.toString(), '2B\r\n2B\r\n');
  });
}
