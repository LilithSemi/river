import 'package:rohd/rohd.dart';

/// Holds one memory request until completion. A continuous enable may supply
/// a new request after the previous completion, without an enable-low cycle.
class RiverMemoryRequestBuffer extends Module {
  Logic get memoryEnable => output('memory_enable');
  Logic get memoryAddress => output('memory_address');
  Logic get memoryControl => output('memory_control');
  Logic get memoryWrite => output('memory_write');

  /// Write payload, held stable while [memoryEnable] is high.
  Logic get memoryWriteData => output('memory_write_data');
  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get data => output('data');

  RiverMemoryRequestBuffer(
    Logic clk,
    Logic reset, {
    required Logic requestEnable,
    required Logic requestAddress,
    required Logic requestControl,
    required Logic requestWrite,
    required Logic requestWriteData,
    required Logic memoryDone,
    required Logic memoryValid,
    required Logic memoryData,
    super.name = 'memory_request_buffer',
  }) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    requestEnable = addInput('request_enable', requestEnable);
    requestAddress = addInput(
      'request_address',
      requestAddress,
      width: requestAddress.width,
    );
    requestControl = addInput(
      'request_control',
      requestControl,
      width: requestControl.width,
    );
    requestWrite = addInput('request_write', requestWrite);
    requestWriteData = addInput(
      'request_write_data',
      requestWriteData,
      width: requestWriteData.width,
    );
    memoryDone = addInput('memory_done', memoryDone);
    memoryValid = addInput('memory_valid', memoryValid);
    memoryData = addInput('memory_data', memoryData, width: memoryData.width);
    final write = Logic(name: 'write');
    final writeData = Logic(name: 'writeData', width: requestWriteData.width);
    final occupied = Logic(name: 'occupied');
    final address = Logic(name: 'address', width: requestAddress.width);
    final control = Logic(name: 'control', width: requestControl.width);
    Sequential(clk, reset: reset, [
      If(
        occupied,
        then: [
          If(memoryDone, then: [occupied < 0]),
        ],
        orElse: [
          If(
            requestEnable,
            then: [
              occupied < 1,
              write < requestWrite,
            ],
          ),
        ],
      ),
    ]);
    // Sample payload while idle, including on the acceptance edge. It is
    // only valid while occupied and holds until completion.
    Sequential(clk, [
      If(
        ~occupied,
        then: [
          address < requestAddress,
          control < requestControl,
          writeData < requestWriteData,
        ],
      ),
    ]);
    addOutput('memory_enable') <= occupied;
    addOutput('memory_address', width: address.width) <= address;
    addOutput('memory_control', width: control.width) <= control;
    addOutput('memory_write') <= write;
    addOutput('memory_write_data', width: writeData.width) <= writeData;
    addOutput('done') <= occupied & memoryDone;
    addOutput('valid') <= occupied & memoryValid;
    addOutput('data', width: memoryData.width) <= memoryData;
  }
}
