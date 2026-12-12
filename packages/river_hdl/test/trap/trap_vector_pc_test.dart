import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _TrapVectorHarness extends Module {
  _TrapVectorHarness(Logic tvec, Logic cause, Logic irq, RiscVMxlen mxlen) {
    tvec = addInput('tvec', tvec, width: mxlen.size);
    cause = addInput('cause', cause, width: 6);
    irq = addInput('irq', irq);
    addOutput('pc', width: mxlen.size) <=
        computeTrapVectorPcTop(tvec, cause, irq, mxlen);
  }
}

void main() {
  setUp(Simulator.reset);
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });
  for (final mxlen in [RiscVMxlen.rv32, RiscVMxlen.rv64]) {
    test('trap vector ${mxlen.size}: carry boundaries and modes', () async {
      final width = mxlen.size;
      final mask = (BigInt.one << width) - BigInt.one;
      final bases = <BigInt>{BigInt.zero, mask & ~BigInt.from(3)};
      for (var bit = 4; bit <= width; bit += 4) {
        final boundary = BigInt.one << bit;
        bases.add((boundary - BigInt.from(4)) & mask);
        bases.add((boundary - BigInt.from(32)) & mask & ~BigInt.from(3));
      }
      final tvec = Logic(width: width);
      final cause = Logic(width: 6);
      final irq = Logic();
      final dut = _TrapVectorHarness(tvec, cause, irq, mxlen);
      await dut.build();
      final clk = SimpleClockGenerator(10).clk;
      unawaited(Simulator.run());
      await clk.nextPosedge;
      for (final base in bases) {
        for (var mode = 0; mode < 4; mode++) {
          for (var interrupt = 0; interrupt < 2; interrupt++) {
            for (var code = 0; code < 16; code++) {
              tvec.inject(LogicValue.ofBigInt(base | BigInt.from(mode), width));
              cause.inject(code);
              irq.inject(interrupt);
              await clk.nextPosedge;
              final offset = mode == 1 && interrupt == 1 ? code * 4 : 0;
              expect(
                dut.output('pc').value.toBigInt(),
                (base + BigInt.from(offset)) & mask,
                reason:
                    'base=$base mode=$mode interrupt=$interrupt cause=$code',
              );
            }
          }
        }
      }
    });
  }
}
