import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// The five stage events for the performance counters.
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
      count: ['perf_load_use', 'perf_load_use_sd'],
    );
    // After the loop branch the use reaches ID late, so the load is in MEM
    // and the first pair of the second pass is a memory wait.
    expect(r.counts['perf_load_use'], 31);
    expect(r.counts['perf_load_use_sd'], 0);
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
      count: ['perf_load_use', 'perf_load_use_sd', 'perf_sb_full'],
    );
    // The first pair of the second pass is a memory wait, as above.
    expect(r.counts['perf_load_use_sd'], 15);
    expect(r.counts['perf_load_use'], 15);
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
      count: ['perf_jump_redirect', 'perf_branch_redirect'],
    );
    expect(r.counts['perf_jump_redirect'], 10);
    expect(r.counts['perf_branch_redirect'], 1);
  }, timeout: slow);

  test('a csr read counts long op csr cycles', () async {
    final p = FiveProg();
    p.emit(csr(0x340, 0, 2, 7)); // csrrs x7, mscratch, x0
    final end = p.emit(nop);
    final r = await runFive(
      p,
      end,
      count: ['perf_long_csr', 'perf_long_other', 'perf_long_trap'],
    );
    expect(r.counts['perf_long_csr'], greaterThan(0));
    expect(r.counts['perf_long_other'], 0);
    expect(r.counts['perf_long_trap'], 0);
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
    for (var i = 0; i < 8; i++) {
      p.emit(load(0, 10, 3, 6)); // ld x6, 0(x10)
      p.emit(rtype(0, 6, 6, 0, 7)); // add x7, x6, x6
    }
    p.emit(csr(0xB0A, 0, 2, 20)); // csrr x20, mhpmcounter10
    final end = p.emit(nop);
    p.dword(fiveDataBase, 3);
    final r = await runFive(p, end, init: {Register.x10: fiveDataBase});
    expect(regOf(r.core, 20), 8);
  }, timeout: slow);
}
