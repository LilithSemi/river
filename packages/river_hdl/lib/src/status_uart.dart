import 'package:rohd/rohd.dart';

/// Shares one UART pin between [socTx] and a [StatusUart] line of [data].
/// After [failed] the status line repeats and owns the pin. After [done] it
/// sends [lines] lines, each one only when [socTx] was idle for [idle]
/// clocks, and gives the pin back to [socTx] between lines.
class StatusUartGate extends Module {
  Logic get tx => output('tx');

  StatusUartGate(
    Logic clk,
    Logic done,
    Logic failed,
    Logic socTx,
    Logic data, {
    required int divisor,
    required int idle,
    int lines = 4,
  }) : super(name: 'status_uart_gate', definitionName: 'StatusUartGate') {
    clk = addInput('clk', clk);
    done = addInput('done', done);
    failed = addInput('failed', failed);
    socTx = addInput('soc_tx', socTx);
    data = addInput('data', data, width: data.width);
    final s1 = Logic(name: 's1');
    final s2 = Logic(name: 's2');
    final quiet = Logic(name: 'quiet', width: idle.bitLength);
    final sent = Logic(name: 'sent', width: lines.bitLength);
    final wasBusy = Logic(name: 'was_busy');
    final run = done | failed;
    final go = failed | (quiet.eq(idle) & sent.lt(lines));
    final uart = StatusUart(clk, ~run, go, data, divisor: divisor);
    Sequential(
      clk,
      reset: ~run,
      resetValues: {s1: 1, s2: 1, quiet: 0, sent: 0, wasBusy: 0},
      [
        s1 < socTx,
        s2 < s1,
        wasBusy < uart.busy,
        If(
          ~s2 | uart.busy,
          then: [quiet < 0],
          orElse: [
            If(quiet.lt(idle), then: [quiet < quiet + 1]),
          ],
        ),
        If(wasBusy & ~uart.busy & sent.lt(lines), then: [sent < sent + 1]),
      ],
    );
    addOutput('tx') <= mux(uart.busy, uart.tx, socTx);
  }
}

/// Sends [data] as one line of hex, most significant nibble first, then
/// CR LF. 8N1 at clock / [divisor]. A line starts when [go] is high, and
/// [busy] is high until its LF has gone out.
class StatusUart extends Module {
  Logic get tx => output('tx');
  Logic get busy => output('busy');

  StatusUart(
    Logic clk,
    Logic reset,
    Logic go,
    Logic data, {
    required int divisor,
  }) : super(name: 'status_uart', definitionName: 'StatusUart') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    go = addInput('go', go);
    data = addInput('data', data, width: data.width);
    final n = (data.width + 3) ~/ 4;
    final chars = n + 2;
    final cw = chars.bitLength;
    final baud = Logic(name: 'baud', width: divisor.bitLength);
    final bit = Logic(name: 'bit', width: 4);
    final chr = Logic(name: 'chr', width: cw);
    final active = Logic(name: 'active');
    final snap = data.zeroExtend(n * 4);
    final frame = Logic(name: 'frame', width: 10);
    final txq = Logic(name: 'txq');
    addOutput('tx') <= txq;
    addOutput('busy') <= active;

    // Two registered select stages: a group of 16 nibbles, then the nibble.
    // The frame loads three clocks into the start bit, after both settle.
    final groups = (n + 15) ~/ 16;
    final padded = snap.zeroExtend(groups * 64);
    final nibAt = [
      for (var i = 0; i < groups * 16; i++)
        i < n
            ? padded.getRange((n - 1 - i) * 4, (n - i) * 4)
            : Const(0, width: 4),
    ];
    final groupWords = [
      for (var g = 0; g < groups; g++)
        [for (var j = 15; j >= 0; j--) nibAt[g * 16 + j]].concat(),
    ];
    final hi = chr.width > 4 ? chr.getRange(4) : Const(0, width: 1);
    final groupQ = Logic(name: 'group_q', width: 64);
    final loQ = Logic(name: 'lo_q', width: 4);
    final nibQ = Logic(name: 'nib_q', width: 4);
    final groupNibs = [
      for (var j = 0; j < 16; j++) groupQ.getRange(j * 4, j * 4 + 4),
    ];
    Sequential(clk, [
      groupQ < groupWords.selectIndex(hi, defaultValue: 0),
      loQ < (chr.width >= 4 ? chr.getRange(0, 4) : chr.zeroExtend(4)),
      nibQ < groupNibs.selectIndex(loQ, defaultValue: 0),
    ]);
    final nib = nibQ;
    final hex = mux(
      nib.lt(10),
      nib.zeroExtend(8) + Const(0x30, width: 8),
      nib.zeroExtend(8) + Const(0x37, width: 8),
    );
    final byte = mux(
      chr.lt(n),
      hex,
      mux<Logic>(chr.eq(n), Const(0x0D, width: 8), Const(0x0A, width: 8)),
    );
    final last = baud.eq(divisor - 1);

    Sequential(
      clk,
      reset: reset,
      resetValues: {txq: 1, frame: 0x3ff, baud: 0, bit: 0, chr: 0, active: 0},
      [
        txq < frame[0],
        If(
          ~active,
          then: [
            If(go, then: [active < 1, baud < 0, bit < 0, chr < 0]),
          ],
          orElse: [
            If(
              last,
              then: [
                baud < 0,
                frame < [Const(1), frame.getRange(1)].concat(),
                If(
                  bit.eq(9),
                  then: [
                    bit < 0,
                    If(
                      chr.eq(chars - 1),
                      then: [chr < 0, active < 0],
                      orElse: [chr < chr + 1],
                    ),
                  ],
                  orElse: [bit < bit + 1],
                ),
              ],
              orElse: [
                baud < baud + 1,
                If(
                  bit.eq(0) & baud.eq(3),
                  then: [
                    frame < [Const(1), byte, Const(0)].concat(),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}
