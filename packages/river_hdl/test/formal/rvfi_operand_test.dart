import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../constants.dart';
import '../core_harness.dart';

RiverCoreConfig _rc1f() => RiverCoreConfigV1.full(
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

int _addi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
int _add(int rd, int rs1, int rs2) =>
    (rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x33;
int _lui(int rd, int imm20) => (imm20 << 12) | (rd << 7) | 0x37;
int _lw(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (2 << 12) | (rd << 7) | 0x03;
int _csrrwi(int csr, int uimm) => (csr << 20) | (uimm << 15) | (5 << 12) | 0x73;

String _mem(Map<int, List<int>> blocks) {
  final sb = StringBuffer();
  for (final MapEntry(key: at, value: words) in blocks.entries) {
    sb.write('@${at.toRadixString(16)}\n');
    for (final w in words) {
      for (var b = 0; b < 4; b++) {
        sb.write(
          '${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ',
        );
      }
    }
    sb.write('\n');
  }
  return sb.toString();
}

void main() {
  tearDown(Simulator.reset);

  // The paths that each tier must take: the chain forward of a load to the
  // next read on RC1.f, and the copy of x2 on the tiers that have one.
  final tiers = {
    'RC1.f': (_rc1f(), (forward: true, spCopy: false)),
    'RC1.f with no chain': (
      _rc1f().copyWith(
        decodedBuffer: false,
        branchPredictor: BranchPredictor.none,
      ),
      (forward: false, spCopy: false),
    ),
    for (final e in kCpuConfigs.entries)
      e.key: (e.value, (forward: false, spCopy: true)),
  };

  // The rs1 field of lui and csrrwi and the rs2 field of addi hold immediate
  // bits, and the registers that they name are not 0. An instruction that
  // reads no register there reports 0.
  for (final MapEntry(key: name, value: (base, paths)) in tiers.entries) {
    test('$name reports the operands that execute reads on RVFI', () async {
      final csr = base.hasCsrs;
      final retired = <Map<String, int>>[];
      Module? exec;
      Logic? hit1;
      var forwardPrev = false;
      var forward = false;
      var portX2 = false;
      await coreTest(
        _mem({
          0: [
            _addi(1, 0, 5),
            _lui(5, 0x8),
            _addi(2, 1, 3),
            _add(3, 1, 2),
            _lw(6, 0, 0x100),
            _add(7, 6, 1),
            if (csr) _csrrwi(0x340, 5),
          ],
          0x100: [0x11],
        }),
        {
          Register.x1: 5,
          Register.x2: 8,
          Register.x3: 13,
          Register.x5: 0x8000,
          Register.x6: 0x11,
          Register.x7: 0x16,
        },
        base.copyWith(rvfi: true),
        nextPc: csr ? 0x1c : 0x18,
        onCycle: (core, cycle) {
          exec ??= core.pipeline.subModules.firstWhere(
            (m) => m.outputs.containsKey('rvfiRs1Take'),
          );
          final e = exec!;
          hit1 ??= e.signals.where((s) => s.name == 'mopReadHit1').firstOrNull;
          bool high(Logic? l) =>
              l != null && l.value.isValid && l.value.toBool();
          int val(Logic l) => l.value.isValid ? l.value.toInt() : -1;
          // The load-use read latches in the chained first cycle with a hit,
          // and its take comes one cycle later.
          if (high(e.output('rvfiRs1Take')) &&
              val(e.output('rvfiRs1Data')) == 0x11) {
            forward = forwardPrev;
          }
          forwardPrev = high(e.outputs['chained']) && high(hit1);
          for (final p in ['rs1Read', 'rs2Read']) {
            if (high(e.output('${p}_en')) && val(e.output('${p}_addr')) == 2) {
              portX2 = true;
            }
          }
          if (core.output('rvfi_valid').value.toInt() == 1) {
            retired.add({
              for (final n in RvfiPort.names)
                if (n != 'rvfi_valid')
                  n: core.output(n).value.toBigInt().toInt(),
            });
          }
        },
      );
      List<int> operands(Map<String, int> r) => [
        r['rvfi_rs1_addr']!,
        r['rvfi_rs1_rdata']!,
        r['rvfi_rs2_addr']!,
        r['rvfi_rs2_rdata']!,
      ];
      expect(retired.length, csr ? 7 : 6);
      expect(operands(retired[0]), [0, 0, 0, 0]);
      expect(operands(retired[1]), [0, 0, 0, 0], reason: 'lui');
      expect(operands(retired[2]), [1, 5, 0, 0], reason: 'addi');
      expect(operands(retired[3]), [1, 5, 2, 8], reason: 'add');
      expect(operands(retired[4]), [0, 0, 0, 0], reason: 'lw');
      expect(operands(retired[5]), [6, 0x11, 1, 5], reason: 'load use');
      expect(retired[5]['rvfi_rd_wdata'], 0x16);
      if (csr) expect(operands(retired[6]), [0, 0, 0, 0], reason: 'csrrwi');
      expect(forward, paths.forward, reason: 'chain forward with a hit');
      expect(!portX2, paths.spCopy, reason: 'x2 from the copy');
    }, timeout: Timeout(Duration(minutes: 60)));
  }
}
