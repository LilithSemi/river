import 'package:test/test.dart';

import 'iterative_fp_arith_test.dart' as arithmetic;
import 'fp_rounding_flags_test.dart' as rounding;

void main() {
  group('27-bit product pipeline with native binary32 split', () {
    arithmetic.main(productSplit: 27);
    rounding.main(productSplit: 27);
  });
}
