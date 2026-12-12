import 'package:harbor/harbor.dart'
    show RiscVAlu, RiscVAluFunct, RiscVMicroOpField;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';
import '../matrix_encoders.dart';

/// Microcode UPDATE: patch a live instruction's microcode through the
/// rmicrocode* CSRs and prove the CPU's behaviour changes. We rewrite addi's
/// Alu micro-op from ADD to SUB in the exec ROM, then run `addi x1, x2, 5`:
/// unpatched that is x2+5=25, patched it must be x2-5=15. A pure-HDL check (the
/// emulator does not model the ROM patch), so coreTest asserts the HDL result
/// directly. See project_hdl_microcode_coverage / project_microcode_update.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  final legacy = RiverCoreConfig(
    clock: const HarborClockConfig(
      name: 'test',
      rate: HarborFixedClockRate(10000),
    ),
    mxlen: RiscVMxlen.rv64,
    extensions: [rv64i, rv32i, rvZicsr, rvZifencei, rvPriv],
    interrupts: const [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      pagingModes: const [RiscVPagingMode.bare],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
    ),
    type: RiverCoreType.general,
    microcodeMode: MicrocodeMode.full,
  );

  final configs = {
    'legacy': legacy,
    'rc1-f': RiverCoreConfigV1.full(
      interrupts: [],
      clock: const HarborClockConfig(
        name: 'test',
        rate: HarborFixedClockRate(10000),
      ),
      mmu: HarborMmuConfig(
        mxlen: RiscVMxlen.rv64,
        pagingModes: const [RiscVPagingMode.bare],
        tlbLevels: const [],
        pmp: HarborPmpConfig.none,
        pma: const HarborPmaConfig(
          regions: [HarborPmaRegion(start: 0, size: 0x10000)],
        ),
      ),
    ),
  };
  for (final entry in configs.entries) {
    final config = entry.value;
    for (final (mnemonic, patchPc) in [
      ('addi', false),
      if (entry.key == 'rc1-f') ...[('addi', true), ('bne', true)],
    ]) {
      final change = patchPc ? 'PC increment 4->8' : 'add->sub';
      test('patch $mnemonic $change via rmicrocode CSRs, ${entry.key}', () async {
        MicrocodeRom.mopEncodings = kMicroOpTable;
        final rom = MicrocodeRom(
          config.isa,
          encodings: kMicroOpTable,
          slotRows: config.microcodeSlotRows,
        );
        final operation = rom.operations.firstWhere(
          (o) => o.mnemonic == mnemonic,
        );

        // Each operation starts with its count, followed by its micro-ops.
        // Fixed slots can add padding after those rows.
        var base = 0;
        for (final op in rom.operations) {
          if (identical(op, operation)) break;
          base += config.microcodeSlotRows ?? (1 + op.microcode.length);
        }
        final pos = operation.microcode.indexWhere(
          (m) => patchPc ? m is RiscVUpdatePc : m is RiscVAlu,
        );
        final rowIndex = base + 1 + pos;
        final orig = operation.microcode[pos];
        final patched = patchPc
            ? const RiscVUpdatePc(RiscVMicroOpField.pc, offset: 8)
            : RiscVAlu(RiscVAluFunct.sub, (orig as RiscVAlu).a, orig.b);
        final encoding = kMicroOpTable.firstWhere(
          (e) => e.name == (patchPc ? 'UpdatePC' : 'Alu'),
        );
        final patchWord = encoding.encodeMop(patched, config.mxlen).toInt();

        // CSR encoders (matrix_encoders: csr=csrrw/rs/rc by f3, csri=immediate).
        int csrrw(int addr, int rs1) => csr(addr, rs1, 0x1, 0);
        int csrrwi(int addr, int zimm) => csri(addr, zimm, 0x5, 0);
        // Load a 32-bit value into rd (lui + addi, with the addi sign carry).
        List<int> li(int rd, int v) {
          v &= 0xFFFFFFFF;
          final lo = v & 0xFFF;
          var hi = (v >> 12) & 0xFFFFF;
          if (lo & 0x800 != 0) hi = (hi + 1) & 0xFFFFF;
          final loSigned = lo & 0x800 != 0 ? lo - 0x1000 : lo;
          return [lui(hi, rd), iimm(loSigned, rd, 0x0, rd)];
        }

        const aAddr = 0x7C4; // rmicrocodeaddr
        const dAddr = 0x7C5; // rmicrocodedata
        const cAddr = 0x7C6; // rmicrocodectl
        const push = 0x1, commit = 0x2, clear = 0x4;

        final program = <int>[
          iimm(
            20,
            0,
            0x0,
            2,
          ), // addi x2, x0, 20  (normal add, before the patch)
          ...li(5, patchWord),
          csrrw(dAddr, 5), // rmicrocodedata = x5
          csrrwi(cAddr, clear), // CLEAR staging
          csrrwi(cAddr, push), // PUSH  -> staging = patch word
          ...li(6, rowIndex), // x6 = exec ROM row index
          csrrw(aAddr, 6), // rmicrocodeaddr = x6
          csrrwi(cAddr, commit), // COMMIT -> ROM[row] = staging
          iimm(5, 2, 0x0, 1),
          if (mnemonic == 'bne') branch(4, 2, 2, 1), // bne x2, x2, +4
          if (patchPc) iimm(1, 0, 0x0, 7), // Skipped by the patched PC update.
          nop,
        ];
        final nextPc = (program.length - 1) * 4;

        String memString(List<int> ws) {
          final sb = StringBuffer();
          for (final w in ws) {
            for (var b = 0; b < 4; b++) {
              sb.write(
                ((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'),
              );
              sb.write(' ');
            }
          }
          return sb.toString().trimRight();
        }

        await coreTest(
          memString(program),
          {Register.x1: patchPc ? 25 : 15, if (patchPc) Register.x7: 0},
          config,
          nextPc: nextPc,
        );
      }, timeout: Timeout(Duration(minutes: 20)));
    }
  }
}
