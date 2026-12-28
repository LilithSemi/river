import 'package:river/river.dart';

import '../matrix_configs.dart';
import '../matrix_harness.dart';
import '../matrix_instructions.dart';

/// The ISA matrix on the five stage build. Each category builds its own core,
/// so select one with `--plain-name` to run it alone.
void main() {
  const mxlen = RiscVMxlen.rv64;
  const uarch = Uarch.inOrderP5;
  for (final category in [
    'base',
    'loadstore',
    'branch',
    'csr',
    'm',
    'a',
    'fd',
  ]) {
    if (!microarchSupports(uarch, category)) continue;
    runMatrix(
      'matrix: $category ${mxlenLabel(mxlen)} ${uarchLabel(uarch)}',
      matrixConfig(mxlen, uarch, category),
      instructionsFor(category, mxlen),
      timeout: const Duration(hours: 1),
    );
  }
}
