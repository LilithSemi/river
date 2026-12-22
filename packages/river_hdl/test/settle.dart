import 'package:rohd/rohd.dart';

/// Waits one clock cycle after the commit that stops a test. An instruction
/// can write its register at the clock edge of its commit, so the register
/// file holds the value one cycle later.
Future<void> settleCommit(Logic clk) => clk.nextPosedge;
