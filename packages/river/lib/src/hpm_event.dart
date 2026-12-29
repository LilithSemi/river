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
  trapTaken(10),

  /// Cycles where ID waits for a result that EX gives only in MEM, from a
  /// load or a multiply.
  loadUseStall(11),

  /// Cycles where the access of the op in MEM is not complete.
  memoryWaitCycle(12),

  /// Cycles where ID gets no op from IF and does not stall.
  fetchBubbleCycle(13),

  /// Conditional branches that EX sends to a new pc.
  branchRedirect(14),

  /// jal and jalr that EX sends to a new pc.
  jumpRedirect(15),

  /// Cycles of the long-op unit for a multiply or a divide.
  longOpMulDivCycle(16),

  /// Cycles of the long-op unit for a CSR access.
  longOpCsrCycle(17),

  /// Cycles of the long-op unit for an atomic.
  longOpAmoCycle(18),

  /// Cycles of the long-op unit for a floating-point op.
  longOpFpCycle(19),

  /// Cycles of the long-op unit for a trap or an interrupt.
  longOpTrapCycle(20),

  /// Cycles of the long-op unit for all other ops.
  longOpOtherCycle(21),

  /// Cycles where a store waits in MEM because the store buffer is full.
  storeBufferFullCycle(22),

  /// Load-use or mul-use stalls where the only use is the data of a store.
  loadUseStoreDataStall(23),

  /// Cycles where a divide holds EX.
  divBusyCycle(24);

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
