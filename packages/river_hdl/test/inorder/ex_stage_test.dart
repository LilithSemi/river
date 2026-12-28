import 'dart:async';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/ex_stage.dart';
import 'package:river_hdl/src/core/inorder/id_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';
import 'ex_reference.dart';

/// One operation that goes into EX, with the reference model results.
class _Op {
  bool valid = true;
  int pc = 0, instr = 0, imm = 0, rd = 0, funct = 0, cond = 0, size = 0;
  bool writes = false, useImm = false, branch = false, jal = false;
  bool jalr = false, auipc = false, load = false, store = false;
  bool unsigned = false, illegal = false, comp = false, predTaken = false;
  bool fault = false, access = false;
  int predTarget = 0, tval = 0, rs1Data = 0, rs2Data = 0;
  int fwd1 = 0, fwd2 = 0, memResult = 0, wbResult = 0;
}

/// The values that EX must show for an operation in it.
class _Want {
  final _Op op;
  final int src1, src2;
  final bool misalignedLoads;
  _Want(this.op, this.src1, this.src2, this.misalignedLoads);

  int get b => op.useImm ? op.imm : src2;
  int get link => op.pc + (op.comp ? 2 : 4);
  int get addr => src1 + op.imm;
  bool get taken =>
      op.jal || op.jalr || (op.branch && condRef[op.cond]!(src1, b));
  int get target => op.jalr ? addr & ~1 : op.pc + op.imm;
  int get result {
    if (op.jal || op.jalr) return link;
    final f = aluRef[RiscVAluFunct.values[op.funct]];
    return f == null ? 0 : f(src1, b);
  }

  bool get redirect =>
      op.valid &&
      (op.jalr || taken != op.predTaken || (taken && target != op.predTarget));
  int get redirectPc => taken ? target : link;
  bool get misalign {
    final mask = (1 << op.size) - 1;
    final odd = addr & mask != 0;
    return op.valid && odd && (op.store || (op.load && !misalignedLoads));
  }
}

var _running = false;

class _Rig {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final stall = Logic(name: 'stall_in');
  final flush = Logic(name: 'flush_in');
  final valid = Logic(name: 'valid_in');
  final pc = Logic(name: 'pc_in', width: 64);
  final instr = Logic(name: 'instr_in', width: 32);
  final imm = Logic(name: 'imm_in', width: 64);
  final rd = Logic(name: 'rd_in', width: 5);
  final writes = Logic(name: 'writes_in');
  final funct = Logic(name: 'funct_in', width: 7);
  final useImm = Logic(name: 'use_imm_in');
  final branch = Logic(name: 'branch_in');
  final cond = Logic(name: 'cond_in', width: 3);
  final jal = Logic(name: 'jal_in');
  final jalr = Logic(name: 'jalr_in');
  final auipc = Logic(name: 'auipc_in');
  final load = Logic(name: 'load_in');
  final store = Logic(name: 'store_in');
  final size = Logic(name: 'size_in', width: 2);
  final unsigned = Logic(name: 'unsigned_in');
  final illegal = Logic(name: 'illegal_in');
  final comp = Logic(name: 'comp_in');
  final predTaken = Logic(name: 'pred_taken_in');
  final predTarget = Logic(name: 'pred_target_in', width: 64);
  final fault = Logic(name: 'fault_in');
  final access = Logic(name: 'access_in');
  final tval = Logic(name: 'tval_in', width: 64);
  final rs1Data = Logic(name: 'rs1_data_in', width: 64);
  final rs2Data = Logic(name: 'rs2_data_in', width: 64);
  final fwd1 = Logic(name: 'fwd1_in', width: 2);
  final fwd2 = Logic(name: 'fwd2_in', width: 2);
  final memResult = Logic(name: 'mem_result_in', width: 64);
  final wbResult = Logic(name: 'wb_result_in', width: 64);
  final bool misalignedLoads;
  late final InOrderExStage ex;

  _Rig({this.misalignedLoads = false}) {
    ex = InOrderExStage(
      clk,
      reset,
      mxlen: RiscVMxlen.rv64,
      stall: stall,
      flush: flush,
      inValid: valid,
      pc: pc,
      instr: instr,
      imm: imm,
      rd: rd,
      writesRd: writes,
      aluFunct: funct,
      useImm: useImm,
      isBranch: branch,
      branchCond: cond,
      isJal: jal,
      isJalr: jalr,
      isAuipc: auipc,
      isLoad: load,
      isStore: store,
      memSize: size,
      memUnsigned: unsigned,
      illegal: illegal,
      isCompressed: comp,
      predTaken: predTaken,
      predTarget: predTarget,
      fetchFault: fault,
      fetchAccessFault: access,
      fetchFaultTval: tval,
      rs1Data: rs1Data,
      rs2Data: rs2Data,
      fwdRs1: fwd1,
      fwdRs2: fwd2,
      memResult: memResult,
      wbResult: wbResult,
      misalignedLoads: misalignedLoads,
    );
  }

  Future<void> start() async {
    await ex.build();
    stall.put(0);
    flush.put(0);
    feed(_Op()..valid = false);
    reset.put(1);
    Simulator.setMaxSimTime(100000000);
    _running = true;
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    reset.put(0);
  }

  void feed(_Op o) {
    void b(Logic l, bool v) => l.put(v ? 1 : 0);
    b(valid, o.valid);
    pc.put(u64(o.pc));
    instr.put(o.instr);
    imm.put(u64(o.imm));
    rd.put(o.rd);
    b(writes, o.writes);
    funct.put(o.funct);
    b(useImm, o.useImm);
    b(branch, o.branch);
    cond.put(o.cond);
    b(jal, o.jal);
    b(jalr, o.jalr);
    b(auipc, o.auipc);
    b(load, o.load);
    b(store, o.store);
    size.put(o.size);
    b(unsigned, o.unsigned);
    b(illegal, o.illegal);
    b(comp, o.comp);
    b(predTaken, o.predTaken);
    predTarget.put(u64(o.predTarget));
    b(fault, o.fault);
    b(access, o.access);
    tval.put(u64(o.tval));
    rs1Data.put(u64(o.rs1Data));
    rs2Data.put(u64(o.rs2Data));
    fwd1.put(o.fwd1);
    fwd2.put(o.fwd2);
    memResult.put(u64(o.memResult));
    wbResult.put(u64(o.wbResult));
  }

  /// Puts [o] on the inputs and returns after the clock edge loads it.
  Future<void> step(_Op o, {bool hold = false, bool kill = false}) async {
    feed(o);
    stall.put(hold ? 1 : 0);
    flush.put(kill ? 1 : 0);
    await clk.nextPosedge;
    await clk.nextNegedge;
  }

  /// Checks every EX output against [w], with [tag] in the failure text.
  void check(_Want w, String tag) {
    final o = w.op;
    final v = o.valid;
    expect(ex.valid.value.toBool(), v, reason: '$tag valid');
    expect(s64(ex.result), w.result, reason: '$tag result');
    expect(s64(ex.memAddr), w.addr, reason: '$tag memAddr');
    expect(s64(ex.storeData), w.src2, reason: '$tag storeData');
    expect(s64(ex.linkValue), w.link, reason: '$tag linkValue');
    expect(ex.redirect.value.toBool(), w.redirect, reason: '$tag redirect');
    expect(s64(ex.redirectPc), w.redirectPc, reason: '$tag redirectPc');
    expect(ex.misalignFault.value.toBool(), w.misalign, reason: '$tag mis');
    expect(s64(ex.pc), o.pc, reason: '$tag pc');
    expect(ex.instr.value.toInt(), o.instr, reason: '$tag instr');
    expect(ex.rd.value.toInt(), o.rd, reason: '$tag rd');
    expect(ex.writesRd.value.toBool(), v && o.writes, reason: '$tag writes');
    expect(ex.isLoad.value.toBool(), v && o.load, reason: '$tag load');
    expect(ex.isStore.value.toBool(), v && o.store, reason: '$tag store');
    expect(ex.memSize.value.toInt(), o.size, reason: '$tag size');
    expect(ex.memUnsigned.value.toBool(), o.unsigned, reason: '$tag uns');
    expect(ex.illegal.value.toBool(), v && o.illegal, reason: '$tag ill');
    expect(ex.isCompressed.value.toBool(), o.comp, reason: '$tag comp');
    expect(ex.fetchFault.value.toBool(), v && o.fault, reason: '$tag fault');
    expect(
      ex.fetchAccessFault.value.toBool(),
      v && o.access,
      reason: '$tag access',
    );
    expect(s64(ex.fetchFaultTval), o.tval, reason: '$tag tval');
  }
}

/// The ALU functions that the pipeline can send to EX.
final _functs = aluRef.keys.toList();

_Op _randomOp(Random r) {
  final o = _Op()
    ..valid = r.nextInt(8) != 0
    ..pc = r64(r) & ~1
    ..instr = r.nextInt(1 << 32)
    ..imm = r.nextBool() ? r.nextInt(4096) - 2048 : r64(r)
    ..rd = r.nextInt(32)
    ..writes = r.nextBool()
    ..funct = _functs[r.nextInt(_functs.length)].index
    ..useImm = r.nextBool()
    ..cond = const [0, 1, 4, 5, 6, 7][r.nextInt(6)]
    ..size = r.nextInt(4)
    ..unsigned = r.nextBool()
    ..comp = r.nextBool()
    ..predTaken = r.nextBool()
    ..tval = r64(r)
    ..rs1Data = r64(r)
    ..rs2Data = r64(r)
    ..fwd1 = r.nextInt(4)
    ..fwd2 = r.nextInt(4)
    ..memResult = r64(r)
    ..wbResult = r64(r);
  switch (r.nextInt(9)) {
    case 0:
      o.branch = true;
      o.useImm = false;
      o.funct = 0;
    case 1:
      o.jal = true;
      o.funct = 0;
    case 2:
      o.jalr = true;
      o.funct = 0;
      o.useImm = true;
    case 3:
      o.load = true;
      o.funct = 0;
      o.useImm = true;
    case 4:
      o.store = true;
      o.funct = 0;
      o.useImm = true;
    case 5:
      o.auipc = true;
      o.funct = 0;
      o.useImm = true;
      o.fwd1 = 0;
      o.rs1Data = 0;
    case 6:
      o.illegal = r.nextBool();
      o.fault = !o.illegal;
      o.access = o.fault && r.nextBool();
    default:
  }
  if (o.branch || o.jal) o.imm &= ~1;
  // A predicted-taken op mostly has the right target, as BTFN gives it.
  o.predTarget = r.nextInt(4) == 0 ? r64(r) & ~1 : o.pc + o.imm;
  return o;
}

void main() {
  tearDown(() async {
    if (_running) await Simulator.endSimulation();
    _running = false;
    await Simulator.reset();
  });

  functSetTests();

  test('emits SystemVerilog for RV64 and RV32', () async {
    for (final mx in [RiscVMxlen.rv64, RiscVMxlen.rv32]) {
      final w = mx.size;
      Logic i(int n) => Logic(width: n);
      final ex = InOrderExStage(
        i(1),
        i(1),
        mxlen: mx,
        stall: i(1),
        flush: i(1),
        inValid: i(1),
        pc: i(w),
        instr: i(32),
        imm: i(w),
        rd: i(5),
        writesRd: i(1),
        aluFunct: i(7),
        useImm: i(1),
        isBranch: i(1),
        branchCond: i(3),
        isJal: i(1),
        isJalr: i(1),
        isAuipc: i(1),
        isLoad: i(1),
        isStore: i(1),
        memSize: i(2),
        memUnsigned: i(1),
        illegal: i(1),
        isCompressed: i(1),
        predTaken: i(1),
        predTarget: i(w),
        fetchFault: i(1),
        fetchAccessFault: i(1),
        fetchFaultTval: i(w),
        rs1Data: i(w),
        rs2Data: i(w),
        fwdRs1: i(2),
        fwdRs2: i(2),
        memResult: i(w),
        wbResult: i(w),
      );
      await ex.build();
      final sv = SynthBuilder(ex, SystemVerilogSynthesizer()).synthesisResults
          .expand((r) => r.toSynthFileContents())
          .map((r) => r.contents)
          .join("\n");
      expect(sv, contains('module InOrderExStage'));
      expect(sv, contains('module InOrderExAlu'));
      await Simulator.reset();
    }
  });

  test(
    'random ops through EX with forwarding, holds and flushes',
    timeout: Timeout.none,
    () async {
      final rig = _Rig();
      await rig.start();
      final r = Random(66);
      var cur = _Want(_Op()..valid = false, 0, 0, false);
      for (var n = 0; n < 2000; n++) {
        final o = _randomOp(r);
        final hold = r.nextInt(8) == 0;
        final kill = r.nextInt(10) == 0;
        int fwd(int sel, int regfile) => switch (sel) {
          0 => regfile,
          1 => cur.result,
          2 => o.memResult,
          _ => o.wbResult,
        };
        final src1 = o.auipc ? o.pc : fwd(o.fwd1, o.rs1Data);
        final src2 = fwd(o.fwd2, o.rs2Data);
        await rig.step(o, hold: hold, kill: kill);
        if (kill) {
          cur = _Want(o..valid = false, src1, src2, false);
        } else if (!hold) {
          cur = _Want(o, src1, src2, false);
        }
        rig.check(cur, 'op $n hold=$hold kill=$kill');
      }
    },
  );

  test(
    'a predicted-taken branch that falls through redirects to pc+2 or pc+4',
    () async {
      final rig = _Rig();
      await rig.start();
      for (final comp in [false, true]) {
        final o = _Op()
          ..pc = 0x80001000
          ..branch = true
          ..cond = 0
          ..rs1Data = 1
          ..rs2Data = 2
          ..imm = -64
          ..comp = comp
          ..predTaken = true
          ..predTarget = 0x80001000 - 64;
        await rig.step(o);
        expect(rig.ex.redirect.value.toBool(), isTrue);
        expect(s64(rig.ex.redirectPc), 0x80001000 + (comp ? 2 : 4));
        rig.check(_Want(o, 1, 2, false), 'comp=$comp');
      }
    },
  );

  test('a branch redirects exactly when the prediction is wrong', () async {
    final rig = _Rig();
    await rig.start();
    for (final c in condRef.keys) {
      for (final (x, y) in [(1, 2), (2, 1), (5, 5), (-1, 1), (1, -1)]) {
        for (final pred in [false, true]) {
          final o = _Op()
            ..pc = 0x80002000
            ..branch = true
            ..cond = c
            ..rs1Data = x
            ..rs2Data = y
            ..imm = 0x40
            ..predTaken = pred
            ..predTarget = pred ? 0x80002040 : 0;
          await rig.step(o);
          final taken = condRef[c]!(x, y);
          expect(
            rig.ex.redirect.value.toBool(),
            taken != pred,
            reason: 'cond $c ($x, $y) pred=$pred',
          );
          expect(s64(rig.ex.redirectPc), taken ? 0x80002040 : 0x80002004);
        }
      }
    }
  });

  test(
    'jal redirects only on a wrong target and jalr always redirects',
    () async {
      final rig = _Rig();
      await rig.start();
      final jal = _Op()
        ..pc = 0x80003000
        ..jal = true
        ..imm = 0x100
        ..writes = true
        ..rd = 1
        ..predTaken = true
        ..predTarget = 0x80003100;
      await rig.step(jal);
      expect(rig.ex.redirect.value.toBool(), isFalse);
      expect(s64(rig.ex.result), 0x80003004);
      await rig.step(jal..predTarget = 0x80003200);
      expect(rig.ex.redirect.value.toBool(), isTrue);
      expect(s64(rig.ex.redirectPc), 0x80003100);
      for (final comp in [false, true]) {
        final jalr = _Op()
          ..pc = 0x80004000
          ..jalr = true
          ..useImm = true
          ..rs1Data = 0x80005001
          ..imm = 0x10
          ..comp = comp
          ..writes = true
          ..rd = 1
          ..predTaken = true
          ..predTarget = 0x80005010;
        await rig.step(jalr);
        expect(rig.ex.redirect.value.toBool(), isTrue);
        expect(s64(rig.ex.redirectPc), 0x80005010);
        expect(s64(rig.ex.result), 0x80004000 + (comp ? 2 : 4));
        expect(s64(rig.ex.linkValue), 0x80004000 + (comp ? 2 : 4));
      }
      await rig.step(jal..valid = false);
      expect(rig.ex.redirect.value.toBool(), isFalse);
    },
  );

  for (final misalignedLoads in [false, true]) {
    test(
      'misaligned access faults (misalignedLoads $misalignedLoads)',
      () async {
        final rig = _Rig(misalignedLoads: misalignedLoads);
        await rig.start();
        for (final store in [false, true]) {
          for (var size = 0; size < 4; size++) {
            for (var off = 0; off < 8; off++) {
              final o = _Op()
                ..load = !store
                ..store = store
                ..useImm = true
                ..size = size
                ..rs1Data = 0x80006000
                ..imm = off;
              await rig.step(o);
              final odd = off & ((1 << size) - 1) != 0;
              expect(
                rig.ex.misalignFault.value.toBool(),
                odd && (store || !misalignedLoads),
                reason: 'store=$store size=$size off=$off',
              );
              expect(s64(rig.ex.memAddr), 0x80006000 + off);
            }
          }
        }
        final alu = _Op()
          ..size = 3
          ..rs1Data = 0x80006001
          ..useImm = true;
        await rig.step(alu);
        expect(rig.ex.misalignFault.value.toBool(), isFalse);
      },
    );
  }
}

MicrocodeRom _rc1fRom() {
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

String _sv(Module m) => SynthBuilder(m, SystemVerilogSynthesizer())
    .synthesisResults
    .expand((r) => r.toSynthFileContents())
    .map((r) => r.contents)
    .join('\n');

int _caseItems(String sv) =>
    RegExp(r"7'h[0-9a-fA-F]+\s*:\s*begin").allMatches(sv).length;

void functSetTests() {
  const base = {
    RiscVAluFunct.add,
    RiscVAluFunct.sub,
    RiscVAluFunct.and_,
    RiscVAluFunct.or_,
    RiscVAluFunct.xor_,
    RiscVAluFunct.sll,
    RiscVAluFunct.srl,
    RiscVAluFunct.sra,
    RiscVAluFunct.slt,
    RiscVAluFunct.sltu,
    RiscVAluFunct.addw,
    RiscVAluFunct.subw,
    RiscVAluFunct.sllw,
    RiscVAluFunct.srlw,
    RiscVAluFunct.sraw,
  };

  test('an rc1-f EX builds only the base ALU functions', () async {
    final rom = _rc1fRom();
    Logic i(int n) => Logic(width: n);
    final id = InOrderIdStage(
      i(1),
      i(1),
      microcode: rom,
      mxlen: RiscVMxlen.rv64,
      inValid: i(1),
      pc: i(64),
      instr: i(32),
      isCompressed: i(1),
      predTaken: i(1),
      predTarget: i(64),
      fetchFault: i(1),
      fetchAccessFault: i(1),
      fetchFaultTval: i(64),
      stall: i(1),
      flush: i(1),
      rs1Read: DataPortInterface(64, 5),
      rs2Read: DataPortInterface(64, 5),
      regfileReadLatency: 0,
    );
    expect(id.aluFuncts, base);

    final a = Logic(width: 64);
    final funct = Logic(width: 7);
    final alu = InOrderExAlu(
      a: a,
      b: Logic(width: 64)..put(3),
      imm: Logic(width: 64)..put(0),
      funct: funct,
      cond: Logic(width: 3)..put(0),
      xlen: 64,
      functs: id.aluFuncts,
    );
    await alu.build();
    expect(_caseItems(_sv(alu)), base.length);

    // A function that is not built gives 0.
    a.put(0x1234);
    for (final f in RiscVAluFunct.values.where((f) => !base.contains(f))) {
      funct.put(f.index);
      expect(alu.result.value.toInt(), 0, reason: f.name);
    }
    funct.put(RiscVAluFunct.add.index);
    expect(alu.result.value.toInt(), 0x1237);
  });

  test('the stage passes its function set to the ALU', () async {
    Logic i(int n) => Logic(width: n);
    final ex = InOrderExStage(
      i(1),
      i(1),
      mxlen: RiscVMxlen.rv64,
      stall: i(1),
      flush: i(1),
      inValid: i(1),
      pc: i(64),
      instr: i(32),
      imm: i(64),
      rd: i(5),
      writesRd: i(1),
      aluFunct: i(7),
      useImm: i(1),
      isBranch: i(1),
      branchCond: i(3),
      isJal: i(1),
      isJalr: i(1),
      isAuipc: i(1),
      isLoad: i(1),
      isStore: i(1),
      memSize: i(2),
      memUnsigned: i(1),
      illegal: i(1),
      isCompressed: i(1),
      predTaken: i(1),
      predTarget: i(64),
      fetchFault: i(1),
      fetchAccessFault: i(1),
      fetchFaultTval: i(64),
      rs1Data: i(64),
      rs2Data: i(64),
      fwdRs1: i(2),
      fwdRs2: i(2),
      memResult: i(64),
      wbResult: i(64),
      aluFuncts: base,
    );
    await ex.build();
    expect(_caseItems(_sv(ex)), base.length);
  });
}
