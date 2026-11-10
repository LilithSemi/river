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
    'ordinary FENCE has a data-only pulse; special fences remain full',
    () async {
      final fullFlushPcs = <int>[];
      final dataOnlyFlushPcs = <int>[];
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

      expect(dataOnlyFlushPcs, [8], reason: 'plain FENCE retires at PC 4');
      expect(fullFlushPcs, [
        12,
        16,
        20,
      ], reason: 'FENCE.I, SFENCE.VMA, and satp write retain full flushes');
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
