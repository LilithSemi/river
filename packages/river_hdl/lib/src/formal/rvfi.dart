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
  final offBits = bytes.bitLength - 1;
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

  final order = Logic(name: 'rvfi_orderCount', width: 64);
  final intr = Logic(name: 'rvfi_intrNext');
  Sequential(clk, [
    If(
      reset,
      then: [order < 0, intr < 0],
      orElse: [
        If(retire, then: [order < order + 1]),
        If(
          commit & trap,
          then: [intr < 1],
          orElse: [
            If(retire, then: [intr < 0]),
          ],
        ),
      ],
    ),
  ]);

  final keep = retire & ~trap;
  Logic gate(Logic on, Logic value) =>
      mux<Logic>(on, value, Const(0, width: value.width));
  Logic laneMask(Logic log2, Logic addr) {
    Logic ones(int k) =>
        Const(((1 << (1 << k)) - 1) & ((1 << bytes) - 1), width: bytes);
    final mask = mux<Logic>(
      log2.eq(0),
      ones(0),
      mux<Logic>(log2.eq(1), ones(1), mux<Logic>(log2.eq(2), ones(2), ones(3))),
    );
    return mask << addr.slice(offBits - 1, 0);
  }

  Logic laneData(Logic data, Logic addr) =>
      data << [addr.slice(offBits - 1, 0), Const(0, width: 3)].concat();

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
    'rvfi_rd_addr': gate(keep & rd.seen, rd.addr),
    'rvfi_rd_wdata': gate(keep & rd.seen, rd.data),
    'rvfi_pc_rdata': pcRdata,
    'rvfi_pc_wdata': pcWdata,
    'rvfi_mem_addr': gate(
      keep & (read.seen | write.seen),
      memAddr & ~Const(bytes - 1, width: xlen),
    ),
    'rvfi_mem_rmask': gate(
      keep & read.seen,
      laneMask(_readLog2(insn, xlen), read.addr),
    ),
    'rvfi_mem_wmask': gate(keep & write.seen, laneMask(writeSize, write.addr)),
    'rvfi_mem_rdata': gate(keep & read.seen, laneData(read.data, read.addr)),
    'rvfi_mem_wdata': gate(keep & write.seen, laneData(writeValue, write.addr)),
  };
}
