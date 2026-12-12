import 'package:rohd/rohd.dart';

/// Samples performance events and their selectors on the same edge.
///
/// Selection after the registers keeps cache-event paths out of the selector
/// mux while retaining the one-cycle delay of a registered selected event.
class RiverHpmEventPipeline extends Module {
  final int eventWidth;

  Logic count(int index) => output('count$index');

  RiverHpmEventPipeline(
    Logic clk,
    Logic reset, {
    required Map<int, Logic> events,
    required List<Logic> selectors,
    super.name = 'hpm_event_pipeline',
  }) : eventWidth = events.values.fold(
         1,
         (width, event) => event.width > width ? event.width : width,
       ) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final held = <int, Logic>{};
    for (final entry in events.entries) {
      if (entry.key < 0 ||
          selectors.any((s) => entry.key.bitLength > s.width)) {
        throw ArgumentError('Event code does not fit the selector');
      }
      final event = addInput(
        'event${entry.key}',
        entry.value,
        width: entry.value.width,
      );
      held[entry.key] = flop(clk, event, reset: reset);
    }
    for (var i = 0; i < selectors.length; i++) {
      final selector = addInput(
        'selector$i',
        selectors[i],
        width: selectors[i].width,
      );
      Logic selectedCount = Const(0, width: eventWidth);
      for (final entry in held.entries) {
        final selected = flop(
          clk,
          selector.eq(Const(entry.key, width: selector.width)),
          reset: reset,
        );
        selectedCount =
            selectedCount |
            mux<Logic>(
              selected,
              entry.value.zeroExtend(eventWidth),
              Const(0, width: eventWidth),
            );
      }
      addOutput('count$i', width: eventWidth) <= selectedCount;
    }
  }
}
