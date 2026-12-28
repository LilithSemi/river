import 'package:rohd/rohd.dart';

import '../../data_port.dart';

/// A circular FIFO of stores behind the MEM stage. It writes one store at a
/// time to [writePort] in program order and keeps each store until its done.
/// The port data is the store size in bytes above the value, the same as the
/// exec write port.
///
/// A store can wait in the buffer and a load reads its bytes from the
/// youngest store that has a byte of the load. [fwdData] holds the load bytes
/// from bit 0 with zeros above. MEM does the sign extension.
class InOrderStoreBuffer extends Module {
  /// The number of stores that the buffer holds, 2 to 4.
  final int entries;

  /// High when all entries are in use. A push in this cycle is not taken.
  Logic get full => output('full');

  /// High when every store got its done.
  Logic get empty => output('empty');

  /// High when the youngest store with a byte of the load has all the bytes.
  Logic get fwdHit => output('fwd_hit');
  Logic get fwdData => output('fwd_data');

  /// High when the load must wait: a store has some of the load bytes and
  /// does not give all of them, or an MMIO store is in the buffer.
  Logic get fwdPartial => output('fwd_partial');

  /// High after a store got done with valid low. It stays high until
  /// [busErrorAck]. Only the first error address is kept.
  Logic get drainBusError => output('drain_bus_error');
  Logic get drainBusErrorAddr => output('drain_bus_error_addr');

  InOrderStoreBuffer(
    Logic clk,
    Logic reset,
    DataPortInterface writePort, {
    required Logic pushValid,
    required Logic pushAddr,
    required Logic pushData,
    required Logic pushSize,
    required Logic pushMmio,
    required Logic loadValid,
    required Logic loadAddr,
    required Logic loadSize,
    required Logic drainReq,
    required Logic busErrorAck,
    this.entries = 2,
    super.name = 'inorder_store_buffer',
  }) : super(definitionName: 'InOrderStoreBuffer') {
    if (entries < 2 || entries > 4) {
      throw ArgumentError.value(entries, 'entries', 'must be 2 to 4');
    }
    final xlen = writePort.addrWidth;
    if (xlen != 32 && xlen != 64) {
      throw ArgumentError.value(
        writePort,
        'writePort',
        'address width $xlen is not 32 or 64',
      );
    }
    if (writePort.dataWidth != xlen + 7) {
      throw ArgumentError.value(
        writePort,
        'writePort',
        'data width ${writePort.dataWidth} is not ${xlen + 7}',
      );
    }
    final lanes = xlen ~/ 8;
    final laneBits = lanes == 8 ? 3 : 2;
    final ptrW = entries > 2 ? 2 : 1;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    pushValid = addInput('push_valid', pushValid);
    pushAddr = addInput('push_addr', pushAddr, width: xlen);
    pushData = addInput('push_data', pushData, width: xlen);
    pushSize = addInput('push_size', pushSize, width: 2);
    pushMmio = addInput('push_mmio', pushMmio);
    loadValid = addInput('load_valid', loadValid);
    loadAddr = addInput('load_addr', loadAddr, width: xlen);
    loadSize = addInput('load_size', loadSize, width: 2);
    // The head always drains, so the buffer gets empty with no help. The
    // drain request is kept for the caller, which holds younger stores.
    drainReq = addInput('drain_req', drainReq);
    busErrorAck = addInput('bus_error_ack', busErrorAck);
    final port = writePort.clone()
      ..connectIO(
        this,
        writePort,
        outputTags: {DataPortGroup.control, DataPortGroup.data},
        inputTags: {DataPortGroup.integrity},
        uniquify: (og) => 'store_$og',
      );

    Logic sizeMask(Logic s) => mux<Logic>(
      s.eq(0),
      Const(1, width: lanes),
      mux<Logic>(
        s.eq(1),
        Const(3, width: lanes),
        mux<Logic>(
          s.eq(2),
          Const(15, width: lanes),
          Const((1 << lanes) - 1, width: lanes),
        ),
      ),
    );
    Logic pick(List<Logic> xs, Logic at) {
      var r = xs.last;
      for (var i = xs.length - 2; i >= 0; i--) {
        r = mux<Logic>(at.eq(i), xs[i], r);
      }
      return r;
    }

    Logic bump(Logic p) =>
        mux<Logic>(p.eq(entries - 1), Const(0, width: ptrW), p + 1);

    final valid = [for (var i = 0; i < entries; i++) Logic(name: 'v$i')];
    final addr = [
      for (var i = 0; i < entries; i++) Logic(name: 'addr$i', width: xlen),
    ];
    final data = [
      for (var i = 0; i < entries; i++) Logic(name: 'data$i', width: xlen),
    ];
    final size = [
      for (var i = 0; i < entries; i++) Logic(name: 'size$i', width: 2),
    ];
    final mask = [
      for (var i = 0; i < entries; i++) Logic(name: 'mask$i', width: lanes),
    ];
    final mmio = [for (var i = 0; i < entries; i++) Logic(name: 'mmio$i')];
    final head = Logic(name: 'head', width: ptrW);
    final tail = Logic(name: 'tail', width: ptrW);
    final errHeld = Logic(name: 'err_held');
    final errAddr = Logic(name: 'err_addr', width: xlen);

    final allValid = valid.reduce((a, b) => a & b);
    final anyValid = valid.reduce((a, b) => a | b);
    final isFull = allValid.named('is_full');
    final push = (pushValid & ~isFull).named('push');

    final headValid = pick(valid, head).named('head_valid');
    final headAddr = pick(addr, head).named('head_addr');
    final headSize = pick(size, head);
    final headBytes = mux<Logic>(
      headSize.eq(0),
      Const(1, width: 7),
      mux<Logic>(
        headSize.eq(1),
        Const(2, width: 7),
        mux<Logic>(headSize.eq(2), Const(4, width: 7), Const(8, width: 7)),
      ),
    );
    port.en <= headValid;
    port.addr <= headAddr;
    port.data <= [headBytes, pick(data, head)].concat();
    final pop = (headValid & port.done).named('pop');
    final busErr = (pop & ~port.valid).named('bus_err');

    final pushMask = (sizeMask(pushSize) << pushAddr.getRange(0, laneBits))
        .named('push_mask');
    Sequential(clk, [
      If(
        reset,
        then: [
          for (var i = 0; i < entries; i++) ...[
            valid[i] < 0,
            addr[i] < 0,
            data[i] < 0,
            size[i] < 0,
            mask[i] < 0,
            mmio[i] < 0,
          ],
          head < 0,
          tail < 0,
          errHeld < 0,
          errAddr < 0,
        ],
        orElse: [
          for (var i = 0; i < entries; i++) ...[
            valid[i] < (valid[i] & ~(pop & head.eq(i))) | (push & tail.eq(i)),
            If(
              push & tail.eq(i),
              then: [
                addr[i] < pushAddr,
                data[i] < pushData,
                size[i] < pushSize,
                mask[i] < pushMask,
                mmio[i] < pushMmio,
              ],
            ),
          ],
          If(pop, then: [head < bump(head)]),
          If(push, then: [tail < bump(tail)]),
          errHeld < (errHeld & ~busErrorAck) | busErr,
          If(busErr & (~errHeld | busErrorAck), then: [errAddr < headAddr]),
        ],
      ),
    ]);

    // Forward compare. The age of an entry is its distance from the head,
    // so the youngest entry with a byte of the load has the largest age.
    final loadLane = loadAddr.getRange(0, laneBits);
    final loadWord = loadAddr.getRange(laneBits, xlen);
    final loadMask = (sizeMask(loadSize) << loadLane).named('load_mask');
    final age = [
      for (var i = 0; i < entries; i++)
        pick([
          for (var h = 0; h < entries; h++)
            Const((i - h) % entries, width: ptrW),
        ], head).named('age$i'),
    ];
    final overlap = [
      for (var i = 0; i < entries; i++)
        (valid[i] &
                addr[i].getRange(laneBits, xlen).eq(loadWord) &
                (mask[i] & loadMask).or())
            .named('overlap$i'),
    ];
    final youngest = [
      for (var i = 0; i < entries; i++)
        [
          overlap[i],
          for (var j = 0; j < entries; j++)
            if (j != i) ~(overlap[j] & age[j].gt(age[i])),
        ].reduce((a, b) => a & b).named('youngest$i'),
    ];
    final covers = [
      for (var i = 0; i < entries; i++) (loadMask & ~mask[i]).eq(0),
    ];
    final anyMmio = [
      for (var i = 0; i < entries; i++) valid[i] & mmio[i],
    ].reduce((a, b) => a | b).named('any_mmio');
    final anyOverlap = overlap.reduce((a, b) => a | b);
    final hit = [
      for (var i = 0; i < entries; i++) youngest[i] & covers[i],
    ].reduce((a, b) => a | b).named('hit');

    Logic oneHot(List<Logic> xs) => [
      for (var i = 0; i < entries; i++)
        youngest[i].replicate(xs[i].width) & xs[i],
    ].reduce((a, b) => a | b);
    final selData = oneHot(data).named('sel_data');
    final selLane = oneHot([
      for (final a in addr) a.getRange(0, laneBits),
    ]).named('sel_lane');
    final shift = [loadLane - selLane, Const(0, width: 3)].concat();
    final loadBits = [
      for (var i = 0; i < lanes; i++) sizeMask(loadSize)[i].replicate(8),
    ].rconcat();

    addOutput('full') <= isFull;
    addOutput('empty') <= ~anyValid;
    addOutput('fwd_hit') <= loadValid & ~anyMmio & hit;
    addOutput('fwd_data', width: xlen) <= (selData >> shift) & loadBits;
    addOutput('fwd_partial') <= loadValid & (anyMmio | (anyOverlap & ~hit));
    addOutput('drain_bus_error') <= errHeld;
    addOutput('drain_bus_error_addr', width: xlen) <= errAddr;
  }
}
