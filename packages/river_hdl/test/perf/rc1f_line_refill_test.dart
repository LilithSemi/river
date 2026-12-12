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
  final readLens = <int>{};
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
void _axiMemory(RiverCore core, Logic clk, Logic reset, _Run run) {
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
  int? writeAddr;
  ({BigInt data, int strobes})? writeData;
  var responding = false;
  var writeWait = 0;

  clk.posedge.listen((_) {
    if (reset.value.toBool()) return;
    if (high('ARVALID') && arReady.value.toBool()) {
      readAddr = value('ARADDR');
      final len = core.tryOutput('dataBus_ARLEN');
      readLen = len == null ? 0 : before(len).toInt();
      readBeat = 0;
      readWait = _latency;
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
      writeAddr = value('AWADDR');
    }
    if (high('WVALID') && wReady.value.toBool()) {
      writeData = (
        data: before(core.output('dataBus_WDATA')).toBigInt(),

        strobes: value('WSTRB'),
      );
    }
    if (bValid.value.toBool() && high('BREADY')) {
      responding = false;
      writeAddr = null;
      writeData = null;
    }
    if (!responding && writeAddr != null && writeData != null) {
      run.store(writeAddr!, writeData!.data, writeData!.strobes);
      run.writeRequests++;
      responding = true;
      writeWait = _latency;
    }
  });
  clk.negedge.listen((_) {
    final idle = !reset.value.toBool();
    arReady.inject(idle && readAddr == null);
    awReady.inject(idle && writeAddr == null);
    wReady.inject(idle && writeData == null);
    if (readAddr != null && readWait > 0) readWait--;
    final beat = readAddr != null && readWait == 0;
    rValid.inject(beat);
    if (beat) rData.inject(run.word(readAddr! + 8 * readBeat));
    rLast?.inject(beat && readBeat == readLen);
    rResp.inject(0);
    if (responding && writeWait > 0) writeWait--;
    bValid.inject(responding && writeWait == 0);
    bResp.inject(0);
  });
}

Future<_Run> _run(
  HarborFabricKind kind,
  List<int> program,
  int endPc, {
  void Function(_Run run)? setup,
  bool snoop = false,
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final core = RiverCore(
    _rc1f(),
    busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
    fabricKind: kind,
    // Tied off invalidates still give the data cache its snoop port and the
    // flush rule that goes with it.
    invalValid: snoop ? Const(0) : null,
    invalAddr: snoop ? Const(0, width: 64) : null,
    invalHold: snoop ? Const(0) : null,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final run = _Run()..loadWords(0, program);
  setup?.call(run);
  if (kind == HarborFabricKind.wishbone) {
    _wishboneMemory(core, clk, reset, run);
  } else {
    _axiMemory(core, clk, reset, run);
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
  for (var i = 0; i < 400000; i++) {
    await clk.nextPosedge;
    run.cycles++;
    // The next PC also takes other values inside an instruction, so it only
    // counts when an instruction ends.
    final pc = core.pipeline.nextPc.value;
    final done = core.pipeline.done.value;
    if (done.isValid && done.toBool() && pc.isValid && pc.toInt() == endPc) {
      reached = true;
      break;
    }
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
}
