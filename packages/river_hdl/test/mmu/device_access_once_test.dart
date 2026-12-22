import 'dart:async';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// A device with read side effects, as a UART receive register has.
///
/// The bus model has RAM and one device word at [_device]. Each read request
/// of the device word returns the number of device reads before it, so a
/// read that the core sends twice, or a load that gets a stale word, shows
/// in the values the program sees. The program reads the device in a loop
/// with a device store, RAM traffic and a branch between the reads, and
/// checks each value itself.
const _device = 0x10000000;
const _lite = 0x8000;
const _handler = 0x100;
const _ramData = 0x4000;

/// RC1.s with no paging, so its caches are in front of the MMU and the core
/// has the register port.
RiverCoreConfig _rc1s() => RiverCoreConfigV1.small(
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    pma: const HarborPmaConfig(
      regions: [
        HarborPmaRegion(start: 0, size: _lite),
        HarborPmaRegion.io(
          start: _device,
          size: 0x1000,
          accessWidths: [1, 2, 4, 8],
        ),
      ],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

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
      regions: [
        HarborPmaRegion(start: 0, size: _lite),
        HarborPmaRegion.io(
          start: _lite,
          size: 0x1000,
          accessWidths: [1, 2, 4, 8],
        ),
        HarborPmaRegion.io(
          start: _device,
          size: 0x1000,
          accessWidths: [1, 2, 4, 8],
        ),
      ],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

/// How the bus model answers.
class _Timing {
  /// Cycles before the first beat of a RAM read and before a RAM write
  /// response.
  final int ram;

  /// The same for the device.
  final int device;

  /// Adds random stalls to each ready and each response, from a fixed seed.
  final bool jitter;

  const _Timing({this.ram = 0, this.device = 0, this.jitter = false});

  @override
  String toString() => 'ram=$ram device=$device jitter=$jitter';
}

class _Bus {
  final memory = <int, int>{};
  var deviceReads = 0;
  final deviceReadAddrs = <int>[];

  /// ARSIZE of each device read, or null on a bus with no size.
  final deviceReadSizes = <int?>[];
  final deviceWrites = <int>[];

  /// The address of each device write as the bus gives it.
  final deviceWriteAddrs = <int>[];

  /// The device word has two 32 bit slots. A read of the slot at +0 has the
  /// side effect, and the slot at +4 is a plain register with this value.
  static final upperSlot = BigInt.from(0x60c1) << 32;

  /// One device read. [lowSlot] is true when the read names the slot at +0.
  BigInt readDevice({required bool lowSlot}) {
    if (!lowSlot) return upperSlot;
    return upperSlot | BigInt.from(deviceReads++);
  }

  var cycles = 0;

  bool isDevice(int a) => a >= _device && a < _device + 0x1000;

  /// A region that answers each beat of a burst with an error, as an
  /// AXI4-Lite slave behind the Harbor fabric does.
  bool isLite(int a) => a >= _lite && a < _lite + 0x1000;
  var liteBursts = 0;
  var liteSingles = 0;

  BigInt word(int a) {
    var w = BigInt.zero;
    for (var i = 7; i >= 0; i--) {
      w = (w << 8) | BigInt.from(memory[a + i] ?? 0);
    }
    return w;
  }

  void store(int address, BigInt d, int strobes) {
    final a = address & ~7;
    if (isDevice(a)) {
      deviceWriteAddrs.add(address);
      for (var i = 0; i < 8; i++) {
        if (strobes & (1 << i) != 0) {
          deviceWrites.add(((d >> (8 * i)) & BigInt.from(0xff)).toInt());
        }
      }
      return;
    }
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

/// An AXI4 or AXI4-Lite slave with one read and one write in flight.
void _axiSlave(RiverCore core, Logic clk, Logic reset, _Bus bus, _Timing t) {
  final random = Random(7);
  int stall() => t.jitter ? random.nextInt(4) : 0;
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
  // A flop output can have its new value already in a clock edge listener,
  // so the handshakes use the value before the edge.
  LogicValue before(Logic l) => l.previousValue ?? l.value;
  bool high(String name) => before(core.output('dataBus_$name')).toBool();
  int value(String name) => before(core.output('dataBus_$name')).toInt();

  int? readAddr;
  var readLen = 0;
  var readBeat = 0;
  var readWait = 0;
  var readValue = BigInt.zero;
  int? writeAddr;
  ({BigInt data, int strobes})? writeData;
  var responding = false;
  var writeWait = 0;
  var arStall = 0;
  var awStall = 0;
  var wStall = 0;

  clk.posedge.listen((_) {
    if (reset.value.toBool()) return;
    bus.cycles++;
    if (high('ARVALID') && arReady.value.toBool()) {
      final a = readAddr = value('ARADDR');
      final len = core.tryOutput('dataBus_ARLEN');
      readLen = len == null ? 0 : before(len).toInt();
      readBeat = 0;
      if (bus.isDevice(a)) {
        expect(readLen, 0, reason: 'a device read is one beat');
        readValue = bus.readDevice(lowSlot: a & 4 == 0);
        bus.deviceReadAddrs.add(a);
        final size = core.tryOutput('dataBus_ARSIZE');
        bus.deviceReadSizes.add(size == null ? null : before(size).toInt());
        readWait = t.device + stall();
      } else {
        readWait = t.ram + stall();
        if (bus.isLite(a)) {
          readLen == 0 ? bus.liteSingles++ : bus.liteBursts++;
        }
      }
      arStall = stall();
    }
    if (rValid.value.toBool() && high('RREADY')) {
      if (readBeat == readLen) readAddr = null;
      readBeat++;
      readWait = stall();
    }
    if (high('AWVALID') && awReady.value.toBool()) {
      writeAddr = value('AWADDR');
      final len = core.tryOutput('dataBus_AWLEN');
      expect(len == null ? 0 : before(len).toInt(), 0);
      awStall = stall();
    }
    if (high('WVALID') && wReady.value.toBool()) {
      writeData = (
        data: before(core.output('dataBus_WDATA')).toBigInt(),
        strobes: value('WSTRB'),
      );
      wStall = stall();
    }
    if (bValid.value.toBool() && high('BREADY')) {
      responding = false;
      writeAddr = null;
      writeData = null;
    }
    if (!responding && writeAddr != null && writeData != null) {
      bus.store(writeAddr!, writeData!.data, writeData!.strobes);
      responding = true;
      writeWait = (bus.isDevice(writeAddr!) ? t.device : t.ram) + stall();
    }
  });
  clk.negedge.listen((_) {
    final idle = !reset.value.toBool();
    if (arStall > 0) arStall--;
    if (awStall > 0) awStall--;
    if (wStall > 0) wStall--;
    arReady.inject(idle && readAddr == null && arStall == 0);
    awReady.inject(idle && writeAddr == null && awStall == 0);
    wReady.inject(idle && writeData == null && wStall == 0);
    // A beat that is shown stays shown until it is taken.
    final shown = rValid.value.toBool();
    if (readAddr != null && readWait > 0 && !shown) readWait--;
    final beat = readAddr != null && (shown || readWait == 0);
    rValid.inject(beat);
    if (beat) {
      rData.inject(
        bus.isDevice(readAddr!)
            ? readValue
            : bus.word((readAddr! & ~7) + 8 * readBeat),
      );
    }
    rLast?.inject(beat && readBeat == readLen);
    rResp.inject(
      readAddr != null && bus.isLite(readAddr!) && readLen != 0 ? 2 : 0,
    );
    final bShown = bValid.value.toBool();
    if (responding && writeWait > 0 && !bShown) writeWait--;
    bValid.inject(responding && (bShown || writeWait == 0));
    bResp.inject(0);
  });
}

/// A Wishbone slave. The wait counts from the start of each CYC.
void _wishboneSlave(
  RiverCore core,
  Logic clk,
  Logic reset,
  _Bus bus,
  _Timing t,
) {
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
    if (!reset.value.toBool()) bus.cycles++;
    if (reset.value.toBool() || !core.output('dataBus_CYC').value.toBool()) {
      wait = 0;
      open = false;
      return;
    }
    final a = core.output('dataBus_ADR').value.toInt();
    if (wait < (bus.isDevice(a) ? t.device : t.ram)) {
      wait++;
      return;
    }
    if (core.output('dataBus_WE').value.toBool()) {
      bus.store(
        a,
        core.output('dataBus_DAT_MOSI').value.toBigInt(),
        core.output('dataBus_SEL').value.toInt(),
      );
    } else if (bus.isDevice(a)) {
      expect(open, isFalse, reason: 'a device read is one beat');
      // Wishbone names the lanes of a read in SEL.
      final lanes = core.output('dataBus_SEL').value.toInt();
      miso.inject(bus.readDevice(lowSlot: lanes & 0x0f != 0));
      bus.deviceReadAddrs.add(a);
    } else {
      miso.inject(bus.word(a));
    }
    open = true;
    ack.inject(1);
  });
}

/// Reads the device [count] times. x13 counts the reads and x14 counts the
/// reads that did not return the value of x13.
List<int> _program(int count) => [
  0x100005b7, // lui x11, 0x10000
  0x00004537, // lui x10, 4
  0x10000293, // addi x5, x0, 0x100
  0x30529073, // csrw mtvec, x5
  0x08000293, // addi x5, x0, 0x80
  0x3042a073, // csrs mie, x5
  0x30046073, // csrsi mstatus, 8
  0x00000613 | (count << 20), // addi x12, x0, count
  0x00000693, // addi x13, x0, 0
  0x00000713, // addi x14, x0, 0
  0x0005c303, // loop: lbu x6, 0(x11)
  0x00d30463, // beq x6, x13, +8
  0x00170713, // addi x14, x14, 1
  0x00658023, // sb x6, 0(x11)
  0x00653023, // sd x6, 0(x10)
  0x00053383, // ld x7, 0(x10)
  0x00850513, // addi x10, x10, 8
  0x00168693, // addi x13, x13, 1
  0xfff60613, // addi x12, x12, -1
  0xfc061ee3, // bne x12, x0, loop
  0x00000013,
  0x00000013,
  0x00000013,
];

/// Runs [program] from address 0 to its second last word. Returns the bus
/// model and the 32 integer registers.
Future<({_Bus bus, List<BigInt> regs})> _exec(
  HarborFabricKind kind,
  _Timing timing,
  List<int> program, {
  int? irqPeriod,
  void Function(_Bus bus)? setup,
  RiverCoreConfig? config,
  int? physicalAddressWidth,
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final timer = Logic(name: 'tbTimer')..inject(0);
  final core = RiverCore(
    config ?? _rc1f(),
    busConfig: WishboneConfig(
      addressWidth: physicalAddressWidth ?? 64,
      dataWidth: 64,
      selWidth: 8,
    ),
    fabricKind: kind,
    timerPending: timer,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final endPc = 4 * (program.length - 2);
  final bus = _Bus()
    ..loadWords(0, program)
    ..loadWords(_handler, [0x30200073]); // mret
  setup?.call(bus);
  if (kind == HarborFabricKind.wishbone) {
    _wishboneSlave(core, clk, reset, bus, timing);
  } else {
    _axiSlave(core, clk, reset, bus, timing);
  }
  await core.build();
  Simulator.setMaxSimTime(80000000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  await clk.nextNegedge;
  reset.inject(0);
  var reached = false;
  for (var i = 0; i < 300000; i++) {
    await clk.nextPosedge;
    if (irqPeriod != null) {
      timer.inject(i > 400 && i % irqPeriod < 6 ? 1 : 0);
    }
    final pc = core.pipeline.nextPc.value;
    final done = core.pipeline.done.value;
    if (done.isValid && done.toBool() && pc.isValid && pc.toInt() == endPc) {
      reached = true;
      break;
    }
  }
  final regs = [
    for (var n = 0; n < 32; n++)
      core.regs.getData(LogicValue.ofInt(n, 5))!.toBigInt(),
  ];
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  expect(reached, isTrue, reason: 'the program did not reach its end');
  return (bus: bus, regs: regs);
}

Future<void> _run(
  HarborFabricKind kind,
  _Timing timing, {
  required int count,
  int? irqPeriod,
}) async {
  final (:bus, :regs) = await _exec(
    kind,
    timing,
    _program(count),
    irqPeriod: irqPeriod,
  );
  final seen = regs[13].toInt();
  final wrong = regs[14].toInt();
  // ignore: avoid_print
  print(
    'RESULT ${kind.name} $timing irq=$irqPeriod: ${bus.cycles} cycles, '
    '${bus.deviceReads} device reads for $seen loads, $wrong wrong, '
    '${bus.deviceWrites.length} device writes',
  );
  expect(seen, count);
  expect(bus.deviceReads, count, reason: 'one bus read for each load');
  expect(wrong, 0, reason: 'each load gets the value of its own read');
  expect(bus.deviceWrites, [for (var i = 0; i < count; i++) i]);
  for (var i = 0; i < count; i++) {
    expect(bus.word(_ramData + 8 * i).toInt(), i, reason: 'RAM word $i');
  }
}

int _addi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
int _load(int funct3, int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (funct3 << 12) | (rd << 7) | 0x03;
int _store(int funct3, int rs2, int rs1, int imm) =>
    (((imm >> 5) & 0x7f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (funct3 << 12) |
    ((imm & 0x1f) << 7) |
    0x23;

/// The receive path of a frame protocol: one byte at a time goes into a
/// buffer whose cache line is resident, and loads of each size read the
/// buffer back between the stores and after them.
Future<void> _frame(HarborFabricKind kind, _Timing timing, int base) async {
  const lbu = 4, lhu = 5, lwu = 6, ld = 3;
  final expected = <int, BigInt>{};
  final golden = List<int>.generate(48, (i) => 0xa0 + i);
  final program = <int>[
    0x00004537, // lui x10, 4
    _addi(10, 10, base),
    _load(lbu, 5, 10, 1), // makes the first line resident
    _load(lbu, 5, 10, 33), // and the second
  ];
  var reg = 16;
  void check(int funct3, int offset) {
    final bytes = funct3 == ld ? 8 : 1 << (funct3 - 4);
    var v = BigInt.zero;
    for (var i = bytes - 1; i >= 0; i--) {
      v = (v << 8) | BigInt.from(golden[offset + i]);
    }
    program.add(_load(funct3, reg, 10, offset));
    expected[reg] = v;
    reg++;
  }

  void put(int offset, int value) {
    golden[offset] = value;
    program
      ..add(_addi(6, 0, value))
      ..add(_store(0, 6, 10, offset));
  }

  for (var i = 2; i < 6; i++) {
    put(i, 0x10 + i);
  }
  check(lhu, 4);
  for (var i = 6; i < 20; i++) {
    put(i, 0x40 + i);
  }
  check(lwu, 16);
  check(ld, 0);
  check(ld, 8);
  check(ld, 16);
  check(lwu, 4);
  check(lhu, 18);
  check(lbu, 7);
  put(31, 0x7e);
  put(32, 0x7f);
  check(ld, 24);
  check(ld, 32);
  program.addAll([0x00000013, 0x00000013, 0x00000013]);
  final (:bus, :regs) = await _exec(
    kind,
    timing,
    program,
    setup: (bus) {
      for (var i = 0; i < 48; i++) {
        bus.memory[_ramData + base + i] = 0xa0 + i;
      }
    },
  );
  for (var i = 0; i < 48; i++) {
    expect(bus.memory[_ramData + base + i], golden[i], reason: 'memory $i');
  }
  for (final MapEntry(key: r, value: v) in expected.entries) {
    expect(
      regs[r].toRadixString(16),
      v.toRadixString(16),
      reason: 'x$r, load ${r - 16}',
    );
  }
}

/// Reads and writes of the upper slot of the device word, as a driver does
/// with the line status register of a 16550 and the claim register of a
/// PLIC. They must reach the device as accesses to the upper slot, so the
/// side effect of the lower slot does not occur.
Future<void> _poll(HarborFabricKind kind, {RiverCoreConfig? config}) async {
  const rounds = 6;
  final program = <int>[
    0x100005b7, // lui x11, 0x10000
    for (var i = 0; i < rounds; i++) ...[
      _load(4, 6, 11, 5), // lbu x6, 5(x11)
      _load(2, 7, 11, 4), // lw x7, 4(x11)
    ],
    _store(2, 7, 11, 4), // sw x7, 4(x11)
    _load(4, 28, 11, 0), // lbu x28, 0(x11)
    _load(4, 29, 11, 0), // lbu x29, 0(x11)
    0x00000013,
    0x00000013,
    0x00000013,
  ];
  final (:bus, :regs) = await _exec(
    kind,
    const _Timing(),
    program,
    config: config,
  );

  // ignore: avoid_print
  print(
    'RESULT ${kind.name} poll: device reads at '
    '${bus.deviceReadAddrs.map((a) => a.toRadixString(16)).toList()} '
    'sizes ${bus.deviceReadSizes}, writes at '
    '${bus.deviceWriteAddrs.map((a) => a.toRadixString(16)).toList()}, '
    '${bus.deviceReads} side effects',
  );
  expect(regs[6].toInt(), 0x60, reason: 'the byte at +5');
  expect(regs[7].toInt(), 0x60c1, reason: 'the word at +4');
  expect([regs[28].toInt(), regs[29].toInt()], [0, 1]);
  expect(bus.deviceReads, 2, reason: 'only the two reads of +0');
  expect(bus.deviceWrites, [0xc1, 0x60, 0, 0]);
  if (kind == HarborFabricKind.axi4) {
    expect(bus.deviceReadAddrs, [
      for (var i = 0; i < rounds; i++) ...[_device + 5, _device + 4],
      _device,
      _device,
    ]);
    // The register port has no size. Its reads are always the full word.
    expect(bus.deviceReadSizes.toSet().difference({3, null}), isEmpty);
    expect(bus.deviceWriteAddrs, [_device + 4]);
  }
}

/// Code in a device region: its slave takes one beat for each request and
/// refuses a burst, as a flash controller with a register port does.
Future<void> _liteCode(HarborFabricKind kind) async {
  final program = <int>[
    0x000082b7, // lui x5, 8
    0x00028067, // jalr x0, x5
    0x00000013,
    0x00000013,
  ];
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final core = RiverCore(
    _rc1f(),
    busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
    fabricKind: kind,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final bus = _Bus()
    ..loadWords(0, program)
    ..loadWords(_lite, [
      for (var i = 0; i < 12; i++) 0x00168693, // addi x13, x13, 1
      0x0000006f, // jal x0, 0
    ]);
  _axiSlave(core, clk, reset, bus, const _Timing());
  await core.build();
  Simulator.setMaxSimTime(80000000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  await clk.nextNegedge;
  reset.inject(0);
  for (var i = 0; i < 2500; i++) {
    await clk.nextPosedge;
  }
  final x13 = core.regs.getData(LogicValue.ofInt(13, 5))!.toInt();
  final trap = core.pipeline.trap.value;
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  // ignore: avoid_print
  print(
    'RESULT lite code: x13=$x13, ${bus.liteBursts} bursts and '
    '${bus.liteSingles} single reads in the region, trap=$trap',
  );
  expect(x13, 12, reason: 'the code in the region runs');
  expect(bus.liteBursts, 0);
}

void main() {
  tearDown(Simulator.reset);
  test('axi4: narrow port rejects a high instruction address', () async {
    final (:bus, :regs) = await _exec(
      HarborFabricKind.axi4,
      const _Timing(ram: 4, device: 2, jitter: true),
      [
        _addi(5, 0, _handler),
        0x30529073,
        _addi(10, 0, 1),
        0x02051513,
        0x100005b7,
        0x00b50533,
        0x000504e7, // jalr x9, x10, 0
        _load(4, 13, 11, 0),
        0x00000013,
        0x00000013,
        0x00000013,
      ],
      physicalAddressWidth: 32,
      setup: (bus) => bus.loadWords(_handler, [
        0x34202373,
        0x343023f3,
        0x34149073, // csrw mepc, x9
        0x30200073,
      ]),
    );
    expect(regs[6].toInt(), 1);
    expect(regs[7], BigInt.from(0x110000000));
    expect(bus.deviceReads, 1);
    expect(bus.deviceWrites, isEmpty);
  }, timeout: Timeout(Duration(minutes: 20)));
  test('axi4: code runs from a region with no bursts', () {
    return _liteCode(HarborFabricKind.axi4);
  }, timeout: Timeout(Duration(minutes: 20)));

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    test('${kind.name}: narrow port faults without device aliasing', () async {
      final (:bus, :regs) = await _exec(
        kind,
        const _Timing(ram: 4, device: 2, jitter: true),
        [
          _addi(5, 0, _handler),
          0x30529073, // csrw mtvec, x5
          _addi(10, 0, 1),
          0x02051513, // slli x10, x10, 32
          0x100005b7, // lui x11, 0x10000
          0x00b50533, // add x10, x10, x11
          _load(4, 12, 10, 0),
          _addi(20, 6, 0),
          _addi(21, 7, 0),
          _store(0, 0, 10, 0),
          _addi(22, 6, 0),
          _addi(23, 7, 0),
          _load(4, 13, 11, 0),
          _store(0, 13, 11, 0),
          0x00000013,
          0x00000013,
          0x00000013,
        ],
        physicalAddressWidth: 32,
        setup: (bus) => bus.loadWords(_handler, [
          0x34202373, // csrr x6, mcause
          0x343023f3, // csrr x7, mtval
          0x34102473, // csrr x8, mepc
          _addi(8, 8, 4),
          0x34141073, // csrw mepc, x8
          0x30200073,
        ]),
      );
      expect(regs[20].toInt(), 5);
      expect(regs[22].toInt(), 7);
      expect(regs[21], BigInt.from(0x110000000));
      expect(regs[23], BigInt.from(0x110000000));
      expect(bus.deviceReads, 1);
      expect(bus.deviceWrites, [0]);
    }, timeout: Timeout(Duration(minutes: 20)));
    test('${kind.name}: an access to the upper slot keeps its address', () {
      return _poll(kind);
    }, timeout: Timeout(Duration(minutes: 20)));
    test(
      '${kind.name} rc1-s: an access to the upper slot keeps its address',
      () {
        return _poll(kind, config: _rc1s());
      },
      timeout: Timeout(Duration(minutes: 20)),
    );
  }

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    for (final timing in const [_Timing(), _Timing(ram: 8, device: 1)]) {
      for (final base in [0, 16, 8]) {
        test(
          '${kind.name} $timing base=$base: byte stores to a resident line',
          () => _frame(kind, timing, base),
          timeout: Timeout(Duration(minutes: 20)),
        );
      }
    }
  }
  const count = 16;

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    for (final timing in const [
      _Timing(),
      _Timing(ram: 8, device: 1),
      _Timing(ram: 3),
      _Timing(ram: 12, device: 2, jitter: true),
      _Timing(ram: 2, device: 0, jitter: true),
    ]) {
      if (timing.jitter && kind == HarborFabricKind.wishbone) continue;
      for (final irqPeriod in [null, 97, 211]) {
        test(
          '${kind.name} $timing irq=$irqPeriod: each device access is seen once',
          () => _run(kind, timing, count: count, irqPeriod: irqPeriod),
          timeout: Timeout(Duration(minutes: 20)),
        );
      }
    }
  }
}
