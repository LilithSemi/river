import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

// The memory waits this many cycles before the first beat of a read.
const _readLatency = 8;

// The memory takes this many requests before it stops taking more, as the
// DDR3 slave does.
const _depth = 8;

const _memorySize = 0x10000;

RiverCoreConfig _rc1f(int hartId, int resetVector) => RiverCoreConfigV1.full(
  hartId: hartId,
  resetVector: resetVector,
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
    pma: const HarborPmaConfig(
      regions: [HarborPmaRegion(start: 0, size: _memorySize)],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

/// Two rc1-f cores on one AXI4 fabric with one memory slave. The slave is
/// a Harbor AXI4 memory slave with an exclusive monitor, and its memory
/// waist ports are on the top as `mem_*`. With [snoop], a snoop stage
/// sends the writes of each core to the data cache of the other core.
class _TwoCoreTop extends BridgeModule {
  late final List<RiverCore> cores;
  late final int slaveIdWidth;

  /// The exclusive monitor of the memory slave.
  late final HarborAxi4Exclusive exclusive;

  _TwoCoreTop({required bool snoop}) : super('TwoCoreTop', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final inval = [
      for (var i = 0; i < 2; i++)
        snoop
            ? (
                valid: Logic(name: 'core${i}_inval_valid'),
                addr: Logic(name: 'core${i}_inval_addr', width: 64),
                hold: Logic(name: 'core${i}_inval_hold'),
              )
            : null,
    ];
    cores = [
      for (final (hart, vector) in [(0, 0x0), (1, 0x1000)])
        addSubModule(
          RiverCore(
            _rc1f(hart, vector),
            busConfig: WishboneConfig(
              addressWidth: 64,
              dataWidth: 64,
              selWidth: 8,
            ),
            fabricKind: HarborFabricKind.axi4,
            sharedMemory: true,
            invalValid: inval[hart]?.valid,
            invalAddr: inval[hart]?.addr,
            invalHold: inval[hart]?.hold,
            name: 'core$hart',
          ),
        ),
    ];
    for (final core in cores) {
      for (final p in ['clk', 'reset']) {
        core.input(p).srcConnection! <= input(p);
      }
    }
    final buses = <PairInterface>[
      for (final core in cores) core.interface('dataBus').interface,
    ];
    if (snoop) {
      final stage = addSubModule(
        RiverSnoopStage(
          ports: {
            for (final (i, core) in cores.indexed)
              'core$i': core.interface('dataBus').interface,
          },
          targets: {
            'core0': {1},
            'core1': {0},
          },
          targetCount: 2,
          lineSize: cores.first.config.l1cache!.d!.lineSize,
          addressWidth: 64,
          writeWindow: const [BusAddressRange(0, _memorySize)],
        ),
      );
      for (final p in ['clk', 'reset']) {
        stage.input(p).srcConnection! <= input(p);
      }
      for (final (i, core) in cores.indexed) {
        connectInterfaces(
          core.interface('dataBus'),
          stage.interface('core${i}_up'),
        );
        inval[i]!.valid <= stage.output('inval_valid_$i');
        inval[i]!.addr <= stage.output('inval_addr_$i');
        inval[i]!.hold <= stage.output('inval_hold_$i');
        stage.input('inval_busy_$i').srcConnection! <=
            core.output('inval_busy');
        stage.input('fill_line_$i').srcConnection! <= core.output('fill_line');
        buses[i] = stage.interface('core${i}_down').interface;
      }
    }
    // Each core uses ID 0 for its exclusive accesses, as in genip.
    final masters = [
      for (final (i, bus) in buses.indexed)
        HarborFabricMaster(name: 'hart$i', interface: bus, exclusiveIds: 1),
    ];
    slaveIdWidth = HarborAxi4Fabric.fullIdWidthOf(masters);
    exclusive = HarborAxi4Fabric.exclusiveOf(masters)!;
    final mem = Axi4Interface(
      addressWidth: 64,
      dataWidth: 64,
      idWidth: slaveIdWidth,
    );
    final waist = HarborMemoryWaist(
      HarborMemoryWaistConfig(
        addressWidth: 64,
        dataWidth: 64,
        idWidth: slaveIdWidth,
        outstanding: _depth,
      ),
    );
    for (final e in waist.getPorts([PairDirection.fromConsumer]).entries) {
      createPort('mem_${e.key}', PortDirection.input, width: e.value.width);
      e.value <= input('mem_${e.key}');
    }
    for (final e in waist.getPorts([PairDirection.fromProvider]).entries) {
      createPort('mem_${e.key}', PortDirection.output, width: e.value.width);
      output('mem_${e.key}') <= e.value;
    }
    HarborAxi4MemorySlave(
      clk: input('clk'),
      reset: input('reset'),
      axi: mem,
      waist: waist,
      exclusive: exclusive,
      deviceAddressWidth: _memorySize.bitLength - 1,
    );
    HarborFabric.build(
      kind: HarborFabricKind.axi4,
      topology: HarborFabricTopology.shared,
      clk: input('clk'),
      reset: input('reset'),
      masters: masters,
      slaves: [
        HarborFabricSlave(
          name: 'mem',
          range: const BusAddressRange(0, _memorySize),
          interface: mem,
          outstanding: _depth,
          exclusive: exclusive,
        ),
      ],
    );
  }
}

/// The memory and the cycle count of one run of [runTwoCores].
class TwoCoreRun {
  var cycles = 0;

  /// The exclusive monitor of the memory slave.
  late final HarborAxi4Exclusive exclusive;

  /// For each hart, true when it got to its end address.
  final reached = [false, false];

  /// For each hart, the writes that changed memory.
  final writes = [0, 0];

  final memory = <int, int>{};

  int byteAt(int a) => memory[a] ?? 0;

  int word(int a) {
    var w = 0;
    for (var i = 7; i >= 0; i--) {
      w = (w << 8) | byteAt(a + i);
    }
    return w;
  }

  void _store(int a, BigInt d, int strobes) {
    for (var i = 0; i < 8; i++) {
      if (strobes & (1 << i) != 0) {
        memory[a + i] = ((d >> (8 * i)) & BigInt.from(0xff)).toInt();
      }
    }
  }

  void _store64(int a, int value) {
    for (var i = 0; i < 8; i++) {
      memory[a + i] = (value >> (8 * i)) & 0xff;
    }
  }

  void _loadWords(int base, List<int> words) {
    for (final (i, w) in words.indexed) {
      for (var b = 0; b < 4; b++) {
        memory[base + 4 * i + b] = (w >> (8 * b)) & 0xff;
      }
    }
  }
}

/// The memory device behind the memory waist. It takes up to [_depth]
/// requests. Reads go one at a time. A write waits [writeLatency] cycles
/// after its last beat and lands in memory when its response goes out, and
/// responses come in request order. The memory slave in front of it makes
/// the exclusive decisions, and a dropped write comes with no strobes.
void _waistMemory(
  _TwoCoreTop top,
  Logic clk,
  Logic reset,
  TwoCoreRun run, {
  required int writeLatency,
}) {
  Logic drive(String name) {
    final port = top.input('mem_$name');
    final l = Logic(name: 'tb_$name', width: port.width)..inject(0);
    port.srcConnection! <= l;
    return l;
  }

  final reqReady = drive('REQ_READY');
  final wdataReady = drive('WDATA_READY');
  final rValid = drive('RDATA_VALID');
  final rId = drive('RDATA_ID');
  final rData = drive('RDATA_DATA');
  final rLast = drive('RDATA_LAST');
  final wrespValid = drive('WRESP_VALID');
  final wrespId = drive('WRESP_ID');
  for (final name in [
    'RDATA_ERR',
    'RDATA_EXOKAY',
    'WRESP_ERR',
    'WRESP_EXOKAY',
  ]) {
    drive(name);
  }

  // A listener on a clock edge can see the new value of a flop already. The
  // value before the edge is the one that counts.
  LogicValue before(String name) {
    final l = top.output('mem_$name');
    return l.previousValue ?? l.value;
  }

  bool high(String name) => before(name).toBool();
  int value(String name) => before(name).toInt();

  final reads = <({int addr, int id, int len})>[];
  var readBeat = 0;
  var readWait = _readLatency;
  // Writes that wait for data, then writes that wait for their response.
  final open = <({int addr, int id, int len, List<(BigInt, int)> beats})>[];
  final done = <({int addr, int id, List<(BigInt, int)> beats, int wait})>[];

  clk.posedge.listen((_) {
    if (reset.value.toBool()) return;
    if (high('REQ_VALID') && reqReady.value.toBool()) {
      if (value('REQ_BURST') == HarborMemoryBurst.wrap.value) {
        throw StateError('the memory model takes no wrap bursts');
      }
      final req = (
        addr: value('REQ_ADDR') & ~7,
        id: value('REQ_ID'),
        len: value('REQ_LEN'),
      );
      if (high('REQ_WRITE')) {
        open.add((addr: req.addr, id: req.id, len: req.len, beats: []));
      } else {
        reads.add(req);
      }
    }
    if (rValid.value.toBool() && high('RDATA_READY')) {
      if (readBeat == reads.first.len) {
        reads.removeAt(0);
        readBeat = 0;
        readWait = _readLatency;
      } else {
        readBeat++;
      }
    }
    if (wdataReady.value.toBool() && high('WDATA_VALID')) {
      final w = open.first;
      w.beats.add((before('WDATA_DATA').toBigInt(), value('WDATA_STRB')));
      if (w.beats.length == w.len + 1) {
        open.removeAt(0);
        done.add((addr: w.addr, id: w.id, beats: w.beats, wait: writeLatency));
      }
    }
    if (wrespValid.value.toBool() && high('WRESP_READY')) {
      final w = done.removeAt(0);
      var changed = false;
      for (final (i, (data, strobes)) in w.beats.indexed) {
        run._store(w.addr + 8 * i, data, strobes);
        changed |= strobes != 0;
      }
      if (changed) run.writes[w.id >> (top.slaveIdWidth - 1)]++;
    }
  });
  clk.negedge.listen((_) {
    final idle = !reset.value.toBool();
    reqReady.inject(idle && reads.length + open.length + done.length < _depth);
    wdataReady.inject(idle && open.isNotEmpty);
    if (reads.isNotEmpty && readWait > 0) readWait--;
    final beat = reads.isNotEmpty && readWait == 0;
    rValid.inject(beat);
    if (beat) {
      final r = reads.first;
      rData.inject(BigInt.from(run.word(r.addr + 8 * readBeat)));
      rId.inject(r.id);
      rLast.inject(readBeat == r.len);
    } else {
      rLast.inject(0);
    }
    for (final (i, w) in done.indexed) {
      if (w.wait == 0) continue;
      done[i] = (addr: w.addr, id: w.id, beats: w.beats, wait: w.wait - 1);
    }
    final respond = done.isNotEmpty && done.first.wait == 0;
    wrespValid.inject(respond);
    wrespId.inject(respond ? done.first.id : 0);
  });
}

/// Runs hart 0 from [program0] at 0x0 and hart 1 from [program1] at 0x1000,
/// both on one memory. The run stops when both harts got to their end
/// address or after [maxCycles]. Then the posted writes drain.
///
/// [snoop] puts a snoop stage between the cores, so that a store of one
/// core invalidates the line in the other. [preload] gives doublewords that
/// go into memory after the programs.
Future<TwoCoreRun> runTwoCores(
  List<int> program0,
  List<int> program1, {
  required int endPc0,
  required int endPc1,
  bool snoop = true,
  int writeLatency = 8,
  int maxCycles = 200000,
  Map<int, int> preload = const {},
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final top = _TwoCoreTop(snoop: snoop);
  top.input('clk').srcConnection! <= clk;
  top.input('reset').srcConnection! <= reset;
  final run = TwoCoreRun()
    ..exclusive = top.exclusive
    .._loadWords(0x0, program0)
    .._loadWords(0x1000, program1);
  preload.forEach(run._store64);
  _waistMemory(top, clk, reset, run, writeLatency: writeLatency);
  await top.build();
  Simulator.setMaxSimTime(20 * 2 * (maxCycles + 1000));
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  await clk.nextNegedge;
  reset.inject(0);
  final ends = [endPc0, endPc1];
  for (var i = 0; i < maxCycles && run.reached.contains(false); i++) {
    await clk.nextPosedge;
    run.cycles++;
    for (final (h, core) in top.cores.indexed) {
      // The next PC also takes other values inside an instruction, so it
      // only counts when an instruction ends.
      final pc = core.pipeline.nextPc.value;
      final done = core.pipeline.done.value;
      if (done.isValid &&
          done.toBool() &&
          pc.isValid &&
          pc.toInt() == ends[h]) {
        run.reached[h] = true;
      }
    }
  }
  for (var i = 0; i < 64 + 4 * writeLatency; i++) {
    await clk.nextPosedge;
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return run;
}
