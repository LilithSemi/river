import 'package:rohd/rohd.dart';

/// riscv-formal RVFI output names, slot 0 in the low bits.
abstract final class RvfiPort {
  static const names = [
    'rvfi_valid',
    'rvfi_order',
    'rvfi_insn',
    'rvfi_trap',
    'rvfi_halt',
    'rvfi_intr',
    'rvfi_mode',
    'rvfi_ixl',
    'rvfi_rs1_addr',
    'rvfi_rs2_addr',
    'rvfi_rs1_rdata',
    'rvfi_rs2_rdata',
    'rvfi_rd_addr',
    'rvfi_rd_wdata',
    'rvfi_pc_rdata',
    'rvfi_pc_wdata',
    'rvfi_mem_addr',
    'rvfi_mem_rmask',
    'rvfi_mem_wmask',
    'rvfi_mem_rdata',
    'rvfi_mem_wdata',
  ];

  static int width(String name, {required int nret, required int xlen}) =>
      nret *
      switch (name) {
        'rvfi_valid' || 'rvfi_trap' || 'rvfi_halt' || 'rvfi_intr' => 1,
        'rvfi_order' => 64,
        'rvfi_insn' => 32,
        'rvfi_mode' || 'rvfi_ixl' => 2,
        'rvfi_rs1_addr' || 'rvfi_rs2_addr' || 'rvfi_rd_addr' => 5,
        'rvfi_mem_rmask' || 'rvfi_mem_wmask' => xlen ~/ 8,
        _ => xlen,
      };
}

/// The log2 of the bytes that [insn] reads from memory. Only a load, an AMO
/// or a compressed load reads.
Logic _readLog2(Logic insn, int xlen) {
  final f3 = insn.slice(14, 12);
  final cf3 = insn.slice(15, 13);
  final quad = insn.slice(1, 0);
  final wideLog2 = mux<Logic>(
    cf3.eq(1),
    Const(3, width: 2),
    mux<Logic>(
      cf3.eq(3) & Const(xlen == 64 ? 1 : 0),
      Const(3, width: 2),
      Const(2, width: 2),
    ),
  );
  return mux<Logic>(quad.eq(3), f3.slice(1, 0), wideLog2);
}

Logic _gate(Logic on, Logic value) =>
    mux<Logic>(on, value, Const(0, width: value.width));

/// The byte lanes of an access of 2^[log2] bytes at [addr] in an aligned word.
Logic _laneMask(Logic log2, Logic addr, int xlen) {
  final bytes = xlen ~/ 8;
  final offBits = bytes.bitLength - 1;
  Logic ones(int k) =>
      Const(((1 << (1 << k)) - 1) & ((1 << bytes) - 1), width: bytes);
  final mask = mux<Logic>(
    log2.eq(0),
    ones(0),
    mux<Logic>(log2.eq(1), ones(1), mux<Logic>(log2.eq(2), ones(2), ones(3))),
  );
  return mask << addr.slice(offBits - 1, 0);
}

/// Moves [data] to the byte lanes of [addr] in an aligned word.
Logic _laneData(Logic data, Logic addr, int xlen) {
  final offBits = (xlen ~/ 8).bitLength - 1;
  return data << [addr.slice(offBits - 1, 0), Const(0, width: 3)].concat();
}

/// The order counter adds [step] at each [retire]. The intr flag goes high
/// after a [trapped] cycle and goes low at the next retire.
({Logic order, Logic intr}) _retireState(
  Logic clk,
  Logic reset, {
  required Logic retire,
  required Logic step,
  required Logic trapped,
}) {
  final order = Logic(name: 'rvfi_orderCount', width: 64);
  final intr = Logic(name: 'rvfi_intrNext');
  Sequential(clk, [
    If(
      reset,
      then: [order < 0, intr < 0],
      orElse: [
        If(retire, then: [order < order + step]),
        If(
          trapped,
          then: [intr < 1],
          orElse: [
            If(retire, then: [intr < 0]),
          ],
        ),
      ],
    ),
  ]);
  return (order: order, intr: intr);
}

/// Builds the RVFI trace of a core that retires one instruction at a time.
///
/// The trace keeps a copy of the integer registers, so the source values are
/// the values before the instruction. The copy takes each write to the
/// register file at the commit of its instruction, or at once when [seed] is
/// high. Memory fields use the aligned form: the address of the word, and
/// masks and data at their byte lanes in the word.
Map<String, Logic> rvfiTrace({
  required Logic clk,
  required Logic reset,
  required int xlen,
  required Logic commit,
  required Logic retire,
  required Logic trap,
  required Logic insn,
  required Logic mode,
  required Logic pcRdata,
  required Logic pcWdata,
  required Logic rs1Addr,
  required Logic rs2Addr,
  required Logic rdEn,
  required Logic rdAddr,
  required Logic rdData,
  required Logic readDone,
  required Logic readAddr,
  required Logic readData,
  required Logic writeDone,
  required Logic writeAddr,
  required Logic writeData,
  required Logic writeLog2,
  Logic? seed,
}) {
  final bytes = xlen ~/ 8;
  final seedIn = seed ?? Const(0);

  // Each source keeps its last value in the instruction, and a value in the
  // commit cycle goes in front of the kept one.
  ({Logic seen, Logic addr, Logic data}) hold(
    String name,
    Logic event,
    Logic addr,
    Logic data,
  ) {
    final seen = Logic(name: 'rvfi_${name}Seen');
    final keptAddr = Logic(name: 'rvfi_${name}Addr', width: addr.width);
    final keptData = Logic(name: 'rvfi_${name}Data', width: data.width);
    Sequential(clk, [
      If(
        reset | commit,
        then: [seen < 0, keptAddr < 0, keptData < 0],
        orElse: [
          If(event, then: [seen < 1, keptAddr < addr, keptData < data]),
        ],
      ),
    ]);
    return (
      seen: event | seen,
      addr: mux<Logic>(event, addr, keptAddr),
      data: mux<Logic>(event, data, keptData),
    );
  }

  final rdWrite = rdEn & rdAddr.neq(0);
  // A unit can hold the write of an instruction on the port after its
  // commit. That write is not a write of the next instruction.
  final stale = Logic(name: 'rvfi_rdStale');
  final staleAddr = Logic(name: 'rvfi_rdStaleAddr', width: 5);
  final staleData = Logic(name: 'rvfi_rdStaleData', width: xlen);
  final repeat = stale & rdWrite & rdAddr.eq(staleAddr) & rdData.eq(staleData);
  Sequential(clk, [
    If(
      reset,
      then: [stale < 0, staleAddr < 0, staleData < 0],
      orElse: [
        If(
          commit,
          then: [stale < rdWrite, staleAddr < rdAddr, staleData < rdData],
          orElse: [stale < repeat],
        ),
      ],
    ),
  ]);
  final rd = hold('rd', rdWrite & ~seedIn & ~repeat, rdAddr, rdData);
  final read = hold('read', readDone, readAddr, readData);
  final write = hold(
    'write',
    writeDone,
    writeAddr,
    [writeLog2.slice(1, 0), writeData].concat(),
  );

  final regs = [
    Const(0, width: xlen),
    for (var i = 1; i < 32; i++) Logic(name: 'rvfi_x$i', width: xlen),
  ];
  Sequential(clk, [
    If(
      reset,
      then: [for (var i = 1; i < 32; i++) regs[i] < 0],
      orElse: [
        for (var i = 1; i < 32; i++)
          If(
            (seedIn & rdWrite & rdAddr.eq(i)) |
                (commit & rd.seen & rd.addr.eq(i)),
            then: [regs[i] < mux<Logic>(seedIn, rdData, rd.data)],
          ),
      ],
    ),
  ]);
  Logic regAt(Logic addr, String name) {
    final out = Logic(name: name, width: xlen);
    Combinational([
      Case(addr, [
        for (var i = 0; i < 32; i++)
          CaseItem(Const(i, width: 5), [out < regs[i]]),
      ]),
    ]);
    return out;
  }

  final (:order, :intr) = _retireState(
    clk,
    reset,
    retire: retire,
    step: Const(1, width: 64),
    trapped: commit & trap,
  );

  final keep = retire & ~trap;
  Logic laneMask(Logic log2, Logic addr) => _laneMask(log2, addr, xlen);
  Logic laneData(Logic data, Logic addr) => _laneData(data, addr, xlen);

  final memAddr = mux<Logic>(write.seen, write.addr, read.addr);
  final writeValue = write.data.slice(xlen - 1, 0);
  final writeSize = write.data.slice(xlen + 1, xlen);

  return {
    'rvfi_valid': retire,
    'rvfi_order': order,
    'rvfi_insn': insn,
    'rvfi_trap': retire & trap,
    'rvfi_halt': Const(0),
    'rvfi_intr': retire & intr,
    'rvfi_mode': mode.slice(1, 0),
    'rvfi_ixl': Const(xlen == 64 ? 2 : 1, width: 2),
    'rvfi_rs1_addr': rs1Addr,
    'rvfi_rs2_addr': rs2Addr,
    'rvfi_rs1_rdata': regAt(rs1Addr, 'rvfi_rs1Value'),
    'rvfi_rs2_rdata': regAt(rs2Addr, 'rvfi_rs2Value'),
    'rvfi_rd_addr': _gate(keep & rd.seen, rd.addr),
    'rvfi_rd_wdata': _gate(keep & rd.seen, rd.data),
    'rvfi_pc_rdata': pcRdata,
    'rvfi_pc_wdata': pcWdata,
    'rvfi_mem_addr': _gate(
      keep & (read.seen | write.seen),
      memAddr & ~Const(bytes - 1, width: xlen),
    ),
    'rvfi_mem_rmask': _gate(
      keep & read.seen,
      laneMask(_readLog2(insn, xlen), read.addr),
    ),
    'rvfi_mem_wmask': _gate(keep & write.seen, laneMask(writeSize, write.addr)),
    'rvfi_mem_rdata': _gate(keep & read.seen, laneData(read.data, read.addr)),
    'rvfi_mem_wdata': _gate(
      keep & write.seen,
      laneData(writeValue, write.addr),
    ),
  };
}

/// An instruction that goes into reorder buffer entry [tag].
typedef RvfiAlloc = ({
  Logic valid,
  Logic tag,
  Logic insn,
  Logic pc,
  Logic rs1Addr,
  Logic rs2Addr,
});

/// The source values that an instruction reads when it issues.
typedef RvfiIssue = ({Logic valid, Logic tag, Logic rs1Data, Logic rs2Data});

/// The next PC of a control transfer, from its functional unit.
typedef RvfiJump = ({Logic valid, Logic tag, Logic pcWdata});

/// A memory access that completes. [log2] is the log2 of its byte count.
typedef RvfiMem = ({
  Logic valid,
  Logic tag,
  Logic store,
  Logic addr,
  Logic log2,
  Logic data,
});

/// A commit slot. [rdEn], [rdAddr] and [rdData] are its register file write.
typedef RvfiCommit = ({
  Logic valid,
  Logic tag,
  Logic trap,
  Logic pc,
  Logic rdEn,
  Logic rdAddr,
  Logic rdData,
});

/// Builds the RVFI trace of a reorder buffer that commits one instruction in
/// each slot of [commits]. Slot 0 is in the low bits of each output.
///
/// Each event writes its fields in an array that has one entry for each
/// reorder buffer entry, and each slot reads the entry that it commits. When
/// [redirect] is high, slot 0 goes to [redirectPc]. A [fault] is a trap that
/// has no entry. It uses slot 0 and has no instruction. Only slot 0 can be the
/// first instruction after a trap, so only slot 0 reports intr.
Map<String, Logic> rvfiTraceOutOfOrder({
  required Logic clk,
  required int xlen,
  required int depth,
  required Logic reset,
  required Logic mode,
  required List<RvfiAlloc> allocs,
  required List<RvfiIssue> issues,
  required List<RvfiJump> jumps,
  required List<RvfiMem> mems,
  required List<RvfiCommit> commits,
  required Logic redirect,
  required Logic redirectPc,
  required Logic fault,
  required Logic faultPc,
}) {
  final bytes = xlen ~/ 8;
  List<Logic> array(String name, int width) => [
    for (var i = 0; i < depth; i++)
      Logic(name: 'rvfi_${name}_$i', width: width),
  ];
  final insn = array('insn', 32);
  final pcWdata = array('pcWdata', xlen);
  final rs1Addr = array('rs1Addr', 5);
  final rs2Addr = array('rs2Addr', 5);
  final rs1Data = array('rs1Data', xlen);
  final rs2Data = array('rs2Data', xlen);
  final memAddr = array('memAddr', xlen);
  final rmask = array('memRmask', bytes);
  final wmask = array('memWmask', bytes);
  final rdata = array('memRdata', xlen);
  final wdata = array('memWdata', xlen);

  // Each port computes its values once, and each entry only selects them.
  final allocValues = [
    for (final a in allocs)
      () {
        final short = a.insn.slice(1, 0).neq(3);
        return (
          insn: mux<Logic>(short, a.insn.slice(15, 0).zeroExtend(32), a.insn),
          next:
              a.pc +
              mux<Logic>(short, Const(2, width: xlen), Const(4, width: xlen)),
        );
      }(),
  ];
  final aligned = ~Const(bytes - 1, width: xlen);
  final memValues = [
    for (final m in mems)
      (
        addr: m.addr & aligned,
        mask: _laneMask(m.log2, m.addr, xlen),
        data: _laneData(m.data, m.addr, xlen),
      ),
  ];
  Sequential(clk, [
    for (var i = 0; i < depth; i++) ...[
      for (var p = 0; p < allocs.length; p++)
        If(
          allocs[p].valid & allocs[p].tag.eq(i),
          then: [
            insn[i] < allocValues[p].insn,
            pcWdata[i] < allocValues[p].next,
            rs1Addr[i] < allocs[p].rs1Addr,
            rs2Addr[i] < allocs[p].rs2Addr,
            memAddr[i] < 0,
            rmask[i] < 0,
            wmask[i] < 0,
            rdata[i] < 0,
            wdata[i] < 0,
          ],
        ),
      for (final s in issues)
        If(
          s.valid & s.tag.eq(i),
          then: [rs1Data[i] < s.rs1Data, rs2Data[i] < s.rs2Data],
        ),
      for (final j in jumps)
        If(j.valid & j.tag.eq(i), then: [pcWdata[i] < j.pcWdata]),
      for (var p = 0; p < mems.length; p++)
        If(
          mems[p].valid & mems[p].tag.eq(i),
          then: [
            memAddr[i] < memValues[p].addr,
            If(
              mems[p].store,
              then: [
                wmask[i] < memValues[p].mask,
                wdata[i] < memValues[p].data,
              ],
              orElse: [
                rmask[i] < memValues[p].mask,
                rdata[i] < memValues[p].data,
              ],
            ),
          ],
        ),
    ],
  ]);

  // A balanced mux tree on the tag bits. The depth is a power of two.
  Logic at(List<Logic> entries, Logic tag) {
    var level = entries;
    for (var b = 0; level.length > 1; b++) {
      level = [
        for (var i = 0; i < level.length; i += 2)
          mux<Logic>(tag[b], level[i + 1], level[i]),
      ];
    }
    return level.first;
  }

  final fired = [
    for (var s = 0; s < commits.length; s++)
      s == 0 ? commits[0].valid | fault : commits[s].valid,
  ];
  final trapped = [
    for (var s = 0; s < commits.length; s++)
      (commits[s].valid & commits[s].trap) | (s == 0 ? fault : Const(0)),
  ];
  Logic count = Const(0, width: 64);
  Logic anyTrap = Const(0);
  for (var s = 0; s < commits.length; s++) {
    count = count + fired[s].zeroExtend(64);
    anyTrap = anyTrap | trapped[s];
  }
  final (:order, :intr) = _retireState(
    clk,
    reset,
    retire: fired.reduce((a, b) => a | b),
    step: count,
    trapped: anyTrap,
  );

  final slots = <Map<String, Logic>>[];
  for (var s = 0; s < commits.length; s++) {
    final c = commits[s];
    final e = c.valid;
    final keep = e & ~c.trap;
    final rdOn = e & c.rdEn & c.rdAddr.neq(0);
    final next = at(pcWdata, c.tag);
    slots.add({
      'rvfi_valid': fired[s],
      'rvfi_order': order + s,
      'rvfi_insn': _gate(e, at(insn, c.tag)),
      'rvfi_trap': trapped[s],
      'rvfi_halt': Const(0),
      'rvfi_intr': s == 0 ? fired[0] & intr : Const(0),
      'rvfi_mode': mode.slice(1, 0),
      'rvfi_ixl': Const(xlen == 64 ? 2 : 1, width: 2),
      'rvfi_rs1_addr': _gate(e, at(rs1Addr, c.tag)),
      'rvfi_rs2_addr': _gate(e, at(rs2Addr, c.tag)),
      'rvfi_rs1_rdata': _gate(e, at(rs1Data, c.tag)),
      'rvfi_rs2_rdata': _gate(e, at(rs2Data, c.tag)),
      'rvfi_rd_addr': _gate(rdOn, c.rdAddr),
      'rvfi_rd_wdata': _gate(rdOn, c.rdData),
      'rvfi_pc_rdata': _gate(
        fired[s],
        s == 0 ? mux<Logic>(fault, faultPc, c.pc) : c.pc,
      ),
      'rvfi_pc_wdata': _gate(
        fired[s],
        s == 0 ? mux<Logic>(redirect | fault, redirectPc, next) : next,
      ),
      'rvfi_mem_addr': _gate(keep, at(memAddr, c.tag)),
      'rvfi_mem_rmask': _gate(keep, at(rmask, c.tag)),
      'rvfi_mem_wmask': _gate(keep, at(wmask, c.tag)),
      'rvfi_mem_rdata': _gate(keep, at(rdata, c.tag)),
      'rvfi_mem_wdata': _gate(keep, at(wdata, c.tag)),
    });
  }
  return {
    for (final name in RvfiPort.names)
      name: [for (final slot in slots.reversed) slot[name]!].concat(),
  };
}
