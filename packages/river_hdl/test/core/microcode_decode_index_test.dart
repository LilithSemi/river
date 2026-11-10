import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// The indexed decode must select the same operation as the linear scan for
/// every instruction. The scan is the reference: it is what the hardware did
/// before the key table existed, and a disagreement is a decode bug.
MicrocodeRom _rom() {
  final config = RiverCoreConfigV1.full(
    interrupts: [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      pagingModes: const [RiscVPagingMode.bare],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
    ),
    clock: const HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(25000000),
    ),
  );
  return MicrocodeRom(config.isa, encodings: kMicroOpTable);
}

void main() {
  final rom = _rom();

  // The hardware packs two patterns per word, so the buckets must be checked
  // at that lane count as well as unpacked.
  void checkAt(int instr, int lanes) {
    final want = rom.lookup(instr);
    final got = rom.lookupIndexed(instr, lanes: lanes);
    expect(
      got,
      want,
      reason:
          'instr 0x${instr.toRadixString(16).padLeft(8, '0')} '
          'key ${MicrocodeRom.decodeKeyOf(instr)} lanes $lanes',
    );
  }

  void check(int instr) {
    checkAt(instr, 1);
    checkAt(instr, 2);
  }

  test('every compressed encoding decodes the same', () {
    for (var instr = 0; instr < 1 << 16; instr++) {
      if ((instr & 3) == 3) continue;
      check(instr);
    }
  });

  test('every opcode, funct3 and funct7 combination decodes the same', () {
    // The fills exercise the nzf/zf masks, which reject reserved encodings by
    // requiring a field to be nonzero or zero.
    const fills = [0x00000000, 0x0ff80f80, 0x01f0f800, 0x000f8f80];
    for (var opcode = 3; opcode < 128; opcode += 4) {
      for (var funct3 = 0; funct3 < 8; funct3++) {
        for (var funct7 = 0; funct7 < 128; funct7++) {
          final base = opcode | (funct3 << 12) | (funct7 << 25);
          for (final fill in fills) {
            check(base | fill);
          }
        }
      }
    }
  });

  test('random instructions decode the same', () {
    var state = 0x12345678;
    for (var i = 0; i < 300000; i++) {
      state = (state * 1103515245 + 12345) & 0x7fffffff;
      final instr = (state ^ (state << 1)) & 0xffffffff;
      check(instr);
    }
  });

  test('the key table buckets every pattern and stays small', () {
    const lanes = 2;
    final table = rom.decodeKeyTable(lanes: lanes);
    final grouped = rom.groupedPatterns(lanes: lanes);
    final depths = table.map((e) => e.$2 * lanes).toList();
    final occupied = depths.where((d) => d > 0).length;
    final maxDepth = depths.reduce((a, b) => a > b ? a : b);
    expect(grouped.length, greaterThanOrEqualTo(rom.map.length));
    expect(occupied, greaterThan(200));
    // A bucket is scanned in full, so the deepest bucket bounds decode time.
    expect(maxDepth, lessThan(64));
    // Every pattern must appear, or an instruction would never decode.
    expect(grouped.toSet().length, rom.map.length);
  });
}
