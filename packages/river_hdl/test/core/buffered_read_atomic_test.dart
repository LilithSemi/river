import 'package:river/river.dart';
import 'package:river_hdl/src/core/memory_request_buffer.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

void main() {
  tearDown(Simulator.reset);
  for (final interveningStore in [false, true]) {
    test('buffered LR/SC with intervening store=$interveningStore', () async {
      final config = RiverCoreConfigV1.full(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv64,
          pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
        ),
        clock: const HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(48000000),
        ),
      );
      final words = [
        0x1005332f, // lr.d x6, (x10)
        if (interveningStore) 0x00b53023, // sd x11, 0(x10)
        0x18c533af, // sc.d x7, x12, (x10)
        0x0000006f,
      ];
      final program = StringBuffer('@0\n');
      for (final word in words) {
        for (var byte = 0; byte < 4; byte++) {
          program.write(
            '${((word >> (8 * byte)) & 0xff).toRadixString(16).padLeft(2, '0')} ',
          );
        }
      }
      var checkedBuffer = false;
      await coreTest(
        program.toString(),
        {Register.x7: interveningStore ? 1 : 0},
        config,
        initRegisters: {
          Register.x10: 0x80001000,
          Register.x11: 0xa5,
          Register.x12: 0x5a,
        },
        memStates: {0x80001000: interveningStore ? 0xa5 : 0x5a},
        nextPc: 4 * (words.length - 1),
        onCycle: (core, _) {
          if (!checkedBuffer) {
            expect(
              core.subModules.whereType<RiverMemoryRequestBuffer>(),
              hasLength(1),
            );
            checkedBuffer = true;
          }
        },
      );
      expect(checkedBuffer, isTrue);
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}
