import 'package:rohd/rohd.dart';

/// Holds a core in reset for `debug_reset`. The reset starts in the cycle
/// after the data bus is idle while `debug_reset` is high.
class RiverDebugResetHold {
  /// Drive this high when the bus has no request out and no posted write.
  final idle = Logic(name: 'debug_reset_idle');

  /// High while the core is in the debug reset.
  final held = Logic(name: 'debug_reset_held');

  /// `reset` or [held].
  late final Logic hartReset;

  /// High until the core flops take the debug reset.
  late final Logic block;

  /// Set [lateReset] when the core flops take a copy of the reset that is
  /// one cycle late.
  RiverDebugResetHold(
    Logic clk,
    Logic reset,
    Logic debugReset, {
    bool lateReset = false,
  }) {
    Sequential(clk, reset: reset, [held < debugReset & (held | idle)]);
    hartReset = (reset | held).named('hart_reset');
    var blocked = debugReset | held;
    if (lateReset) blocked |= flop(clk, held, reset: reset);
    block = blocked.named('debug_reset_block');
  }

  /// The bus strobe. A request that has not [started] waits while [block]
  /// is high.
  Logic gate(Logic stb, Logic started) =>
      (stb & (started | ~block)).named('busStb');
}
