import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import '../fpvector/fp_boot.dart';

/// What a floating-point instruction costs on rc1-f, as a regression guard.
///
/// Each instruction runs as a straight-line block of 8 under mcycle, with
/// f1 = 3.0, f2 = 5.0 and f3 = 3.0. The program puts the cycles of each block
/// in a register. The counts depend on the operands, because the units
/// iterate. A change in a count fails the case and prints the new count.
RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
  resetVector: fpResetVector,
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

int _fop(int funct7, int rs2, int rs1, int funct3, int rd) =>
    (funct7 << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (funct3 << 12) |
    (rd << 7) |
    0x53;
int _addi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
int _sub(int rd, int rs1, int rs2) =>
    (0x20 << 25) | (rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x33;

void main() {
  const block = 8;
  // The instruction of each block and the cycles the block takes.
  final cases = <(String, int, int)>[
    ('add', 0x00B503B3, 37),
    ('fadd.d', _fop(0x01, 2, 1, 0, 4), 184),
    ('fmul.d', _fop(0x09, 2, 1, 0, 4), 168),
    ('fdiv.d', _fop(0x0D, 2, 1, 0, 4), 600),
    ('fsqrt.d', _fop(0x2D, 0, 1, 0, 4), 528),
    (
      'fmadd.d',
      (3 << 27) | (1 << 25) | (2 << 20) | (1 << 15) | (4 << 7) | 0x43,
      248,
    ),
    ('fcvt.w.d', _fop(0x61, 0, 1, 1, 7), 497),
    ('fcvt.d.w', _fop(0x69, 0, 10, 0, 4), 584),
    ('fcvt.s.d', _fop(0x20, 1, 1, 0, 4), 152),
    ('flt.d', _fop(0x51, 2, 1, 1, 7), 88),
    ('fmin.d', _fop(0x15, 2, 1, 0, 4), 96),
    ('fsgnj.d', _fop(0x11, 2, 1, 0, 4), 96),
    ('fclass.d', _fop(0x71, 0, 1, 1, 7), 72),
    ('fmv.x.d', _fop(0x71, 0, 1, 0, 7), 72),
  ];

  test('cycles of a block of $block of each instruction', () async {
    await Simulator.reset();
    final words = <int>[
      _addi(10, 0, 3),
      _addi(11, 0, 5),
      _fop(0x69, 0, 10, 0, 1), // fcvt.d.w f1, x10
      _fop(0x69, 0, 11, 0, 2), // fcvt.d.w f2, x11
      _fop(0x69, 0, 10, 0, 3), // fcvt.d.w f3, x10
    ];
    for (final (i, c) in cases.indexed) {
      words.add(0xB00022F3); // csrr x5, mcycle
      for (var k = 0; k < block; k++) {
        words.add(c.$2);
      }
      words.add(0xB0002373); // csrr x6, mcycle
      words.add(_sub(12 + i, 6, 5));
    }
    words.add(0x00000013);
    final sb = StringBuffer('@0\n');
    for (final w in [...words, 0x00000013, 0x00000013]) {
      for (var b = 0; b < 4; b++) {
        sb.write(
          '${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ',
        );
      }
    }
    // Read the counts in one list, so that a failure prints all of them.
    var counts = <int>[];
    await coreTest(
      withFpBoot(sb.toString()),
      {},
      _rc1f(),
      nextPc: 4 * words.length,
      maxCycles: 40000,
      onCycle: (core, _) {
        counts = [
          for (var i = 0; i < cases.length; i++)
            switch (core.regs.getData(LogicValue.ofInt(12 + i, 5))) {
              final v? when v.isValid => v.toInt(),
              _ => -1,
            },
        ];
      },
    );
    expect(
      {for (final (i, c) in cases.indexed) c.$1: counts[i]},
      {for (final c in cases) c.$1: c.$3},
    );
  }, timeout: Timeout(Duration(minutes: 30)));
}
