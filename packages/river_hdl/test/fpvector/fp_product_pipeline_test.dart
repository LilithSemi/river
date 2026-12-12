import 'package:test/test.dart';

import 'iterative_fp_arith_test.dart' as arithmetic;
import 'fp_rounding_flags_test.dart' as rounding;

void main() {
  group('18-bit partial-product pipeline', () {
    arithmetic.main(productSplit: 18);
    rounding.main(productSplit: 18);
  });
}
