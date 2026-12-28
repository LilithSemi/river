import 'dart:math';

import 'package:river_hdl/src/core/inorder/ex_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ex_reference.dart';

// Each case puts new operands into the full ALU, so this file is slow. It
// has one test per function, so `--total-shards` can split it.
void main() {
  final a = Logic(width: 64);
  final b = Logic(width: 64);
  final imm = Logic(width: 64);
  final funct = Logic(width: 7);
  final cond = Logic(width: 3);
  final alu = InOrderExAlu(
    a: a,
    b: b,
    imm: imm,
    funct: funct,
    cond: cond,
    xlen: 64,
  );
  setUpAll(alu.build);

  for (final e in aluRef.entries) {
    test(
      '${e.key.name} matches the reference on 2000 operands',
      timeout: Timeout.none,
      () {
        final r = Random(1000 + e.key.index);
        funct.put(e.key.index);
        cond.put(0);
        for (var n = 0; n < 2000; n++) {
          final (x, y) = pair(r);
          final k = r64(r);
          a.put(u64(x));
          b.put(u64(y));
          imm.put(u64(k));
          final got = s64(alu.result);
          if (got != e.value(x, y)) {
            fail('${e.key.name} a=${u64(x)} b=${u64(y)}: got ${u64(got)}');
          }
          if (s64(alu.addr) != x + k) {
            fail('addr a=${u64(x)} imm=${u64(k)}');
          }
        }
      },
    );
  }

  for (final e in condRef.entries) {
    test(
      'branch condition ${e.key} matches the reference on 2000 operands',
      timeout: Timeout.none,
      () {
        final r = Random(2000 + e.key);
        funct.put(0);
        imm.put(0);
        cond.put(e.key);
        for (var n = 0; n < 2000; n++) {
          final (x, y) = pair(r);
          a.put(u64(x));
          b.put(u64(y));
          if (alu.taken.value.toBool() != e.value(x, y)) {
            fail('cond ${e.key} a=${u64(x)} b=${u64(y)}');
          }
        }
      },
    );
  }
}
