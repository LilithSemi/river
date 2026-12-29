import 'dart:async';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

const _min64 = -9223372036854775808;
const _min32 = -2147483648;

BigInt _u(int x, int bits) => BigInt.from(x).toUnsigned(bits);

int _mulRef(RiscVAluFunct f, int a, int b) {
  final p = BigInt.from(a) * BigInt.from(b);
  final pu = _u(a, 64) * _u(b, 64);
  final psu = BigInt.from(a) * _u(b, 64);
  return switch (f) {
    RiscVAluFunct.mul => p.toSigned(64).toInt(),
    RiscVAluFunct.mulh => (p >> 64).toSigned(64).toInt(),
    RiscVAluFunct.mulhu => (pu >> 64).toSigned(64).toInt(),
    RiscVAluFunct.mulhsu => (psu >> 64).toSigned(64).toInt(),
    RiscVAluFunct.mulw => (p.toSigned(32)).toInt(),
    _ => throw ArgumentError(f),
  };
}

int _divRef(RiscVAluFunct f, int a, int b) {
  int s32(int x) => x.toSigned(32);
  switch (f) {
    case RiscVAluFunct.div:
      if (b == 0) return -1;
      if (a == _min64 && b == -1) return a;
      return a ~/ b;
    case RiscVAluFunct.divu:
      if (b == 0) return -1;
      return (_u(a, 64) ~/ _u(b, 64)).toSigned(64).toInt();
    case RiscVAluFunct.rem:
      if (b == 0) return a;
      if (a == _min64 && b == -1) return 0;
      return a.remainder(b);
    case RiscVAluFunct.remu:
      if (b == 0) return a;
      return (_u(a, 64) % _u(b, 64)).toSigned(64).toInt();
    case RiscVAluFunct.divw:
      final x = s32(a), y = s32(b);
      if (y == 0) return -1;
      if (x == _min32 && y == -1) return x;
      return s32(x ~/ y);
    case RiscVAluFunct.divuw:
      final x = _u(a, 32), y = _u(b, 32);
      if (y == BigInt.zero) return -1;
      return (x ~/ y).toSigned(32).toInt();
    case RiscVAluFunct.remw:
      final x = s32(a), y = s32(b);
      if (y == 0) return x;
      if (x == _min32 && y == -1) return 0;
      return s32(x.remainder(y));
    case RiscVAluFunct.remuw:
      final x = _u(a, 32), y = _u(b, 32);
      if (y == BigInt.zero) return x.toSigned(32).toInt();
      return (x % y).toSigned(32).toInt();
    default:
      throw ArgumentError(f);
  }
}

final _corners = [
  0,
  1,
  -1,
  2,
  -2,
  7,
  _min64,
  _min64 + 1,
  -_min64 - 1,
  _min32,
  -_min32 - 1,
  0xFFFFFFFF,
  0x80000000,
  0x123456789ABCDEF0,
];

void main() {
  test('the two mul halves give every mul result', () {
    final a = Logic(width: 64), b = Logic(width: 64);
    final kind = Logic(width: 2), word = Logic();
    final parts = InOrderMulParts(a: a, b: b, kind: kind);
    final out = inOrderMulResult(
      ll: parts.ll,
      lh: parts.lh,
      hl: parts.hl,
      hh: parts.hh,
      corr: parts.corr,
      kind: kind,
      word: word,
    );
    final rnd = Random(7);
    final vals = [
      ..._corners,
      for (var i = 0; i < 40; i++)
        rnd.nextInt(1 << 32) << 31 ^ rnd.nextInt(1 << 32),
    ];
    const cases = {
      RiscVAluFunct.mul: (InOrderMulKind.low, false),
      RiscVAluFunct.mulh: (InOrderMulKind.highSS, false),
      RiscVAluFunct.mulhsu: (InOrderMulKind.highSU, false),
      RiscVAluFunct.mulhu: (InOrderMulKind.highUU, false),
      RiscVAluFunct.mulw: (InOrderMulKind.low, true),
    };
    for (final x in vals) {
      for (final y in vals) {
        for (final e in cases.entries) {
          a.put(LogicValue.ofInt(x, 64));
          b.put(LogicValue.ofInt(y, 64));
          kind.put(e.value.$1);
          word.put(e.value.$2 ? 1 : 0);
          expect(
            out.value.toBigInt().toSigned(64).toInt(),
            _mulRef(e.key, x, y),
            reason: '${e.key.name} $x $y',
          );
        }
      }
    }
  });

  test('the divider gives every div and rem result', () async {
    await Simulator.reset();
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(), start = Logic(), clear = Logic();
    final a = Logic(width: 64), b = Logic(width: 64);
    final signed = Logic(), rem = Logic(), word = Logic();
    final div = InOrderDivUnit(
      clk,
      reset,
      start: start,
      clear: clear,
      a: a,
      b: b,
      signed: signed,
      rem: rem,
      word: word,
    );
    await div.build();
    unawaited(Simulator.run());
    reset.inject(1);
    start.inject(0);
    clear.inject(0);
    await clk.nextPosedge;
    reset.inject(0);
    const flags = {
      RiscVAluFunct.div: (true, false, false),
      RiscVAluFunct.divu: (false, false, false),
      RiscVAluFunct.rem: (true, true, false),
      RiscVAluFunct.remu: (false, true, false),
      RiscVAluFunct.divw: (true, false, true),
      RiscVAluFunct.divuw: (false, false, true),
      RiscVAluFunct.remw: (true, true, true),
      RiscVAluFunct.remuw: (false, true, true),
    };
    for (final x in _corners) {
      for (final y in _corners) {
        for (final e in flags.entries) {
          a.inject(LogicValue.ofInt(x, 64));
          b.inject(LogicValue.ofInt(y, 64));
          signed.inject(e.value.$1 ? 1 : 0);
          rem.inject(e.value.$2 ? 1 : 0);
          word.inject(e.value.$3 ? 1 : 0);
          start.inject(1);
          await clk.nextPosedge;
          start.inject(0);
          var n = 0;
          while (!div.ready.value.toBool()) {
            await clk.nextPosedge;
            expect(++n, lessThan(70));
          }
          expect(
            div.result.value.toBigInt().toSigned(64).toInt(),
            _divRef(e.key, x, y),
            reason: '${e.key.name} $x $y',
          );
          clear.inject(1);
          await clk.nextPosedge;
          clear.inject(0);
        }
      }
    }
    await Simulator.endSimulation();
  }, timeout: const Timeout(Duration(hours: 2)));

  test('a clear during a divide drops it', () async {
    await Simulator.reset();
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(), start = Logic(), clear = Logic();
    final a = Logic(width: 64), b = Logic(width: 64);
    final div = InOrderDivUnit(
      clk,
      reset,
      start: start,
      clear: clear,
      a: a,
      b: b,
      signed: Const(0),
      rem: Const(0),
      word: Const(0),
    );
    await div.build();
    unawaited(Simulator.run());
    reset.inject(1);
    start.inject(0);
    clear.inject(0);
    await clk.nextPosedge;
    reset.inject(0);
    a.inject(100);
    b.inject(7);
    start.inject(1);
    await clk.nextPosedge;
    start.inject(0);
    for (var i = 0; i < 10; i++) {
      await clk.nextPosedge;
    }
    clear.inject(1);
    await clk.nextPosedge;
    clear.inject(0);
    a.inject(90);
    b.inject(9);
    start.inject(1);
    await clk.nextPosedge;
    start.inject(0);
    while (!div.ready.value.toBool()) {
      await clk.nextPosedge;
    }
    expect(div.result.value.toInt(), 10);
    await Simulator.endSimulation();
  });

  test('a mul then a use costs one more cycle', () async {
    Future<double> pair(bool use) async {
      final b = twiceBlock((p) {
        for (var i = 0; i < 32; i++) {
          p.emit(rtype(1, 6, 5, 0, 7)); // mul x7, x5, x6
          p.emit(use ? rtype(0, 7, 7, 0, 8) : rtype(0, 9, 9, 0, 8));
        }
      });
      final r = await runFive(
        b.p,
        b.end,
        init: {Register.x5: 3, Register.x6: 5, Register.x9: 1},
        expect: {Register.x7: 15, Register.x8: use ? 30 : 2},
      );
      return cpiOf(r, 16, 48) * 2;
    }

    final withUse = await pair(true);
    final noUse = await pair(false);
    print('mul + add: $noUse cycles, mul + dependent add: $withUse cycles');
    expect(noUse, lessThanOrEqualTo(2.1));
    expect(withUse - noUse, closeTo(1, 0.1));
  }, timeout: const Timeout(Duration(hours: 1)));

  test('a divide holds EX while MEM and WB drain', () async {
    final p = FiveProg();
    p.emit(load(0, 10, 3, 11)); // ld x11, 0(x10), older than the div
    p.emit(rtype(1, 6, 5, 4, 7)); // div x7, x5, x6
    p.emit(rtype(0, 7, 11, 0, 8)); // add x8, x11, x7
    final end = p.emit(nop);
    p.dword(fiveDataBase, 1000);
    final r = await runFive(
      p,
      end,
      init: {Register.x5: 100, Register.x6: 7, Register.x10: fiveDataBase},
      expect: {Register.x7: 14, Register.x8: 1014},
      count: ['perf_div_busy', 'perf_long_muldiv'],
    );
    expect(r.counts['perf_long_muldiv'], 0);
    expect(r.counts['perf_div_busy'], inInclusiveRange(64, 66));
  }, timeout: const Timeout(Duration(hours: 1)));

  test('mul and div registers match rc1-f', () async {
    final p = FiveProg();
    var rd = 7;
    for (final (f7, f3, w) in [
      (1, 0, false),
      (1, 1, false),
      (1, 2, false),
      (1, 3, false),
      (1, 4, false),
      (1, 5, false),
      (1, 6, false),
      (1, 7, false),
      (1, 0, true),
      (1, 4, true),
      (1, 5, true),
      (1, 6, true),
      (1, 7, true),
    ]) {
      p.emit(w ? rtypeW(f7, 6, 5, f3, rd) : rtype(f7, 6, 5, f3, rd));
      rd++;
    }
    final end = p.emit(nop);
    final regs = <String, List<int>>{};
    for (final (n, cfg) in [('five', fiveConfig()), ('rc1-f', rc1fConfig())]) {
      final r = await runFive(
        p,
        end,
        config: cfg,
        init: {Register.x5: -123456789012345, Register.x6: 98765},
      );
      regs[n] = [for (var i = 7; i < rd; i++) regOf(r.core, i)];
    }
    expect(regs['five'], regs['rc1-f']);
  }, timeout: const Timeout(Duration(hours: 1)));
}
