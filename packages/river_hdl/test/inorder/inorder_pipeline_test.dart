import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import '../matrix_encoders.dart';

/// The five stage pipeline in the core. Each test runs a program and reads
/// the cycle of each retire from the commit outputs.

HarborMmuConfig _mmu() => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
  pma: const HarborPmaConfig(
    regions: [HarborPmaRegion(start: 0, size: 0x10000)],
  ),
);

const _clock = HarborClockConfig(
  name: 'sysclk',
  rate: HarborFixedClockRate(48000000),
);

RiverCoreConfig _five(int latency) => RiverCoreConfigV1.fullPipelined(
  interrupts: [],
  mmu: _mmu(),
  clock: _clock,
  regfileReadLatency: latency,
);

RiverCoreConfig _rc1f() =>
    RiverCoreConfigV1.full(interrupts: [], mmu: _mmu(), clock: _clock);

const _dataBase = 0x2000;

String _memString(Map<int, int> words) {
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

/// A program builder. [at] is the address of the next word.
class _Prog {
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
}

typedef _Run = ({Map<int, List<int>> retired, RiverCore core, int cycles});

/// Runs [p] to [endPc]. [retired] has the cycles at which the commit outputs
/// showed each next pc.
Future<_Run> _run(
  int latency,
  _Prog p,
  int endPc, {
  RiverCoreConfig? config,
  Map<Register, int> init = const {},
  Map<Register, int> expect = const {},
  void Function(RiverCore core, int cycle)? onCycle,
}) async {
  await Simulator.reset();
  final retired = <int, List<int>>{};
  RiverCore? seen;
  var cycles = 0;
  await coreTest(
    _memString(p.words),
    expect,
    config ?? _five(latency),
    initRegisters: init,
    nextPc: endPc,
    maxCycles: 20000,
    onCycle: (core, cycle) {
      seen = core;
      cycles = cycle;
      final d = core.pipeline.done.value;
      final v = core.pipeline.nextPc.value;
      if (d.isValid && d.toBool() && v.isValid) {
        retired.putIfAbsent(v.toInt(), () => []).add(cycle);
      }
      onCycle?.call(core, cycle);
    },
  );
  return (retired: retired, core: seen!, cycles: cycles);
}

/// A block that runs two times, with x31 as the count. The block starts at
/// 4, so the second pass runs with warm caches.
({_Prog p, int end}) _twice(void Function(_Prog p) body) {
  final p = _Prog();
  p.emit(iimm(2, 0, 0, 31)); // addi x31, x0, 2
  body(p);
  p.emit(iimm(-1, 31, 0, 31)); // addi x31, x31, -1
  p.emit(branch(4 - p.at, 0, 31, 1)); // bne x31, x0, 4
  return (p: p, end: p.emit(nop));
}

/// The cycles for each instruction from the retire of op [a] to op [b] of
/// the block, in the second pass.
double _cpi(_Run r, int a, int b) {
  final ca = r.retired[4 + (a + 1) * 4]![1];
  final cb = r.retired[4 + (b + 1) * 4]![1];
  return (cb - ca) / (b - a);
}

int _reg(RiverCore core, int r) =>
    core.regs.getData(LogicValue.ofInt(r, 5))!.toInt();

void main() {
  const slow = Timeout(Duration(hours: 2));

  for (final lat in [0, 1]) {
    group('read latency $lat', () {
      test('independent addi retire at one per cycle', () async {
        final b = _twice((p) {
          for (var i = 0; i < 64; i++) {
            p.emit(iimm(i, 0, 0, 6 + (i % 8)));
          }
        });
        final r = await _run(lat, b.p, b.end);
        final cpi = _cpi(r, 16, 48);
        print('addi independent CPI $cpi');
        expect(cpi, lessThanOrEqualTo(1.2));
      }, timeout: slow);

      test('dependent add retire at one per cycle with forwarding', () async {
        final b = _twice((p) {
          for (var i = 0; i < 64; i++) {
            p.emit(rtype(0, 6, 5, 0, 5)); // add x5, x5, x6
          }
        });
        final r = await _run(
          lat,
          b.p,
          b.end,
          init: {Register.x5: 1, Register.x6: 3},
          expect: {Register.x5: 1 + 2 * 64 * 3},
        );
        final cpi = _cpi(r, 16, 48);
        print('add dependent CPI $cpi');
        expect(cpi, lessThanOrEqualTo(1.2));
      }, timeout: slow);

      test('a load followed by a use costs one more cycle', () async {
        // Block A: ld x5 then add x6 = x5 + x5. Block B: the add does not use
        // x5. The difference is the load-use cost.
        Future<double> block(bool use) async {
          final b = _twice((p) {
            for (var i = 0; i < 32; i++) {
              p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10)
              p.emit(use ? rtype(0, 5, 5, 0, 6) : rtype(0, 7, 7, 0, 6));
            }
          });
          b.p.dword(_dataBase, 21);
          final r = await _run(
            lat,
            b.p,
            b.end,
            init: {Register.x10: _dataBase, Register.x7: 4},
            expect: {Register.x5: 21, Register.x6: use ? 42 : 8},
          );
          final pair = _cpi(r, 16, 48) * 2;
          print('ld + ${use ? 'dependent' : 'independent'} add: $pair cycles');
          return pair;
        }

        final withUse = await block(true);
        final noUse = await block(false);
        print('load-use cost ${withUse - noUse}');
        expect(noUse, lessThanOrEqualTo(2.1));
        expect(withUse - noUse, closeTo(1, 0.1));
      }, timeout: slow);

      test('back to back loads each get their own answer', () async {
        final p = _Prog();
        for (var i = 0; i < 8; i++) {
          p.emit(load(i * 8, 10, 3, 11 + i)); // ld x(11+i), 8i(x10)
          p.dword(_dataBase + i * 8, 0x100 + i);
        }
        final end = p.emit(nop);
        var reads = 0;
        await _run(
          lat,
          p,
          end,
          init: {Register.x10: _dataBase},
          expect: {
            for (var i = 0; i < 8; i++)
              Register.values.firstWhere((r) => r.value == 11 + i): 0x100 + i,
          },
          onCycle: (core, cycle) {
            final pipe = core.pipeline as InOrderPipeline;
            final d = pipe.mem.input('read_done').value;
            if (d.isValid && d.toBool()) reads++;
          },
        );
        expect(reads, 8, reason: 'one read answer for each load');
      }, timeout: slow);

      test('a counted loop of 100 runs at the BTFN cost', () async {
        final p = _Prog();
        final top = p.emit(iimm(-1, 5, 0, 5)); // addi x5, x5, -1
        p.emit(branch(top - p.at, 0, 5, 1)); // bne x5, x0, top
        final end = p.emit(nop);
        final r = await _run(
          lat,
          p,
          end,
          init: {Register.x5: 100},
          expect: {Register.x5: 0},
        );
        final hits = r.retired[top + 4]!;
        final iter = (hits[80] - hits[20]) / 60;
        print('loop iteration (addi + taken bne) $iter cycles');
        // Two instructions and the three bubbles of a predicted taken branch in
        // IF: the fetch buffer starts the target fetch one cycle after the
        // redirect, and the fetch takes two.
        expect(iter, lessThanOrEqualTo(5));
        expect(hits.length, 100);
        expect(r.core.pipeline, isA<InOrderPipeline>());
      }, timeout: slow);

      test('final registers match rc1-f for the same program', () async {
        final p = _Prog();
        p.emit(lui(0x12345, 1));
        p.emit(iimm(0x678, 1, 0, 1)); // addi x1, x1, 0x678
        p.emit(auipc(1, 2));
        p.emit(rtype(0, 1, 2, 0, 3)); // add x3, x2, x1
        p.emit(rtype(0x20, 1, 3, 0, 4)); // sub x4, x3, x1
        p.emit(iimm(5, 4, 1, 5)); // slli x5, x4, 5
        p.emit(store(0, 5, 10, 3)); // sd x5, 0(x10)
        p.emit(load(0, 10, 3, 6)); // ld x6, 0(x10)
        p.emit(load(0, 10, 0, 7)); // lb x7, 0(x10)
        p.emit(store(9, 1, 10, 0)); // sb x1, 9(x10)
        p.emit(load(8, 10, 4, 8)); // lbu x8, 8(x10)
        p.emit(load(9, 10, 0, 9)); // lb x9, 9(x10)
        p.emit(rtype(1, 6, 1, 0, 11)); // mul x11, x1, x6
        p.emit(csr(0xC02, 0, 2, 12)); // csrrs x12, instret, x0
        p.emit(iimm(3, 0, 0, 13)); // addi x13, x0, 3
        final loop = p.emit(iimm(7, 14, 0, 14)); // addi x14, x14, 7
        p.emit(iimm(-1, 13, 0, 13)); // addi x13, x13, -1
        p.emit(branch(loop - p.at, 0, 13, 1)); // bne x13, x0, loop
        p.emit(jal(8, 15)); // jal x15, +8
        p.emit(iimm(1, 0, 0, 16)); // skipped
        p.emit(iimm(0x40, 0, 0, 17)); // addi x17, x0, 0x40
        p.emit(rtype(0, 15, 17, 0, 17)); // add x17, x17, x15
        p.emit(jalr(8, 17, 18)); // jalr x18, 8(x17)
        // The jal at 0x48 links x15 = 0x4C, so the jalr goes to 0x94.
        const land = 0x4C + 0x40 + 8;
        final stop = p.at + 0x100;
        p.words[stop] = nop;
        p.words[land] = iimm(0x5A, 0, 0, 19); // addi x19, x0, 0x5A
        p.words[land + 4] = jal(stop - (land + 4), 20); // jal x20, stop
        final regs = <String, Map<int, int>>{};
        for (final (name, cfg) in [('five', _five(lat)), ('rc1-f', _rc1f())]) {
          final r = await _run(
            lat,
            p,
            stop + 4,
            config: cfg,
            init: {Register.x10: _dataBase},
          );
          regs[name] = {for (var i = 1; i < 32; i++) i: _reg(r.core, i)};
        }
        expect(regs['five'], regs['rc1-f']);
        expect(regs['five']![19], 0x5A);
        expect(regs['five']![14], 21);
      }, timeout: slow);
    });
  }
}
