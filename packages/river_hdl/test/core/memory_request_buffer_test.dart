import 'package:river_hdl/src/core/memory_request_buffer.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);
  test(
    'holds read/write requests through stalls, faults and continuous enable',
    () async {
      final clk = Logic()..put(0);
      final reset = Logic()..put(1);
      final en = Logic()..put(0);
      final addr = Logic(width: 64)..put(0);
      final control = Logic(width: 4)..put(0);
      final write = Logic()..put(1);
      final writeData = Logic(width: 64)..put(0xaa);
      final done = Logic()..put(0);
      final valid = Logic()..put(0);
      final data = Logic(width: 64)..put(0);
      final dut = RiverMemoryRequestBuffer(
        clk,
        reset,
        requestEnable: en,
        requestAddress: addr,
        requestControl: control,
        requestWrite: write,
        requestWriteData: writeData,
        memoryDone: done,
        memoryValid: valid,
        memoryData: data,
      );
      await dut.build();
      void at(int t, void Function() f) => Simulator.registerAction(t, f);
      for (var t = 5; t <= 125; t += 10) {
        at(t, () => clk.put(1));
        at(t + 3, () => clk.put(0));
      }
      at(10, () {
        reset.put(0);
        en.put(1);
        addr.put(0x1000);
        control.put(3);
      });
      at(11, () => expect(dut.memoryEnable.value.toInt(), 0));
      at(16, () {
        expect(dut.memoryEnable.value.toInt(), 1);
        expect(dut.memoryAddress.value.toInt(), 0x1000);
      });
      at(20, () {
        addr.put(0x2000);
        write.put(0);
        writeData.put(0xbb);
        control.put(9);
      });
      at(36, () {
        expect(dut.memoryAddress.value.toInt(), 0x1000);
        expect(dut.memoryControl.value.toInt(), 3);
        expect(dut.memoryWrite.value.toInt(), 1);
        expect(dut.memoryWriteData.value.toInt(), 0xaa);
        expect(dut.done.value.toInt(), 0);
      });
      at(40, () {
        done.put(1);
        valid.put(1);
        data.put(0x1234);
      });
      at(41, () {
        expect(dut.done.value.toInt(), 1);
        expect(dut.valid.value.toInt(), 1);
        expect(dut.data.value.toInt(), 0x1234);
      });
      at(46, () {
        expect(dut.memoryEnable.value.toInt(), 0);
        expect(dut.done.value.toInt(), 0);
        done.put(0);
        valid.put(0);
      });
      // Enable stays high. The second address is accepted after completion.
      at(56, () {
        expect(dut.memoryEnable.value.toInt(), 1);
        expect(dut.memoryAddress.value.toInt(), 0x2000);
        expect(dut.memoryControl.value.toInt(), 9);
        expect(dut.memoryWrite.value.toInt(), 0);
        expect(dut.memoryWriteData.value.toInt(), 0xbb);
      });
      at(60, () {
        done.put(1);
        valid.put(0);
      });
      at(61, () {
        expect(dut.done.value.toInt(), 1);
        expect(dut.valid.value.toInt(), 0);
      });
      at(66, () {
        en.put(0);
        done.put(0);
      });
      at(76, () => expect(dut.memoryEnable.value.toInt(), 0));
      at(80, () {
        en.put(1);
        addr.put(0x3000);
      });
      at(86, () => expect(dut.memoryEnable.value.toInt(), 1));
      at(90, () {
        reset.put(1);
        en.put(0);
      });
      at(96, () => expect(dut.memoryEnable.value.toInt(), 0));
      at(100, () {
        reset.put(0);
        done.put(1);
        valid.put(1);
      });
      at(106, () {
        expect(dut.memoryEnable.value.toInt(), 0);
        expect(dut.done.value.toInt(), 0);
        expect(dut.valid.value.toInt(), 0);
        expect(dut.memoryWrite.value.toInt(), 0);
      });
      at(110, () {
        en.put(1);
        write.put(1);
        writeData.put(0xfeed);
        addr.put(0x4000);
        done.put(0);
        valid.put(0);
      });
      at(116, () {
        expect(dut.memoryEnable.value.toInt(), 1);
        expect(dut.memoryWrite.value.toInt(), 1);
        expect(dut.memoryWriteData.value.toInt(), 0xfeed);
        expect(dut.memoryAddress.value.toInt(), 0x4000);
      });
      await Simulator.run();
    },
  );
}
