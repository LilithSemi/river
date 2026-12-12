import 'package:river_hdl/src/core/csr_read_response.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);
  test(
    'CSR responses preserve faults, isolate payload, and reject stale tags',
    () async {
      final clk = Logic()..put(0), reset = Logic()..put(1);
      final en = Logic()..put(0), done = Logic()..put(0);
      final valid = Logic()..put(0);
      final addr = Logic(width: 12)..put(0);
      final data = Logic(width: 64)..put(0);
      final dut = RiverCsrReadResponse(
        clk,
        reset,
        enable: en,
        address: addr,
        readDone: done,
        readValid: valid,
        readData: data,
      );
      await dut.build();
      void at(int t, void Function() f) => Simulator.registerAction(t, f);
      for (var t = 5; t <= 85; t += 10) {
        at(t, () => clk.put(1));
        at(t + 3, () => clk.put(0));
      }
      at(10, () {
        reset.put(0);
        en.put(1);
        addr.put(0x300);
      });
      at(16, () => expect(dut.done.value.toInt(), 0));
      at(20, () {
        done.put(1);
        valid.put(1);
        data.put(0x1234);
      });
      at(21, () => expect(dut.done.value.toInt(), 0));
      at(26, () {
        expect(dut.done.value.toInt(), 1);
        expect(dut.valid.value.toInt(), 1);
        expect(dut.data.value.toInt(), 0x1234);
        data.put(0x5678);
      });
      at(27, () => expect(dut.data.value.toInt(), 0x1234));
      // Continuous enable, different address: old response must not acknowledge.
      at(30, () {
        addr.put(0xfff);
        valid.put(0);
      });
      at(31, () => expect(dut.done.value.toInt(), 0));
      at(36, () {
        expect(dut.done.value.toInt(), 1);
        expect(dut.valid.value.toInt(), 0);
      });
      at(40, () => en.put(0));
      at(41, () => expect(dut.done.value.toInt(), 0));
      at(50, () {
        en.put(1);
        valid.put(1);
        data.put(0xabcd);
      });
      at(51, () => expect(dut.done.value.toInt(), 0));
      at(56, () {
        expect(dut.done.value.toInt(), 1);
        expect(dut.data.value.toInt(), 0xabcd);
      });
      at(60, () => reset.put(1));
      at(66, () => expect(dut.done.value.toInt(), 0));
      at(70, () {
        reset.put(0);
        done.put(0);
      });
      at(76, () => expect(dut.done.value.toInt(), 0));
      Simulator.setMaxSimTime(90);
      await Simulator.run();
    },
  );
}
