import 'package:river/river.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// A load hit in the data cache takes one cycle in MEM.
void main() {
  const slow = Timeout(Duration(hours: 1));

  Future<double> pair({required bool use, int stride = 0}) async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 32; i++) {
        p.emit(load(stride * (i % 4), 10, 3, 5)); // ld x5, off(x10)
        p.emit(use ? rtype(0, 5, 5, 0, 6) : rtype(0, 7, 7, 0, 6));
      }
    });
    for (var i = 0; i < 4; i++) {
      b.p.dword(fiveDataBase + stride * i, 21);
    }
    final r = await runFive(
      b.p,
      b.end,
      init: {Register.x10: fiveDataBase, Register.x7: 4},
      expect: {Register.x5: 21, Register.x6: use ? 42 : 8},
    );
    return cpiOf(r, 16, 48) * 2;
  }

  test('a load hit and an independent add take two cycles', () async {
    final c = await pair(use: false);
    print('ld + independent add: $c cycles');
    expect(c, lessThanOrEqualTo(2.1));
  }, timeout: slow);

  test('a load hit then a use costs one bubble', () async {
    final noUse = await pair(use: false);
    final withUse = await pair(use: true);
    print('ld + dependent add: $withUse cycles');
    expect(withUse - noUse, closeTo(1, 0.1));
  }, timeout: slow);

  test('loads to other words of the same page take two cycles each', () async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 32; i++) {
        p.emit(load(8 * (i % 8), 10, 3, 11 + (i % 8)));
      }
    });
    for (var i = 0; i < 8; i++) {
      b.p.dword(fiveDataBase + 8 * i, 0x100 + i);
    }
    final r = await runFive(b.p, b.end, init: {Register.x10: fiveDataBase});
    final c = cpiOf(r, 8, 24);
    print('back to back loads: $c cycles each');
    expect(c, lessThanOrEqualTo(2.1));
    for (var i = 0; i < 8; i++) {
      expect(regOf(r.core, 11 + i), 0x100 + i);
    }
  }, timeout: slow);

  test('a load outside the cached region takes the old path', () async {
    final p = FiveProg();
    p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10)
    p.emit(rtype(0, 5, 5, 0, 6)); // add x6, x5, x5
    final end = p.emit(nop);
    p.dword(0x10008, 0x55);
    await runFive(
      p,
      end,
      init: {Register.x10: 0x10008},
      expect: {Register.x5: 0x55, Register.x6: 0xAA},
    );
  }, timeout: slow);

  test('a load after a store to the same word gets the stored value', () async {
    final p = FiveProg();
    p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10), fills the line
    p.emit(store(0, 6, 10, 3)); // sd x6, 0(x10)
    p.emit(load(0, 10, 3, 7)); // ld x7, 0(x10)
    p.emit(load(0, 10, 2, 8)); // lw x8, 0(x10)
    final end = p.emit(nop);
    p.dword(fiveDataBase, 1);
    await runFive(
      p,
      end,
      init: {Register.x10: fiveDataBase, Register.x6: 0x1122334455667788},
      expect: {
        Register.x5: 1,
        Register.x7: 0x1122334455667788,
        Register.x8: 0x55667788,
      },
    );
  }, timeout: slow);

  test('registers match rc1-f for a mixed load program', () async {
    final p = FiveProg();
    // The base is x25, so the loads to x5 to x10 do not change it.
    for (var i = 0; i < 6; i++) {
      p.emit(load(i * 8, 25, 3, 5 + i)); // ld x(5+i), 8i(x25)
      p.emit(rtype(0, 5 + i, 20, 0, 20)); // add x20, x20, x(5+i)
      p.emit(store(64 + i * 8, 20, 25, 3)); // sd x20, 64+8i(x25)
      p.emit(load(64 + i * 8, 25, 0, 21)); // lb x21, 64+8i(x25)
      p.emit(rtype(0, 21, 22, 0, 22)); // add x22, x22, x21
    }
    final end = p.emit(nop);
    for (var i = 0; i < 6; i++) {
      p.dword(fiveDataBase + i * 8, 0x81 * (i + 1));
    }
    final regs = <String, List<int>>{};
    for (final (n, cfg) in [('five', fiveConfig()), ('rc1-f', rc1fConfig())]) {
      final r = await runFive(
        p,
        end,
        config: cfg,
        init: {Register.x25: fiveDataBase},
      );
      regs[n] = [for (var i = 5; i < 23; i++) regOf(r.core, i)];
    }
    expect(regs['five'], regs['rc1-f']);
  }, timeout: slow);
}
