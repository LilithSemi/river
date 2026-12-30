import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// A predicted target outside fetch memory never goes to the bus. The
/// harness region is [0, 0x10000), and no region holds 0x10000 and up.
void main() {
  const slow = Timeout(Duration(hours: 1));
  const mret = 0x30200073;
  const handler = 0x400;

  bool high(Logic l) => l.value.isValid && l.value.toBool();
  bool atWord(Logic l, int addr) =>
      l.value.isValid && l.value.toInt() >> 3 == addr >> 3;

  // The cycles after [from] with a fetch request and with a bus access for
  // the word of [addr].
  Future<({int asks, int hits})> accessesAfter(
    FiveProg p,
    int end,
    int addr,
    int Function(FiveRun r) from,
    Map<Register, int> expect, {
    Map<Register, int> init = const {},
  }) async {
    final asks = <int>[];
    final hits = <int>[];
    final r = await runFive(
      p,
      end,
      expect: expect,
      init: init,
      onCycle: (core, cycle) {
        if (high(core.pipeline.output('memFetchRead_en')) &&
            atWord(core.pipeline.output('memFetchRead_addr'), addr)) {
          asks.add(cycle);
        }
        if (high(core.output('dataBus_CYC')) &&
            atWord(core.output('dataBus_ADR'), addr)) {
          hits.add(cycle);
        }
      },
    );
    final t0 = from(r);
    return (
      asks: asks.where((c) => c > t0).length,
      hits: hits.where((c) => c > t0).length,
    );
  }

  test('a stale BTB target outside fetch memory is not fetched', () async {
    final p = FiveProg();
    p.emit(csr(0x305, 11, 1, 0)); // csrw mtvec, x11
    p.emit(lui(0x10, 7)); // lui x7, 0x10
    p.emit(iimm(0x20, 7, 0, 7)); // addi x7, x7, 0x20
    final jump = p.emit(jalr(0, 7, 0)); // 0x0c: jalr x0, 0(x7)
    while (p.at < 0x40) {
      p.emit(nop);
    }
    p.emit(iimm(1, 0, 0, 6)); // 0x40: addi x6, x0, 1
    final end = p.emit(nop);
    // The first jump traps. The handler runs it again to 0x40, and the BTB
    // predicts 0x10020.
    p.at = handler;
    p.emit(iimm(0x40, 0, 0, 7)); // addi x7, x0, 0x40
    p.emit(csr(0x341, 12, 1, 0)); // csrw mepc, x12
    p.emit(mret);
    final n = await accessesAfter(
      p,
      end,
      0x10020,
      (r) => r.retired[handler + 4]!.first,
      {Register.x6: 1},
      init: {Register.x11: handler, Register.x12: jump},
    );
    expect(n.asks, greaterThan(0), reason: 'the BTB predicts 0x10020');
    expect(n.hits, 0);
  }, timeout: slow);

  test('a stale stack value outside fetch memory is not fetched', () async {
    final p = FiveProg();
    p.emit(iimm(2, 0, 0, 5)); // addi x5, x0, 2
    final top = p.emit(jal(0xFFFC - p.at, 0)); // 0x04: j 0xfffc
    p.at = 0x148;
    p.emit(iimm(0x260, 0, 0, 1)); // f: addi x1, x0, 0x260
    p.emit(jalr(0, 1, 0)); // ret, to 0x260 and not to the link
    p.at = 0x260;
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    final end = p.emit(nop);
    p.at = 0xFFFC;
    p.emit(jal(0x148 - p.at, 1)); // jal x1, f, pushes 0x10000
    // The second ret finds 0x10000 on the stack.
    final n = await accessesAfter(
      p,
      end,
      0x10000,
      (r) => r.retired[0x260]!.first,
      {Register.x5: 0},
    );
    expect(n.asks, greaterThan(0), reason: 'the stack gives 0x10000');
    expect(n.hits, 0);
  }, timeout: slow);
}
