import 'package:rohd/rohd.dart';

/// Holds two stage payloads without a combinational ready path.
class InOrderStage extends Module {
  Logic get inputReady => output('inputReady');
  Logic get outputValid => output('outputValid');
  Logic get outputData => output('outputData');
  Logic get outputDataNext => output('outputDataNext');
  /// Lookahead for consumers whose registers independently handle reset.
  /// Matches [outputDataNext] whenever reset is deasserted, including flushes.
  Logic get outputDataNextUnreset => output('outputDataNextUnreset');
  Logic get outputPresentNext => output('outputPresentNext');

  InOrderStage(
    Logic clk,
    Logic reset,
    Logic flush,
    Logic inputValid,
    Logic inputData,
    Logic outputReady, {
    super.name = 'in_order_stage',
  }) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    flush = addInput('flush', flush);
    inputValid = addInput('inputValid', inputValid);
    inputData = addInput('inputData', inputData, width: inputData.width);
    outputReady = addInput('outputReady', outputReady);
    addOutput('inputReady');
    addOutput('outputValid');
    addOutput('outputPresentNext');
    addOutput('outputData', width: inputData.width);
    addOutput('outputDataNext', width: inputData.width);
    addOutput('outputDataNextUnreset', width: inputData.width);

    final count = Logic(name: 'count', width: 2);
    final head = Logic(name: 'head', width: inputData.width);
    final tail = Logic(name: 'tail', width: inputData.width);
    final clear = reset | flush;
    inputReady <= ~clear & count.neq(2);
    outputValid <= ~clear & count.neq(0);
    // The consumer reads a fixed register, without a wide slot-selection mux.
    outputData <= head;
    final push = inputValid & inputReady;
    final pop = outputValid & outputReady;
    final nextPresent =
        ~clear & ((count.neq(0) & (count.neq(1) | ~pop)) | push);
    outputPresentNext <= nextPresent;
    final incomingHead = push & (count.eq(0) | (count.eq(1) & pop));
    final promoteTail = pop & count.eq(2);
    final nextHead = mux(incomingHead, inputData, mux(promoteTail, tail, head));
    outputDataNext <=
        mux(nextPresent, nextHead, Const(0, width: inputData.width));

    // Keep reset out of the instruction lookahead decoder. Its registered
    // consumers reset locally; flush still selects the empty-stage index.
    final lookPush = inputValid & ~flush & count.neq(2);
    final lookPop = ~flush & count.neq(0) & outputReady;
    final lookPresent =
        ~flush & ((count.neq(0) & (count.neq(1) | ~lookPop)) | lookPush);
    final lookIncoming =
        lookPush & (count.eq(0) | (count.eq(1) & lookPop));
    final lookHead = mux(
      lookIncoming,
      inputData,
      mux(lookPop & count.eq(2), tail, head),
    );
    outputDataNextUnreset <=
        mux(lookPresent, lookHead, Const(0, width: inputData.width));

    Sequential(clk, [
      If(
        clear,
        then: [count < 0],
        orElse: [
          If(push & ~pop, then: [count < count + 1]),
          If(pop & ~push, then: [count < count - 1]),
          If(incomingHead | promoteTail, then: [head < nextHead]),
          If(push & ~incomingHead, then: [tail < inputData]),
        ],
      ),
    ]);
  }
}
