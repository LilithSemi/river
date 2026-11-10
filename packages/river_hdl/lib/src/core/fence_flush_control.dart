import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// Routes committed fence events to cache and translation invalidation.
///
/// [allFlush] is reserved for FENCE.I, SFENCE.VMA, and address-space changes.
/// [dataOnlyFlush] is an ordinary FENCE on the in-order core: it keeps the
/// platform's data-cache invalidation workaround for noncoherent DMA while
/// avoiding unrelated instruction-cache and TLB invalidation.
class RiverFenceFlushControl extends BridgeModule {
  Logic get instructionFlush => output('instruction_flush');
  Logic get dataFlush => output('data_flush');
  Logic get translationFlush => output('translation_flush');

  RiverFenceFlushControl({
    required Logic allFlush,
    required Logic dataOnlyFlush,
    required bool isolateOrdinaryFence,
  }) : super('RiverFenceFlushControl') {
    allFlush = addInput('all_flush', allFlush);
    dataOnlyFlush = addInput('data_only_flush', dataOnlyFlush);
    addOutput('instruction_flush');
    addOutput('data_flush');
    addOutput('translation_flush');

    final includeDataOnly = isolateOrdinaryFence ? Const(0) : dataOnlyFlush;
    instructionFlush <= allFlush | includeDataOnly;
    translationFlush <= allFlush | includeDataOnly;
    dataFlush <= allFlush | dataOnlyFlush;
  }
}
