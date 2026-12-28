import 'package:rohd/rohd.dart';

/// The commit outputs that the core reads from a pipeline. Each output is
/// valid in the cycles that [done] is high.
abstract class RiverCommitPipeline extends Module {
  RiverCommitPipeline({super.name, super.definitionName});

  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get nextSp => output('nextSp');
  Logic get nextPc => output('nextPc');
  Logic get nextMode => output('nextMode');
  Logic get trap => output('trap');
  Logic get trapCause => output('trapCause');
  Logic get trapInterrupt => output('trapInterrupt');
  Logic get trapTval => output('trapTval');
  Logic get fpFlags => output('fpFlags');
  Logic get trapEpc => output('trapEpc');
  Logic get isReturn => output('isReturn');
  Logic get returnLevel => output('returnLevel');
  Logic get memGuest => output('memGuest');
  Logic get memExclusive => output('memExclusive');
  Logic get fence => output('fence');
  Logic get dataFence => output('dataFence');
  Logic get xlateFence => output('xlateFence');
  Logic get interruptHold => output('interruptHold');
  Logic get counter => output('counter');
}
