import 'dart:async';
import 'package:river/river.dart';
import 'package:river_hdl/src/core/physical_l1.dart';
import 'package:river_hdl/src/dma_snoop_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// One request on the bus side of the stage, from the rise of `cyc` to its
/// fall.
class _Txn {
  final bool write;
  final int addr;
  final int len;
  final int sel;
  var beats = 0;
  var lastSeen = false;
  _Txn(this.write, this.addr, this.len, this.sel);
}

/// The stage with a byte memory behind it. RAM is 0x1000 to 0x1fff, and every
/// other address is a device.
class _Bench {
  static const lineSize = 32;
  static const ramBase = 0x1000;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic()..inject(1);
  final valid = Logic()..inject(0);
  final addr = Logic(width: 64)..inject(0);
  final write = Logic()..inject(0);
  final data = Logic(width: 64)..inject(0);
  final size = Logic(width: 3)..inject(3);
  final fetch = Logic()..inject(0);
  final walk = Logic()..inject(0);
  final flush = Logic()..inject(0);
  final ack = Logic()..inject(0);
  final error = Logic()..inject(0);
  final rdata = Logic(width: 64)..inject(0);
  late final RiverPhysicalL1 stage;

  final memory = <int, int>{};
  final txns = <_Txn>[];

  /// Cycles from a beat on the bus to its answer.
  int latency;

  /// Beat of the next read burst that gets an error, then null again.
  int? failBeat;

  /// Builds the data cache with a snoop and a DMA master port in front of it.
  final bool snoop;
  RiverDmaSnoopStage? tap;
  final _dma = <String, Logic>{};
  var cycle = 0;

  _Txn? _open;
  var _wait = 0;

  _Bench({this.latency = 0, this.snoop = false});

  int byteAt(int a) => memory[a] ?? (a * 7 + 3) & 0xff;

  BigInt word(int a) {
    var w = BigInt.zero;
    for (var i = 7; i >= 0; i--) {
      w = (w << 8) | BigInt.from(byteAt(a + i));
    }
    return w;
  }

  Future<void> start() async {
    if (snoop) {
      final t = tap = RiverDmaSnoopStage(
        ports: {
          'dma': Axi4Interface(addressWidth: 64, dataWidth: 64, idWidth: 1),
        },
        lineSize: lineSize,
        addressWidth: 64,
      );
      t.input('clk').srcConnection! <= clk;
      t.input('reset').srcConnection! <= reset;
      for (final MapEntry(key: name, value: port) in t.inputs.entries) {
        if (name.startsWith('dma_')) {
          port.srcConnection! <=
              (_dma[name] = Logic(name: 'tb_$name', width: port.width)
                ..inject(0));
        }
      }
    }
    stage = RiverPhysicalL1(
      clk,
      reset,
      valid,
      addr,
      write,
      data,
      size,
      fetch,
      walk,
      flush,
      ack,
      error,
      rdata,
      config: HarborL1CacheConfig.split(
        iSize: 256,
        dSize: 256,
        ways: 1,
        lineSize: lineSize,
      ),
      pma: const HarborPmaConfig(
        regions: [HarborPmaRegion.memory(start: ramBase, size: 0x1000)],
      ),
      invalValid: tap?.output('inval_valid'),
      invalAddr: tap?.output('inval_addr'),
      invalHold: tap?.output('inval_hold'),
    );
    if (snoop) {
      tap!.input('inval_busy').srcConnection! <= stage.output('inval_busy');
      tap!.input('fill_line').srcConnection! <= stage.output('fill_line');
      await tap!.build();
    }
    await stage.build();
    clk.negedge.listen((_) {
      cycle++;
      _memory();
    });
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    await tick();
    await tick();
    reset.inject(0);
    // The valid bits clear after reset before the caches answer.
    for (var i = 0; i < 80; i++) {
      await tick();
    }
  }

  void _memory() {
    ack.inject(0);
    error.inject(0);
    if (reset.value.toBool()) return;
    if (!stage.output('cyc').value.toBool()) {
      _open = null;
      _wait = 0;
      return;
    }
    final a = stage.output('addr').value.toInt();
    final we = stage.output('we').value.toBool();
    final sel = stage.output('sel').value.toInt();
    final len = stage.output('len').value.toInt();
    final txn = _open ??= () {
      final t = _Txn(we, a, len, sel);
      txns.add(t);
      return t;
    }();
    if (_wait < latency) {
      _wait++;
      return;
    }
    _wait = 0;
    expect(a, txn.addr + 8 * txn.beats, reason: 'beats go up by one word');
    expect(len, txn.len, reason: 'the length holds for the request');
    final isLast = stage.output('last').value.toBool();
    expect(isLast, txn.beats == txn.len);
    txn.lastSeen = isLast;
    if (we) {
      final d = stage.output('data').value.toBigInt();
      for (var i = 0; i < 8; i++) {
        if (sel & (1 << i) != 0) {
          memory[a + i] = ((d >> (8 * i)) & BigInt.from(0xff)).toInt();
        }
      }
      ack.inject(1);
    } else {
      if (failBeat == txn.beats) {
        failBeat = null;
        error.inject(1);
      } else {
        rdata.inject(word(a));
        ack.inject(1);
      }
    }
    txn.beats++;
  }

  Future<void> tick() => clk.nextNegedge;

  /// One word write from the DMA master. The fabric side takes the write in
  /// one cycle and gives its response at once, so only the snoop can delay
  /// the response to the master. Returns the cycle of the first invalidate
  /// and the cycles of the response on the fabric side and at the master.
  Future<({int inval, int fabric, int master})> dmaWrite(
    int a,
    BigInt value,
  ) async {
    final t = tap!;
    void drive(String name, Object v) => _dma['dma_$name']!.inject(v);
    drive('down_AWREADY', 1);
    drive('down_WREADY', 1);
    drive('up_BREADY', 1);
    drive('up_AWADDR', a);
    drive('up_AWSIZE', 3);
    drive('up_AWBURST', 1);
    drive('up_WDATA', value);
    drive('up_WSTRB', 0xff);
    drive('up_WLAST', 1);
    drive('up_AWVALID', 1);
    drive('up_WVALID', 1);
    await tick();
    drive('up_AWVALID', 0);
    drive('up_WVALID', 0);
    for (var i = 0; i < 8; i++) {
      memory[a + i] = ((value >> (8 * i)) & BigInt.from(0xff)).toInt();
    }
    drive('down_BVALID', 1);
    final fabric = cycle;
    int? inval;
    for (var n = 0; n < 200; n++) {
      if (inval == null && t.output('inval_valid').value.toBool()) {
        inval = cycle;
      }
      if (t.output('dma_up_BVALID').value.toBool()) {
        final master = cycle;
        // The fabric side sees the handshake in the same cycle.
        expect(t.output('dma_down_BREADY').value.toBool(), isTrue);
        await tick();
        drive('down_BVALID', 0);
        return (inval: inval ?? -1, fabric: fabric, master: master);
      }
      await tick();
    }
    fail('no write response for 0x${a.toRadixString(16)}');
  }

  /// One request from the MMU side. Returns the response data in the lanes
  /// of the bus word, or null for an error.
  Future<BigInt?> access(
    int a, {
    bool store = false,
    int value = 0,
    int bytesLog = 3,
    bool isFetch = false,
    bool isWalk = false,
  }) async {
    addr.inject(a);
    write.inject(store);
    data.inject(value);
    size.inject(bytesLog);
    fetch.inject(isFetch);
    walk.inject(isWalk);
    valid.inject(1);
    for (var n = 0; n < 400; n++) {
      await tick();
      final ok = stage.output('response_ack').value.toBool();
      final bad = stage.output('response_error').value.toBool();
      if (ok || bad) {
        final result = stage.output('response_data').value.toBigInt();
        await tick();
        valid.inject(0);
        await tick();
        await tick();
        return ok ? result : null;
      }
    }
    fail('no response for 0x${a.toRadixString(16)}');
  }

  Future<void> stop() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  }
}

void main() {
  tearDown(Simulator.reset);
  snoopTests();

  for (final isFetch in [false, true]) {
    final kind = isFetch ? 'fetch' : 'load';
    test('a $kind refill is one burst and the line then hits', () async {
      final b = _Bench(latency: 2);
      await b.start();
      try {
        expect(await b.access(0x1050, isFetch: isFetch), b.word(0x1050));
        expect(b.txns, hasLength(1));
        final t = b.txns.single;
        expect(t.write, isFalse);
        expect(t.addr, 0x1040);
        expect(t.len, 3);
        expect(t.beats, 4);
        expect(t.lastSeen, isTrue);
        for (final a in [0x1040, 0x1048, 0x1050, 0x1058]) {
          expect(await b.access(a, isFetch: isFetch), b.word(a));
        }
        expect(b.txns, hasLength(1), reason: 'the line answers with no bus');
        expect(await b.access(0x1060, isFetch: isFetch), b.word(0x1060));
        expect(b.txns, hasLength(2));
      } finally {
        await b.stop();
      }
    });
  }

  test('a store hit keeps the line and a load gets the new bytes', () async {
    final b = _Bench();
    await b.start();
    try {
      var line = 0x1100;
      for (var bytesLog = 0; bytesLog <= 3; bytesLog++) {
        final bytes = 1 << bytesLog;
        for (var lane = 0; lane < 8; lane += bytes) {
          line += 0x20;
          final word = line + 8;
          expect(await b.access(word), b.word(word));
          final before = b.txns.length;
          final value = 0x1122334455667788 + lane * 0x0101 + bytesLog;
          expect(
            await b.access(
              word + lane,
              store: true,
              value: value,
              bytesLog: bytesLog,
            ),
            isNotNull,
          );
          // The store waits in the store slot before it goes on the bus.
          for (var i = 0; i < 80 && b.txns.length == before; i++) {
            await b.tick();
          }
          expect(b.txns, hasLength(before + 1));
          final t = b.txns.last;
          expect(t.write, isTrue);
          expect(t.len, 0);
          expect(t.sel, ((1 << bytes) - 1) << lane);
          // The memory model has the store, and the line must match it.
          final want = b.word(word);
          final mask = (BigInt.one << (8 * bytes)) - BigInt.one;
          expect((want >> (8 * lane)) & mask, BigInt.from(value) & mask);
          expect(await b.access(word), want);
          expect(await b.access(line), b.word(line));
          expect(
            b.txns,
            hasLength(before + 1),
            reason: 'size $bytes lane $lane: the line stays valid',
          );
        }
      }
    } finally {
      await b.stop();
    }
  });

  for (final isFetch in [false, true]) {
    final kind = isFetch ? 'fetch' : 'load';
    // The cache stops the simulation when the stage gives it a beat count
    // or a last beat that does not match the burst, so these cases also
    // check that an error leaves the burst whole.
    for (var failBeat = 0; failBeat < 4; failBeat++) {
      test('an error on beat $failBeat faults the $kind', () async {
        final b = _Bench(latency: 1);
        await b.start();
        try {
          b.failBeat = failBeat;
          expect(await b.access(0x1208, isFetch: isFetch), isNull);
          expect(b.txns, hasLength(1));
          expect(
            b.txns.single.beats,
            failBeat + 1,
            reason: 'the error ends the cycle',
          );
          // A fetch keeps its fault until the fetch moves to another address.
          if (isFetch) {
            expect(await b.access(0x1300, isFetch: true), b.word(0x1300));
          }
          final before = b.txns.length;
          for (final a in [0x1200, 0x1208, 0x1210, 0x1218]) {
            expect(await b.access(a, isFetch: isFetch), b.word(a));
          }
          expect(b.txns, hasLength(before + 1), reason: 'no line was valid');
          expect(b.txns.last.beats, 4);
          expect(b.txns.last.lastSeen, isTrue);
        } finally {
          await b.stop();
        }
      });
    }
  }
}

void snoopTests() {
  test('a DMA write to a cached line is seen by the next load', () async {
    final b = _Bench(snoop: true);
    await b.start();
    try {
      expect(await b.access(0x1400), b.word(0x1400));
      expect(await b.access(0x1440), b.word(0x1440));
      expect(b.txns, hasLength(2));
      final old = b.word(0x1408);
      final value = old ^ BigInt.from(0x5a5a5a5a);
      final w = await b.dmaWrite(0x1408, value);
      expect(w.inval, greaterThan(0), reason: 'the line gets an invalidate');
      expect(
        w.master,
        greaterThan(w.inval),
        reason: 'the response waits for the invalidate',
      );
      expect(w.master, greaterThan(w.fabric));
      expect(b.stage.output('inval_busy').value.toBool(), isFalse);
      // The master has its response, so a load from now on must miss.
      expect(await b.access(0x1408), value);
      expect(b.txns, hasLength(3), reason: 'the written line is gone');
      expect(await b.access(0x1440), b.word(0x1440));
      expect(b.txns, hasLength(3), reason: 'the other line stays');
    } finally {
      await b.stop();
    }
  });

  test('a DMA write during the refill of its line drops the line', () async {
    final b = _Bench(latency: 6, snoop: true);
    await b.start();
    try {
      // Start the load, then write the line while its refill is on the bus.
      final load = b.access(0x1500);
      while (b.txns.isEmpty || b.txns.last.beats < 2) {
        await b.tick();
      }
      final value = BigInt.parse('1122334455667788', radix: 16);
      final write = b.dmaWrite(0x1500, value);
      final seen = await load;
      await write;
      expect(seen, isNotNull);
      expect(b.txns, hasLength(1));
      expect(await b.access(0x1500), value);
      expect(b.txns, hasLength(2), reason: 'the refill did not stay valid');
      expect(await b.access(0x1508), b.word(0x1508));
      expect(b.txns, hasLength(2));
    } finally {
      await b.stop();
    }
  });

  for (final snoop in [true, false]) {
    final what = snoop ? 'keeps' : 'empties';
    test('a device store $what the data cache, snoop=$snoop', () async {
      final b = _Bench(snoop: snoop);
      await b.start();
      try {
        expect(await b.access(0x1700), b.word(0x1700));
        expect(b.txns, hasLength(1));
        expect(
          await b.access(0x8000, store: true, value: 0x55, bytesLog: 0),
          isNotNull,
        );
        for (var i = 0; i < 20; i++) {
          await b.tick();
        }
        expect(b.txns, hasLength(2));
        expect(b.txns.last.write, isTrue);
        expect(await b.access(0x1700), b.word(0x1700));
        expect(b.txns, hasLength(snoop ? 2 : 3));
      } finally {
        await b.stop();
      }
    });
  }

  test('a walker write empties the data cache with a snoop', () async {
    final b = _Bench(snoop: true);
    await b.start();
    try {
      expect(await b.access(0x1700), b.word(0x1700));
      expect(
        await b.access(0x1f00, store: true, value: 0x99, isWalk: true),
        isNotNull,
      );
      for (var i = 0; i < 20; i++) {
        await b.tick();
      }
      expect(b.txns, hasLength(2));
      expect(await b.access(0x1700), b.word(0x1700));
      expect(b.txns, hasLength(3));
    } finally {
      await b.stop();
    }
  });
}
