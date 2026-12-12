import 'package:rohd/rohd.dart';

/// Registers a CSR read response without resetting its wide payload.
///
/// The requester holds its address and enable until [done]. A changed address
/// cannot consume the previous sample, even when enable stays high. CSR reads
/// have no read side effects, so a held request may be sampled on every clock.
class RiverCsrReadResponse extends Module {
  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get data => output('data');

  RiverCsrReadResponse(
    Logic clk,
    Logic reset, {
    required Logic enable,
    required Logic address,
    required Logic readDone,
    required Logic readValid,
    required Logic readData,
    super.name = 'csr_read_response',
  }) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
    address = addInput('address', address, width: address.width);
    readDone = addInput('read_done', readDone);
    readValid = addInput('read_valid', readValid);
    readData = addInput('read_data', readData, width: readData.width);
    final sampled = Logic(name: 'sampled');
    final tag = Logic(name: 'tag', width: address.width);
    final payload = Logic(name: 'payload', width: readData.width);
    final legal = Logic(name: 'legal');
    Sequential(clk, reset: reset, [sampled < (enable & readDone)]);
    Sequential(clk, [tag < address, payload < readData, legal < readValid]);
    addOutput('done') <= enable & sampled & tag.eq(address);
    addOutput('valid') <= done & legal;
    addOutput('data', width: readData.width) <= payload;
  }
}
