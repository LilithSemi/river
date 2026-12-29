import 'package:river/river.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// Repairs and compressed forms of the return address stack.
void main() {
  const slow = Timeout(Duration(hours: 1));

  test('a long op before a return does not move the stack', () async {
    // g is `csrs mscratch, a0; ret`. The csrs commit refetches the word of
    // the ret, so the ret looks up the stack again.
    final p = FiveProg();
    p.emit(iimm(20, 0, 0, 5)); // addi x5, x0, 20
    p.emit(iimm(0, 0, 0, 10)); // addi x10, x0, 0
    final top = p.emit(jal(0x18 - p.at, 1)); // 0x08: jal x1, f
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    p.emit(jal(0x30 - p.at, 0)); // j end
    p.emit(iimm(0, 1, 0, 8)); // 0x18: f: addi x8, x1, 0
    p.emit(jal(0x28 - p.at, 1)); // jal x1, g
    p.emit(iimm(0, 8, 0, 1)); // addi x1, x8, 0
    p.emit(jalr(0, 1, 0)); // ret
    p.emit(csr(0x340, 10, 2, 0)); // 0x28: g: csrrs x0, mscratch, x10
    p.emit(jalr(0, 1, 0)); // ret
    final end = p.emit(nop);
    final r = await runFive(p, end, count: ['perf_jump_redirect']);
    print('jump redirects for 20 passes: ${r.counts['perf_jump_redirect']}');
    // The first pass teaches the BTB the two returns.
    expect(r.counts['perf_jump_redirect'], lessThanOrEqualTo(3));
  }, timeout: slow);

  test('c.jalr calls and c.jr ra returns use the stack', () async {
    // Two call sites, so a return goes to a different place each time.
    final p = FiveProg();
    p.emit(iimm(20, 0, 0, 5)); // addi x5, x0, 20
    p.emit(iimm(0x30, 0, 0, 7)); // addi x7, x0, 0x30
    final top = p.emit(0x00019382); // 0x08: c.jalr x7, c.nop
    p.emit(nop);
    p.emit(0x00019382); // 0x10: c.jalr x7, c.nop
    p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
    p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
    p.emit(jal(0x38 - p.at, 0)); // j end
    while (p.at < 0x30) {
      p.emit(nop);
    }
    p.emit(iimm(1, 6, 0, 6)); // 0x30: addi x6, x6, 1
    p.emit(0x00018082); // c.jr ra, c.nop
    final end = p.emit(nop);
    final on = await runFive(
      p,
      end,
      expect: {Register.x6: 40},
      count: ['perf_jump_redirect'],
    );
    final off = await runFive(
      p,
      end,
      config: fiveConfig(returnAddressStack: false),
      expect: {Register.x6: 40},
      count: ['perf_jump_redirect'],
    );
    print(
      'jump redirects for 40 calls: ${on.counts['perf_jump_redirect']} '
      'with the stack, ${off.counts['perf_jump_redirect']} without',
    );
    expect(on.counts['perf_jump_redirect'], lessThanOrEqualTo(4));
    expect(off.counts['perf_jump_redirect'], greaterThanOrEqualTo(30));
  }, timeout: slow);
}
