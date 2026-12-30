import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  test('an rc1-n core with debug gives a valid debug_halted', () async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset_tb')..inject(1);
    final core = RiverCore(
      RiverCoreConfigV1.nano(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv32,
          pagingModes: const [RiscVPagingMode.bare],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
        ),
        clock: const HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(48000000),
        ),
        resetVector: 0x100,
      ),
      withDebug: true,
      busConfig: WishboneConfig(addressWidth: 32, dataWidth: 32, selWidth: 4),
    );
    for (final e in <String, Logic>{
      'clk': clk,
      'reset': reset,
      'debug_halt_req': Const(0),
      'debug_resume_req': Const(0),
      'debug_reg_read': Const(0),
      'debug_reg_write': Const(0),
      'debug_reg_addr': Const(0, width: 16),
      'debug_reg_wdata': Const(0, width: 32),
      'dataBus_ACK': Const(0),
      'dataBus_DAT_MISO': Const(0x13, width: 32),
    }.entries) {
      core.input(e.key).srcConnection! <= e.value;
    }
    await core.build();
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    for (var i = 0; i < 3; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 6; i++) {
      await clk.nextPosedge;
      expect(core.output('debug_halted').value.isValid, isTrue, reason: '$i');
      expect(core.output('dataBus_CYC').value.isValid, isTrue, reason: '$i');
    }
  });
}
