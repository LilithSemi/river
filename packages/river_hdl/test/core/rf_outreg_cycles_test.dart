import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';
import '../core_harness.dart';

RiverCoreConfig _rc1f(int readLatency) => RiverCoreConfigV1.full(
  regfileReadLatency: readLatency,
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

void main() {
  tearDown(() async => Simulator.reset());
  for (final readLatency in [1, 2]) {
    for (final latency in [0, 8]) {
      test(
        'mixed-width stream and backward branch at memory $latency and regfile $readLatency',
        () async {
          final bytes = <int>[];
          void emit(int word, int width) {
            for (var i = 0; i < width; i++) {
              bytes.add((word >> (8 * i)) & 255);
            }
          }

          // Repeated 6-byte pairs exercise 32-bit instructions across fetch words.
          for (var i = 0; i < 16; i++) {
            emit(0x0385, 2); // c.addi x7,1
            emit(0x00138393, 4); // addi x7,x7,1
          }
          emit(0x00138393, 4); // loop: addi x7,x7,1
          emit(0xfff40413, 4); // addi x8,x8,-1
          emit(0xfe041ce3, 4); // bne x8,x0,loop (-8)
          emit(0x00000013, 4); // nop
          var cycles = 0;
          await coreTest(
            '@0\n${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}\n',
            {Register.x7: 36, Register.x8: 0},
            _rc1f(readLatency),
            initRegisters: {Register.x7: 0, Register.x8: 4},
            nextPc: bytes.length,
            maxCycles: 5000,
            memLatency: latency,
            onCycle: (_, cycle) => cycles = cycle + 1,
          );
          // ignore: avoid_print
          print(
            'RF_OUTREG_CYCLES regfile=$readLatency memory=$latency cycles=$cycles',
          );
        },
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  }
}
