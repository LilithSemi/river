import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// The BTB at the fetch address and the return address stack.
void main() {
  const slow = Timeout(Duration(hours: 1));

  // The mean cycles between the retires of a loop back edge, over the last
  // 32 passes.
  double passCycles(FiveRun r, int top) {
    final t = r.retired[top]!;
    final last = t.sublist(t.length - 33);
    return (last.last - last.first) / 32;
  }

  test('a taken loop branch costs no fetch bubble', () async {
    final p = FiveProg();
    p.emit(iimm(60, 0, 0, 5)); // addi x5, x0, 60
    p.emit(nop);
    final top = p.emit(iimm(-1, 5, 0, 5)); // 0x08: addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // 0x0c: bne x5, x0, top
    final end = p.emit(nop);
    final r = await runFive(p, end, expect: {Register.x5: 0});
    final off = await runFive(
      p,
      end,
      config: fiveConfig(branchTargetBuffer: false, returnAddressStack: false),
    );
    final on = passCycles(r, top);
    print(
      'loop pass: $on cycles with the BTB, ${passCycles(off, top)} without',
    );
    // One 8-byte word for each pass. The fetch port gives one every 2 cycles.
    expect(on, lessThanOrEqualTo(2.1));
  }, timeout: slow);

  test('a return takes its target from the stack', () async {
    final p = FiveProg();
    p.emit(iimm(50, 0, 0, 5)); // addi x5, x0, 50
    final top = p.emit(jal(16, 1)); // jal x1, f
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    p.emit(jal(12, 0)); // j end
    p.emit(iimm(1, 6, 0, 6)); // f: addi x6, x6, 1
    p.emit(jalr(0, 1, 0)); // ret
    final end = p.emit(nop);
    final r = await runFive(
      p,
      end,
      expect: {Register.x6: 50},
      count: ['perf_jump_redirect'],
    );
    print('jump redirects for 50 calls: ${r.counts['perf_jump_redirect']}');
    expect(r.counts['perf_jump_redirect'], lessThanOrEqualTo(1));
  }, timeout: slow);

  test('an indirect jump takes its target from the BTB', () async {
    final p = FiveProg();
    p.emit(iimm(40, 0, 0, 5)); // addi x5, x0, 40
    p.emit(iimm(0x20, 0, 0, 7)); // addi x7, x0, 0x20
    final top = p.emit(jalr(0, 7, 0)); // jalr x0, 0(x7)
    while (p.at < 0x20) {
      p.emit(iimm(1, 9, 0, 9)); // not run
    }
    p.emit(iimm(1, 6, 0, 6)); // 0x20: addi x6, x6, 1
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    final end = p.emit(nop);
    final r = await runFive(
      p,
      end,
      expect: {Register.x6: 40, Register.x9: 0},
      count: ['perf_jump_redirect'],
    );
    expect(r.counts['perf_jump_redirect'], lessThanOrEqualTo(1));
  }, timeout: slow);

  test('fence.i clears the BTB', () async {
    final p = FiveProg();
    p.emit(iimm(3, 0, 0, 5)); // addi x5, x0, 3
    p.emit(iimm(0x30, 0, 0, 7)); // addi x7, x0, 0x30
    final top = p.emit(0x0000100F); // fence.i
    p.emit(jalr(0, 7, 0)); // jalr x0, 0(x7)
    while (p.at < 0x30) {
      p.emit(nop);
    }
    p.emit(iimm(-1, 5, 0, 5)); // 0x30: addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    final end = p.emit(nop);
    final r = await runFive(p, end, count: ['perf_jump_redirect']);
    expect(r.counts['perf_jump_redirect'], 3);
  }, timeout: slow);

  test('calls deeper than the stack still return to the right place', () async {
    // f calls itself 12 times, deeper than the 8 entries, then returns.
    final p = FiveProg();
    p.emit(iimm(12, 0, 0, 5)); // addi x5, x0, 12
    p.emit(iimm(0x400, 0, 0, 2)); // addi sp, x0, 0x400
    p.emit(jal(8, 1)); // jal x1, f
    p.emit(jal(40, 0)); // j end
    final f = p.emit(iimm(-16, 2, 0, 2)); // f: addi sp, sp, -16
    p.emit(store(0, 1, 2, 3)); // sd ra, 0(sp)
    p.emit(iimm(1, 6, 0, 6)); // addi x6, x6, 1
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(8, 0, 5, 0)); // beq x5, x0, +8
    p.emit(jal(f - p.at, 1)); // jal x1, f
    p.emit(load(0, 2, 3, 1)); // ld ra, 0(sp)
    p.emit(iimm(16, 2, 0, 2)); // addi sp, sp, 16
    p.emit(jalr(0, 1, 0)); // ret
    final end = p.emit(nop);
    final regs = <String, List<int>>{};
    for (final (n, cfg) in [('five', fiveConfig()), ('rc1-f', rc1fConfig())]) {
      final r = await runFive(p, end, config: cfg);
      regs[n] = [regOf(r.core, 2), regOf(r.core, 5), regOf(r.core, 6)];
    }
    expect(regs['five'], regs['rc1-f']);
    expect(regs['five'], [0x400, 0, 12]);
  }, timeout: slow);

  test('a wrong path call does not break the next return', () async {
    final p = FiveProg();
    p.emit(iimm(1, 0, 0, 5)); // addi x5, x0, 1
    p.emit(jal(16, 1)); // jal x1, g
    p.emit(jal(36, 0)); // j end
    p.emit(nop);
    p.emit(nop);
    p.emit(
      branch(8, 0, 5, 1),
    ); // g: bne x5, x0, +8, forward so predicted not taken
    p.emit(jal(16, 1)); // wrong path: jal x1, h
    p.emit(iimm(7, 0, 0, 6)); // addi x6, x0, 7
    p.emit(jalr(0, 1, 0)); // ret to 0x08
    p.emit(nop);
    p.emit(iimm(9, 0, 0, 6)); // h: never runs
    final end = p.emit(nop);
    await runFive(p, end, expect: {Register.x6: 7});
  }, timeout: slow);

  test('an entry that ends inside an instruction refetches the word', () async {
    // The words at a and b have the same BTB index and tag. The loop at a
    // teaches the BTB a c.j that ends at halfword 2. At b a 32-bit addi
    // is on halfwords 1 and 2, so the entry ends inside it.
    const a = 0x08;
    const b = 0x10008;
    final p = FiveProg();
    p.emit(iimm(3, 0, 0, 5)); // addi x5, x0, 3
    p.emit(nop);
    p.emit(0xA0090001); // a: c.nop, then c.j +2 to a + 4
    p.emit(iimm(1, 6, 0, 6)); // a + 4: addi x6, x6, 1
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(a - p.at, 0, 5, 1)); // bne x5, x0, a
    p.emit(jal(b - p.at, 0)); // j b
    final addi = iimm(1, 9, 0, 9); // addi x9, x9, 1
    p.at = b;
    p.emit(0x0001 | ((addi & 0xFFFF) << 16)); // b: c.nop, addi
    p.emit((addi >> 16) | (0x0001 << 16)); // addi, c.nop
    final end = p.emit(nop);
    var bad = 0;
    await runFive(
      p,
      end,
      config: fiveConfig(mmu: fiveMmu(size: 0x20000)),
      expect: {Register.x6: 3, Register.x9: 1},
      onCycle: (core, cycle) {
        final v = (core.pipeline as InOrderPipeline).fetch
            .output('cut_bad')
            .value;
        if (v.isValid && v.toBool()) bad++;
      },
    );
    expect(bad, greaterThan(0));
  }, timeout: slow);

  test('the rc1-f configs have no BTB and fiveConfig turns both parts on', () {
    expect(rc1fConfig().branchTargetBuffer, isFalse);
    expect(rc1fConfig().returnAddressStack, isFalse);
    expect(fiveConfig().branchTargetBuffer, isTrue);
    expect(fiveConfig().returnAddressStack, isTrue);
  });
}
