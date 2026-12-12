import 'package:river/river.dart';

import '../matrix_configs.dart';
import '../matrix_instructions.dart';
import '../matrix_harness.dart';

void main() {
  const category = 'branch';
  const mxlen = RiscVMxlen.rv32;
  const uarch = Uarch.inOrder;
  runMatrix(
    'matrix: $category ${mxlenLabel(mxlen)} ${uarchLabel(uarch)} (microcode)',
    matrixConfig(mxlen, uarch, category, microcodeMode: MicrocodeMode.full),
    instructionsFor(category, mxlen),
  );
}
