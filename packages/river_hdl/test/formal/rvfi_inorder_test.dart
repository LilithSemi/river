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
int _sw(int rs2, int rs1, int imm) =>
    (((imm >> 5) & 0x7f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (2 << 12) |
    ((imm & 0x1f) << 7) |
    0x23;
int _csrrw(int csr, int rs1) => (csr << 20) | (rs1 << 15) | (1 << 12) | 0x73;
const _ecall = 0x00000073;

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

Future<List<Map<String, int>>> _trace(
  RiverCoreConfig config,
  String program,
  Map<Register, int> regs,
  int nextPc,
) async {
  final retired = <Map<String, int>>[];
  await coreTest(
    program,
    regs,
    config,
    nextPc: nextPc,
    onCycle: (core, cycle) {
      if (core.output('rvfi_valid').value.toInt() == 1) {
        retired.add({
          for (final n in RvfiPort.names)
            if (n != 'rvfi_valid') n: core.output(n).value.toBigInt().toInt(),
        });
      }
    },
  );
  return retired;
}

void main() {
  tearDown(Simulator.reset);

  final tiers = {
    'RC1.f': _rc1f(),
    for (final e in kCpuConfigs.entries) e.key: e.value,
  };

  for (final MapEntry(key: name, value: base) in tiers.entries) {
    test('$name reports each retired instruction on RVFI', () async {
      final config = base.copyWith(rvfi: true);
      final retired = await _trace(
        config,
        _mem({
          0: [_addi(1, 0, 5), _addi(2, 1, 3), _sw(2, 0, 0)],
        }),
        {Register.x1: 5, Register.x2: 8},
        12,
      );
      expect(retired.length, 3);
      expect(retired.map((r) => r['rvfi_order']), [0, 1, 2]);
      expect(retired[0]['rvfi_insn'], _addi(1, 0, 5));
      expect(retired[0]['rvfi_rd_addr'], 1);
      expect(retired[0]['rvfi_rd_wdata'], 5);
      expect(retired[1]['rvfi_rs1_addr'], 1);
      expect(retired[1]['rvfi_rs1_rdata'], 5);
      expect(retired[1]['rvfi_rd_wdata'], 8);
      expect(retired[1]['rvfi_pc_rdata'], 4);
      expect(retired[1]['rvfi_pc_wdata'], 8);
      expect(retired[2]['rvfi_rd_addr'], 0);
      expect(retired[2]['rvfi_mem_wmask'], 0xF);
      expect(retired[2]['rvfi_mem_wdata']! & 0xFFFFFFFF, 8);
      expect(retired[2]['rvfi_mode'], 3);
      expect(retired[2]['rvfi_ixl'], config.mxlen == RiscVMxlen.rv64 ? 2 : 1);
      for (final r in retired) {
        expect(r['rvfi_trap'], 0);
        expect(r['rvfi_intr'], 0);
      }
    }, timeout: Timeout(Duration(minutes: 60)));
  }

  test('RC1.f reports a trap on RVFI', () async {
    final retired = await _trace(
      _rc1f().copyWith(rvfi: true),
      _mem({
        0: [_addi(1, 0, 0x40), _csrrw(0x305, 1), _ecall],
        0x40: [_addi(3, 0, 1)],
      }),
      {Register.x3: 1},
      0x44,
    );
    expect(retired.length, 4);
    expect(retired.map((r) => r['rvfi_trap']), [0, 0, 1, 0]);
    expect(retired[2]['rvfi_pc_rdata'], 8);
    expect(retired[2]['rvfi_pc_wdata'], 0x40);
    expect(retired[2]['rvfi_rd_addr'], 0);
    expect(retired[3]['rvfi_pc_rdata'], 0x40);
    expect(retired[3]['rvfi_intr'], 1);
  }, timeout: Timeout(Duration(minutes: 60)));
}
