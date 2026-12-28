import 'dart:math';

import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

const _min = 1 << 63;
int _sx(int v, int bits) => (v << (64 - bits)) >> (64 - bits);
int _zx(int v, int bits) => v & ((1 << bits) - 1);
bool ult(int a, int b) => (a ^ _min) < (b ^ _min);
int _pop(int v) {
  var n = 0;
  for (var i = 0; i < 64; i++) {
    n += (v >>> i) & 1;
  }
  return n;
}

int _clz(int v, int bits) {
  for (var i = bits - 1; i >= 0; i--) {
    if ((v >>> i) & 1 != 0) return bits - 1 - i;
  }
  return bits;
}

int _ctz(int v, int bits) {
  for (var i = 0; i < bits; i++) {
    if ((v >>> i) & 1 != 0) return i;
  }
  return bits;
}

int _rotl(int a, int s, int bits) {
  final v = _zx(a, bits);
  if (s == 0) return v;
  return _zx((v << s) | (v >>> (bits - s)), bits);
}

int _rotr(int a, int s, int bits) => _rotl(a, (bits - s) % bits, bits);

int _bytes(int a, int Function(int b) f) {
  var r = 0;
  for (var i = 0; i < 8; i++) {
    r |= f((a >>> (8 * i)) & 0xff) << (8 * i);
  }
  return r;
}

int _rev8(int a) {
  var r = 0;
  for (var i = 0; i < 8; i++) {
    r |= ((a >>> (8 * i)) & 0xff) << (8 * (7 - i));
  }
  return r;
}

/// Reference RV64 results for the one-cycle ALU functions.
final Map<RiscVAluFunct, int Function(int a, int b)> aluRef = {
  RiscVAluFunct.add: (a, b) => a + b,
  RiscVAluFunct.sub: (a, b) => a - b,
  RiscVAluFunct.and_: (a, b) => a & b,
  RiscVAluFunct.or_: (a, b) => a | b,
  RiscVAluFunct.xor_: (a, b) => a ^ b,
  RiscVAluFunct.sll: (a, b) => a << (b & 63),
  RiscVAluFunct.srl: (a, b) => a >>> (b & 63),
  RiscVAluFunct.sra: (a, b) => a >> (b & 63),
  RiscVAluFunct.slt: (a, b) => a < b ? 1 : 0,
  RiscVAluFunct.sltu: (a, b) => ult(a, b) ? 1 : 0,
  RiscVAluFunct.addw: (a, b) => _sx(a + b, 32),
  RiscVAluFunct.subw: (a, b) => _sx(a - b, 32),
  RiscVAluFunct.sllw: (a, b) => _sx(_zx(a, 32) << (b & 31), 32),
  RiscVAluFunct.srlw: (a, b) => _sx(_zx(a, 32) >>> (b & 31), 32),
  RiscVAluFunct.sraw: (a, b) => _sx(_sx(a, 32) >> (b & 31), 32),
  RiscVAluFunct.andn: (a, b) => a & ~b,
  RiscVAluFunct.orn: (a, b) => a | ~b,
  RiscVAluFunct.xnor: (a, b) => ~(a ^ b),
  RiscVAluFunct.sextb: (a, b) => _sx(a, 8),
  RiscVAluFunct.sexth: (a, b) => _sx(a, 16),
  RiscVAluFunct.zexth: (a, b) => _zx(a, 16),
  RiscVAluFunct.zextb: (a, b) => _zx(a, 8),
  RiscVAluFunct.zextw: (a, b) => _zx(a, 32),
  RiscVAluFunct.notOp: (a, b) => ~a,
  RiscVAluFunct.minOp: (a, b) => a < b ? a : b,
  RiscVAluFunct.maxOp: (a, b) => a < b ? b : a,
  RiscVAluFunct.minuOp: (a, b) => ult(a, b) ? a : b,
  RiscVAluFunct.maxuOp: (a, b) => ult(a, b) ? b : a,
  RiscVAluFunct.rol: (a, b) => _rotl(a, b & 63, 64),
  RiscVAluFunct.ror: (a, b) => _rotr(a, b & 63, 64),
  RiscVAluFunct.rolw: (a, b) => _sx(_rotl(a, b & 31, 32), 32),
  RiscVAluFunct.rorw: (a, b) => _sx(_rotr(a, b & 31, 32), 32),
  RiscVAluFunct.clz: (a, b) => _clz(a, 64),
  RiscVAluFunct.ctz: (a, b) => _ctz(a, 64),
  RiscVAluFunct.cpop: (a, b) => _pop(a),
  RiscVAluFunct.clzw: (a, b) => _clz(_zx(a, 32), 32),
  RiscVAluFunct.ctzw: (a, b) => _ctz(_zx(a, 32), 32),
  RiscVAluFunct.cpopw: (a, b) => _pop(_zx(a, 32)),
  RiscVAluFunct.orcb: (a, b) => _bytes(a, (x) => x == 0 ? 0 : 0xff),
  RiscVAluFunct.rev8: (a, b) => _rev8(a),
  RiscVAluFunct.sh1add: (a, b) => (a << 1) + b,
  RiscVAluFunct.sh2add: (a, b) => (a << 2) + b,
  RiscVAluFunct.sh3add: (a, b) => (a << 3) + b,
  RiscVAluFunct.adduw: (a, b) => _zx(a, 32) + b,
  RiscVAluFunct.sh1adduw: (a, b) => (_zx(a, 32) << 1) + b,
  RiscVAluFunct.sh2adduw: (a, b) => (_zx(a, 32) << 2) + b,
  RiscVAluFunct.sh3adduw: (a, b) => (_zx(a, 32) << 3) + b,
  RiscVAluFunct.bset: (a, b) => a | (1 << (b & 63)),
  RiscVAluFunct.bclr: (a, b) => a & ~(1 << (b & 63)),
  RiscVAluFunct.binv: (a, b) => a ^ (1 << (b & 63)),
  RiscVAluFunct.bext: (a, b) => (a >>> (b & 63)) & 1,
  RiscVAluFunct.czeroEqz: (a, b) => b == 0 ? 0 : a,
  RiscVAluFunct.czeroNez: (a, b) => b == 0 ? a : 0,
};

final Map<int, bool Function(int a, int b)> condRef = {
  0: (a, b) => a == b,
  1: (a, b) => a != b,
  4: (a, b) => a < b,
  5: (a, b) => a >= b,
  6: (a, b) => ult(a, b),
  7: (a, b) => !ult(a, b),
};

int r64(Random r) => (r.nextInt(1 << 32) << 32) | r.nextInt(1 << 32);

/// A random operand pair, with the edge cases on purpose.
(int, int) pair(Random r) {
  final a = r64(r);
  switch (r.nextInt(8)) {
    case 0:
      return (a, a);
    case 1:
      return (a, 0);
    case 2:
      return (r.nextInt(130) - 65, r.nextInt(130) - 65);
    case 3:
      const edge = [0, 1, -1, _min, _min - 1, 0x7fffffff, 0x80000000];
      return (edge[r.nextInt(edge.length)], edge[r.nextInt(edge.length)]);
    case 4:
      return (a, a ^ _min);
    default:
      return (a, r64(r));
  }
}

BigInt u64(int v) => BigInt.from(v).toUnsigned(64);
int s64(Logic l) => l.value.toBigInt().toSigned(64).toInt();
