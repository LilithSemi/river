import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

/// Cycles for each instruction on rc1-f, after warm-up.
///
/// A straight-line block of 64 copies of one instruction runs. The cycle
/// when the next pc first equals the 16th and the 48th copy gives the cost of
/// 32 instructions in steady state. The same block is bracketed by reads of
/// mcycle and minstret, which gives the cost of the whole block as the core
/// itself counts it.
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

const _dataBase = 0x2000;
const _nop = 0x00000013;
const _csrrMcycleX28 = 0xB0002E73;
const _csrrMinstretX27 = 0xB0202DF3;
const _csrrMcycleX29 = 0xB0002EF3;
const _csrrMinstretX26 = 0xB0202D73;
const _subX30 = 0x41CE8F33; // x30 = x29 - x28, the mcycle delta
const _subX25 = 0x41BD0CB3; // x25 = x26 - x27, the minstret delta

String _memString(Map<int, int> words) {
  final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
  final sb = StringBuffer('@0\n');
  for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
    final w = words[addr] ?? _nop;
    for (var b = 0; b < 4; b++) {
      sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return sb.toString();
}

/// Appends the closing counter reads at [at] and returns the end pc.
int _close(Map<int, int> p, int at) {
  p[at] = _csrrMcycleX29;
  p[at + 4] = _csrrMinstretX26;
  p[at + 8] = _subX30;
  p[at + 12] = _subX25;
  p[at + 16] = _nop;
  p[at + 20] = _nop;
  p[at + 24] = _nop;
  return at + 24;
}

typedef _Result = ({
  Map<int, List<int>> seen,
  int mcycle,
  int minstret,
  int simCycles,
});

Future<_Result> _run(
  Map<int, int> program,
  int endPc,
  List<int> watch, {
  Map<Register, int> init = const {},
}) async {
  await Simulator.reset();
  final seen = <int, List<int>>{for (final a in watch) a: []};
  int? last;
  var mcycle = -1;
  var minstret = -1;
  var simCycles = -1;
  await coreTest(
    _memString(program),
    {},
    _rc1f(),
    initRegisters: init,
    nextPc: endPc,
    onCycle: (core, cycle) {
      final v = core.pipeline.nextPc.value;
      if (!v.isValid) return;
      final pc = v.toInt();
      if (pc != last) seen[pc]?.add(cycle);
      last = pc;
      if (pc == endPc) {
        mcycle = core.regs.getData(LogicValue.ofInt(30, 5))!.toInt();
        minstret = core.regs.getData(LogicValue.ofInt(25, 5))!.toInt();
        simCycles = cycle;
      }
    },
  );
  return (seen: seen, mcycle: mcycle, minstret: minstret, simCycles: simCycles);
}

Future<void> _straight(
  String label,
  int instr, {
  Map<Register, int> init = const {},
}) async {
  const n = 64;
  const start = 8;
  final p = <int, int>{0: _csrrMcycleX28, 4: _csrrMinstretX27};
  for (var i = 0; i < n; i++) {
    p[start + i * 4] = instr;
  }
  p[_dataBase] = 0x1234;
  final end = _close(p, start + n * 4);
  final a = start + 16 * 4;
  final b = start + 48 * 4;
  final r = await _run(p, end, [a, b], init: init);
  final steady = (r.seen[b]!.first - r.seen[a]!.first) / 32;
  print(
    '$label steady $steady cycles each, whole block of 64 plus two counter '
    'reads: sim ${r.simCycles}, mcycle ${r.mcycle}, minstret ${r.minstret}',
  );
  expect(steady, greaterThan(0));
}

void main() {
  const slow = Timeout(Duration(hours: 3));
  final x10 = {Register.x10: _dataBase};

  test('rc1-f independent addi', () async {
    await _straight('addi independent', 0x00100313); // addi x6, x0, 1
  }, timeout: slow);

  test('rc1-f dependent add', () async {
    await _straight('add dependent', 0x005282B3); // add x5, x5, x5
  }, timeout: slow);

  test('rc1-f load hit', () async {
    await _straight('ld hit', 0x00053283, init: x10); // ld x5, 0(x10)
  }, timeout: slow);

  test('rc1-f store', () async {
    await _straight('sd', 0x00553023, init: x10); // sd x5, 0(x10)
  }, timeout: slow);

  test('rc1-f taken backward branch loop', () async {
    // 8: addi x5, x5, -1   12: bne x5, x0, 8
    final p = <int, int>{
      0: _csrrMcycleX28,
      4: _csrrMinstretX27,
      8: 0xFFF28293,
      12: 0xFE029EE3,
    };
    final end = _close(p, 16);
    final r = await _run(p, end, [8], init: {Register.x5: 40});
    final hits = r.seen[8]!;
    final iter = (hits[30] - hits[10]) / 20;
    print(
      'loop iteration (addi + taken bne) steady $iter cycles, 40 iterations: '
      'sim ${r.simCycles}, mcycle ${r.mcycle}, minstret ${r.minstret}',
    );
    expect(iter, greaterThan(0));
  }, timeout: slow);
}
