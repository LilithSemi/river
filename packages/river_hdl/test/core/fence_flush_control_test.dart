@Timeout(Duration(minutes: 30))
library;

import 'dart:async';

import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:river_hdl/src/core/fence_flush_control.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
  ),
  interrupts: [],
  clock: const HarborClockConfig(
    name: 'fence-test',
    rate: HarborFixedClockRate(12000000),
  ),
  resetVector: 0,
);

/// RC1.f with RAM that the physical caches can hold.
RiverCoreConfig _rc1fCached() => RiverCoreConfigV1.full(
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
  interrupts: [],
  clock: const HarborClockConfig(
    name: 'fence-test',
    rate: HarborFixedClockRate(12000000),
  ),
  resetVector: 0,
);

RiverCoreConfig _rc1s() => RiverCoreConfigV1.small(
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
  ),
  interrupts: [],
  clock: const HarborClockConfig(
    name: 'fence-test',
    rate: HarborFixedClockRate(12000000),
  ),
);

String _program(List<int> words) {
  final sb = StringBuffer('@0\n');
  for (final word in words) {
    for (var b = 0; b < 4; b++) {
      sb.write(((word >> (b * 8)) & 0xff).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return '$sb\n';
}

void main() {
  tearDown(() async => Simulator.reset());

  test('ordinary FENCE optimization is limited to RC1.f', () {
    expect(_rc1f().isolateOrdinaryFence, isTrue);
    expect(_rc1s().isolateOrdinaryFence, isFalse);
  });

  test(
    'ordinary FENCE, FENCE.I and translation changes pulse separate flushes',
    () async {
      final fullFlushPcs = <int>[];
      final dataOnlyFlushPcs = <int>[];
      final translationFlushPcs = <int>[];
      await coreTest(
        _program([
          0x00000093, // addi x1, x0, 0
          0x0ff0000f, // fence iorw,iorw
          0x0000100f, // fence.i
          0x12000073, // sfence.vma x0,x0
          0x18009073, // csrw satp,x1
          0x07700393, // addi x7,x0,0x77
          0x00000013, // nop
        ]),
        {Register.x7: 0x77},
        _rc1f(),
        nextPc: 0x1c,
        maxCycles: 4000,
        onCycle: (core, _) {
          final nextPc = core.pipeline.nextPc.value;
          final full = core.pipeline.fence.value;
          final dataOnly = core.pipeline.dataFence.value;
          final translation = core.pipeline.xlateFence.value;
          if (nextPc.isValid &&
              translation.isValid &&
              translation.toInt() != 0) {
            final pc = nextPc.toInt();
            if (translationFlushPcs.isEmpty || translationFlushPcs.last != pc) {
              translationFlushPcs.add(pc);
            }
          }
          if (nextPc.isValid && full.isValid && full.toInt() != 0) {
            final pc = nextPc.toInt();
            if (fullFlushPcs.isEmpty || fullFlushPcs.last != pc) {
              fullFlushPcs.add(pc);
            }
          }
          if (nextPc.isValid && dataOnly.isValid && dataOnly.toInt() != 0) {
            final pc = nextPc.toInt();
            if (dataOnlyFlushPcs.isEmpty || dataOnlyFlushPcs.last != pc) {
              dataOnlyFlushPcs.add(pc);
            }
          }
        },
      );

      expect(dataOnlyFlushPcs, [
        8,
      ], reason: 'plain FENCE at PC 4 redirects fetch to PC 8');
      expect(fullFlushPcs, [12], reason: 'FENCE.I empties the caches');
      // The translation caches of RC1.f have identifier tags, so the satp
      // write at PC 16 pulses no flush.
      expect(translationFlushPcs, [
        16,
      ], reason: 'SFENCE.VMA flushes translation only');
    },
  );

  test(
    'FENCE.I empties both physical caches, SFENCE.VMA and satp do not',
    () async {
      // Bus requests for the first code line and for the data line.
      var codeFills = 0;
      var dataFills = 0;
      var dataFillsBeforeFenceI = 0;
      var fenceSeen = false;
      var open = false;
      await coreTest(
        _program([
          0x00001537, // lui x10, 1
          0x00053283, // ld x5, 0(x10)
          0x12000073, // sfence.vma x0,x0
          0x00053303, // ld x6, 0(x10)
          0x18001073, // csrw satp, x0
          0x00053383, // ld x7, 0(x10)
          0x0000100f, // fence.i
          0x00053e03, // ld x28, 0(x10)
          0x07700593, // addi x11,x0,0x77
          0x00000013, // nop
        ]),
        {Register.x11: 0x77},
        _rc1fCached(),
        nextPc: 0x24,
        maxCycles: 6000,
        onCycle: (core, _) {
          final cyc = core.output('dataBus_CYC').value.toBool();
          if (cyc && !open && !core.output('dataBus_WE').value.toBool()) {
            final a = core.output('dataBus_ADR').value.toInt();
            if (a < 0x20) codeFills++;
            if (a >= 0x1000 && a < 0x1020) {
              dataFills++;
              if (!fenceSeen) dataFillsBeforeFenceI++;
            }
          }
          open = cyc;
          final full = core.pipeline.fence.value;
          if (full.isValid && full.toBool()) fenceSeen = true;
        },
      );
      expect(
        [dataFillsBeforeFenceI, dataFills],
        [1, 2],
        reason: 'SFENCE.VMA and satp keep the data line, FENCE.I drops it',
      );
      expect(codeFills, 2, reason: 'FENCE.I empties the instruction cache');
    },
  );

  test(
    'flush routing keeps ordinary FENCE data-only on selected cores',
    () async {
      final all = Logic(name: 'all_flush');
      final data = Logic(name: 'data_only_flush');
      final dut = RiverFenceFlushControl(
        allFlush: all,
        dataOnlyFlush: data,
        isolateOrdinaryFence: true,
      );
      await dut.build();
      final clk = SimpleClockGenerator(10).clk;
      unawaited(Simulator.run());
      await clk.nextPosedge;
      all.inject(0);
      data.inject(1);
      await clk.nextPosedge;
      expect(dut.instructionFlush.value.toInt(), 0);
      expect(dut.dataFlush.value.toInt(), 1);
      expect(dut.translationFlush.value.toInt(), 0);

      all.inject(1);
      data.inject(0);
      await clk.nextPosedge;
      expect(dut.instructionFlush.value.toInt(), 1);
      expect(dut.dataFlush.value.toInt(), 1);
      expect(dut.translationFlush.value.toInt(), 1);

      final legacyAll = Logic(name: 'legacy_all_flush');
      final legacyData = Logic(name: 'legacy_data_only_flush');
      final legacy = RiverFenceFlushControl(
        allFlush: legacyAll,
        dataOnlyFlush: legacyData,
        isolateOrdinaryFence: false,
      );
      await legacy.build();
      unawaited(Simulator.run());
      await clk.nextPosedge;
      legacyAll.inject(0);
      legacyData.inject(1);
      await clk.nextPosedge;
      expect(legacy.instructionFlush.value.toInt(), 1);
      expect(legacy.dataFlush.value.toInt(), 1);
      expect(legacy.translationFlush.value.toInt(), 1);
      await Simulator.endSimulation();
      await Simulator.simulationEnded;
    },
  );
}
