import 'package:river/river.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// A predicted target that is not in fetch memory never goes to the bus.
/// The harness region is [0, 0x10000), so the code from 0x10000 stands in
/// for a device.
void main() {
  const slow = Timeout(Duration(hours: 1));

  // The cycles after [from] with a fetch request for the word of [addr].
  Future<int> fetchesAfter(
    FiveProg p,
    int end,
    int addr,
    int Function(FiveRun r) from,
    Map<Register, int> expect,
  ) async {
    final reqs = <int>[];
    final r = await runFive(
      p,
      end,
      expect: expect,
      onCycle: (core, cycle) {
        final en = core.pipeline.output('memFetchRead_en').value;
        final a = core.pipeline.output('memFetchRead_addr').value;
        if (en.isValid &&
            en.toBool() &&
            a.isValid &&
            a.toInt() >> 3 == addr >> 3) {
          reqs.add(cycle);
        }
      },
    );
    final t0 = from(r);
    return reqs.where((c) => c > t0).length;
  }

  test('a stale BTB target outside fetch memory is not fetched', () async {
    final p = FiveProg();
    p.emit(lui(0x10, 7)); // lui x7, 0x10
    p.emit(iimm(0x20, 7, 0, 7)); // addi x7, x7, 0x20
    p.emit(nop);
    final top = p.emit(jalr(0, 7, 0)); // 0x0c: jalr x0, 0(x7)
    while (p.at < 0x40) {
      p.emit(nop);
    }
    p.emit(iimm(1, 0, 0, 6)); // 0x40: addi x6, x0, 1
    final end = p.emit(nop);
    p.at = 0x10020;
    p.emit(iimm(0x40, 0, 0, 7)); // addi x7, x0, 0x40
    p.emit(jal(top - p.at, 0)); // j top
    // The second jalr finds the entry to 0x10020 and goes to 0x40.
    final n = await fetchesAfter(
      p,
      end,
      0x10020,
      (r) => r.retired[0x10024]!.first,
      {Register.x6: 1},
    );
    expect(n, 0);
  }, timeout: slow);

  test('a stale stack value outside fetch memory is not fetched', () async {
    // Each jump word has its own BTB index.
    final p = FiveProg();
    p.emit(iimm(2, 0, 0, 5)); // addi x5, x0, 2
    final top = p.emit(jal(0x10014 - p.at, 0)); // 0x04: j 0x10014
    p.at = 0x148;
    p.emit(iimm(0x260, 0, 0, 1)); // f: addi x1, x0, 0x260
    p.emit(jalr(0, 1, 0)); // ret, to 0x260 and not to the link
    p.at = 0x260;
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    final end = p.emit(nop);
    p.at = 0x10014;
    p.emit(jal(0x148 - p.at, 1)); // jal x1, f, pushes 0x10018
    // The second ret finds 0x10018 on the stack.
    final n = await fetchesAfter(
      p,
      end,
      0x10018,
      (r) => r.retired[0x260]!.first,
      {Register.x5: 0},
    );
    expect(n, 0);
  }, timeout: slow);
}
