import 'dart:async';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/hazard.dart';
import 'package:river_hdl/src/core/inorder/mem_stage.dart';
import 'package:river_hdl/src/core/inorder/wb_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'port_model.dart';

enum _Kind { alu, load, store }

/// One instruction as EX hands it to MEM.
class _Op {
  final _Kind kind;
  final int pc;
  final int rd;
  final int size;
  final bool unsigned;
  final int addr;
  final BigInt data;

  /// Drive misalignFault low even if EX would set it.
  final bool noExMisalign;

  _Op.alu(this.pc, this.rd, this.data)
    : kind = _Kind.alu,
      size = 0,
      unsigned = false,
      addr = 0,
      noExMisalign = false;
  _Op.load(
    this.pc,
    this.rd,
    this.addr,
    this.size, {
    this.unsigned = false,
    this.noExMisalign = false,
  }) : kind = _Kind.load,
       data = BigInt.zero;
  _Op.store(this.pc, this.addr, this.size, this.data)
    : kind = _Kind.store,
      rd = 0,
      unsigned = false,
      noExMisalign = false;

  bool get writesRd => kind != _Kind.store && rd != 0;
  bool get isMem => kind != _Kind.alu;

  /// The EX rule for rc1-f: every misaligned load and store faults.
  bool get exMisalign => isMem && !noExMisalign && addr % (1 << size) != 0;

  @override
  String toString() =>
      '${kind.name}@0x${pc.toRadixString(16)} rd=$rd size=$size'
      '${unsigned ? 'u' : ''} addr=0x${addr.toRadixString(16)}';
}

/// What WB did for one instruction.
class _Event {
  final int pc;
  final bool trap;
  final int cause;
  final BigInt tval;
  final bool rdEn;
  final int rd;
  final BigInt rdData;
  _Event.retire(this.pc, bool en, int rd, BigInt data)
    : rdEn = en,
      rd = en ? rd : 0,
      rdData = en ? data : BigInt.zero,
      trap = false,
      cause = 0,
      tval = BigInt.zero;
  _Event.trap(this.pc, this.cause, this.tval)
    : trap = true,
      rdEn = false,
      rd = 0,
      rdData = BigInt.zero;

  @override
  bool operator ==(Object other) =>
      other is _Event &&
      other.pc == pc &&
      other.trap == trap &&
      other.cause == cause &&
      other.tval == tval &&
      other.rdEn == rdEn &&
      other.rd == rd &&
      other.rdData == rdData;

  @override
  int get hashCode => pc;

  @override
  String toString() => trap
      ? 'trap@0x${pc.toRadixString(16)} cause=$cause '
            'tval=0x${tval.toRadixString(16)}'
      : 'retire@0x${pc.toRadixString(16)}'
            '${rdEn ? ' x$rd=0x${rdData.toRadixString(16)}' : ''}';
}

/// The state seen in one cycle, for the per-cycle checks.
class _Seen {
  final int cycle;
  final bool memValid;
  final int memPc;
  final bool accessWait;
  final bool storeReady;
  _Seen(
    this.cycle,
    this.memValid,
    this.memPc,
    this.accessWait,
    this.storeReady,
  );
}

BigInt _mask(int bits) => (BigInt.one << bits) - BigInt.one;

/// MEM and WB with the hazard unit, a read and a write port model. The test
/// drives the EX outputs. A held EX op stays in EX and a flushMem kills it.
class _Rig {
  final int xlen;
  final bool exact;
  final int entries;
  final bool wireFlushMem;
  final int Function(int addr) readLatency;
  final int Function(int addr) writeLatency;
  final Set<int> pageWords;
  final Set<int> accessWords;
  final Set<int> mmioWords;
  final Set<int> busErrorWords;
  final bool Function(int cycle) storeReadyAt;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  late final DataPortInterface readPort, writePort;
  late final PortModel readModel, writeModel;
  late final InOrderMemStage mem;
  late final InOrderWbStage wb;
  late final InOrderHazard hazard;

  final exValid = Logic();
  late final Logic exPc, exResult, exAddr, exStoreData;
  final exInstr = Logic(width: 32);
  final exRd = Logic(width: 5);
  final exWrites = Logic();
  final exIsLoad = Logic();
  final exIsStore = Logic();
  final exSize = Logic(width: 2);
  final exUnsigned = Logic();
  final exMisalign = Logic();
  final readAccessFault = Logic();
  final storeReady = Logic();
  final storePageFault = Logic();
  final storeAccessFault = Logic();
  final storeMmio = Logic();
  final drainReq = Logic();
  final busErrorAck = Logic();

  /// Bytes as the ports see them, and in program order.
  final phys = <int, int>{};
  final arch = <int, int>{};

  final events = <_Event>[];
  final killed = <_Op>{};
  final seen = <_Seen>[];
  var cycle = 0;

  _Rig({
    this.xlen = 64,
    this.exact = true,
    this.entries = 2,
    this.wireFlushMem = true,
    this.readLatency = _one,
    this.writeLatency = _one,
    this.pageWords = const {},
    this.accessWords = const {},
    this.mmioWords = const {},
    this.busErrorWords = const {},
    this.storeReadyAt = _always,
    int seed = 1,
  }) {
    final r = Random(seed);
    for (var a = 0; a < 0x400; a++) {
      final byte = r.nextInt(256) | (r.nextBool() ? 0x80 : 0);
      phys[a] = byte;
      arch[a] = byte;
    }
    readPort = DataPortInterface(xlen, xlen);
    writePort = DataPortInterface(xlen + 7, xlen);
    readModel = PortModel(
      readPort,
      latency: readLatency,
      fault: (a) =>
          pageWords.contains(word(a)) || accessWords.contains(word(a)),
      readData: (a) => bytesAt(phys, a, xlen ~/ 8),
    );
    writeModel = PortModel(
      writePort,
      latency: writeLatency,
      fault: (a) => busErrorWords.contains(word(a)),
    );
    exPc = Logic(width: xlen);
    exResult = Logic(width: xlen);
    exAddr = Logic(width: xlen);
    exStoreData = Logic(width: xlen);
  }

  static int _one(int _) => 1;
  static bool _always(int _) => true;

  int get lanes => xlen ~/ 8;
  int word(int a) => a ~/ lanes * lanes;

  static BigInt bytesAt(Map<int, int> m, int a, int n) {
    var v = BigInt.zero;
    for (var i = n - 1; i >= 0; i--) {
      v = (v << 8) | BigInt.from(m[a + i] ?? 0);
    }
    return v;
  }

  static void storeBytes(Map<int, int> m, int a, int n, BigInt v) {
    for (var i = 0; i < n; i++) {
      m[a + i] = ((v >> (8 * i)) & BigInt.from(0xff)).toInt();
    }
  }

  Future<void> start() async {
    for (final l in [
      readPort.done,
      readPort.valid,
      readPort.data,
      writePort.done,
      writePort.valid,
      exValid,
      exPc,
      exInstr,
      exRd,
      exWrites,
      exIsLoad,
      exIsStore,
      exSize,
      exUnsigned,
      exResult,
      exAddr,
      exStoreData,
      exMisalign,
      readAccessFault,
      storePageFault,
      storeAccessFault,
      storeMmio,
      drainReq,
      busErrorAck,
    ]) {
      l.inject(0);
    }
    storeReady.inject(1);
    reset.inject(1);

    final holdEx = Logic(name: 'hold_ex');
    final flushMem = Logic(name: 'flush_mem');
    final bubbleWb = Logic(name: 'bubble_wb');
    final olderTrap = Logic(name: 'older_trap');
    mem = InOrderMemStage(
      clk,
      reset,
      readPort,
      writePort,
      mxlen: xlen == 64 ? RiscVMxlen.rv64 : RiscVMxlen.rv32,
      exactMemoryReads: exact,
      stall: holdEx,
      flush: flushMem,
      inValid: exValid,
      pc: exPc,
      instr: exInstr,
      rd: exRd,
      writesRd: exWrites,
      isLoad: exIsLoad,
      isStore: exIsStore,
      memSize: exSize,
      memUnsigned: exUnsigned,
      result: exResult,
      memAddr: exAddr,
      storeData: exStoreData,
      misalignFault: exMisalign,
      readAccessFault: readAccessFault,
      storeReady: storeReady,
      storePageFault: storePageFault,
      storeAccessFault: storeAccessFault,
      storeMmio: storeMmio,
      olderTrap: olderTrap,
      drainReq: drainReq,
      busErrorAck: busErrorAck,
      storeBufferEntries: entries,
    );
    wb = InOrderWbStage(
      clk,
      reset,
      mxlen: xlen == 64 ? RiscVMxlen.rv64 : RiscVMxlen.rv32,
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
    hazard = InOrderHazard(
      idRs1: Const(0, width: 5),
      idRs2: Const(0, width: 5),
      idUsesRs1: Const(0),
      idUsesRs2: Const(0),
      exRd: exRd,
      exWrites: exValid & exWrites,
      exIsLoad: exValid & exIsLoad,
      memRd: mem.rd,
      memWrites: mem.writesRd,
      memAccessWait: mem.memAccessWait,
      memTrap: mem.memFault,
      wbRd: wb.rdWriteAddr,
      wbWrites: wb.rdWriteEn,
      longOpInId: Const(0),
      olderInFlight: Const(0),
      redirect: Const(0),
    );
    holdEx <= hazard.holdEx;
    flushMem <= (wireFlushMem ? hazard.flushMem : Const(0));
    bubbleWb <= hazard.bubbleWb;
    olderTrap <= wb.trapReq;

    await mem.build();
    await wb.build();
    await hazard.build();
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

  bool b(Logic l) => l.value.toBool();
  int v(Logic l) => l.value.toInt();
  BigInt big(Logic l) => l.value.toBigInt();

  void putEx(_Op? op) {
    exValid.put(op != null ? 1 : 0);
    exPc.put(op?.pc ?? 0);
    exInstr.put(op?.pc ?? 0);
    exRd.put(op?.rd ?? 0);
    exWrites.put(op?.writesRd ?? false ? 1 : 0);
    exIsLoad.put(op?.kind == _Kind.load ? 1 : 0);
    exIsStore.put(op?.kind == _Kind.store ? 1 : 0);
    exSize.put(op?.size ?? 0);
    exUnsigned.put(op?.unsigned ?? false ? 1 : 0);
    exResult.put(
      op?.kind == _Kind.alu ? op!.data : _mask(xlen) ~/ BigInt.from(3),
    );
    exAddr.put(op?.addr ?? 0);
    exStoreData.put(op?.kind == _Kind.store ? op!.data : BigInt.zero);
    exMisalign.put(op?.exMisalign ?? false ? 1 : 0);
  }

  /// One cycle: port answers, EX inputs, store check, then the checks.
  /// Returns true when the EX op leaves EX at the next edge.
  bool driveCycle(_Op? op, {void Function(_Rig)? hook}) {
    readModel.respond();
    writeModel.respond();
    if (writeModel.doneNow &&
        !busErrorWords.contains(word(writeModel.capAddr))) {
      final d = writeModel.capData;
      storeBytes(
        phys,
        writeModel.capAddr,
        (d >> xlen).toInt() & 0x7f,
        d & _mask(xlen),
      );
    }
    readAccessFault.put(
      readModel.doneNow && accessWords.contains(word(readModel.capAddr))
          ? 1
          : 0,
    );
    putEx(op);
    final memWord = mem.addr.value.isValid ? word(v(mem.addr)) : 0;
    final ready = storeReadyAt(cycle);
    storeReady.put(ready ? 1 : 0);
    storePageFault.put(pageWords.contains(memWord) ? 1 : 0);
    storeAccessFault.put(accessWords.contains(memWord) ? 1 : 0);
    storeMmio.put(mmioWords.contains(memWord) ? 1 : 0);
    hook?.call(this);
    readModel.sample();
    writeModel.sample();

    seen.add(
      _Seen(cycle, b(mem.valid), v(mem.pc), b(mem.memAccessWait), ready),
    );
    final retire = b(wb.retire);
    final trap = b(wb.trapReq);
    expect(retire && trap, isFalse, reason: 'retire and trap at $cycle');
    if (trap) {
      expect(b(wb.rdWriteEn), isFalse, reason: 'a trap writes rd at $cycle');
      expect(v(wb.trapPc), v(wb.retirePc));
      events.add(_Event.trap(v(wb.trapPc), v(wb.trapCause), big(wb.trapTval)));
    }
    if (retire) {
      final en = b(wb.rdWriteEn);
      events.add(
        _Event.retire(
          v(wb.retirePc),
          en,
          en ? v(wb.rdWriteAddr) : 0,
          en ? big(wb.rdWriteData) : BigInt.zero,
        ),
      );
    }
    if (!retire && !trap) {
      expect(b(wb.rdWriteEn), isFalse, reason: 'rd write with no retire');
    }

    if (op == null) return false;
    if (b(hazard.holdEx)) return false;
    if (b(hazard.flushMem)) killed.add(op);
    return true;
  }

  Future<void> run(List<_Op> ops, {void Function(_Rig)? hook}) async {
    var i = 0;
    for (var n = 0; n < 20000; n++) {
      final idle =
          i >= ops.length &&
          !b(mem.valid) &&
          !b(wb.valid) &&
          b(mem.sbEmpty) &&
          !writeModel.busy &&
          !readModel.busy;
      if (idle) return;
      final op = i < ops.length ? ops[i] : null;
      if (driveCycle(op, hook: hook)) i++;
      await clk.nextNegedge;
      cycle++;
      readModel.tick();
      writeModel.tick();
    }
    fail('the ops did not finish');
  }

  /// The WB events in program order, from the ops and the kill list.
  List<_Event> golden(List<_Op> ops) {
    final out = <_Event>[];
    for (final op in ops) {
      if (killed.contains(op)) continue;
      final bytes = 1 << op.size;
      final tval = BigInt.from(op.addr);
      final crosses = op.isMem && op.addr % lanes + bytes > lanes;
      if (op.isMem && (op.exMisalign || crosses)) {
        out.add(_Event.trap(op.pc, op.kind == _Kind.load ? 4 : 6, tval));
        continue;
      }
      final w = word(op.addr);
      if (op.isMem && (pageWords.contains(w) || accessWords.contains(w))) {
        final access = accessWords.contains(w);
        final cause = op.kind == _Kind.load
            ? (access ? 5 : 13)
            : (access ? 7 : 15);
        out.add(_Event.trap(op.pc, cause, tval));
        continue;
      }
      switch (op.kind) {
        case _Kind.alu:
          out.add(
            _Event.retire(op.pc, op.writesRd, op.rd, op.data & _mask(xlen)),
          );
        case _Kind.store:
          storeBytes(arch, op.addr, bytes, op.data);
          out.add(_Event.retire(op.pc, false, 0, BigInt.zero));
        case _Kind.load:
          final raw = bytesAt(arch, op.addr, bytes);
          final bits = 8 * bytes;
          var val = raw;
          if (!op.unsigned &&
              bits < xlen &&
              (raw >> (bits - 1)) & BigInt.one == BigInt.one) {
            val = raw | (_mask(xlen) ^ _mask(bits));
          }
          out.add(_Event.retire(op.pc, op.writesRd, op.rd, val));
      }
    }
    return out;
  }

  void expectGolden(List<_Op> ops) {
    final want = golden(ops);
    for (var i = 0; i < want.length && i < events.length; i++) {
      expect(events[i], want[i], reason: 'event $i, ops $ops');
    }
    expect(events.length, want.length, reason: 'events $events\nwant $want');
    for (var a = 0; a < 0x400; a++) {
      expect(phys[a], arch[a], reason: 'memory at 0x${a.toRadixString(16)}');
    }
  }
}

List<_Op> _sizesAndSigns(int xlen) {
  final ops = <_Op>[];
  var pc = 0x1000;
  final maxSize = xlen == 64 ? 3 : 2;
  for (var size = 0; size <= maxSize; size++) {
    for (final unsigned in [false, true]) {
      if (size == maxSize && unsigned) continue;
      for (var off = 0; off < xlen ~/ 8; off += 1 << size) {
        ops.add(_Op.load(pc, 5, 0x40 + off, size, unsigned: unsigned));
        pc += 4;
      }
    }
  }
  return ops;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('emits SystemVerilog for RV64 and RV32', () async {
    for (final xlen in [64, 32]) {
      final rig = _Rig(xlen: xlen);
      await rig.start();
      expect(_sv(rig.mem), contains('module InOrderMemStage'));
      expect(_sv(rig.wb), contains('module InOrderWbStage'));
      await rig.stop();
      await Simulator.reset();
    }
  });

  for (final exact in [true, false]) {
    for (final xlen in [64, 32]) {
      test('loads of each size and sign return the extended value, xlen $xlen'
          '${exact ? '' : ', aligned reads'}', () async {
        final r = Random(xlen);
        final rig = _Rig(
          xlen: xlen,
          exact: exact,
          readLatency: (_) => 1 + r.nextInt(4),
        );
        await rig.start();
        for (var a = 0x40; a < 0x48; a++) {
          rig.phys[a] = rig.arch[a] = 0x80 | a;
        }
        final ops = _sizesAndSigns(xlen);
        await rig.run(ops);
        rig.expectGolden(ops);
        // lb and lbu of 0xc0.
        final lb = rig.events.firstWhere((e) => e.pc == ops.first.pc);
        expect(lb.rdData, _mask(xlen) ^ BigInt.from(0x3f));
        final lbuOp = ops.firstWhere((o) => o.size == 0 && o.unsigned);
        final lbu = rig.events.firstWhere((e) => e.pc == lbuOp.pc);
        expect(lbu.rdData, BigInt.from(0xc0));
        if (exact) {
          expect(
            rig.readModel.requests.map((q) => q.addr),
            ops.map((o) => o.addr),
          );
        } else {
          for (final q in rig.readModel.requests) {
            expect(q.addr % (xlen ~/ 8), 0, reason: 'aligned read address');
          }
        }
        await rig.stop();
      });
    }
  }

  test('faults reach WB as traps with the RISC-V cause and tval', () async {
    final rig = _Rig(
      readLatency: (_) => 2,
      pageWords: {0x200},
      accessWords: {0x208},
    );
    await rig.start();
    final ops = [
      _Op.load(0x1000, 3, 0x204, 2),
      _Op.alu(0x1004, 4, BigInt.from(1)),
      _Op.load(0x1008, 3, 0x20a, 1),
      _Op.alu(0x100c, 4, BigInt.from(2)),
      _Op.store(0x1010, 0x200, 3, BigInt.from(7)),
      _Op.alu(0x1014, 4, BigInt.from(3)),
      _Op.store(0x1018, 0x20c, 2, BigInt.from(7)),
      _Op.alu(0x101c, 4, BigInt.from(4)),
      _Op.load(0x1020, 3, 0x101, 1),
      _Op.alu(0x1024, 4, BigInt.from(5)),
      _Op.store(0x1028, 0x106, 2, BigInt.from(7)),
      _Op.alu(0x102c, 4, BigInt.from(6)),
      _Op.load(0x1030, 6, 0x100, 3),
    ];
    await rig.run(ops);
    final traps = rig.events.where((e) => e.trap).toList();
    expect(traps.map((e) => e.cause), [13, 5, 15, 7, 4, 6]);
    expect(traps.map((e) => e.tval.toInt()), [
      0x204,
      0x20a,
      0x200,
      0x20c,
      0x101,
      0x106,
    ]);
    expect(traps.map((e) => e.pc), [
      0x1000,
      0x1008,
      0x1010,
      0x1018,
      0x1020,
      0x1028,
    ]);
    // The op after each fault is in EX at the trap and is killed.
    expect(rig.killed.map((o) => o.pc), [
      0x1004,
      0x100c,
      0x1014,
      0x101c,
      0x1024,
      0x102c,
    ]);
    rig.expectGolden(ops);
    await rig.stop();
  });

  test('a faulting store is never pushed into the store buffer', () async {
    final rig = _Rig(pageWords: {0x200}, accessWords: {0x208});
    await rig.start();
    // Each fault kills the ALU op behind it.
    final ops = [
      _Op.store(0x1000, 0x200, 3, BigInt.from(0x11)),
      _Op.alu(0x1004, 1, BigInt.one),
      _Op.store(0x1008, 0x208, 2, BigInt.from(0x22)),
      _Op.alu(0x100c, 1, BigInt.one),
      _Op.store(0x1010, 0x101, 1, BigInt.from(0x33)),
      _Op.alu(0x1014, 1, BigInt.one),
    ];
    var everNotEmpty = false;
    await rig.run(ops, hook: (r) => everNotEmpty |= !r.b(r.mem.sbEmpty));
    expect(rig.writeModel.requests, isEmpty);
    expect(everNotEmpty, isFalse);
    expect(rig.events.map((e) => e.cause), [15, 7, 6]);
    expect(rig.killed.map((o) => o.pc), [0x1004, 0x100c, 0x1014]);
    await rig.stop();
  });

  test('a faulting instruction never writes rd', () async {
    final rig = _Rig(readLatency: (_) => 3, pageWords: {0x200});
    await rig.start();
    final ops = [_Op.load(0x1000, 9, 0x200, 3), _Op.load(0x1004, 9, 0x203, 1)];
    var rdWrites = 0;
    await rig.run(ops, hook: (r) => rdWrites += r.b(r.wb.rdWriteEn) ? 1 : 0);
    expect(rdWrites, 0);
    expect(rig.events.where((e) => e.trap).length, 1);
    await rig.stop();
  });

  test(
    'memAccessWait is high in the first MEM cycle of a load that waits',
    () async {
      final rig = _Rig(readLatency: (_) => 3);
      await rig.start();
      final ops = [
        _Op.alu(0x1000, 1, BigInt.one),
        _Op.load(0x1004, 2, 0x100, 3),
      ];
      await rig.run(ops);
      final first = rig.seen.firstWhere((s) => s.memValid && s.memPc == 0x1004);
      expect(first.accessWait, isTrue);
      final waits = rig.seen.where((s) => s.memValid && s.memPc == 0x1004);
      // The done comes 3 cycles after the request cycle.
      expect(waits.length, 4, reason: 'in MEM until the done');
      expect(waits.last.accessWait, isFalse, reason: 'done cycle');
      rig.expectGolden(ops);
      await rig.stop();
    },
  );

  test('memAccessWait is high in the first MEM cycle of a store into a full '
      'buffer', () async {
    final rig = _Rig(entries: 2, writeLatency: (_) => 12);
    await rig.start();
    final ops = [
      _Op.store(0x1000, 0x100, 3, BigInt.from(1)),
      _Op.store(0x1004, 0x108, 3, BigInt.from(2)),
      _Op.store(0x1008, 0x110, 3, BigInt.from(3)),
    ];
    await rig.run(ops);
    final first = rig.seen.firstWhere((s) => s.memValid && s.memPc == 0x1008);
    expect(first.accessWait, isTrue);
    expect(
      rig.seen.firstWhere((s) => s.memValid && s.memPc == 0x1004).accessWait,
      isFalse,
    );
    rig.expectGolden(ops);
    await rig.stop();
  });

  test('a store waits in MEM while its address check is not ready', () async {
    final rig = _Rig(storeReadyAt: (c) => c < 1 || c > 4);
    await rig.start();
    final ops = [_Op.store(0x1000, 0x100, 3, BigInt.from(9))];
    int? firstNotEmpty;
    await rig.run(
      ops,
      hook: (r) {
        if (!r.b(r.mem.sbEmpty)) firstNotEmpty ??= r.cycle;
      },
    );
    expect(firstNotEmpty, 6, reason: 'pushed in cycle 5, the first ready');
    final inMem = rig.seen.where((s) => s.memValid && s.memPc == 0x1000);
    expect(inMem.length, 5);
    expect(inMem.where((s) => s.accessWait).length, 4);
    rig.expectGolden(ops);
    await rig.stop();
  });

  test('a load right after a store to the same address forwards', () async {
    final rig = _Rig(readLatency: (_) => 5, writeLatency: (_) => 8);
    await rig.start();
    final ops = [
      _Op.store(0x1000, 0x101, 0, BigInt.from(0x80)),
      _Op.load(0x1004, 1, 0x101, 0),
      _Op.load(0x1008, 2, 0x101, 0, unsigned: true),
      _Op.store(0x100c, 0x108, 3, BigInt.parse('8877665544332211', radix: 16)),
      _Op.load(0x1010, 3, 0x108, 3),
      _Op.load(0x1014, 4, 0x10c, 2),
      _Op.load(0x1018, 5, 0x10e, 1, unsigned: true),
    ];
    await rig.run(ops);
    expect(rig.readModel.requests, isEmpty, reason: 'every load forwards');
    for (final pc in [0x1004, 0x1008, 0x1010, 0x1014, 0x1018]) {
      final s = rig.seen.where((s) => s.memValid && s.memPc == pc).toList();
      expect(
        s.length,
        1,
        reason: 'one MEM cycle for 0x${pc.toRadixString(16)}',
      );
      expect(s.single.accessWait, isFalse);
    }
    expect(rig.events[1].rdData, _mask(64) ^ BigInt.from(0x7f));
    expect(rig.events[2].rdData, BigInt.from(0x80));
    expect(
      rig.events[5].rdData,
      (_mask(64) ^ _mask(32)) | BigInt.from(0x88776655),
    );
    expect(rig.events[6].rdData, BigInt.from(0x8877));
    rig.expectGolden(ops);
    await rig.stop();
  });

  test('a store behind a trap is not pushed, through flushMem', () async {
    final rig = _Rig(readLatency: (_) => 2, pageWords: {0x200});
    await rig.start();
    final ops = [
      _Op.load(0x1000, 1, 0x200, 3),
      _Op.store(0x1004, 0x100, 3, BigInt.from(5)),
      _Op.alu(0x1008, 2, BigInt.from(6)),
    ];
    var everNotEmpty = false;
    await rig.run(ops, hook: (r) => everNotEmpty |= !r.b(r.mem.sbEmpty));
    expect(rig.killed.map((o) => o.pc), [0x1004]);
    expect(rig.writeModel.requests, isEmpty);
    expect(everNotEmpty, isFalse);
    rig.expectGolden(ops);
    await rig.stop();
  });

  test(
    'a store in MEM is not pushed and does not retire while WB traps',
    () async {
      // No flushMem: the store reaches MEM in the cycle that the older load
      // raises trapReq in WB.
      final rig = _Rig(wireFlushMem: false);
      await rig.start();
      final ops = [
        _Op.load(0x1000, 1, 0x103, 2),
        _Op.store(0x1004, 0x100, 3, BigInt.from(5)),
        _Op.alu(0x1008, 2, BigInt.from(6)),
      ];
      var overlap = false;
      await rig.run(
        ops,
        hook: (r) {
          if (r.b(r.wb.trapReq) && r.v(r.mem.pc) == 0x1004) overlap = true;
        },
      );
      expect(overlap, isTrue, reason: 'the store was in MEM during the trap');
      expect(rig.writeModel.requests, isEmpty);
      expect(rig.events.map((e) => e.pc), [0x1000, 0x1008]);
      await rig.stop();
    },
  );

  test(
    'a load that crosses a word traps as misaligned with no access',
    () async {
      final rig = _Rig();
      await rig.start();
      // EX leaves misalignFault low. The last lh is misaligned but stays in
      // the word, so it reads.
      final ops = [
        _Op.load(0x1000, 1, 0x104, 3, noExMisalign: true),
        _Op.alu(0x1004, 2, BigInt.one),
        _Op.load(0x1008, 1, 0x106, 2, noExMisalign: true),
        _Op.alu(0x100c, 2, BigInt.one),
        _Op.load(0x1010, 1, 0x107, 1, noExMisalign: true),
        _Op.alu(0x1014, 2, BigInt.one),
        _Op.load(0x1018, 1, 0x105, 1, noExMisalign: true),
      ];
      var asked = false;
      await rig.run(
        ops,
        hook: (r) {
          if (r.b(r.mem.valid) && r.v(r.mem.pc) != 0x1018) {
            asked |= r.b(r.readPort.en);
          }
        },
      );
      expect(asked, isFalse);
      expect(rig.events.where((e) => e.trap).map((e) => e.cause), [4, 4, 4]);
      expect(rig.readModel.requests.map((q) => q.addr), [0x105]);
      rig.expectGolden(ops);
      await rig.stop();
    },
  );

  test('a drain bus error passes through until busErrorAck', () async {
    final rig = _Rig(busErrorWords: {0x100});
    await rig.start();
    final ops = [_Op.store(0x1000, 0x104, 2, BigInt.from(5))];
    await rig.run(ops);
    expect(rig.b(rig.mem.drainBusError), isTrue);
    expect(rig.v(rig.mem.drainBusErrorAddr), 0x104);
    rig.busErrorAck.put(1);
    await rig.clk.nextNegedge;
    rig.busErrorAck.put(0);
    expect(rig.b(rig.mem.drainBusError), isFalse);
    await rig.stop();
  });

  for (final xlen in [64, 32]) {
    test('random ops retire once each in order, xlen $xlen', () async {
      final r = Random(40 + xlen);
      final lanes = xlen ~/ 8;
      final rig = _Rig(
        xlen: xlen,
        entries: 3,
        readLatency: (_) => 1 + r.nextInt(r.nextBool() ? 2 : 6),
        writeLatency: (_) => 1 + r.nextInt(r.nextBool() ? 2 : 8),
        pageWords: {0x180},
        accessWords: {0x1a0},
        mmioWords: {0x1c0},
        storeReadyAt: (_) => r.nextInt(6) != 0,
        seed: xlen,
      );
      await rig.start();
      final maxSize = xlen == 64 ? 3 : 2;
      final words = [0x100, 0x100 + lanes, 0x140, 0x180, 0x1a0, 0x1c0];
      final ops = <_Op>[];
      var pc = 0x4000;
      _Op? last;
      for (var i = 0; i < 400; i++) {
        final size = r.nextInt(maxSize + 1);
        final aligned = r.nextInt(10) != 0;
        final off = aligned
            ? r.nextInt(lanes) & ~((1 << size) - 1)
            : r.nextInt(lanes);
        final addr = words[r.nextInt(words.length)] + off;
        final data =
            BigInt.from(r.nextInt(1 << 32)) << 32 |
            BigInt.from(r.nextInt(1 << 32));
        switch (r.nextInt(3)) {
          case 0:
            ops.add(_Op.alu(pc, r.nextInt(32), data & _mask(xlen)));
          case 1:
            final reuse = last != null && r.nextInt(5) < 2;
            final lsize = reuse ? last.size : size;
            ops.add(
              _Op.load(
                pc,
                r.nextInt(32),
                reuse ? last.addr : addr,
                lsize,
                unsigned: lsize < maxSize && r.nextBool(),
              ),
            );
          default:
            last = _Op.store(pc, addr, size, data & _mask(xlen));
            ops.add(last);
        }
        pc += 4;
      }
      var hits = 0, bufferWaits = 0;
      await rig.run(
        ops,
        hook: (r) {
          if (!r.b(r.mem.isLoad) || r.b(r.mem.memFault)) return;
          if (r.b(r.readPort.en) || r.readModel.busy) return;
          if (r.b(r.mem.memDataReady)) hits++;
          if (r.b(r.mem.memAccessWait)) bufferWaits++;
        },
      );
      rig.expectGolden(ops);
      expect(rig.events.where((e) => !e.trap).length, greaterThan(200));
      expect(rig.events.where((e) => e.trap).length, greaterThan(10));
      expect(hits, greaterThan(10), reason: 'loads that forward');
      expect(
        bufferWaits,
        greaterThan(10),
        reason: 'loads that wait on a store',
      );
      await rig.stop();
    });
  }
}

String _sv(Module m) => SynthBuilder(m, SystemVerilogSynthesizer())
    .synthesisResults
    .expand((r) => r.toSynthFileContents())
    .map((r) => r.contents)
    .join('\n');
