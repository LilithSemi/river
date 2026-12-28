import 'package:river/river.dart';

import '../matrix_configs.dart';
import '../matrix_harness.dart';
import '../matrix_instructions.dart';

/// The 'loadstore' category on the five stage build with a register file read
/// latency of 1, the block RAM latency of the Xilinx builds.
void main() {
  const category = 'loadstore';
  const mxlen = RiscVMxlen.rv64;
  const uarch = Uarch.inOrderP5;
  runMatrix(
    'matrix: $category ${mxlenLabel(mxlen)} ${uarchLabel(uarch)} read latency 1',
    matrixConfig(mxlen, uarch, category, regfileReadLatency: 1),
    instructionsFor(category, mxlen),
    timeout: const Duration(hours: 1),
  );
}
