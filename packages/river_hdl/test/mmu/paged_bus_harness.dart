import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';

/// rc1-f in supervisor mode on a Wishbone memory that takes a set number of
/// cycles for each request. The memory from 0 to [cacheable] is a region of
/// the PMA, so the physical caches hold its lines.
RiverCoreConfig pagedRc1f(int cacheable) => RiverCoreConfigV1.full(
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
    pma: HarborPmaConfig(regions: [HarborPmaRegion(start: 0, size: cacheable)]),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

class PagedRun {
  var cycles = 0;
  var reached = false;

  /// Cause of the first exception, or null. The run stops there.
  int? trapCause;
  final memory = <int, int>{};

  /// Called for the first beat of each read and each write on the bus.
  void Function(int address)? onRead;
  void Function(int address)? onWrite;

  int word(int a) {
    var w = 0;
    for (var i = 7; i >= 0; i--) {
      w = (w << 8) | (memory[a + i] ?? 0);
    }
    return w;
  }

  void store64(int a, int value) {
    for (var i = 0; i < 8; i++) {
      memory[a + i] = (value >> (8 * i)) & 0xff;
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

// Sv39 table entries. A and D are set, so the walker writes nothing back.
int pagedLeaf(int pa, {bool global = false}) =>
    ((pa >> 12) << 10) | (global ? 0xEF : 0xCF);
int pagedPointer(int table) => ((table >> 12) << 10) | 1;

int rvAddi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
int rvLd(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (3 << 12) | (rd << 7) | 0x03;
int rvSd(int rs2, int rs1, int imm) =>
    (((imm >> 5) & 0x7f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (3 << 12) |
    ((imm & 0x1f) << 7) |
    0x23;
int rvJalr(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x67;
int rvCsrw(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (1 << 12) | 0x73;
const rvSfenceVma = 0x12000073;
const rvNop = 0x00000013;
const rvCsrSatp = 0x180;

/// Runs [program] from address 0 until the instruction before [endPc] ends.
/// [eachCycle] gets the core at the falling edge of each clock cycle.
Future<PagedRun> runPaged(
  List<int> program,
  int endPc, {
  required void Function(PagedRun run) setup,
  int cacheable = 0x40000,
  int latency = 8,
  int maxCycles = 400000,
  int addressWidth = 64,
  PrivilegeMode privilege = PrivilegeMode.supervisor,
  void Function(RiverCore core)? built,
  void Function(int cycle)? eachCycle,
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic(name: 'tbReset')..inject(1);
  final core = RiverCore(
    pagedRc1f(cacheable),
    busConfig: WishboneConfig(
      addressWidth: addressWidth,
      dataWidth: 64,
      selWidth: 8,
    ),
    resetPrivilege: privilege.id,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final run = PagedRun()..loadWords(0, program);
  setup(run);

  final ack = Logic(name: 'tbAck')..inject(0);
  final miso = Logic(name: 'tbMiso', width: 64)..inject(0);
  core.input('dataBus_ACK').srcConnection! <= ack;
  core.input('dataBus_DAT_MISO').srcConnection! <= miso;
  final err = core.tryInput('dataBus_ERR');
  if (err != null) err.srcConnection! <= Const(0);

  await core.build();
  built?.call(core);

  var wait = 0;
  var open = false;
  clk.negedge.listen((_) {
    eachCycle?.call(run.cycles);
    ack.inject(0);
    if (reset.value.toBool() || !core.output('dataBus_CYC').value.toBool()) {
      wait = 0;
      open = false;
      return;
    }
    if (wait < latency) {
      wait++;
      return;
    }
    final a = core.output('dataBus_ADR').value.toInt();
    if (core.output('dataBus_WE').value.toBool()) {
      final data = core.output('dataBus_DAT_MOSI').value.toBigInt();
      final strobes = core.output('dataBus_SEL').value.toInt();
      for (var i = 0; i < 8; i++) {
        if (strobes & (1 << i) != 0) {
          run.memory[a + i] = ((data >> (8 * i)) & BigInt.from(0xff)).toInt();
        }
      }
      if (!open) run.onWrite?.call(a);
    } else {
      miso.inject(LogicValue.ofInt(run.word(a), 64));
      if (!open) run.onRead?.call(a);
    }
    open = true;
    ack.inject(1);
  });

  Simulator.setMaxSimTime(40 * maxCycles + 1000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  await clk.nextNegedge;
  reset.inject(0);
  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;
    run.cycles++;
    final trap = core.pipeline.trap.value;
    if (trap.isValid && trap.toBool()) {
      run.trapCause = core.pipeline.trapCause.value.toInt();
      break;
    }
    final pc = core.pipeline.nextPc.value;
    final done = core.pipeline.done.value;
    if (done.isValid && done.toBool() && pc.isValid && pc.toInt() == endPc) {
      run.reached = true;
      break;
    }
  }
  // A posted store can still be on the bus when the last instruction ends.
  // A device store flushes the data cache. A posted store after it waits for
  // the sweep of the valid bits, which clears 8 lines in each cycle.
  if (run.reached) {
    final d = core.config.l1cache?.d;
    final sweep = d == null ? 0 : (d.size ~/ d.lineSize + 7) ~/ 8;
    var wrote = false;
    for (var i = 0; i < latency + 16 + sweep; i++) {
      await clk.nextPosedge;
      final writing =
          core.output('dataBus_CYC').value.toBool() &&
          core.output('dataBus_WE').value.toBool();
      if (wrote && !writing) break;
      wrote |= writing;
    }
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return run;
}
