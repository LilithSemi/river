import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// Carries a counter from the `src_clk` domain to the `dst_clk` domain.
///
/// The source side holds a copy of `src_time` and changes a request bit. The
/// destination side loads the copy after the request bit is through two
/// flops, and sends the bit back. The source side takes a new copy only
/// after that, so the copy does not change while the other side reads it.
///
/// `dst_time` is thus a past value of `src_time` and never a mix of two
/// values. The two clocks need no relation. One transfer takes approximately
/// three cycles of each clock, so `dst_time` moves in steps and is late by
/// one to two transfers.
class RiverTimeCrossing extends BridgeModule {
  final int width;

  RiverTimeCrossing({this.width = 64, super.name = 'time_crossing'})
    : super(width == 64 ? 'RiverTimeCrossing' : 'RiverTimeCrossing_W$width') {
    createPort('src_clk', PortDirection.input);
    createPort('src_reset', PortDirection.input);
    createPort('src_time', PortDirection.input, width: width);
    createPort('dst_clk', PortDirection.input);
    createPort('dst_reset', PortDirection.input);
    addOutput('dst_time', width: width);

    final hold = Logic(name: 'hold', width: width);
    final req = Logic(name: 'req');
    final ack = Logic(name: 'ack');
    final ackSync = Logic(name: 'ack_sync', width: 2);
    final reqSync = Logic(name: 'req_sync', width: 2);
    final dstTime = Logic(name: 'dst_time_q', width: width);

    Sequential(input('src_clk'), [
      If(
        input('src_reset'),
        then: [
          hold < Const(0, width: width),
          req < Const(0),
          ackSync < Const(0, width: 2),
        ],
        orElse: [
          ackSync < [ackSync[0], ack].concat(),
          If(ackSync[1].eq(req), then: [hold < input('src_time'), req < ~req]),
        ],
      ),
    ]);

    Sequential(input('dst_clk'), [
      If(
        input('dst_reset'),
        then: [
          dstTime < Const(0, width: width),
          ack < Const(0),
          reqSync < Const(0, width: 2),
        ],
        orElse: [
          reqSync < [reqSync[0], req].concat(),
          If(reqSync[1].neq(ack), then: [dstTime < hold, ack < reqSync[1]]),
        ],
      ),
    ]);

    output('dst_time') <= dstTime;
  }
}
