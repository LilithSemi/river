import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';

import '../core_harness.dart';
import '../matrix_encoders.dart';

// Configs and run helpers for core tests of the five stage pipeline.

HarborMmuConfig fiveMmu({int size = 0x10000}) => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
  pma: HarborPmaConfig(regions: [HarborPmaRegion(start: 0, size: size)]),
);

const fiveClock = HarborClockConfig(
  name: 'sysclk',
  rate: HarborFixedClockRate(48000000),
);

RiverCoreConfig fiveConfig({
  int latency = 1,
  bool branchTargetBuffer = true,
  bool returnAddressStack = true,
  HarborMmuConfig? mmu,
}) =>
    RiverCoreConfigV1.fullPipelined(
      interrupts: [],
      mmu: mmu ?? fiveMmu(),
      clock: fiveClock,
      regfileReadLatency: latency,
    ).copyWith(
      branchTargetBuffer: branchTargetBuffer,
      returnAddressStack: returnAddressStack,
    );

RiverCoreConfig rc1fConfig() =>
    RiverCoreConfigV1.full(interrupts: [], mmu: fiveMmu(), clock: fiveClock);

const fiveDataBase = 0x2000;

/// A program builder. [at] is the address of the next word.
class FiveProg {
  final words = <int, int>{};
  int at = 0;

  int emit(int w) {
    final pc = at;
    words[at] = w;
    at += 4;
    return pc;
  }

  void dword(int addr, int v) {
    words[addr] = v & 0xFFFFFFFF;
    words[addr + 4] = (v >> 32) & 0xFFFFFFFF;
  }

  String memString() {
    final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
    final sb = StringBuffer('@0\n');
    for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
      final w = words[addr] ?? nop;
      for (var b = 0; b < 4; b++) {
        sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
        sb.write(' ');
      }
    }
    return sb.toString();
  }
}

typedef FiveRun = ({
  Map<int, List<int>> retired,
  Map<String, int> counts,
  RiverCore core,
  int cycles,
});

/// Runs [p] to [endPc]. [retired] has the cycles at which the commit outputs
/// showed each next pc. [counts] sums each pipeline output in [count].
Future<FiveRun> runFive(
  FiveProg p,
  int endPc, {
  RiverCoreConfig? config,
  Map<Register, int> init = const {},
  Map<Register, int> expect = const {},
  List<String> count = const [],
  int maxCycles = 20000,
  void Function(RiverCore core, int cycle)? onCycle,
}) async {
  await Simulator.reset();
  final retired = <int, List<int>>{};
  final counts = {for (final n in count) n: 0};
  RiverCore? seen;
  var cycles = 0;
  await coreTest(
    p.memString(),
    expect,
    config ?? fiveConfig(),
    initRegisters: init,
    nextPc: endPc,
    maxCycles: maxCycles,
    onCycle: (core, cycle) {
      seen = core;
      cycles = cycle;
      final d = core.pipeline.done.value;
      final v = core.pipeline.nextPc.value;
      if (d.isValid && d.toBool() && v.isValid) {
        retired.putIfAbsent(v.toInt(), () => []).add(cycle);
      }
      for (final n in count) {
        final x = core.pipeline.output(n).value;
        if (x.isValid && x.toBool()) counts[n] = counts[n]! + 1;
      }
      onCycle?.call(core, cycle);
    },
  );
  return (retired: retired, counts: counts, core: seen!, cycles: cycles);
}

/// A block that runs two times, with x31 as the count. The block starts at
/// 4, so the second pass runs with warm caches.
({FiveProg p, int end}) twiceBlock(void Function(FiveProg p) body) {
  final p = FiveProg();
  p.emit(iimm(2, 0, 0, 31)); // addi x31, x0, 2
  body(p);
  p.emit(iimm(-1, 31, 0, 31)); // addi x31, x31, -1
  p.emit(branch(4 - p.at, 0, 31, 1)); // bne x31, x0, 4
  return (p: p, end: p.emit(nop));
}

/// The cycles for each instruction from the retire of op [a] to op [b] of a
/// [twiceBlock] body, in the second pass.
double cpiOf(FiveRun r, int a, int b) {
  final ca = r.retired[4 + (a + 1) * 4]![1];
  final cb = r.retired[4 + (b + 1) * 4]![1];
  return (cb - ca) / (b - a);
}

int regOf(RiverCore core, int r) =>
    core.regs.getData(LogicValue.ofInt(r, 5))!.toBigInt().toSigned(64).toInt();
