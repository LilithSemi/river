import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// A core with no branch target buffer has no prediction ports.
void main() {
  const slow = Timeout(Duration(hours: 1));

  Future<InOrderPipeline> build(RiverCoreConfig config) async {
    final p = FiveProg();
    p.emit(iimm(1, 0, 0, 5));
    final end = p.emit(nop);
    final r = await runFive(p, end, config: config, expect: {Register.x5: 1});
    return r.core.pipeline as InOrderPipeline;
  }

  test('the default five stage core has no prediction ports', () async {
    final pipe = await build(
      RiverCoreConfigV1.fullPipelined(
        interrupts: [],
        mmu: fiveMmu(),
        clock: fiveClock,
        regfileReadLatency: 1,
      ),
    );
    for (final name in ['ras_ptr', 'is_call']) {
      expect(pipe.ex.outputs.containsKey(name), isFalse, reason: 'ex $name');
    }
    expect(pipe.fetch.outputs.containsKey('ras_ptr'), isFalse);
    expect(pipe.decode.outputs.containsKey('ras_ptr'), isFalse);
  }, timeout: slow);

  test('a core with the branch target buffer has them', () async {
    final pipe = await build(fiveConfig());
    expect(pipe.ex.outputs.containsKey('ras_ptr'), isTrue);
    expect(pipe.ex.outputs.containsKey('is_call'), isTrue);
    expect(pipe.fetch.outputs.containsKey('ras_ptr'), isTrue);
  }, timeout: slow);
}
