import 'dart:async';
import 'dart:math';

import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/store_buffer.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'port_model.dart';

class _Store {
  final int addr, data, size;
  final bool mmio;
  _Store(this.addr, this.data, this.size, {this.mmio = false});
  int get bytes => 1 << size;

  /// The data bits that the store writes.
  int get value => data & ((1 << (8 << size)) - 1);
  @override
  String toString() =>
      'st${bytes}B 0x${addr.toRadixString(16)}=0x${data.toRadixString(16)}'
      '${mmio ? ' mmio' : ''}';
}

/// What the port saw for one write.
class _Write {
  final int addr, value, bytes;
  _Write(this.addr, this.value, this.bytes);
  @override
  String toString() =>
      'w${bytes}B 0x${addr.toRadixString(16)}=0x${value.toRadixString(16)}';
}

/// The inputs of one cycle.
class _Ctl {
  _Store? push;
  int? loadAddr;
  int loadSize = 0;
  bool drain = false, ack = false;
}

/// The store buffer on a [PortModel] write port. A write to an address in
/// [busError] gets done with valid low.
class _Rig {
  final int entries;
  final int xlen;
  final int Function(int addr) latency;
  final Set<int> busError;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  late final DataPortInterface port;
  final pushValid = Logic();
  late final Logic pushAddr, pushData;
  final pushSize = Logic(width: 2);
  final pushMmio = Logic();
  final loadValid = Logic();
  late final Logic loadAddr;
  final loadSize = Logic(width: 2);
  final drainReq = Logic();
  final busErrorAck = Logic();
  late InOrderStoreBuffer dut;

  late final PortModel model;

  List<_Write> get writes => [
    for (final q in model.requests)
      _Write(
        q.addr,
        (q.data & ((BigInt.one << xlen) - BigInt.one)).toSigned(64).toInt(),
        (q.data >> xlen).toInt() & 0x7f,
      ),
  ];
  List<int> get doneCycles => model.doneCycles;
  int get cycle => model.cycle;
  bool get busy => model.busy;
  int get remaining => model.remaining;

  _Rig({
    this.entries = 4,
    this.xlen = 64,
    this.latency = _one,
    this.busError = const {},
  }) {
    port = DataPortInterface(xlen + 7, xlen);
    model = PortModel(port, latency: latency, fault: busError.contains);
    pushAddr = Logic(width: xlen);
    pushData = Logic(width: xlen);
    loadAddr = Logic(width: xlen);
  }

  static int _one(int _) => 1;

  Future<void> start() async {
    reset.inject(1);
    for (final l in [
      port.done,
      port.valid,
      port.data,
      pushValid,
      pushAddr,
      pushData,
      pushSize,
      pushMmio,
      loadValid,
      loadAddr,
      loadSize,
      drainReq,
      busErrorAck,
    ]) {
      l.inject(0);
    }
    dut = InOrderStoreBuffer(
      clk,
      reset,
      port,
      pushValid: pushValid,
      pushAddr: pushAddr,
      pushData: pushData,
      pushSize: pushSize,
      pushMmio: pushMmio,
      loadValid: loadValid,
      loadAddr: loadAddr,
      loadSize: loadSize,
      drainReq: drainReq,
      busErrorAck: busErrorAck,
      entries: entries,
    );
    await dut.build();
    Simulator.setMaxSimTime(10000000);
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
  int s(Logic l) => big(l).toSigned(64).toInt();

  /// Drives [ctl] for this cycle and checks the port. The outputs settle
  /// before the clock edge, so the caller can read them after [drive] and
  /// before [tick].
  void drive(_Ctl ctl) {
    model.respond();
    final p = ctl.push;
    pushValid.put(p != null ? 1 : 0);
    pushAddr.put(p?.addr ?? 0);
    pushData.put(p?.data ?? 0);
    pushSize.put(p?.size ?? 0);
    pushMmio.put(p?.mmio ?? false ? 1 : 0);
    loadValid.put(ctl.loadAddr != null ? 1 : 0);
    loadAddr.put(ctl.loadAddr ?? 0);
    loadSize.put(ctl.loadSize);
    drainReq.put(ctl.drain ? 1 : 0);
    busErrorAck.put(ctl.ack ? 1 : 0);
    model.sample();
  }

  Future<void> tick() async {
    await clk.nextNegedge;
    model.tick();
  }

  Future<void> step([_Ctl? ctl]) async {
    drive(ctl ?? _Ctl());
    await tick();
  }

  Future<void> push(_Store s) async {
    drive(_Ctl()..push = s);
    expect(b(dut.full), isFalse, reason: 'push $s into a full buffer');
    await tick();
  }

  /// Puts a load on the compare inputs with no clock edge.
  void load(int addr, int size) {
    loadValid.put(1);
    loadAddr.put(addr);
    loadSize.put(size);
  }

  Future<void> runUntilEmpty({int limit = 2000}) async {
    for (var i = 0; i < limit; i++) {
      drive(_Ctl());
      if (b(dut.empty) && !busy) return;
      await tick();
    }
    fail('the buffer did not drain in $limit cycles');
  }
}

const _never = 1 << 30;
int _slow(int _) => _never;

void _expectWrites(List<_Write> got, List<_Store> want) {
  expect(got.length, want.length, reason: 'writes $got, want $want');
  for (var i = 0; i < want.length; i++) {
    final w = want[i];
    expect(got[i].addr, w.addr, reason: 'write $i addr, $got');
    expect(got[i].bytes, w.bytes, reason: 'write $i size, $got');
    expect(
      got[i].value & ((1 << (8 << w.size)) - 1),
      w.value,
      reason: 'write $i data, $got',
    );
  }
}

/// Reference forward for a load: the youngest store with a byte in the
/// load must hold every load byte. Any MMIO store makes the load wait.
({bool hit, bool partial, int data}) _refForward(
  List<_Store> q,
  int addr,
  int size,
  int xlen,
) {
  final lanes = xlen ~/ 8;
  final lWord = addr ~/ lanes;
  final lLane = addr % lanes;
  final lMask = ((1 << (1 << size)) - 1) << lLane & ((1 << lanes) - 1);
  if (q.any((s) => s.mmio)) return (hit: false, partial: true, data: 0);
  for (final s in q.reversed) {
    final sLane = s.addr % lanes;
    final sMask = ((1 << s.bytes) - 1) << sLane & ((1 << lanes) - 1);
    if (s.addr ~/ lanes != lWord || sMask & lMask == 0) continue;
    if (lMask & ~sMask != 0) return (hit: false, partial: true, data: 0);
    final shift = (lLane - sLane) * 8;
    final loadBits = (1 << (8 << size)) - 1;
    return (hit: true, partial: false, data: s.value >> shift & loadBits);
  }
  return (hit: false, partial: false, data: 0);
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('entries out of range throw', () {
    for (final n in [0, 1, 5, 8]) {
      expect(
        () => InOrderStoreBuffer(
          Logic(),
          Logic(),
          DataPortInterface(71, 64),
          pushValid: Logic(),
          pushAddr: Logic(width: 64),
          pushData: Logic(width: 64),
          pushSize: Logic(width: 2),
          pushMmio: Logic(),
          loadValid: Logic(),
          loadAddr: Logic(width: 64),
          loadSize: Logic(width: 2),
          drainReq: Logic(),
          busErrorAck: Logic(),
          entries: n,
        ),
        throwsArgumentError,
        reason: 'entries $n',
      );
    }
  });

  test('a port that is not xlen plus a size prefix throws', () {
    expect(
      () => InOrderStoreBuffer(
        Logic(),
        Logic(),
        DataPortInterface(64, 64),
        pushValid: Logic(),
        pushAddr: Logic(width: 64),
        pushData: Logic(width: 64),
        pushSize: Logic(width: 2),
        pushMmio: Logic(),
        loadValid: Logic(),
        loadAddr: Logic(width: 64),
        loadSize: Logic(width: 2),
        drainReq: Logic(),
        busErrorAck: Logic(),
      ),
      throwsArgumentError,
    );
  });

  test('three stores drain in order with a random done latency', () async {
    final r = Random(7);
    final rig = _Rig(latency: (_) => 1 + r.nextInt(6));
    await rig.start();
    final stores = [
      _Store(0x100, 0x1122334455667788, 3),
      _Store(0x10a, 0xbeef, 1),
      _Store(0x203, 0x5a, 0),
    ];
    for (final s in stores) {
      await rig.push(s);
    }
    await rig.runUntilEmpty();
    _expectWrites(rig.writes, stores);
    await rig.stop();
  });

  test('empty stays low until the last done', () async {
    final rig = _Rig(latency: (a) => a == 0x100 ? 3 : 5);
    await rig.start();
    rig.drive(_Ctl());
    expect(rig.b(rig.dut.empty), isTrue, reason: 'empty after reset');
    for (final l in [rig.port.addr, rig.port.data, rig.dut.drainBusErrorAddr]) {
      expect(l.value.isValid, isTrue, reason: '${l.name} is X after reset');
    }
    await rig.tick();
    await rig.push(_Store(0x100, 1, 2));
    await rig.push(_Store(0x108, 2, 2));
    var lastDone = -1;
    for (var i = 0; i < 40; i++) {
      rig.drive(_Ctl());
      final empty = rig.b(rig.dut.empty);
      if (rig.doneCycles.length == 2 && lastDone < 0) {
        lastDone = rig.doneCycles.last;
      }
      if (lastDone < 0 || rig.cycle <= lastDone) {
        expect(empty, isFalse, reason: 'empty at cycle ${rig.cycle}');
      } else {
        expect(empty, isTrue, reason: 'not empty at cycle ${rig.cycle}');
      }
      await rig.tick();
    }
    expect(lastDone, isNonNegative);
    await rig.stop();
  });

  test('a load that matches the youngest store forwards its data', () async {
    final rig = _Rig(latency: _slow);
    await rig.start();
    await rig.push(_Store(0x100, 0x1122334455667788, 3));
    await rig.push(_Store(0x104, 0xaabbccdd, 2));
    rig.drive(_Ctl());
    for (final (addr, size, want) in [
      (0x104, 2, 0xaabbccdd),
      (0x105, 0, 0xcc),
      (0x106, 1, 0xaabb),
      (0x100, 2, 0x55667788),
      (0x102, 0, 0x66),
    ]) {
      rig.load(addr, size);
      final why = 'load 0x${addr.toRadixString(16)} size $size';
      expect(rig.b(rig.dut.fwdHit), isTrue, reason: why);
      expect(rig.b(rig.dut.fwdPartial), isFalse, reason: why);
      expect(rig.v(rig.dut.fwdData), want, reason: why);
    }
    rig.load(0x108, 3);
    expect(rig.b(rig.dut.fwdHit), isFalse);
    expect(rig.b(rig.dut.fwdPartial), isFalse);
    rig.loadValid.put(0);
    rig.load(0x104, 2);
    rig.loadValid.put(0);
    expect(rig.b(rig.dut.fwdHit), isFalse, reason: 'hit with no load');
    await rig.stop();
  });

  test('a byte overlap that is not a full match sets fwdPartial', () async {
    final rig = _Rig(latency: _slow);
    await rig.start();
    await rig.push(_Store(0x200, 0xdeadbeef, 2));
    rig.drive(_Ctl());
    for (final (addr, size) in [(0x200, 3), (0x202, 2), (0x203, 1)]) {
      rig.load(addr, size);
      final why = 'load 0x${addr.toRadixString(16)} size $size';
      expect(rig.b(rig.dut.fwdPartial), isTrue, reason: why);
      expect(rig.b(rig.dut.fwdHit), isFalse, reason: why);
    }
    rig.load(0x204, 2);
    expect(rig.b(rig.dut.fwdPartial), isFalse);
    expect(rig.b(rig.dut.fwdHit), isFalse);
    await rig.stop();
  });

  test('the youngest overlapping store wins over an older one', () async {
    final rig = _Rig(latency: _slow);
    await rig.start();
    // The older store covers the load, the younger one changes a byte.
    await rig.push(_Store(0x300, 0x1122334455667788, 3));
    await rig.push(_Store(0x301, 0xee, 0));
    // The younger store covers the load, the older one also overlaps.
    await rig.push(_Store(0x400, 0x11, 0));
    await rig.push(_Store(0x400, 0xaabbccdd, 2));
    rig.drive(_Ctl());
    rig.load(0x300, 2);
    expect(rig.b(rig.dut.fwdHit), isFalse, reason: 'stale older bytes');
    expect(rig.b(rig.dut.fwdPartial), isTrue);
    rig.load(0x301, 0);
    expect(rig.b(rig.dut.fwdHit), isTrue);
    expect(rig.v(rig.dut.fwdData), 0xee);
    rig.load(0x304, 2);
    expect(rig.b(rig.dut.fwdHit), isTrue);
    expect(rig.v(rig.dut.fwdData), 0x11223344);
    rig.load(0x400, 0);
    expect(rig.b(rig.dut.fwdHit), isTrue);
    expect(rig.v(rig.dut.fwdData), 0xdd);
    await rig.stop();
  });

  test('an MMIO store drains alone and never forwards', () async {
    final rig = _Rig(latency: (a) => 4);
    await rig.start();
    final stores = [
      _Store(0x1000, 0x41, 0, mmio: true),
      _Store(0x1000, 0x42, 0, mmio: true),
      _Store(0x2000, 0x1234, 1),
      _Store(0x2002, 0x5678, 1),
    ];
    await rig.push(stores[0]);
    rig.drive(_Ctl());
    for (final addr in [0x1000, 0x3000]) {
      rig.load(addr, 0);
      final why = 'load 0x${addr.toRadixString(16)} with MMIO queued';
      expect(rig.b(rig.dut.fwdHit), isFalse, reason: why);
      expect(rig.b(rig.dut.fwdPartial), isTrue, reason: why);
    }
    rig.loadValid.put(0);
    await rig.tick();
    for (final s in stores.skip(1)) {
      await rig.step();
      await rig.push(s);
    }
    await rig.runUntilEmpty();
    _expectWrites(rig.writes, stores);
    await rig.stop();
  });

  test('a full buffer holds back a push', () async {
    final rig = _Rig(entries: 2, latency: (a) => 6);
    await rig.start();
    final a = _Store(0x100, 1, 2);
    final bb = _Store(0x108, 2, 2);
    final c = _Store(0x110, 3, 2);
    await rig.push(a);
    await rig.push(bb);
    // A push into the full buffer is not taken.
    for (var i = 0; i < 3; i++) {
      rig.drive(_Ctl()..push = c);
      expect(rig.b(rig.dut.full), isTrue, reason: 'full at ${rig.cycle}');
      await rig.tick();
    }
    var pushed = false;
    for (var i = 0; i < 40 && !pushed; i++) {
      rig.drive(_Ctl()..push = c);
      pushed = !rig.b(rig.dut.full);
      await rig.tick();
    }
    expect(pushed, isTrue);
    await rig.runUntilEmpty();
    _expectWrites(rig.writes, [a, bb, c]);
    await rig.stop();
  });

  test('full and fwdPartial follow the inputs in the same cycle', () async {
    final rig = _Rig(latency: _slow);
    await rig.start();
    await rig.push(_Store(0x100, 0xff, 0));
    rig.drive(_Ctl());
    expect(rig.b(rig.dut.full), isFalse);
    rig.drainReq.put(1);
    expect(rig.b(rig.dut.full), isFalse, reason: 'drainReq sets full');
    rig.drainReq.put(0);
    rig.load(0x100, 1);
    expect(rig.b(rig.dut.fwdPartial), isTrue);
    rig.loadAddr.put(0x101);
    expect(rig.b(rig.dut.fwdPartial), isFalse);
    rig.loadSize.put(0);
    rig.loadAddr.put(0x100);
    expect(rig.b(rig.dut.fwdPartial), isFalse);
    expect(rig.b(rig.dut.fwdHit), isTrue);
    await rig.stop();
  });

  test('drainReq empties the buffer and does not set full', () async {
    final rig = _Rig(latency: (a) => 3);
    await rig.start();
    final stores = [_Store(0x100, 1, 3), _Store(0x108, 2, 3)];
    for (final s in stores) {
      await rig.push(s);
    }
    var cycles = 0;
    while (cycles < 100) {
      rig.drive(_Ctl()..drain = true);
      expect(rig.b(rig.dut.full), isFalse, reason: 'full at ${rig.cycle}');
      if (rig.b(rig.dut.empty) && !rig.busy) break;
      await rig.tick();
      cycles++;
    }
    expect(rig.b(rig.dut.empty), isTrue);
    _expectWrites(rig.writes, stores);
    await rig.stop();
  });

  test('a push in the cycle that drainReq rises is taken and empty waits '
      'for its done', () async {
    final rig = _Rig(latency: (a) => 3);
    await rig.start();
    final a = _Store(0x100, 1, 3);
    final late = _Store(0x108, 2, 3);
    await rig.push(a);
    rig.drive(
      _Ctl()
        ..drain = true
        ..push = late,
    );
    expect(rig.b(rig.dut.full), isFalse, reason: 'push held back on drain');
    await rig.tick();
    var lastDone = -1;
    for (var i = 0; i < 40; i++) {
      rig.drive(_Ctl()..drain = true);
      if (rig.doneCycles.length == 2 && lastDone < 0) {
        lastDone = rig.doneCycles.last;
      }
      final empty = rig.b(rig.dut.empty);
      if (lastDone < 0 || rig.cycle <= lastDone) {
        expect(empty, isFalse, reason: 'empty at cycle ${rig.cycle}');
      } else {
        expect(empty, isTrue, reason: 'not empty at cycle ${rig.cycle}');
      }
      await rig.tick();
    }
    expect(lastDone, isNonNegative);
    _expectWrites(rig.writes, [a, late]);
    await rig.stop();
  });
  test('a bus error on a drained store is held until acknowledged and '
      'later stores still drain', () async {
    final rig = _Rig(latency: (a) => 2, busError: {0x108, 0x118});
    await rig.start();
    final stores = [
      _Store(0x100, 1, 3),
      _Store(0x108, 2, 3),
      _Store(0x110, 3, 3),
      _Store(0x118, 4, 3),
    ];
    for (final s in stores) {
      await rig.push(s);
    }
    await rig.runUntilEmpty();
    _expectWrites(rig.writes, stores);
    // The first error stays, a later one does not replace it.
    for (var i = 0; i < 20; i++) {
      await rig.step();
      expect(rig.b(rig.dut.drainBusError), isTrue);
      expect(rig.v(rig.dut.drainBusErrorAddr), 0x108);
    }
    await rig.step(_Ctl()..ack = true);
    rig.drive(_Ctl());
    expect(rig.b(rig.dut.drainBusError), isFalse);
    await rig.tick();
    await rig.push(_Store(0x200, 5, 3));
    await rig.runUntilEmpty();
    for (var i = 0; i < 5; i++) {
      await rig.step();
      expect(rig.b(rig.dut.drainBusError), isFalse);
    }
    await rig.stop();
  });

  test('an error in the acknowledge cycle is kept', () async {
    final rig = _Rig(latency: (a) => 2, busError: {0x100, 0x108});
    await rig.start();
    await rig.push(_Store(0x100, 1, 3));
    await rig.push(_Store(0x108, 2, 3));
    // Acknowledge in the cycle of the second done.
    while (rig.doneCycles.isEmpty) {
      await rig.step();
    }
    for (var i = 0; i < 20; i++) {
      final ctl = _Ctl();
      rig.drive(ctl);
      if (rig.b(rig.port.done)) {
        rig.busErrorAck.put(1);
        await rig.tick();
        break;
      }
      await rig.tick();
    }
    rig.drive(_Ctl());
    expect(rig.b(rig.dut.drainBusError), isTrue);
    expect(rig.v(rig.dut.drainBusErrorAddr), 0x108);
    await rig.stop();
  });

  for (final xlen in [64, 32]) {
    for (final n in [2, 3, 4]) {
      test('random pushes and loads match the reference, xlen $xlen, '
          '$n entries', () async {
        final r = Random(100 * n + xlen);
        final rig = _Rig(
          entries: n,
          xlen: xlen,
          latency: (_) => 1 + r.nextInt(r.nextBool() ? 2 : 8),
        );
        await rig.start();
        final lanes = xlen ~/ 8;
        final maxSize = xlen == 64 ? 3 : 2;
        int addrOf(int size) =>
            0x100 +
            r.nextInt(4) * lanes +
            (r.nextInt(lanes) & ~((1 << size) - 1));
        final q = <_Store>[];
        final want = <_Store>[];
        var hits = 0, partials = 0;
        for (var i = 0; i < 1500; i++) {
          final ctl = _Ctl();
          if (r.nextInt(3) == 0) {
            final size = r.nextInt(maxSize + 1);
            final data = r.nextInt(1 << 32) | r.nextInt(1 << 31) << 32;
            ctl.push = _Store(
              addrOf(size),
              xlen == 64 ? data : data & 0xffffffff,
              size,
              mmio: r.nextInt(20) == 0,
            );
          } else if (r.nextBool()) {
            ctl.loadSize = r.nextInt(maxSize + 1);
            ctl.loadAddr = addrOf(ctl.loadSize);
          }
          ctl.drain = r.nextInt(15) == 0;
          final doneNow = rig.busy && rig.remaining == 1;
          rig.drive(ctl);
          final why = 'cycle ${rig.cycle} q=$q';
          expect(rig.b(rig.dut.full), q.length == n, reason: why);
          expect(rig.b(rig.dut.empty), q.isEmpty, reason: why);
          if (ctl.loadAddr != null) {
            final ref = _refForward(q, ctl.loadAddr!, ctl.loadSize, xlen);
            final lw =
                'load 0x${ctl.loadAddr!.toRadixString(16)} '
                'size ${ctl.loadSize} $why';
            expect(rig.b(rig.dut.fwdHit), ref.hit, reason: lw);
            expect(rig.b(rig.dut.fwdPartial), ref.partial, reason: lw);
            if (ref.hit) {
              expect(rig.s(rig.dut.fwdData), ref.data, reason: lw);
              hits++;
            }
            if (ref.partial) partials++;
          }
          final taken = ctl.push != null && q.length < n;
          if (doneNow) q.removeAt(0);
          if (taken) {
            q.add(ctl.push!);
            want.add(ctl.push!);
          }
          await rig.tick();
        }
        await rig.runUntilEmpty();
        _expectWrites(rig.writes, want);
        expect(hits, greaterThan(20));
        expect(partials, greaterThan(20));
        await rig.stop();
      });
    }
  }
}
