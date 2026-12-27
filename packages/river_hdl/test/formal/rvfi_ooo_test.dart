import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

RiverCoreConfig _rc1ma() => RiverCoreConfigV1.macro(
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

int _addi(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (rd << 7) | 0x13;
const _jumpSelf = 0x0000006f;
const _nop = 0x00000013;

String _mem(List<int> words) {
  final sb = StringBuffer('@0\n');
  for (final w in words) {
    for (var b = 0; b < 4; b++) {
      sb.write('${((w >> (8 * b)) & 0xff).toRadixString(16).padLeft(2, '0')} ');
    }
  }
  sb.write('\n');
  return sb.toString();
}

void main() {
  tearDown(Simulator.reset);

  // The `j .` tail keeps retiring, so the test counts the addi records only.
  test('RC1.ma reports both commit slots on RVFI', () async {
    final records = <Map<String, int>>[];
    var dualCycles = 0;
    var slot1Alone = 0;

    BigInt field(RiverCore core, String name, int slot) =>
        _slot(core.output(name).value.toBigInt(), name, slot);

    await coreTest(
      _mem([for (var n = 1; n <= 8; n++) _addi(n, 0, n), _jumpSelf]),
      {for (var n = 1; n <= 8; n++) Register.values[n]: n},
      _rc1ma().copyWith(rvfi: true),
      nextPc: 36,
      onCycle: (core, cycle) {
        final v0 = field(core, 'rvfi_valid', 0) == BigInt.one;
        final v1 = field(core, 'rvfi_valid', 1) == BigInt.one;
        if (v1 && !v0) slot1Alone++;
        if (v0 && v1) dualCycles++;
        for (final (slot, on) in [(0, v0), (1, v1)]) {
          if (!on) continue;
          records.add({
            for (final n in RvfiPort.names)
              if (n != 'rvfi_valid') n: field(core, n, slot).toInt(),
          });
        }
      },
    );

    expect(slot1Alone, 0);
    expect(dualCycles, greaterThan(0));
    expect(
      records.map((r) => r['rvfi_order']),
      List.generate(records.length, (i) => i),
    );

    final addis = records.where((r) => r['rvfi_insn'] != _jumpSelf).toList();
    expect(addis.length, 8);
    for (var i = 0; i < 8; i++) {
      final r = addis[i];
      expect(r['rvfi_order'], i);
      expect(r['rvfi_insn'], _addi(i + 1, 0, i + 1));
      expect(r['rvfi_pc_rdata'], 4 * i);
      expect(r['rvfi_pc_wdata'], 4 * i + 4);
      expect(r['rvfi_rs1_addr'], 0);
      expect(r['rvfi_rs1_rdata'], 0);
      expect(r['rvfi_rd_addr'], i + 1);
      expect(r['rvfi_rd_wdata'], r['rvfi_rd_addr']);
      expect(r['rvfi_trap'], 0);
      expect(r['rvfi_mode'], 3);
      expect(r['rvfi_ixl'], 2);
      expect(r['rvfi_mem_rmask'], 0);
      expect(r['rvfi_mem_wmask'], 0);
    }
    for (final r in records.skip(8)) {
      expect(r['rvfi_pc_rdata'], 32);
      expect(r['rvfi_pc_wdata'], 32);
    }
  }, timeout: Timeout(Duration(minutes: 120)));

  test('RC1.ma reports the operand values it reads on RVFI', () async {
    final records = <Map<String, int>>[];
    await coreTest(
      _mem([_addi(1, 0, 5), _addi(2, 1, 3), _add(3, 1, 2), _jumpSelf]),
      {Register.x1: 5, Register.x2: 8, Register.x3: 13},
      _rc1ma().copyWith(rvfi: true),
      nextPc: 16,
      maxCycles: 4000,
      onCycle: (core, cycle) {
        for (final slot in [0, 1]) {
          final valid = core.output('rvfi_valid').value.toBigInt();
          if (_slot(valid, 'rvfi_valid', slot) == BigInt.zero) continue;
          records.add({
            for (final n in RvfiPort.names)
              n: _slot(core.output(n).value.toBigInt(), n, slot).toInt(),
          });
        }
      },
    );
    expect(records.take(3).map((r) => r['rvfi_order']), [0, 1, 2]);
    expect(records[1]['rvfi_rs1_addr'], 1);
    expect(records[1]['rvfi_rs1_rdata'], 5);
    expect(records[1]['rvfi_rd_wdata'], 8);
    expect(records[2]['rvfi_insn'], _add(3, 1, 2));
    expect(records[2]['rvfi_rs1_rdata'], 5);
    expect(records[2]['rvfi_rs2_addr'], 2);
    expect(records[2]['rvfi_rs2_rdata'], 8);
    expect(records[2]['rvfi_rd_addr'], 3);
    expect(records[2]['rvfi_rd_wdata'], 13);
  }, timeout: Timeout(Duration(minutes: 120)));

  test('RC1.ma reports a load on RVFI', () async {
    final records = await _records(
      '${_mem([_lw(3, 0, 0x100), ...List.filled(4, _nop), _jumpSelf])}'
      '@100\n78 56 34 12\n',
      {Register.x3: 0x12345678},
      0x18,
    );
    final load = records.first;
    expect(load['rvfi_insn']!.toInt(), _lw(3, 0, 0x100));
    expect(load['rvfi_mem_addr']!.toInt(), 0x100);
    expect(load['rvfi_mem_rmask']!.toInt(), 0xF);
    expect(load['rvfi_mem_wmask']!.toInt(), 0);
    expect(load['rvfi_mem_rdata']!.toInt() & 0xFFFFFFFF, 0x12345678);
    expect(load['rvfi_rd_addr']!.toInt(), 3);
    expect(load['rvfi_rd_wdata']!.toInt(), 0x12345678);
  }, timeout: Timeout(Duration(minutes: 120)));

  test('RC1.ma reports a deferred slot 1 write once on RVFI', () async {
    final records = await _records(
      _mem([_addi(1, 0, 1), _addi(1, 0, 2), _jumpSelf]),
      {Register.x1: 2},
      12,
    );
    expect(
      records.map((r) => r['rvfi_order']!.toInt()),
      List.generate(records.length, (i) => i),
    );
    final addis = records.where((r) => r['rvfi_insn']!.toInt() != _jumpSelf);
    expect(addis.map((r) => r['rvfi_rd_wdata']!.toInt()), [1, 2]);
    expect(addis.map((r) => r['rvfi_rd_addr']!.toInt()), [1, 1]);
    final cycles = addis.map((r) => r['cycle']!).toList();
    expect(cycles[1], greaterThan(cycles[0]));
  }, timeout: Timeout(Duration(minutes: 120)));

  test('RC1.ma reports compressed instructions on RVFI', () async {
    final records = await _records(
      _mem([_cli(8, 1) | (_cli(9, 2) << 16), _jumpSelf]),
      {Register.x8: 1, Register.x9: 2},
      8,
    );
    expect(records[0]['rvfi_insn']!.toInt(), _cli(8, 1));
    expect(records[0]['rvfi_pc_rdata']!.toInt(), 0);
    expect(records[0]['rvfi_pc_wdata']!.toInt(), 2);
    expect(records[1]['rvfi_insn']!.toInt(), _cli(9, 2));
    expect(records[1]['rvfi_pc_rdata']!.toInt(), 2);
    expect(records[1]['rvfi_pc_wdata']!.toInt(), 4);
    expect(records[1]['rvfi_rd_wdata']!.toInt(), 2);
  }, timeout: Timeout(Duration(minutes: 120)));
}

Future<List<Map<String, BigInt>>> _records(
  String program,
  Map<Register, int> regs,
  int nextPc,
) async {
  final records = <Map<String, BigInt>>[];
  await coreTest(
    program,
    regs,
    _rc1ma().copyWith(rvfi: true),
    nextPc: nextPc,
    maxCycles: 4000,
    onCycle: (core, cycle) {
      for (final slot in [0, 1]) {
        final valid = core.output('rvfi_valid').value.toBigInt();
        if (_slot(valid, 'rvfi_valid', slot) == BigInt.zero) continue;
        records.add({
          for (final n in RvfiPort.names)
            n: _slot(core.output(n).value.toBigInt(), n, slot),
          'cycle': BigInt.from(cycle),
        });
      }
    },
  );
  return records;
}

int _lw(int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (2 << 12) | (rd << 7) | 0x03;
int _cli(int rd, int imm) =>
    0x4000 | (((imm >> 5) & 1) << 12) | (rd << 7) | ((imm & 0x1f) << 2) | 1;

int _add(int rd, int rs1, int rs2) =>
    (rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x33;

BigInt _slot(BigInt packed, String name, int slot) {
  final w = RvfiPort.width(name, nret: 1, xlen: 64);
  return (packed >> (slot * w)) & ((BigInt.one << w) - BigInt.one);
}
