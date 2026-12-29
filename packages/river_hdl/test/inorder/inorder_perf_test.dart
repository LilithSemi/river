import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

// The five stage events for the performance counters.

/// The pipeline output of [e]. The tests count through it, so they also
/// check the event map.
String o(RiscVHpmEvent e) => InOrderPipeline.perfEvents[e]!;

void main() {
  const slow = Timeout(Duration(hours: 1));

  test('every five stage event has an output', () async {
    expect(
      InOrderPipeline.perfEvents.keys,
      containsAll([
        RiscVHpmEvent.loadUseStall,
        RiscVHpmEvent.memoryWaitCycle,
        RiscVHpmEvent.fetchBubbleCycle,
        RiscVHpmEvent.branchRedirect,
        RiscVHpmEvent.jumpRedirect,
        RiscVHpmEvent.longOpMulDivCycle,
        RiscVHpmEvent.longOpCsrCycle,
        RiscVHpmEvent.longOpAmoCycle,
        RiscVHpmEvent.longOpFpCycle,
        RiscVHpmEvent.longOpTrapCycle,
        RiscVHpmEvent.longOpOtherCycle,
        RiscVHpmEvent.storeBufferFullCycle,
        RiscVHpmEvent.loadUseStoreDataStall,
        RiscVHpmEvent.divBusyCycle,
      ]),
    );
  });

  test('each load-use pair gives one load-use stall', () async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 16; i++) {
        p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10)
        p.emit(rtype(0, 5, 5, 0, 6)); // add x6, x5, x5
      }
    });
    b.p.dword(fiveDataBase, 21);
    final r = await runFive(
      b.p,
      b.end,
      init: {Register.x10: fiveDataBase},
      expect: {Register.x6: 42},
      count: [
        o(RiscVHpmEvent.loadUseStall),
        o(RiscVHpmEvent.loadUseStoreDataStall),
        o(RiscVHpmEvent.memoryWaitCycle),
        o(RiscVHpmEvent.fetchBubbleCycle),
      ],
    );
    // A pair has no stall when the add reaches ID after the load left EX. In
    // the first pass that occurs at the four instruction line misses. The
    // loop branch goes to pc 4 and IF restarts with a bubble, so it also
    // occurs for the first pair of the second pass.
    expect(r.counts[o(RiscVHpmEvent.loadUseStall)], 27);
    expect(r.counts[o(RiscVHpmEvent.memoryWaitCycle)], greaterThan(0));
    expect(r.counts[o(RiscVHpmEvent.fetchBubbleCycle)], greaterThan(0));
    expect(r.counts[o(RiscVHpmEvent.loadUseStoreDataStall)], 0);
  }, timeout: slow);

  test('a store of a loaded value counts as a store data stall', () async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 8; i++) {
        p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10)
        p.emit(store(8, 5, 10, 3)); // sd x5, 8(x10)
      }
    });
    b.p.dword(fiveDataBase, 7);
    final r = await runFive(
      b.p,
      b.end,
      init: {Register.x10: fiveDataBase},
      count: [
        o(RiscVHpmEvent.loadUseStall),
        o(RiscVHpmEvent.loadUseStoreDataStall),
        o(RiscVHpmEvent.storeBufferFullCycle),
      ],
    );
    // The first pair of the second pass is a memory wait, as above.
    expect(r.counts[o(RiscVHpmEvent.loadUseStoreDataStall)], 15);
    expect(r.counts[o(RiscVHpmEvent.loadUseStall)], 15);
    expect(r.counts[o(RiscVHpmEvent.storeBufferFullCycle)], 0);
  }, timeout: slow);

  test('jalr redirects count as jumps and a loop exit as a branch', () async {
    final p = FiveProg();
    p.emit(iimm(10, 0, 0, 5)); // addi x5, x0, 10
    final top = p.emit(jal(8, 1)); // jal x1, +8
    p.emit(jal(12, 0)); // j over the function
    p.emit(iimm(1, 6, 0, 6)); // f: addi x6, x6, 1
    p.emit(jalr(0, 1, 0)); // ret
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    final end = p.emit(nop);
    final r = await runFive(
      p,
      end,
      expect: {Register.x6: 10},
      count: [o(RiscVHpmEvent.jumpRedirect), o(RiscVHpmEvent.branchRedirect)],
    );
    // The return stack predicts the returns after the first.
    expect(r.counts[o(RiscVHpmEvent.jumpRedirect)], lessThanOrEqualTo(1));
    expect(r.counts[o(RiscVHpmEvent.branchRedirect)], 1);
  }, timeout: slow);

  test('each long op class counts its own cycles', () async {
    final p = FiveProg();
    final setTvec = p.emit(nop);
    p.emit(csr(0x305, 9, 1, 0)); // csrw mtvec, x9
    p.emit(csr(0x340, 0, 2, 7)); // csrrs x7, mscratch, x0
    p.emit(rtype(1, 10, 10, 0, 8)); // mul x8, x10, x10
    p.emit(rtype(1, 10, 10, 4, 12)); // div x12, x10, x10
    p.emit(amo(0, 0, 10, 3, 11)); // amoadd.d x11, x0, (x10)
    p.emit(0); // illegal, traps to mtvec
    final end = p.emit(nop);
    p.words[setTvec] = iimm(end, 0, 0, 9); // addi x9, x0, end
    p.dword(fiveDataBase, 5);
    final r = await runFive(
      p,
      end,
      init: {Register.x10: fiveDataBase},
      count: [
        for (final e in InOrderPipeline.perfEvents.keys)
          if (e.name.startsWith('longOp')) o(e),
        o(RiscVHpmEvent.divBusyCycle),
      ],
    );
    expect(r.counts[o(RiscVHpmEvent.longOpCsrCycle)], greaterThan(0));
    // EX runs mul and div, so they never use the long-op unit.
    expect(r.counts[o(RiscVHpmEvent.longOpMulDivCycle)], 0);
    expect(r.counts[o(RiscVHpmEvent.divBusyCycle)], greaterThan(0));
    expect(regOf(r.core, 12), 1);
    expect(r.counts[o(RiscVHpmEvent.longOpAmoCycle)], greaterThan(0));
    expect(r.counts[o(RiscVHpmEvent.longOpTrapCycle)], greaterThan(0));
    expect(r.counts[o(RiscVHpmEvent.longOpFpCycle)], 0);
    expect(r.counts[o(RiscVHpmEvent.longOpOtherCycle)], 0);
  }, timeout: slow);

  test(
    'mhpmcounter3 counts the load-use stalls that mhpmevent3 selects',
    () async {
      final p = FiveProg();
      p.emit(iimm(RiscVHpmEvent.loadUseStall.selector, 0, 0, 5));
      p.emit(csr(0x323, 5, 1, 0)); // csrw mhpmevent3, x5
      for (var i = 0; i < 16; i++) {
        p.emit(load(0, 10, 3, 6)); // ld x6, 0(x10)
        p.emit(rtype(0, 6, 6, 0, 7)); // add x7, x6, x6
      }
      p.emit(csr(0xB03, 0, 2, 20)); // csrr x20, mhpmcounter3
      final end = p.emit(nop);
      p.dword(fiveDataBase, 3);
      final r = await runFive(p, end, init: {Register.x10: fiveDataBase});
      expect(regOf(r.core, 20), 16);
    },
    timeout: slow,
  );

  test('rc1-f-p5x has eight counters and rc1-f keeps four', () {
    expect(fiveConfig().hpmCounters, 8);
    expect(rc1fConfig().hpmCounters, 4);
  });

  test('mhpmcounter10 counts what mhpmevent10 selects', () async {
    final p = FiveProg();
    p.emit(iimm(RiscVHpmEvent.loadUseStall.selector, 0, 0, 5));
    p.emit(csr(0x32A, 5, 1, 0)); // csrw mhpmevent10, x5
    p.emit(iimm(RiscVHpmEvent.memoryWaitCycle.selector, 0, 0, 5));
    p.emit(csr(0x324, 5, 1, 0)); // csrw mhpmevent4, x5
    for (var i = 0; i < 8; i++) {
      p.emit(load(0, 10, 3, 6)); // ld x6, 0(x10)
      p.emit(rtype(0, 6, 6, 0, 7)); // add x7, x6, x6
    }
    p.emit(csr(0xB0A, 0, 2, 20)); // csrr x20, mhpmcounter10
    p.emit(csr(0xB04, 0, 2, 21)); // csrr x21, mhpmcounter4
    final end = p.emit(nop);
    p.dword(fiveDataBase, 3);
    final r = await runFive(p, end, init: {Register.x10: fiveDataBase});
    expect(regOf(r.core, 20), 8);
    expect(regOf(r.core, 21), greaterThan(0));
  }, timeout: slow);
}
