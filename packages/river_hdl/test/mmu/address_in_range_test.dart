import 'dart:math';

import 'package:river_hdl/src/core/physical_l1.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  // Each address of a 12 bit space against the arithmetic definition.
  void check(int start, int size) {
    final addr = Logic(width: 12);
    final hit = riverAddressInRange(addr, start, size);
    for (var a = 0; a < 4096; a++) {
      addr.put(a);
      expect(
        hit.value.toBool(),
        a >= start && a < start + size,
        reason: 'start $start size $size addr $a',
      );
    }
  }

  test('aligned power of two ranges', () {
    for (final (start, size) in [
      (0, 4096),
      (0, 1),
      (2048, 2048),
      (1024, 256),
    ]) {
      check(start, size);
    }
  });

  test('ranges that need more than one block', () {
    for (final (start, size) in [(8, 24), (100, 1), (4095, 1), (1000, 3000)]) {
      check(start, size);
    }
  });

  test('random ranges, with the compare form for the ragged ones', () {
    final random = Random(7);
    for (var i = 0; i < 200; i++) {
      final start = random.nextInt(4096);
      final size = 1 + random.nextInt(4096 - start);
      check(start, size);
    }
  });
}
