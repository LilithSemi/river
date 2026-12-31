import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';

/// Gives the BSCANE2 style strobes of one ECP5 JTAGG user register (ER1 or
/// ER2) on JTCK. [ce] is JCE1 or JCE2.
///
/// JTAGG gives no select and no capture. [ce] is high only in Capture-DR and
/// Shift-DR, so a flop keeps [sel] high to the end of Update-DR.
class RiverEcp5UserChain extends Module {
  Logic get sel => output('sel');
  Logic get capture => output('capture');
  Logic get shift => output('shift');
  Logic get update => output('update');

  RiverEcp5UserChain(
    Logic jtck,
    Logic ce,
    Logic jshift,
    Logic jupdate, {
    super.name = 'ecp5_user_chain',
  }) : super(definitionName: 'RiverEcp5UserChain') {
    jtck = addInput('jtck', jtck);
    ce = addInput('ce', ce);
    jshift = addInput('jshift', jshift);
    jupdate = addInput('jupdate', jupdate);

    final held = Logic(name: 'held');
    Sequential(jtck, [held < mux(ce, Const(1), mux(jupdate, Const(0), held))]);
    harborSimPowerUp(jtck, [held], value: 0);

    addOutput('sel') <= ce | held;
    addOutput('capture') <= ce & ~jshift;
    addOutput('shift') <= ce & jshift;
    addOutput('update') <= jupdate;
  }
}
