import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/ex_stage.dart';
import 'package:river_hdl/src/core/inorder/hazard.dart';
import 'package:river_hdl/src/core/inorder/id_stage.dart';
import 'package:river_hdl/src/core/inorder/if_stage.dart';
import 'package:river_hdl/src/core/inorder/long_op.dart';
import 'package:river_hdl/src/core/inorder/mem_stage.dart';
import 'package:river_hdl/src/core/inorder/wb_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'port_model.dart';

const _mstatus = 0x300, _mie = 0x304, _mtvec = 0x305, _mscratch = 0x340;
const _mepc = 0x341;
const _handler = 0x400;
const _data = 0x600;
const _mmio = 0x700;
const _illegal = 0xffffffff;
const _mret = 0x30200073;
const _ecall = 0x00000073;

int _addi(int rd, int rs1, int imm) => iimm(imm, rs1, 0, rd);
int _ld(int rd, int rs1, int imm) => load(imm, rs1, 3, rd);
int _sd(int rs2, int rs1, int imm) => store(imm, rs2, rs1, 3);
int _csrrw(int rd, int c, int rs1) => csr(c, rs1, 1, rd);
int _csrrs(int rd, int c, int rs1) => csr(c, rs1, 2, rd);
int _csrrc(int rd, int c, int rs1) => csr(c, rs1, 3, rd);
int _amoaddD(int rd, int rs2, int rs1) => amo(0, rs2, rs1, 3, rd);
final _loop = jal(0, 0);

MicrocodeRom _rom() {
  final config = RiverCoreConfigV1.full(
    interrupts: [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
    ),
    clock: const HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(48000000),
    ),
  );
  return MicrocodeRom(
    config.isa,
    encodings: kMicroOpTable,
    slotRows: config.microcodeSlotRows,
    endInRow: config.microcodeEndInRow,
    stepBits: config.microcodeStepBits,
    aluBits: config.microcodeAluBits,
  );
}

/// IF, ID, the hazard unit, EX, MEM, WB, the long-op unit, a register file,
/// a CSR file and the commit of the core.
class _Top extends Module {
  late final InOrderIfStage ifs;
  late final InOrderIdStage id;
  late final InOrderExStage ex;
  late final InOrderMemStage mem;
  late final InOrderWbStage wb;
  late final InOrderHazard hz;
  late final InOrderLongOp lo;
  late final RiscVCsrFile csrs;
  late final Logic mode;
  late final DataPortInterface rd;

  _Top(
    Logic clk,
    Logic reset,
    DataPortInterface fetch,
    DataPortInterface dRead,
    DataPortInterface dWrite,
    Logic mtip,
    Logic haltReq,
    Logic resumeReq,
    MicrocodeRom rom,
  ) : super(name: 'top') {
    const mx = RiscVMxlen.rv64;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    mtip = addInput('mtip', mtip);
    haltReq = addInput('halt_req', haltReq);
    resumeReq = addInput('resume_req', resumeReq);
    DataPortInterface master(DataPortInterface p, String n, bool write) =>
        p.clone()..connectIO(
          this,
          p,
          outputTags: {DataPortGroup.control, if (write) DataPortGroup.data},
          inputTags: {if (!write) DataPortGroup.data, DataPortGroup.integrity},
          uniquify: (o) => '${n}_$o',
        );
    final fetchPort = master(fetch, 'fetch', false);
    final readPort = master(dRead, 'dread', false);
    final writePort = master(dWrite, 'dwrite', true);

    final stallId = Logic(name: 'stall_id');
    final flushId = Logic(name: 'flush_id');
    final holdEx = Logic(name: 'hold_ex');
    final flushEx = Logic(name: 'flush_ex');
    final flushMem = Logic(name: 'flush_mem');
    final bubbleWb = Logic(name: 'bubble_wb');
    final pcHold = Logic(name: 'pc_hold');
    final redirectGo = Logic(name: 'redirect_go');
    final fwd1 = Logic(name: 'fwd1', width: 2);
    final fwd2 = Logic(name: 'fwd2', width: 2);
    final loRedirect = Logic(name: 'lo_redirect');
    final loRedirectPc = Logic(name: 'lo_redirect_pc', width: 64);
    final exRedirectPc = Logic(name: 'ex_redirect_pc', width: 64);
    final memResult = Logic(name: 'mem_result', width: 64);
    final wbResult = Logic(name: 'wb_result', width: 64);
    final loadSize = Logic(name: 'load_size', width: 3);
    final drainReq = Logic(name: 'drain_req');
    final wbTrap = Logic(name: 'wb_trap');

    ifs = InOrderIfStage(
      clk,
      reset,
      Const(0, width: 64),
      fetchPort,
      redirectGo: redirectGo,
      redirectPc: exRedirectPc,
      trapTake: loRedirect,
      trapPc: loRedirectPc,
      pcHold: pcHold,
      fault: Const(0),
      accessFault: Const(0),
    );

    final idRs1 = DataPortInterface(64, 5);
    final idRs2 = DataPortInterface(64, 5);
    id = InOrderIdStage(
      clk,
      reset,
      microcode: rom,
      mxlen: mx,
      inValid: ifs.valid,
      pc: ifs.pc,
      instr: ifs.instr,
      isCompressed: ifs.isCompressed,
      predTaken: ifs.predTaken,
      predTarget: ifs.predTarget,
      fetchFault: ifs.fetchFault,
      fetchAccessFault: ifs.fetchAccessFault,
      fetchFaultTval: ifs.fetchFaultTval,
      stall: stallId,
      flush: flushId,
      rs1Read: idRs1,
      rs2Read: idRs2,
      regfileReadLatency: 0,
    );

    ex = InOrderExStage(
      clk,
      reset,
      mxlen: mx,
      stall: holdEx,
      flush: flushEx,
      inValid: id.valid,
      pc: id.pc,
      instr: id.instr,
      imm: id.imm,
      rd: id.rd,
      writesRd: id.writesRd,
      aluFunct: id.aluFunct,
      useImm: id.useImm,
      isBranch: id.isBranch,
      branchCond: id.branchCond,
      isJal: id.isJal,
      isJalr: id.isJalr,
      isAuipc: id.isAuipc,
      isLoad: id.isLoad,
      isStore: id.isStore,
      memSize: id.memSize,
      memUnsigned: id.memUnsigned,
      illegal: id.illegal,
      isCompressed: id.isCompressed,
      predTaken: id.predTaken,
      predTarget: id.predTarget,
      fetchFault: id.fetchFault,
      fetchAccessFault: id.fetchAccessFault,
      fetchFaultTval: id.fetchFaultTval,
      rs1Data: id.rs1Data,
      rs2Data: id.rs2Data,
      fwdRs1: fwd1,
      fwdRs2: fwd2,
      memResult: memResult,
      wbResult: wbResult,
      aluFuncts: id.aluFuncts,
    );
    exRedirectPc <= ex.redirectPc;

    final pMemR = DataPortInterface(64, 64);
    final pMemW = DataPortInterface(71, 64);
    mem = InOrderMemStage(
      clk,
      reset,
      pMemR,
      pMemW,
      mxlen: mx,
      exactMemoryReads: true,
      stall: holdEx,
      flush: flushMem,
      inValid: ex.valid,
      pc: ex.pc,
      instr: ex.instr,
      rd: ex.rd,
      writesRd: ex.writesRd,
      isLoad: ex.isLoad,
      isStore: ex.isStore,
      memSize: ex.memSize,
      memUnsigned: ex.memUnsigned,
      result: ex.result,
      memAddr: ex.memAddr,
      storeData: ex.storeData,
      misalignFault: ex.misalignFault,
      readAccessFault: Const(0),
      storeReady: Const(1),
      storePageFault: Const(0),
      storeAccessFault: Const(0),
      storeMmio: Const(0),
      olderTrap: wbTrap,
      drainReq: drainReq,
      busErrorAck: Const(0),
    );
    memResult <= mem.result;

    wb = InOrderWbStage(
      clk,
      reset,
      mxlen: mx,
      bubble: bubbleWb,
      inValid: mem.valid,
      pc: mem.pc,
      instr: mem.instr,
      rd: mem.rd,
      writesRd: mem.writesRd,
      result: mem.result,
      fault: mem.memFault,
      faultCause: mem.trapCause,
      faultTval: mem.trapTval,
    );
    wbResult <= wb.rdWriteData;
    wbTrap <= wb.trapReq;
    final pRd = DataPortInterface(64, 5);
    pRd.en <= wb.rdWriteEn;
    pRd.addr <= wb.rdWriteAddr;
    pRd.data <= wb.rdWriteData;

    final rs1 = DataPortInterface(64, 5);
    final rs2 = DataPortInterface(64, 5);
    rd = DataPortInterface(64, 5);
    RegisterFile(
      clk,
      reset,
      [wrapWriteForRegisterFile(rd)],
      [wrapReadForRegisterFile(rs1), wrapReadForRegisterFile(rs2)],
      numEntries: 32,
    );

    final microcodeRead = DataPortInterface(
      rom.mopWidth(mx),
      rom.mopIndexWidth(mx),
    );
    final mops = rom.encodedMops(mx);
    final raw = DataPortInterface(rom.mopWidth(mx), rom.mopIndexWidth(mx));
    raw.en <= microcodeRead.en;
    raw.addr <= microcodeRead.addr;
    RegisterFile<Logic>(
      clk,
      reset,
      [],
      [wrapReadForRegisterFile(raw)],
      numEntries: mops.length,
      resetValue: mops,
    );
    microcodeRead.data <= flop(clk, raw.data);
    microcodeRead.done <=
        microcodeRead.en & flop(clk, microcodeRead.en, reset: reset);
    microcodeRead.valid <= microcodeRead.done;

    mode = Logic(name: 'mode', width: 3);
    final csrRead = DataPortInterface(64, 12);
    final csrWrite = DataPortInterface(64, 12);
    final trapActive = Logic(name: 'trap_active');
    final trapIsM = Logic(name: 'trap_is_m');
    final trapPc = Logic(name: 'trap_pc', width: 64);
    final trapCauseVal = Logic(name: 'trap_cause_val', width: 64);
    final trapTval = Logic(name: 'trap_tval', width: 64);
    final retActive = Logic(name: 'ret_active');
    final retFromM = Logic(name: 'ret_from_m');
    csrs = RiscVCsrFile(
      clk,
      reset,
      mode,
      mxlen: mx,
      misa: mx.misa,
      hasSupervisor: true,
      hasUser: true,
      timerPending: mtip,
      trapActive: trapActive,
      trapTargetIsM: trapIsM,
      trapPc: trapPc,
      trapCauseVal: trapCauseVal,
      trapTval: trapTval,
      returnActive: retActive,
      returnFromM: retFromM,
      csrRead: csrRead,
      csrWrite: csrWrite,
    );

    final m = Const(PrivilegeMode.machine.id, width: 3);
    final isM = mode.eq(m);
    final irq = (csrs.mip & csrs.mie)[7] & (~isM | csrs.mstatus[3]);

    final resumeAt = Logic(name: 'resume_at', width: 64);
    lo = InOrderLongOp(
      clk,
      reset,
      microcode: rom,
      mxlen: mx,
      idValid: id.valid,
      idIsLongOp: id.isLongOp,
      idTrapTag: id.trapTag,
      idPc: id.pc,
      idIndex: id.index,
      idFields: id.fields,
      idTypes: id.instrTypeMap,
      idFetchFault: id.fetchFault,
      idFetchAccessFault: id.fetchAccessFault,
      idFetchFaultTval: id.fetchFaultTval,
      exValid: ex.valid,
      memValid: mem.valid,
      wbValid: wb.valid,
      sbEmpty: mem.sbEmpty,
      storesIdle: Const(1),
      wbTrapReq: wb.trapReq,
      wbTrapCause: wb.trapCause,
      wbTrapTval: wb.trapTval,
      wbTrapPc: wb.trapPc,
      currentMode: mode,
      pipeRs1Read: idRs1,
      pipeRs2Read: idRs2,
      pipeRdWrite: pRd,
      pipeMemRead: pMemR,
      pipeMemWrite: pMemW,
      pipeLoadSize: mem.readSize,
      rs1Read: rs1,
      rs2Read: rs2,
      rdWrite: rd,
      memRead: readPort,
      memWrite: writePort,
      microcodeRead: microcodeRead,
      csrRead: csrRead,
      csrWrite: csrWrite,
      mideleg: csrs.mideleg,
      medeleg: csrs.medeleg,
      mtvec: csrs.mtvec,
      stvec: csrs.stvec,
      mepc: csrs.mepc,
      sepc: csrs.sepc,
      interruptTake: irq,
      interruptCause: Const(7, width: 6),
      haltReq: haltReq,
      resumeReq: resumeReq,
      resumePc: resumeAt,
      frm: csrs.frm,
      hasSupervisor: true,
      hasUser: true,
      exactMemoryReads: true,
      microcodePrefetch: true,
    );
    resumeAt <= lo.dpc;
    loRedirect <= lo.redirect;
    loRedirectPc <= lo.redirectPc;
    loadSize <= lo.loadSize;
    drainReq <= lo.drainReq;
    addOutput('load_size', width: 3) <= loadSize;

    hz = InOrderHazard(
      idRs1: id.rs1,
      idRs2: id.rs2,
      idUsesRs1: id.usesRs1,
      idUsesRs2: id.usesRs2,
      exRd: ex.rd,
      exWrites: ex.writesRd,
      exIsLoad: ex.isLoad,
      memRd: mem.rd,
      memWrites: mem.writesRd,
      memAccessWait: mem.memAccessWait,
      memTrap: mem.memFault,
      wbRd: wb.rdWriteAddr,
      wbWrites: wb.rdWriteEn,
      longOpInId: lo.longOpInId,
      olderInFlight: lo.olderInFlight,
      redirect: ex.redirect,
    );
    stallId <= hz.stallId;
    flushId <= hz.flushIfId | lo.redirect;
    holdEx <= hz.holdEx;
    flushEx <= hz.flushEx;
    flushMem <= hz.flushMem;
    bubbleWb <= hz.bubbleWb;
    pcHold <= hz.pcHold;
    redirectGo <= hz.redirectGo;
    fwd1 <= hz.fwdRs1;
    fwd2 <= hz.fwdRs2;

    trapActive <= lo.done & lo.trap;
    trapIsM <= lo.nextMode.eq(m);
    trapPc <= lo.trapEpc;
    trapCauseVal <=
        (lo.trapInterrupt.zeroExtend(64) << 63) | lo.trapCause.zeroExtend(64);
    trapTval <= lo.trapTval;
    retActive <= lo.done & lo.isReturn;
    retFromM <= lo.returnLevel.eq(m);
    final retMode = mux<Logic>(
      retFromM,
      csrs.mstatus.slice(12, 11).zeroExtend(3),
      mux<Logic>(
        csrs.sstatus![8],
        Const(PrivilegeMode.supervisor.id, width: 3),
        Const(PrivilegeMode.user.id, width: 3),
      ),
    );
    Sequential(clk, [
      If(
        reset,
        then: [mode < m],
        orElse: [
          If(
            lo.done,
            then: [mode < mux<Logic>(lo.isReturn, retMode, lo.nextMode)],
          ),
        ],
      ),
    ]);
  }
}

class _Trap {
  final int epc, cause, tval;
  final bool interrupt;
  _Trap(this.epc, this.cause, this.interrupt, this.tval);
  @override
  String toString() =>
      'trap epc=0x${epc.toRadixString(16)} cause=$cause '
      'int=$interrupt tval=0x${tval.toRadixString(16)}';
}

/// Data memory with exact reads: the bytes at the address, at bit 0, for the
/// load size. A write applies its bytes in its done cycle.
class _DataMem {
  final DataPortInterface r, w;
  final Logic size;
  final int Function(int addr) readLatency, writeLatency;
  final bytes = <int, int>{};
  final reads = <int>[];
  var rBusy = false, rDone = false, rRem = 0, rAddr = 0, rSize = 0;
  var wBusy = false, wDone = false, wRem = 0, wAddr = 0;
  var wData = BigInt.zero;

  _DataMem(
    this.r,
    this.w,
    this.size, {
    required this.readLatency,
    required this.writeLatency,
  });

  BigInt value(int addr, int n) {
    var v = BigInt.zero;
    for (var i = n - 1; i >= 0; i--) {
      v = (v << 8) | BigInt.from(bytes[addr + i] ?? 0);
    }
    return v;
  }

  void put64(int addr, int v) {
    for (var i = 0; i < 8; i++) {
      bytes[addr + i] = (v >> (8 * i)) & 0xff;
    }
  }

  void respond() {
    rDone = false;
    if (rBusy) {
      rRem--;
      rDone = rRem == 0;
    }
    r.done.put(rDone ? 1 : 0);
    r.valid.put(rDone ? 1 : 0);
    r.data.put(
      rDone
          ? value(rAddr, 1 << rSize)
          : BigInt.parse('a5c3a5c3a5c3a5c3', radix: 16),
    );
    wDone = false;
    if (wBusy) {
      wRem--;
      wDone = wRem == 0;
    }
    if (wDone) {
      final n = (wData >> 64).toInt() & 0x7f;
      for (var i = 0; i < n; i++) {
        bytes[wAddr + i] = ((wData >> (8 * i)) & BigInt.from(0xff)).toInt();
      }
    }
    w.done.put(wDone ? 1 : 0);
    w.valid.put(wDone ? 1 : 0);
  }

  void sample(int cycle) {
    if (rDone) {
      rBusy = false;
    } else if (rBusy) {
      expect(r.en.value.toBool(), isTrue, reason: 'read en dropped @$cycle');
      expect(r.addr.value.toInt(), rAddr, reason: 'read addr moved @$cycle');
    } else if (r.en.value.toBool()) {
      rAddr = r.addr.value.toInt();
      rSize = size.value.toInt();
      reads.add(rAddr);
      rBusy = true;
      rRem = readLatency(rAddr);
    }
    if (wDone) {
      wBusy = false;
    } else if (wBusy) {
      expect(w.en.value.toBool(), isTrue, reason: 'write en dropped @$cycle');
    } else if (w.en.value.toBool()) {
      wAddr = w.addr.value.toInt();
      wData = w.data.value.toBigInt();
      wBusy = true;
      wRem = writeLatency(wAddr);
    }
  }
}

int _one(int _) => 1;

class _Rig {
  final _code = <int, int>{};
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final mtip = Logic();
  final haltReq = Logic();
  final resumeReq = Logic();
  final fetch = DataPortInterface(64, 64);
  final dRead = DataPortInterface(64, 64);
  final dWrite = DataPortInterface(71, 64);
  late final _Top top;
  late final PortModel fetchModel;
  late final _DataMem dmem;

  final regs = <int, BigInt>{};
  final retired = <int>[];
  final traps = <_Trap>[];
  final grants = <int>[];
  final grantCycles = <int>[];
  final retireCycles = <int, int>{};
  final commitCycles = <int>[];
  var cycle = 0;
  var grantWas = false;

  /// Called after the outputs settle in each cycle.
  void Function(_Rig)? hook;

  _Rig(
    Map<int, int> program,
    MicrocodeRom rom, {
    int Function(int addr) readLatency = _one,
    int Function(int addr) writeLatency = _one,
  }) {
    _code.addAll(program);
    top = _Top(clk, reset, fetch, dRead, dWrite, mtip, haltReq, resumeReq, rom);
    fetchModel = PortModel(
      fetch,
      latency: _one,
      fault: (_) => false,
      readData: (a) => BigInt.from(_word(a & ~7)).toUnsigned(64),
    );
    dmem = _DataMem(
      dRead,
      dWrite,
      top.output('load_size'),
      readLatency: readLatency,
      writeLatency: writeLatency,
    );
  }

  int _half(int addr) {
    final w = _code[addr & ~3];
    if (w == null) return 0x0001;
    return (addr & 2) == 0 ? w & 0xffff : (w >> 16) & 0xffff;
  }

  int _word(int addr) {
    var w = 0;
    for (var h = 3; h >= 0; h--) {
      w = (w << 16) | _half(addr + 2 * h);
    }
    return w;
  }

  bool b(Logic l) => l.value.toBool();
  int v(Logic l) => l.value.toInt();
  BigInt big(Logic l) => l.value.toBigInt();

  Future<void> start() async {
    for (final l in [
      fetch.done,
      fetch.valid,
      fetch.data,
      dRead.done,
      dRead.valid,
      dRead.data,
      dWrite.done,
      dWrite.valid,
      mtip,
      haltReq,
      resumeReq,
    ]) {
      l.inject(0);
    }
    reset.inject(1);
    await top.build();
    Simulator.setMaxSimTime(100000000);
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    reset.put(0);
  }

  Future<void> stop() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  }

  /// Runs until [until] is true or [max] cycles pass.
  Future<void> run({required bool Function() until, int max = 2000}) async {
    final lo = top.lo;
    for (var i = 0; i < max && !until(); i++) {
      fetchModel.respond();
      dmem.respond();
      fetchModel.sample();
      dmem.sample(cycle);

      if (b(top.rd.en) && v(top.rd.addr) != 0) {
        regs[v(top.rd.addr)] = big(top.rd.data);
      }
      if (b(top.wb.retire)) {
        retired.add(v(top.wb.retirePc));
        retireCycles[v(top.wb.retirePc)] = cycle;
      }
      final grant = b(lo.grant);
      if (grant && !grantWas) {
        grants.add(v(top.id.pc));
        grantCycles.add(cycle);
      }
      grantWas = grant;
      if (b(lo.done)) {
        commitCycles.add(cycle);
        // Every trap entry and every long op commit sees an empty pipeline
        // and an empty store buffer with no write in flight.
        expect(b(top.mem.sbEmpty), isTrue, reason: 'store queued @$cycle');
        expect(dmem.wBusy && !dmem.wDone, isFalse, reason: 'write @$cycle');
        expect(
          b(top.ex.valid) || b(top.mem.valid) || b(top.wb.valid),
          isFalse,
          reason: 'older op in flight @$cycle',
        );
        if (b(lo.trap)) {
          // An interrupt is never taken while the engine holds the ports.
          if (b(lo.trapInterrupt)) {
            expect(grant, isFalse, reason: 'interrupt in grant @$cycle');
          }
          traps.add(
            _Trap(
              v(lo.trapEpc),
              v(lo.trapCause),
              b(lo.trapInterrupt),
              v(lo.trapTval),
            ),
          );
        } else {
          retired.add(v(lo.trapEpc));
          retireCycles[v(lo.trapEpc)] = cycle;
        }
      }
      hook?.call(this);
      fetchModel.tick();
      cycle++;
      await clk.nextNegedge;
    }
  }

  BigInt reg(int r) => regs[r] ?? BigInt.zero;
  int csrValue(Logic l) => l.value.toBigInt().toUnsigned(64).toInt();
}

Map<int, int> _prog(List<int> instrs, {int at = 0}) {
  final m = <int, int>{};
  var pc = at;
  for (final i in instrs) {
    m[pc] = i;
    pc += 4;
  }
  return m;
}

/// Sets mtvec to the handler. The handler writes 0x77 to x31 and loops.
final _setup = [_addi(30, 0, _handler), _csrrw(0, _mtvec, 30)];
final _handlerCode = _prog([_addi(31, 0, 0x77), _loop], at: _handler);

void main() {
  final rom = _rom();

  tearDown(() async {
    await Simulator.reset();
  });

  test('emits SystemVerilog', () async {
    final rig = _Rig(_prog([_loop]), rom);
    await rig.top.build();
    final sv = SynthBuilder(rig.top.lo, SystemVerilogSynthesizer())
        .synthesisResults
        .expand((r) => r.toSynthFileContents())
        .map((r) => r.contents)
        .join('\n');
    expect(sv, contains('module InOrderLongOp'));
    // The port select and the engine enable are the same flop.
    expect(sv, contains('assign grant = sel_r;'));
  });

  test('csrrw waits for older ops, then reads and writes the CSR', () async {
    final p = _prog([
      ..._setup,
      _addi(9, 0, 0x33),
      _csrrw(0, _mscratch, 9),
      _addi(10, 0, _data),
      _addi(6, 0, 0x55),
      _ld(7, 10, 0),
      _csrrw(5, _mscratch, 6),
      _addi(8, 5, 1),
      _loop,
    ])..addAll(_handlerCode);
    final rig = _Rig(p, rom, readLatency: (_) => 6);
    rig.dmem.put64(_data, 0x1234);
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(8));
    await rig.run(until: () => false, max: 5);

    expect(rig.reg(5), BigInt.from(0x33));
    expect(rig.reg(7), BigInt.from(0x1234));
    expect(rig.reg(8), BigInt.from(0x34));
    expect(rig.csrValue(rig.top.csrs.mscratch), 0x55);
    // The csrrw at 0x1c starts after the slow load at 0x18 retires.
    final g = rig.grants.indexOf(0x1c);
    expect(g, isNot(-1));
    expect(rig.grantCycles[g], greaterThan(rig.retireCycles[0x18]!));
    expect(rig.traps, isEmpty);
    expect(rig.retired.where((pc) => pc == 0x1c).length, 1);
    await rig.stop();
  });

  test('amoadd.d between two loads gives the right values', () async {
    final p = _prog([
      ..._setup,
      _addi(10, 0, _data),
      _addi(11, 0, 5),
      _ld(20, 10, 0),
      _amoaddD(21, 11, 10),
      _ld(22, 10, 0),
      _addi(23, 0, 1),
      _loop,
    ])..addAll(_handlerCode);
    final rig = _Rig(p, rom, readLatency: (_) => 2, writeLatency: (_) => 3);
    rig.dmem.put64(_data, 100);
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(23));
    await rig.run(until: () => false, max: 5);

    expect(rig.reg(20), BigInt.from(100));
    expect(rig.reg(21), BigInt.from(100));
    expect(rig.reg(22), BigInt.from(105));
    expect(rig.dmem.value(_data, 8), BigInt.from(105));
    expect(rig.traps, isEmpty);
    await rig.stop();
  });

  test('a misaligned load traps from WB with mepc, mcause and mtval', () async {
    final p = _prog([
      ..._setup,
      _addi(10, 0, _data),
      _ld(7, 10, 3),
      _addi(8, 0, 1),
      _loop,
    ])..addAll(_handlerCode);
    final rig = _Rig(p, rom);
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(31));
    await rig.run(until: () => false, max: 5);

    expect(rig.traps.length, 1);
    expect(rig.csrValue(rig.top.csrs.mepc), 0xc);
    expect(rig.csrValue(rig.top.csrs.mcause), 4);
    expect(rig.csrValue(rig.top.csrs.mtval), _data + 3);
    expect(rig.regs.containsKey(7), isFalse);
    expect(rig.regs.containsKey(8), isFalse);
    expect(rig.reg(31), BigInt.from(0x77));
    await rig.stop();
  });

  test(
    'an illegal op traps from ID and the load behind it never issues',
    () async {
      final p = _prog([
        ..._setup,
        _addi(16, 0, _mmio),
        _addi(10, 0, _data),
        _ld(5, 10, 0),
        _illegal,
        _ld(9, 16, 0),
        _addi(8, 0, 1),
        _loop,
      ])..addAll(_handlerCode);
      final rig = _Rig(p, rom, readLatency: (_) => 4);
      await rig.start();
      await rig.run(until: () => rig.regs.containsKey(31));
      await rig.run(until: () => false, max: 10);

      expect(rig.dmem.reads, isNot(contains(_mmio)));
      expect(rig.traps.length, 1);
      expect(rig.traps.single.cause, 2);
      expect(rig.csrValue(rig.top.csrs.mepc), 0x14);
      expect(rig.csrValue(rig.top.csrs.mcause), 2);
      expect(rig.csrValue(rig.top.csrs.mtval), 0);
      expect(rig.retired, contains(0x10));
      expect(rig.regs.containsKey(9), isFalse);
      expect(rig.regs.containsKey(8), isFalse);
      await rig.stop();
    },
  );

  test('a trap and an mret wait for the queued stores', () async {
    final p =
        _prog([
            ..._setup,
            _addi(10, 0, _data),
            _addi(11, 0, 0x11),
            _addi(12, 0, 0x22),
            _addi(13, 0, 0x60),
            _csrrw(0, _mepc, 13),
            _sd(11, 10, 0),
            _sd(12, 10, 8),
            _mret,
          ])
          ..addAll(
            _prog([
              _sd(12, 10, 16),
              _sd(11, 10, 24),
              _illegal,
              _addi(8, 0, 1),
            ], at: 0x60),
          )
          ..addAll(_handlerCode);
    final rig = _Rig(p, rom, writeLatency: (_) => 12);
    final atMret = <BigInt>[];
    final atTrap = <BigInt>[];
    rig.hook = (r) {
      if (r.b(r.top.lo.done) && r.b(r.top.lo.isReturn)) {
        atMret.add(r.dmem.value(_data + 8, 8));
      }
      if (r.b(r.top.lo.done) && r.b(r.top.lo.trap)) {
        atTrap.add(r.dmem.value(_data + 24, 8));
      }
    };
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(31), max: 3000);
    await rig.run(until: () => false, max: 5);

    expect(rig.traps.length, 1);
    expect(rig.traps.single.epc, 0x68);
    expect(rig.dmem.value(_data, 8), BigInt.from(0x11));
    expect(rig.dmem.value(_data + 8, 8), BigInt.from(0x22));
    expect(rig.dmem.value(_data + 16, 8), BigInt.from(0x22));
    expect(rig.dmem.value(_data + 24, 8), BigInt.from(0x11));
    expect(rig.retired, contains(0x24));
    expect(rig.regs.containsKey(8), isFalse);
    // The last store before the mret and before the trap is in memory when
    // each one commits.
    expect(atMret, [BigInt.from(0x22)]);
    expect(atTrap, [BigInt.from(0x11)]);
    await rig.stop();
  });

  test(
    'an interrupt is taken between instructions, not during an AMO',
    () async {
      final p = _prog([
        ..._setup,
        _addi(10, 0, _data),
        _addi(11, 0, 5),
        _addi(13, 0, 0x80),
        _csrrs(0, _mie, 13),
        _addi(13, 0, 8),
        _csrrs(0, _mstatus, 13),
        _amoaddD(14, 11, 10),
        _addi(15, 0, 1),
        _addi(16, 0, 2),
        _loop,
      ])..addAll(_handlerCode);
      final rig = _Rig(p, rom, readLatency: (_) => 3, writeLatency: (_) => 4);
      rig.dmem.put64(_data, 100);
      var raised = false;
      rig.hook = (r) {
        if (!raised && r.b(r.top.lo.grant) && r.v(r.top.id.pc) == 0x20) {
          raised = true;
          r.mtip.put(1);
        }
      };
      await rig.start();
      await rig.run(until: () => rig.regs.containsKey(31));
      await rig.run(until: () => false, max: 5);

      expect(raised, isTrue);
      expect(rig.traps.length, 1);
      final t = rig.traps.single;
      expect(t.interrupt, isTrue);
      expect(t.cause, 7);
      expect(t.epc, 0x24);
      expect(rig.csrValue(rig.top.csrs.mepc), 0x24);
      expect(
        rig.top.csrs.mcause.value.toBigInt(),
        (BigInt.one << 63) | BigInt.from(7),
      );
      expect(rig.dmem.value(_data, 8), BigInt.from(105));
      expect(rig.reg(14), BigInt.from(100));
      expect(rig.regs.containsKey(15), isFalse);
      expect(rig.retired.where((pc) => pc == 0x20).length, 1);
      await rig.stop();
    },
  );

  test('a debug halt drains, halts at the next pc and resumes', () async {
    final body = [for (var r = 1; r <= 12; r++) _addi(r, r - 1, 1)];
    final p = _prog([
      ..._setup,
      ...body.sublist(0, 6),
      _csrrs(20, _mstatus, 0),
      ...body.sublist(6),
      _loop,
    ])..addAll(_handlerCode);
    final rig = _Rig(p, rom, readLatency: (_) => 2);
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(3));
    rig.haltReq.put(1);
    await rig.run(until: () => rig.b(rig.top.lo.halted), max: 200);
    rig.haltReq.put(0);
    expect(rig.b(rig.top.lo.halted), isTrue);
    final dpc = rig.v(rig.top.lo.dpc);
    final before = [...rig.retired];
    await rig.run(until: () => false, max: 30);
    expect(rig.retired, before, reason: 'nothing retires while halted');
    expect(dpc, greaterThan(0x8));
    // Everything before dpc retired, in order, and nothing at or after it.
    expect(before.last + 4, dpc);
    expect(before.where((pc) => pc >= dpc), isEmpty);

    rig.resumeReq.put(1);
    await rig.run(until: () => false, max: 1);
    rig.resumeReq.put(0);
    await rig.run(until: () => rig.regs.containsKey(12));
    await rig.run(until: () => false, max: 5);
    expect(rig.b(rig.top.lo.halted), isFalse);
    for (var r = 1; r <= 12; r++) {
      expect(rig.reg(r), BigInt.from(r), reason: 'x$r');
    }
    final pcs = [for (var pc = 0; pc < 0x3c; pc += 4) pc];
    expect(rig.retired.where((pc) => pc < 0x3c), pcs);
    expect(rig.traps, isEmpty);
    await rig.stop();
  });

  test('mret restores the mode and the pc', () async {
    final p =
        _prog([
            ..._setup,
            _addi(13, 0, 0x100),
            _csrrw(0, _mepc, 13),
            _lui(0x2, 14),
            _addi(14, 14, -0x800),
            _csrrc(0, _mstatus, 14),
            _mret,
            _addi(8, 0, 1),
          ])
          ..addAll(_prog([_addi(20, 0, 9), _ecall], at: 0x100))
          ..addAll(_handlerCode);
    final rig = _Rig(p, rom);
    var userSeen = false;
    rig.hook = (r) {
      if (r.v(r.top.mode) == PrivilegeMode.user.id) userSeen = true;
    };
    await rig.start();
    await rig.run(until: () => rig.regs.containsKey(31));
    await rig.run(until: () => false, max: 5);

    expect(userSeen, isTrue);
    expect(rig.reg(20), BigInt.from(9));
    expect(rig.regs.containsKey(8), isFalse);
    expect(rig.traps.length, 1);
    expect(rig.traps.single.cause, 8);
    expect(rig.csrValue(rig.top.csrs.mepc), 0x104);
    expect(rig.v(rig.top.mode), PrivilegeMode.machine.id);
    // MPP holds U after the trap from U-mode.
    expect((rig.csrValue(rig.top.csrs.mstatus) >> 11) & 3, 0);
    await rig.stop();
  });
}

int _lui(int imm20, int rd) => lui(imm20, rd);
