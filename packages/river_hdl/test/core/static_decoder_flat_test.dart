import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The flat form of the static decoder gives the same outputs as the
/// priority chain for each instruction word.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('flat decode equals the priority chain on rc1-f', () async {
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
    final microcode = MicrocodeRom(
      config.isa,
      encodings: kMicroOpTable,
      slotRows: config.microcodeSlotRows,
      endInRow: config.microcodeEndInRow,
      stepBits: config.microcodeStepBits,
      aluBits: config.microcodeAluBits,
    );

    final clk = SimpleClockGenerator(20).clk;
    final reset = Logic(name: 'reset');
    final enable = Logic(name: 'enable');
    final instr = Logic(name: 'instr', width: 32);
    StaticInstructionDecoder make(bool flat) => StaticInstructionDecoder(
      clk,
      reset,
      enable,
      instr,
      microcode: microcode,
      mxlen: config.mxlen,
      flat: flat,
      name: flat ? 'flat_decoder' : 'chain_decoder',
    );
    final chain = make(false);
    final flat = make(true);
    await chain.build();
    await flat.build();

    // Each pattern with random bits outside its mask, compressed words, and
    // random words. RIVER_DECODE_WORDS multiplies the number of words.
    final scale = int.parse(Platform.environment['RIVER_DECODE_WORDS'] ?? '1');
    final random = Random(7);
    final words = <int>[];
    for (final p in microcode.decodeLookup.values) {
      for (var n = 0; n < 12 * scale; n++) {
        words.add((p.value & p.mask) | (random.nextInt(1 << 32) & ~p.mask));
      }
    }
    for (var n = 0; n < 8000 * scale; n++) {
      final word = random.nextInt(1 << 32);
      if (word & 3 != 3) words.add(word);
    }
    for (var n = 0; n < 6000 * scale; n++) {
      words.add(random.nextInt(1 << 32));
    }

    final names = [
      'valid',
      'done',
      'index',
      for (final key in chain.fields.keys) InstructionDecoder.computeName(key),
      for (final type in chain.instrTypes) 'is_$type',
    ];

    reset.inject(1);
    enable.inject(0);
    instr.inject(0);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    enable.inject(1);
    var differences = 0;
    await clk.nextNegedge;
    for (final word in words) {
      instr.inject(word);
      await clk.nextPosedge;
      await clk.nextNegedge;
      for (final name in names) {
        final a = chain.output(name).value;
        final b = flat.output(name).value;
        if (a != b) {
          differences++;
          if (differences < 20) {
            printOnFailure(
              '0x${word.toRadixString(16)} $name: chain $a, flat $b',
            );
          }
        }
      }
    }
    await Simulator.endSimulation();
    expect(differences, 0);
    expect(chain.output('valid').value.isValid, isTrue);
  }, timeout: const Timeout(Duration(hours: 2)));
}
