import 'package:rohd/rohd.dart';

import '../data_port.dart';
import 'fetcher.dart';
import 'in_order_stage.dart';

/// Buffers fetched instructions while the current instruction executes.
class InOrderFetch extends Module {
  InOrderFetch(
    Logic clk,
    Logic reset,
    Logic pc,
    DataPortInterface memRead, {
    required Logic consume,
    required Logic flush,
    required bool hasCompressed,
    required Logic fault,
    required Logic accessFault,
    super.name = 'river_in_order_fetch',
  }) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    pc = addInput('pc', pc, width: pc.width);
    consume = addInput('consume', consume);
    flush = addInput('flush', flush);
    fault = addInput('fault', fault);
    accessFault = addInput('accessFault', accessFault);
    memRead = memRead.clone()
      ..connectIO(
        this,
        memRead,
        outputTags: {DataPortGroup.control},
        inputTags: {DataPortGroup.data, DataPortGroup.integrity},
        uniquify: (name) => 'memRead_$name',
      );
    final redirect = flush;
    final take = Logic(name: 'take');
    final fetch = FetchUnit(
      clk,
      reset,
      Const(1),
      pc,
      memRead,
      hasCompressed: hasCompressed,
      reuseSequentialWord: true,
      advance: take,
      redirect: redirect,
      redirectPc: pc,
      fault: fault,
      accessFault: accessFault,
    );
    final packet = [
      fetch.fetchFaultTval,
      fetch.output('fetch_access_fault'),
      fetch.fetchFault,
      hasCompressed ? fetch.compressed : Const(0),
      fetch.pcOut,
      fetch.result,
    ].swizzle();
    final queue = InOrderStage(
      clk,
      reset,
      redirect,
      fetch.done & fetch.valid,
      packet,
      consume,
    );
    take <= fetch.done & fetch.valid & queue.inputReady;
    final headPc = queue.outputData.getRange(32, 32 + pc.width);
    final delivered = queue.outputValid;
    addOutput('done') <= delivered;
    addOutput('valid') <= delivered;
    addOutput('result', width: 32) <= queue.outputData.getRange(0, 32);
    addOutput('pc_out', width: pc.width) <= headPc;
    addOutput('compressed') <= queue.outputData[32 + pc.width];
    addOutput('fetch_fault') <= delivered & queue.outputData[33 + pc.width];
    addOutput('fetch_access_fault') <=
        delivered & queue.outputData[34 + pc.width];
    addOutput('fetch_fault_tval', width: pc.width) <=
        queue.outputData.getRange(35 + pc.width, packet.width);
  }
}
