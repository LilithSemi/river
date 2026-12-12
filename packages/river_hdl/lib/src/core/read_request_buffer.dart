import 'package:rohd/rohd.dart';

/// Holds one read request until completion. A continuous enable may supply
/// a new request after the previous completion, without an enable-low cycle.
class RiverReadRequestBuffer extends Module {
  Logic get readEnable => output('read_enable');
  Logic get readAddress => output('read_address');
  Logic get readControl => output('read_control');
  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get data => output('data');

  RiverReadRequestBuffer(
    Logic clk,
    Logic reset, {
    required Logic requestEnable,
    required Logic requestAddress,
    required Logic requestControl,
    required Logic readDone,
    required Logic readValid,
    required Logic readData,
    super.name = 'read_request_buffer',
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
    readDone = addInput('read_done', readDone);
    readValid = addInput('read_valid', readValid);
    readData = addInput('read_data', readData, width: readData.width);
    final occupied = Logic(name: 'occupied');
    final address = Logic(name: 'address', width: requestAddress.width);
    final control = Logic(name: 'control', width: requestControl.width);
    Sequential(clk, reset: reset, [
      If(
        occupied,
        then: [
          If(readDone, then: [occupied < 0]),
        ],
        orElse: [
          If(
            requestEnable,
            then: [
              occupied < 1,
              address < requestAddress,
              control < requestControl,
            ],
          ),
        ],
      ),
    ]);
    addOutput('read_enable') <= occupied;
    addOutput('read_address', width: address.width) <= address;
    addOutput('read_control', width: control.width) <= control;
    addOutput('done') <= occupied & readDone;
    addOutput('valid') <= occupied & readValid;
    addOutput('data', width: readData.width) <= readData;
  }
}
