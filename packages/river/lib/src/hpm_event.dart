/// Events that a performance counter can count.
///
/// Software selects an event by writing its [selector] to the matching
/// mhpmevent CSR. Selector 0 stops the counter, which is the reset state.
///
/// The counters answer where the cycles go. River is in-order and fully
/// microcoded, so a high cycles per instruction can come from the memory
/// system or from the sequencer, and these events separate the two. An example
/// read of a slow workload:
///
/// ```
/// mhpmevent3 = 3   icacheMiss
/// mhpmevent4 = 5   dcacheMiss
/// mhpmevent5 = 7   decodeCycle
/// mhpmevent6 = 8   executeCycle
/// ```
enum RiscVHpmEvent {
  /// The counter does not advance.
  none(0),

  /// Cycles where the front end waits for an instruction.
  fetchStallCycle(1),

  /// Instruction cache lookups.
  icacheAccess(2),

  /// Instruction cache lookups that did not hit.
  icacheMiss(3),

  /// Data cache lookups.
  dcacheAccess(4),

  /// Data cache lookups that did not hit.
  dcacheMiss(5),

  /// Cycles where a load or a store waits for the bus.
  memoryStallCycle(6),

  /// Cycles the decoder spends to find an instruction in the microcode ROM.
  decodeCycle(7),

  /// Cycles the sequencer spends to run the microcode of an instruction.
  executeCycle(8),

  /// Branches and jumps that changed the program counter.
  branchTaken(9),

  /// Traps taken, which includes interrupts.
  trapTaken(10);

  const RiscVHpmEvent(this.selector);

  /// The value software writes to an mhpmevent CSR to select this event.
  final int selector;

  /// The event with this [selector], or null when no event uses it.
  static RiscVHpmEvent? find(int selector) {
    for (final event in RiscVHpmEvent.values) {
      if (event.selector == selector) return event;
    }
    return null;
  }

  /// The number of bits that hold a selector.
  static int get selectorWidth => 8;
}
