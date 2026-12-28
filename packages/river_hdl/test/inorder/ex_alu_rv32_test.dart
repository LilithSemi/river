import 'dart:math';

import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:river_hdl/src/core/inorder/ex_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

int _sx(int v) => (v << 32) >> 32;
int _zx(int v) => v & 0xffffffff;
bool _ult(int a, int b) => _zx(a) < _zx(b);

/// Reference RV32 results. Register shifts use rs2[4:0].
final Map<RiscVAluFunct, int Function(int a, int b)> _alu32 = {
  RiscVAluFunct.add: (a, b) => _sx(a + b),
  RiscVAluFunct.sub: (a, b) => _sx(a - b),
  RiscVAluFunct.and_: (a, b) => a & b,
  RiscVAluFunct.or_: (a, b) => a | b,
  RiscVAluFunct.xor_: (a, b) => a ^ b,
  RiscVAluFunct.sll: (a, b) => _sx(a << (b & 31)),
  RiscVAluFunct.srl: (a, b) => _sx(_zx(a) >>> (b & 31)),
  RiscVAluFunct.sra: (a, b) => a >> (b & 31),
  RiscVAluFunct.slt: (a, b) => a < b ? 1 : 0,
  RiscVAluFunct.sltu: (a, b) => _ult(a, b) ? 1 : 0,
};

final Map<int, bool Function(int a, int b)> _cond32 = {
  0: (a, b) => a == b,
  1: (a, b) => a != b,
  4: (a, b) => a < b,
  5: (a, b) => a >= b,
  6: (a, b) => _ult(a, b),
  7: (a, b) => !_ult(a, b),
};

/// A random signed 32-bit pair. b is often a shift amount above 31, or an
/// srai style immediate with bit 10 set.
(int, int) _pair(Random r) {
  final a = _sx(r.nextInt(1 << 32));
  const shifts = [31, 32, 33, 47, 63, 0x400 | 3, 0x400 | 31];
  switch (r.nextInt(6)) {
    case 0:
      return (a, shifts[r.nextInt(shifts.length)]);
    case 1:
      return (a, r.nextInt(64));
    case 2:
      return (a, a);
    case 3:
      const edge = [0, 1, -1, -0x80000000, 0x7fffffff];
      return (edge[r.nextInt(5)], edge[r.nextInt(5)]);
    default:
      return (a, _sx(r.nextInt(1 << 32)));
  }
}

BigInt _u(int v) => BigInt.from(v).toUnsigned(32);
int _s(Logic l) => l.value.toBigInt().toSigned(32).toInt();

void main() {
  final a = Logic(width: 32);
  final b = Logic(width: 32);
  final funct = Logic(width: 7);
  final cond = Logic(width: 3);
  final alu = InOrderExAlu(
    a: a,
    b: b,
    imm: Logic(width: 32)..put(0),
    funct: funct,
    cond: cond,
    xlen: 32,
    functs: _alu32.keys.toSet(),
  );
  setUpAll(alu.build);

  test('register shifts by 33 and 63 use rs2[4:0]', () {
    cond.put(0);
    a.put(_u(0x80000001));
    for (final s in [33, 63]) {
      b.put(s);
      for (final f in [
        RiscVAluFunct.sll,
        RiscVAluFunct.srl,
        RiscVAluFunct.sra,
      ]) {
        funct.put(f.index);
        expect(_s(alu.result), _alu32[f]!(-0x7fffffff, s), reason: '$f $s');
      }
    }
  });

  for (final e in _alu32.entries) {
    test('RV32 ${e.key.name} matches the reference on 2000 operands', () {
      final r = Random(3000 + e.key.index);
      funct.put(e.key.index);
      cond.put(0);
      for (var n = 0; n < 2000; n++) {
        final (x, y) = _pair(r);
        a.put(_u(x));
        b.put(_u(y));
        if (_s(alu.result) != e.value(x, y)) {
          fail(
            '${e.key.name} a=${_u(x)} b=${_u(y)}: got ${_u(_s(alu.result))}',
          );
        }
      }
    });
  }

  for (final e in _cond32.entries) {
    test('RV32 branch condition ${e.key} matches on 2000 operands', () {
      final r = Random(4000 + e.key);
      funct.put(0);
      cond.put(e.key);
      for (var n = 0; n < 2000; n++) {
        final (x, y) = _pair(r);
        a.put(_u(x));
        b.put(_u(y));
        if (alu.taken.value.toBool() != e.value(x, y)) {
          fail('cond ${e.key} a=${_u(x)} b=${_u(y)}');
        }
      }
    });
  }
}
