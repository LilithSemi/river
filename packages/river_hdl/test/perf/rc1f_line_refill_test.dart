import 'dart:async';
import 'dart:io';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// rc1-f on a memory that takes [_latency] cycles for each bus request and
/// then gives the beats of a burst one for each cycle, as an SDRAM or DDR3
/// controller does. RIVER_MEM_LATENCY sets another latency.
///
/// The cases print the cycle count of a straight-line block and of a copy
/// loop, and check that each line refill is one request on the bus.
final _latency =
    int.tryParse(Platform.environment['RIVER_MEM_LATENCY'] ?? '') ?? 8;

final _trace = Platform.environment['RIVER_BUS_TRACE']?.isNotEmpty ?? false;

// The AXI memory takes this many writes before it stops taking more, as the
// DDR3 slave does.
const _writeDepth = 8;

const _okay = 0;
const _exOkay = 1;

/// How the AXI memory answers an access with ARLOCK or AWLOCK.
enum _Exclusive {
  /// No exclusive support. Each access is a plain access with OKAY.
  none,

  /// One reserved doubleword. An ARLOCK read sets it. An AWLOCK write gets
  /// EXOKAY and lands only while it holds the reservation. Each write to
  /// the doubleword clears the reservation.
  monitor,

  /// An ARLOCK read gets EXOKAY. An AWLOCK write gets OKAY and is dropped.
  lost,

  /// As [monitor], but before the first AWLOCK write lands, another master
  /// adds 0x11 to the reserved doubleword. That write gets OKAY and is
  /// dropped.
  failOnce,
}

RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
    pma: const HarborPmaConfig(
      regions: [HarborPmaRegion(start: 0, size: 0x10000)],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

class _Run {
  var cycles = 0;
  var readRequests = 0;
  var readBeats = 0;
  var writeRequests = 0;
  // The most writes that had their request but not yet their response.
  var writesInFlight = 0;
  // Bus cycles, also after the end of the program, and the bus cycle of
  // each write request and each write response.
  var busCycles = 0;
  final writeRequestCycles = <int>[];
  final writeRequestAddrs = <int>[];
  final writeResponseCycles = <int>[];
  // The bus cycle in which each fence starts.
  final fenceCycles = <int>[];
  var inFence = false;
  final readLens = <int>{};
  // The address and length of each read with ARLOCK, and the bus cycle of
  // its request.
  final lockedReads = <({int addr, int len, int cycle})>[];
  // The address and strobes of each write with AWLOCK, and the bus cycle of
  // its request.
  final lockedWrites = <({int addr, int strobes, int cycle})>[];
  final memory = <int, int>{};

  int byteAt(int a) => memory[a] ?? 0;

  BigInt word(int a) {
    var w = BigInt.zero;
    for (var i = 7; i >= 0; i--) {
      w = (w << 8) | BigInt.from(byteAt(a + i));
    }
    return w;
  }

  void store(int a, BigInt d, int strobes) {
    for (var i = 0; i < 8; i++) {
      if (strobes & (1 << i) != 0) {
        memory[a + i] = ((d >> (8 * i)) & BigInt.from(0xff)).toInt();
      }
    }
  }

  void loadWords(int base, List<int> words) {
    for (final (i, w) in words.indexed) {
      for (var b = 0; b < 4; b++) {
        memory[base + 4 * i + b] = (w >> (8 * b)) & 0xff;
      }
    }
  }
}

/// A Wishbone memory. A request is one CYC, so the beats of a registered
/// feedback burst come back to back after one wait.
void _wishboneMemory(RiverCore core, Logic clk, Logic reset, _Run run) {
  final ack = Logic(name: 'tbAck')..inject(0);
  final miso = Logic(name: 'tbMiso', width: 64)..inject(0);
  core.input('dataBus_ACK').srcConnection! <= ack;
  core.input('dataBus_DAT_MISO').srcConnection! <= miso;
  final err = core.tryInput('dataBus_ERR');
  if (err != null) err.srcConnection! <= Const(0);

  var wait = 0;
  var open = false;
  clk.negedge.listen((_) {
    ack.inject(0);
    if (reset.value.toBool() || !core.output('dataBus_CYC').value.toBool()) {
      wait = 0;
      open = false;
      return;
    }
    if (wait < _latency) {
      wait++;
      return;
    }
    final a = core.output('dataBus_ADR').value.toInt();
    final we = core.output('dataBus_WE').value.toBool();
    if (we) {
      run.store(
        a,
        core.output('dataBus_DAT_MOSI').value.toBigInt(),
        core.output('dataBus_SEL').value.toInt(),
      );
      if (!open) run.writeRequests++;
    } else {
      miso.inject(run.word(a));
      if (!open) run.readRequests++;
      run.readBeats++;
    }
    open = true;
    ack.inject(1);
  });
}

/// An AXI4 or AXI4-Lite memory with one read and one write in flight.
void _axiMemory(
  RiverCore core,
  Logic clk,
  Logic reset,
  _Run run, {
  required int writeLatency,
  _Exclusive exclusive = _Exclusive.none,
}) {
  Logic drive(String name, [int width = 1]) {
    final l = Logic(name: 'tb_$name', width: width)..inject(0);
    core.input('dataBus_$name').srcConnection! <= l;
    return l;
  }

  final arReady = drive('ARREADY');
  final rValid = drive('RVALID');
  final rData = drive('RDATA', 64);
  final rResp = drive('RRESP', 2);
  final awReady = drive('AWREADY');
  final wReady = drive('WREADY');
  final bValid = drive('BVALID');
  final bResp = drive('BRESP', 2);
  final rLast = core.tryInput('dataBus_RLAST') == null ? null : drive('RLAST');
  for (final id in ['RID', 'BID']) {
    final port = core.tryInput('dataBus_$id');
    if (port != null) port.srcConnection! <= Const(0, width: port.width);
  }
  // The handshakes are sampled in a clock edge listener, where a flop output
  // can have its new value already. The value before the edge is the one
  // that counts.
  LogicValue before(Logic l) => l.previousValue ?? l.value;
  bool high(String name) => before(core.output('dataBus_$name')).toBool();
  int value(String name) => before(core.output('dataBus_$name')).toInt();

  int? readAddr;
  var readLen = 0;
  var readBeat = 0;
  var readWait = 0;
  var readLock = false;
  int? reserved;
  var failed = false;
  // Writes are taken up to [_writeDepth] at a time. Each one waits
  // [_latency] cycles, lands in memory when its response goes out, and the
  // responses keep the request order.
  final writeAddrs = <({int addr, bool lock})>[];
  final writeBeats = <({BigInt data, int strobes})>[];
  final writes =
      <({int addr, bool lock, BigInt data, int strobes, int wait})>[];
  bool lands(int addr, bool lock) => switch (exclusive) {
    _Exclusive.none => true,
    _Exclusive.monitor => !lock || reserved == addr >> 3,
    _Exclusive.lost => !lock,
    _Exclusive.failOnce => !lock || failed && reserved == addr >> 3,
  };

  clk.posedge.listen((_) {
    if (reset.value.toBool()) return;
    run.busCycles++;
    if (high('ARVALID') && arReady.value.toBool()) {
      readAddr = value('ARADDR');
      final len = core.tryOutput('dataBus_ARLEN');
      readLen = len == null ? 0 : before(len).toInt();
      readBeat = 0;
      readWait = _latency;
      readLock = high('ARLOCK');
      if (readLock) {
        run.lockedReads.add((
          addr: readAddr!,
          len: readLen,
          cycle: run.busCycles,
        ));
        if (exclusive != _Exclusive.none) reserved = readAddr! >> 3;
      }
      run.readRequests++;
      run.readLens.add(readLen);
      if (_trace) {
        // ignore: avoid_print
        print('AR ${readAddr!.toRadixString(16)} len $readLen @${run.cycles}');
      }
    }
    if (rValid.value.toBool() && high('RREADY')) {
      run.readBeats++;
      if (readBeat == readLen) readAddr = null;
      readBeat++;
    }
    if (high('AWVALID') && awReady.value.toBool()) {
      writeAddrs.add((addr: value('AWADDR'), lock: high('AWLOCK')));
      run.writeRequestCycles.add(run.busCycles);
      run.writeRequestAddrs.add(value('AWADDR'));
    }
    if (high('WVALID') && wReady.value.toBool()) {
      writeBeats.add((
        data: before(core.output('dataBus_WDATA')).toBigInt(),
        strobes: value('WSTRB'),
      ));
    }
    if (bValid.value.toBool() && high('BREADY')) {
      final done = writes.removeAt(0);
      if (exclusive == _Exclusive.failOnce && done.lock && !failed) {
        failed = true;
        reserved = null;
        final a = done.addr & ~7;
        run.store(a, run.word(a) + BigInt.from(0x11), 0xff);
      } else if (lands(done.addr, done.lock)) {
        run.store(done.addr, done.data, done.strobes);
        if (reserved == done.addr >> 3) reserved = null;
      }
      run.writeResponseCycles.add(run.busCycles);
    }
    while (writeAddrs.isNotEmpty && writeBeats.isNotEmpty) {
      final beat = writeBeats.removeAt(0);
      final head = writeAddrs.removeAt(0);
      if (head.lock) {
        run.lockedWrites.add((
          addr: head.addr,
          strobes: beat.strobes,
          cycle: run.writeRequestCycles[run.writeRequests],
        ));
      }
      writes.add((
        addr: head.addr,
        lock: head.lock,
        data: beat.data,
        strobes: beat.strobes,
        wait: writeLatency,
      ));
      run.writeRequests++;
      if (writes.length > run.writesInFlight) {
        run.writesInFlight = writes.length;
      }
    }
  });
  clk.negedge.listen((_) {
    final idle = !reset.value.toBool();
    arReady.inject(idle && readAddr == null);
    final writeRoom = writes.length + writeAddrs.length < _writeDepth;
    awReady.inject(idle && writeRoom);
    wReady.inject(idle && writes.length + writeBeats.length < _writeDepth);
    if (readAddr != null && readWait > 0) readWait--;
    final beat = readAddr != null && readWait == 0;
    rValid.inject(beat);
    if (beat) rData.inject(run.word(readAddr! + 8 * readBeat));
    rLast?.inject(beat && readBeat == readLen);
    rResp.inject(readLock && exclusive != _Exclusive.none ? _exOkay : _okay);
    for (final (i, w) in writes.indexed) {
      if (w.wait == 0) continue;
      writes[i] = (
        addr: w.addr,
        lock: w.lock,
        data: w.data,
        strobes: w.strobes,
        wait: w.wait - 1,
      );
    }
    final respond = writes.isNotEmpty && writes.first.wait == 0;
    bValid.inject(respond);
    bResp.inject(
      respond &&
              writes.first.lock &&
              exclusive != _Exclusive.none &&
              lands(writes.first.addr, true)
          ? _exOkay
          : _okay,
    );
  });
}

Future<_Run> _run(
  HarborFabricKind kind,
  List<int> program,
  int endPc, {
  void Function(_Run run)? setup,
  bool snoop = false,
  int? writeLatency,
  _Exclusive exclusive = _Exclusive.none,
  // Bus cycles after the first ARLOCK read to send one snoop invalidate of
  // its line, as a write of another master does.
  int? invalAfterLock,
  // The bus cycle of one snoop invalidate of physical line 0.
  int? invalLineZeroAt,
  // The core shares memory with another hart, so its atomics are exclusive.
  bool sharedMemory = false,
  int maxCycles = 400000,
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final invalValid = Logic(name: 'tbInvalValid')..inject(0);
  final invalAddr = Logic(name: 'tbInvalAddr', width: 64)..inject(0);
  final core = RiverCore(
    _rc1f(),
    busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
    fabricKind: kind,
    // The invalidates give the data cache its snoop port and the flush rule
    // that goes with it. They stay low unless [invalAfterLock] is set.
    invalValid: snoop ? invalValid : null,
    invalAddr: snoop ? invalAddr : null,
    invalHold: snoop ? Const(0) : null,
    sharedMemory: sharedMemory,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final run = _Run()..loadWords(0, program);
  setup?.call(run);
  var invalSent = false;
  clk.negedge.listen((_) {
    invalValid.inject(0);
    if (run.busCycles == invalLineZeroAt) {
      invalValid.inject(1);
      invalAddr.inject(0);
      return;
    }
    if (invalAfterLock == null || invalSent || run.lockedReads.isEmpty) return;
    final read = run.lockedReads.first;
    if (run.busCycles - read.cycle < invalAfterLock) return;
    invalValid.inject(1);
    invalAddr.inject(read.addr);
    invalSent = true;
  });
  if (kind == HarborFabricKind.wishbone) {
    _wishboneMemory(core, clk, reset, run);
  } else {
    _axiMemory(
      core,
      clk,
      reset,
      run,
      writeLatency: writeLatency ?? _latency,
      exclusive: exclusive,
    );
  }
  await core.build();
  Simulator.setMaxSimTime(40000000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  await clk.nextNegedge;
  reset.inject(0);
  var reached = false;
  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;
    run.cycles++;
    // The next PC also takes other values inside an instruction, so it only
    // counts when an instruction ends.
    final fence = core.pipeline.output('fenceWait').value;
    final fenceNow = fence.isValid && fence.toBool();
    if (fenceNow && !run.inFence) run.fenceCycles.add(run.busCycles);
    run.inFence = fenceNow;
    final pc = core.pipeline.nextPc.value;
    final done = core.pipeline.done.value;
    if (done.isValid && done.toBool() && pc.isValid && pc.toInt() == endPc) {
      reached = true;
      break;
    }
  }
  // A store can wait in the store slot for 63 cycles and then for its
  // write response, so let the bus go idle. These cycles are not counted.
  for (var i = 0; i < 160; i++) {
    await clk.nextPosedge;
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  expect(reached, isTrue, reason: 'the program did not reach its end');
  return run;
}

void main() {
  tearDown(Simulator.reset);

  final config = _rc1f();
  final lineSize = config.l1cache!.d!.lineSize;
  final lineWords = lineSize ~/ 8;

  for (final (kind, snoop) in [
    (HarborFabricKind.wishbone, false),
    (HarborFabricKind.axi4, false),
    (HarborFabricKind.axi4, true),
  ]) {
    final tag = snoop ? '${kind.name} snoop' : kind.name;
    test('$tag: 128 addi in a straight line', () async {
      const count = 128;
      final program = [
        for (var i = 0; i < count; i++) 0x00108093, // addi x1, x1, 1
        0x00000013,
        0x00000013,
      ];
      final run = await _run(kind, program, 4 * count, snoop: snoop);
      // ignore: avoid_print
      print(
        'RESULT straight $tag line=$lineSize latency=$_latency: '
        '${run.cycles} cycles, ${run.readRequests} read requests, '
        '${run.readBeats} read beats',
      );
      // One request for each code line, and a few more at most for the
      // reset fetch and the end of the block.
      expect(run.readRequests, lessThanOrEqualTo(4 * count ~/ lineSize + 2));
      // The last request can still be in flight when the block ends.
      expect(
        run.readBeats,
        inInclusiveRange(
          (run.readRequests - 1) * lineWords,
          run.readRequests * lineWords,
        ),
      );

      if (kind == HarborFabricKind.axi4) {
        expect(run.readLens, {lineWords - 1});
      }
    }, timeout: Timeout(Duration(minutes: 20)));

    test('$tag: copy 32 words', () async {
      const words = 32;
      const src = 0x4000;
      const dst = 0x6000;
      final program = [
        0x00004537, // lui x10, 4
        0x000065b7, // lui x11, 6
        0x02000613, // addi x12, x0, 32
        0x00053283, // ld x5, 0(x10)
        0x0055b023, // sd x5, 0(x11)
        0x00850513, // addi x10, x10, 8
        0x00858593, // addi x11, x11, 8
        0xfff60613, // addi x12, x12, -1
        0xfe0616e3, // bne x12, x0, -20
        0x00000013,
        0x00000013,
        0x00000013,
      ];
      final run = await _run(
        kind,
        program,
        4 * 10,
        snoop: snoop,
        setup: (run) {
          for (var i = 0; i < 8 * words; i++) {
            run.memory[src + i] = (i * 13 + 5) & 0xff;
          }
        },
      );
      // ignore: avoid_print
      print(
        'RESULT copy $tag line=$lineSize latency=$_latency: '
        '${run.cycles} cycles, ${run.readRequests} read requests, '
        '${run.readBeats} read beats, ${run.writeRequests} write requests',
      );
      for (var i = 0; i < 8 * words; i++) {
        expect(run.byteAt(dst + i), (i * 13 + 5) & 0xff, reason: 'byte $i');
      }
      expect(run.writeRequests, words);
      // One request for each source line and for each code line.
      expect(
        run.readRequests,
        lessThanOrEqualTo(8 * words ~/ lineSize + 48 ~/ lineSize + 3),
      );
    }, timeout: Timeout(Duration(minutes: 20)));

    // Four loads from three lines, then one store to a device, 32 times.
    test('$tag: loads with a device store', () async {
      const rounds = 32;
      const device = 0x10000000;
      final program = [
        0x00004537, // lui x10, 4
        0x100005b7, // lui x11, 0x10000
        0x02000613, // addi x12, x0, 32
        0x00053283, // ld x5, 0(x10)
        0x00853303, // ld x6, 8(x10)
        0x04053383, // ld x7, 64(x10)
        0x08053e03, // ld x28, 128(x10)
        0x00558023, // sb x5, 0(x11)
        0xfff60613, // addi x12, x12, -1
        0xfe0614e3, // bne x12, x0, -24
        0x00000013,
        0x00000013,
        0x00000013,
      ];
      final run = await _run(kind, program, 4 * 11, snoop: snoop);
      // ignore: avoid_print
      print(
        'RESULT device $tag line=$lineSize latency=$_latency: '
        '${run.cycles} cycles, ${run.readRequests} read requests, '
        '${run.readBeats} read beats, ${run.writeRequests} write requests',
      );
      expect(run.writeRequests, rounds);
      expect(run.memory.containsKey(device), isTrue);
      // With the snoop port a device store keeps the data lines, so each of
      // the three lines has one refill. Without it each round refills them.
      final dataLines = lineSize >= 16 ? 3 : 4;
      final codeLines = 52 ~/ lineSize + 3;
      expect(
        run.readRequests,
        snoop
            ? lessThanOrEqualTo(dataLines + codeLines)
            : greaterThanOrEqualTo(dataLines * rounds),
      );
    }, timeout: Timeout(Duration(minutes: 20)));
  }

  // 256 bytes stored to memory one byte at a time and one doubleword at a
  // time. The cases print the cycle and write request counts.
  for (final (name, count, step, store) in [
    ('sb', 256, 0x00158593, 0x00558023),
    ('sd', 32, 0x00858593, 0x0055b023),
  ]) {
    test('axi4 snoop: store 256 bytes with $name', () async {
      const dst = 0x6000;
      final program = [
        0x000065b7, // lui x11, 6
        0x00000613 | (count << 20), // addi x12, x0, count
        0x05a00293, // addi x5, x0, 0x5a
        store, // sb or sd x5, 0(x11)
        step, // addi x11, x11, 1 or 8
        0xfff60613, // addi x12, x12, -1
        0xfe061ae3, // bne x12, x0, -12
        // The core stays here, so it makes no more stores after the end.
        0x0000006f, // jal x0, 0
      ];
      final run = await _run(
        HarborFabricKind.axi4,
        program,
        4 * 7,
        snoop: true,
      );
      // ignore: avoid_print
      print(
        'RESULT store $name latency=$_latency: ${run.cycles} cycles, '
        '${run.writeRequests} write requests',
      );
      // Byte stores to one doubleword merge while the store before them is
      // on the bus, so each request carries about seven of them.
      expect(run.writeRequests, name == 'sb' ? lessThanOrEqualTo(48) : count);
      for (var i = 0; i < 256; i++) {
        expect(
          run.byteAt(dst + i),
          name == 'sb' || i % 8 == 0 ? 0x5a : 0,
          reason: 'byte $i',
        );
      }
    }, timeout: Timeout(Duration(minutes: 30)));
  }

  // Stores of three sizes to one doubleword, then a load of it. The load
  // must see every byte, also while the stores wait to merge. The last load
  // waits for the store before it, so that store is in memory at the end.
  test('axi4 snoop: a load sees the stores to its doubleword', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x01100293, // addi x5, x0, 0x11
      0x00558023, // sb x5, 0(x11)
      0x02200293, // addi x5, x0, 0x22
      0x005580a3, // sb x5, 1(x11)
      0x34400293, // addi x5, x0, 0x344
      0x00559123, // sh x5, 2(x11)
      0x05500293, // addi x5, x0, 0x55
      0x0055a223, // sw x5, 4(x11)
      0x0005b303, // ld x6, 0(x11)
      0x0065b423, // sd x6, 8(x11)
      0x0085b383, // ld x7, 8(x11)
      0x00000013,
      0x00000013,
      0x00000013,
    ];
    final run = await _run(HarborFabricKind.axi4, program, 4 * 12, snoop: true);
    final want = BigInt.parse('0000005503442211', radix: 16);
    expect(run.word(0x6000), want);
    expect(run.word(0x6008), want);
  }, timeout: Timeout(Duration(minutes: 30)));

  // Doubleword stores to memory that answers a write 48 cycles after it
  // takes it. The next store must go on the bus before that answer.
  test('axi4 snoop: stores to memory do not wait for the answer', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x01000613, // addi x12, x0, 16
      0x05a00293, // addi x5, x0, 0x5a
      0x0055b023, // sd x5, 0(x11)
      0x00858593, // addi x11, x11, 8
      0xfff60613, // addi x12, x12, -1
      0xfe061ae3, // bne x12, x0, -12
      0x0005b303, // ld x6, 0(x11)
      0x00000013,
      0x00000013,
      0x00000013,
    ];
    final run = await _run(
      HarborFabricKind.axi4,
      program,
      4 * 8,
      snoop: true,
      writeLatency: 48,
    );
    // ignore: avoid_print
    print(
      'RESULT posted sd: ${run.cycles} cycles, '
      '${run.writesInFlight} writes in flight',
    );
    expect(run.writesInFlight, greaterThan(1));
    for (var i = 0; i < 16; i++) {
      expect(
        run.word(0x6000 + 8 * i),
        BigInt.from(0x5a),
        reason: 'doubleword $i',
      );
    }
  }, timeout: Timeout(Duration(minutes: 30)));

  // A store, a fence for stores, then a store of mcycle, two times. Each
  // fence ends only when the store before it has its write response, so the
  // store after it goes on the bus after that response. In the second pass
  // the fetches hit, so only the fence sends the slot to the bus.
  test('axi4 snoop: a fence waits for posted writes', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x00200613, // addi x12, x0, 2
      0x05a00293, // addi x5, x0, 0x5a
      0x0055b023, // sd x5, 0(x11)
      0x0110000f, // fence w, w
      0xb00023f3, // csrr x7, mcycle
      0x0075b823, // sd x7, 16(x11)
      0xfff60613, // addi x12, x12, -1
      0xfe0616e3, // bne x12, x0, -20
      0x0000006f, // jal x0, 0
    ];
    final run = await _run(
      HarborFabricKind.axi4,
      program,
      4 * 9,
      snoop: true,
      writeLatency: 48,
    );
    expect(run.writeRequestAddrs, [0x6000, 0x6010, 0x6000, 0x6010]);
    expect(run.fenceCycles, hasLength(2));
    for (final i in [0, 2]) {
      expect(
        run.writeRequestCycles[i + 1],
        greaterThan(run.writeResponseCycles[i]),
        reason: 'store $i: the next store did not wait for its answer',
      );
    }
    // With no push from the fence the store waits in the slot until it is
    // 63 cycles old.
    expect(
      run.writeRequestCycles[2] - run.fenceCycles[1],
      lessThan(16),
      reason: 'the second fence did not send the slot to the bus',
    );
    expect(run.word(0x6000), BigInt.from(0x5a));
  }, timeout: Timeout(Duration(minutes: 30)));

  // A store and a load put 0x6000 in the store slot and in the data cache,
  // then lr.d and sc.d. The lr.d reads memory with ARLOCK after the store,
  // and the sc.d writes with AWLOCK. The sc.d result and the load after it
  // follow the answer of memory. A memory with no exclusive support answers
  // OKAY to the read, so the sc.d is a plain write that succeeds.
  for (final exclusive in [
    _Exclusive.none,
    _Exclusive.monitor,
    _Exclusive.lost,
  ]) {
    test('axi4 snoop: lr and sc with ${exclusive.name} exclusive', () async {
      final program = [
        0x000065b7, // lui x11, 6
        0x01100413, // addi x8, x0, 0x11
        0x0085b023, // sd x8, 0(x11)
        0x0005b483, // ld x9, 0(x11)
        0x05a00293, // addi x5, x0, 0x5a
        0x1005b32f, // lr.d x6, (x11)
        0x1855b3af, // sc.d x7, x5, (x11)
        0x0005b503, // ld x10, 0(x11)
        0x0075b423, // sd x7, 8(x11)
        0x0065b823, // sd x6, 16(x11)
        0x00a5bc23, // sd x10, 24(x11)
        0x0000006f, // jal x0, 0
      ];
      final run = await _run(
        HarborFabricKind.axi4,
        program,
        4 * 11,
        snoop: true,
        exclusive: exclusive,
        sharedMemory: true,
      );
      final passed = exclusive != _Exclusive.lost;
      final value = BigInt.from(passed ? 0x5a : 0x11);
      expect(run.lockedReads, hasLength(1));
      expect(run.lockedReads.single.addr, 0x6000);
      expect(run.lockedReads.single.len, 0);
      expect(run.word(0x6010), BigInt.from(0x11), reason: 'lr.d value');
      expect(run.word(0x6008), passed ? BigInt.zero : BigInt.one);
      expect(run.word(0x6000), value, reason: 'memory after sc.d');
      expect(run.word(0x6018), value, reason: 'load after sc.d');
      if (exclusive == _Exclusive.none) {
        expect(run.lockedWrites, isEmpty);
      } else {
        expect(run.lockedWrites, hasLength(1));
        final write = run.lockedWrites.single;
        expect(write.addr, 0x6000);
        expect(write.strobes, 0xff);
        expect(write.cycle, greaterThan(run.lockedReads.single.cycle));
      }
    }, timeout: Timeout(Duration(minutes: 30)));
  }

  // A store, then lr.d with no load between them, and a snoop invalidate of
  // the line while the lr.d read is on the bus. The store must reach the bus
  // before the lr.d read. The sc.d fails in the core: no write, rd = 1.
  for (final exclusive in [_Exclusive.none, _Exclusive.monitor]) {
    test('axi4 snoop: lr and sc lose the reservation with '
        '${exclusive.name} exclusive', () async {
      final program = [
        0x000065b7, // lui x11, 6
        0x01100413, // addi x8, x0, 0x11
        0x0085b023, // sd x8, 0(x11)
        0x05a00293, // addi x5, x0, 0x5a
        0x1005b32f, // lr.d x6, (x11)
        0x1855b3af, // sc.d x7, x5, (x11)
        0x0005b503, // ld x10, 0(x11)
        0x0075b423, // sd x7, 8(x11)
        0x0065b823, // sd x6, 16(x11)
        0x00a5bc23, // sd x10, 24(x11)
        0x0000006f, // jal x0, 0
      ];
      final run = await _run(
        HarborFabricKind.axi4,
        program,
        4 * 10,
        snoop: true,
        exclusive: exclusive,
        sharedMemory: true,
        invalAfterLock: 2,
      );
      expect(run.lockedReads, hasLength(1));
      expect(run.writeRequestAddrs.first, 0x6000);
      expect(
        run.writeRequestCycles.first,
        lessThan(run.lockedReads.single.cycle),
        reason: 'the store was not on the bus before the lr.d read',
      );
      expect(run.word(0x6010), BigInt.from(0x11), reason: 'lr.d value');
      expect(run.lockedWrites, isEmpty);
      expect(run.word(0x6008), BigInt.one, reason: 'sc.d result');
      expect(run.word(0x6000), BigInt.from(0x11), reason: 'memory after sc.d');
      expect(run.word(0x6018), BigInt.from(0x11), reason: 'load after sc.d');
    }, timeout: Timeout(Duration(minutes: 30)));
  }

  // amoadd.d on a doubleword of 0x11, on a core that shares memory with
  // another hart. With failOnce the first exclusive write gets OKAY after
  // another master changed the doubleword to 0x22, so the core reads and
  // writes again, and rd gets the second read. With no exclusive support the
  // write is a plain write and is not sent again.
  for (final exclusive in [
    _Exclusive.none,
    _Exclusive.monitor,
    _Exclusive.failOnce,
  ]) {
    test('axi4 snoop: amo with ${exclusive.name} exclusive', () async {
      final program = [
        0x000065b7, // lui x11, 6
        0x00500293, // addi x5, x0, 5
        0x0055b32f, // amoadd.d x6, x5, (x11)
        0x0005b503, // ld x10, 0(x11)
        0x0065b823, // sd x6, 16(x11)
        0x00a5bc23, // sd x10, 24(x11)
        0x0000006f, // jal x0, 0
      ];
      final run = await _run(
        HarborFabricKind.axi4,
        program,
        4 * 6,
        setup: (run) => run.store(0x6000, BigInt.from(0x11), 0xff),
        snoop: true,
        exclusive: exclusive,
        sharedMemory: true,
      );
      final retry = exclusive == _Exclusive.failOnce;
      final old = BigInt.from(retry ? 0x22 : 0x11);
      final passes = retry ? 2 : 1;
      expect(run.lockedReads, hasLength(passes));
      for (final read in run.lockedReads) {
        expect(read.addr, 0x6000);
        expect(read.len, 0);
      }
      expect(
        run.lockedWrites,
        hasLength(exclusive == _Exclusive.none ? 0 : passes),
      );
      for (final (i, write) in run.lockedWrites.indexed) {
        expect(write.addr, 0x6000);
        expect(write.strobes, 0xff);
        expect(write.cycle, greaterThan(run.lockedReads[i].cycle));
      }
      if (retry) {
        expect(
          run.lockedReads[1].cycle,
          greaterThan(run.lockedWrites[0].cycle),
        );
      }
      expect(run.word(0x6010), old, reason: 'amoadd.d rd');
      expect(run.word(0x6000), old + BigInt.from(5), reason: 'memory');
      expect(run.word(0x6018), old + BigInt.from(5), reason: 'load after');
    }, timeout: Timeout(Duration(minutes: 30)));
  }

  // amoadd.w with rd = x0 retries on failOnce: the second pass ends with no
  // register write.
  test('axi4 snoop: amoadd.w to x0 with failOnce exclusive', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x00500293, // addi x5, x0, 5
      0x0055a02f, // amoadd.w x0, x5, (x11)
      0x0005b503, // ld x10, 0(x11)
      0x00a5bc23, // sd x10, 24(x11)
      0x0000006f, // jal x0, 0
    ];
    final run = await _run(
      HarborFabricKind.axi4,
      program,
      4 * 5,
      setup: (run) => run.store(0x6000, BigInt.from(0x11), 0xff),
      snoop: true,
      exclusive: _Exclusive.failOnce,
      sharedMemory: true,
    );
    expect(run.lockedReads, hasLength(2));
    expect(run.lockedWrites, hasLength(2));
    for (final write in run.lockedWrites) {
      expect(write.addr, 0x6000);
      expect(write.strobes, 0x0f);
    }
    expect(run.word(0x6000), BigInt.from(0x27), reason: 'memory');
    expect(run.word(0x6018), BigInt.from(0x27), reason: 'load after');
  }, timeout: Timeout(Duration(minutes: 30)));

  // A single-core core sends no exclusive access, so LR/SC and an AMO use the
  // data cache and the store slot. The memory has a monitor, but no ARLOCK or
  // AWLOCK reaches it.
  test('axi4 snoop single core: lr and sc are plain accesses', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x01100413, // addi x8, x0, 0x11
      0x0085b023, // sd x8, 0(x11)
      0x0005b483, // ld x9, 0(x11)
      0x05a00293, // addi x5, x0, 0x5a
      0x1005b32f, // lr.d x6, (x11)
      0x1855b3af, // sc.d x7, x5, (x11)
      0x0005b503, // ld x10, 0(x11)
      0x0075b423, // sd x7, 8(x11)
      0x0065b823, // sd x6, 16(x11)
      0x00a5bc23, // sd x10, 24(x11)
      0x0000006f, // jal x0, 0
    ];
    final run = await _run(
      HarborFabricKind.axi4,
      program,
      4 * 11,
      snoop: true,
      exclusive: _Exclusive.monitor,
    );
    expect(run.lockedReads, isEmpty);
    expect(run.lockedWrites, isEmpty);
    expect(run.word(0x6010), BigInt.from(0x11), reason: 'lr.d value');
    expect(run.word(0x6008), BigInt.zero, reason: 'sc.d result');
    expect(run.word(0x6000), BigInt.from(0x5a), reason: 'memory after sc.d');
    expect(run.word(0x6018), BigInt.from(0x5a), reason: 'load after sc.d');
  }, timeout: Timeout(Duration(minutes: 30)));

  test('axi4 snoop single core: amo is a plain access', () async {
    final program = [
      0x000065b7, // lui x11, 6
      0x00500293, // addi x5, x0, 5
      0x0055b32f, // amoadd.d x6, x5, (x11)
      0x0005b503, // ld x10, 0(x11)
      0x0065b823, // sd x6, 16(x11)
      0x00a5bc23, // sd x10, 24(x11)
      0x0000006f, // jal x0, 0
    ];
    final run = await _run(
      HarborFabricKind.axi4,
      program,
      4 * 6,
      setup: (run) => run.store(0x6000, BigInt.from(0x11), 0xff),
      snoop: true,
      exclusive: _Exclusive.monitor,
    );
    expect(run.lockedReads, isEmpty);
    expect(run.lockedWrites, isEmpty);
    expect(run.word(0x6010), BigInt.from(0x11), reason: 'amoadd.d rd');
    expect(run.word(0x6000), BigInt.from(0x16), reason: 'memory');
    expect(run.word(0x6018), BigInt.from(0x16), reason: 'load after');
  }, timeout: Timeout(Duration(minutes: 30)));

  // A snoop invalidate of physical line 0 must not make a later SC fail. The
  // LR/SC loop runs again while the SC fails, so it must reach its end.
  test(
    'axi4 snoop single core: lr and sc after an invalidate of line 0',
    () async {
      final program = [
        0x000065b7, // lui x11, 6
        0x05a00293, // addi x5, x0, 0x5a
        0x1005b32f, // loop: lr.d x6, (x11)
        0x1855b3af, // sc.d x7, x5, (x11)
        0xfe039ce3, // bne x7, x0, loop
        0x0075b423, // sd x7, 8(x11)
        0x0000006f, // jal x0, 0
      ];
      final run = await _run(
        HarborFabricKind.axi4,
        program,
        4 * 6,
        setup: (run) => run.store(0x6000, BigInt.from(0x11), 0xff),
        snoop: true,
        invalLineZeroAt: 2,
        maxCycles: 3000,
      );
      expect(run.lockedReads, isEmpty);
      expect(run.word(0x6000), BigInt.from(0x5a), reason: 'memory after sc.d');
      expect(run.word(0x6008), BigInt.zero, reason: 'sc.d result');
    },
    timeout: Timeout(Duration(minutes: 30)),
  );
}
