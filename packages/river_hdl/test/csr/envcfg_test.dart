import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../core_harness.dart';

int _csr(int addr, int rs1, int funct3, int rd) =>
    (addr << 20) | (rs1 << 15) | (funct3 << 12) | (rd << 7) | 0x73;

/// senvcfg (0x10A) / menvcfg (0x30A) environment-configuration CSR regression.
///
/// Linux 6.x accesses senvcfg from the context-switch path (envcfg_update_bits)
/// and probes it in try_to_set_pmm/tagged_addr_init; OpenSBI/Weir touch menvcfg.
/// River omitted both. An access to an unimplemented CSR raises ILLEGAL, so the
/// kernel would trap (the same failure shape as the earlier scounteren gap).
///
/// River implements none of the envcfg-controlled features (Zicbo CBIE/CBCFE/
/// CBZE, pointer-masking PMM, Sstc STCE, Svpbmt PBMTE), so every field is
/// WARL-0: writes drop, reads return 0. That is the correct "feature absent"
/// report; e.g. try_to_set_pmm reads PMM back as 0 and disables pointer masking.
RiverCoreConfig _rc1s() => RiverCoreConfigV1.small(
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
    name: 'test',
    rate: HarborFixedClockRate(12000000),
  ),
  resetVector: 0,
);

String _memString(Map<int, int> words) {
  const nop = 0x00000013;
  final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
  final sb = StringBuffer('@0\n');
  for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
    final w = words[addr] ?? nop;
    for (var b = 0; b < 4; b++) {
      sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
      sb.write(' ');
    }
  }
  return sb.toString();
}

void main() {
  test(
    'menvcfg (M) + senvcfg (S) are legal and WARL-0 (write all-ones -> read 0)',
    () async {
      await Simulator.reset();
      // Exercise all three register-write forms with all ones and zero. Then
      // drop to S (MPP=S via mret) and exercise senvcfg the same way. A missing
      // CSR or a field-level RO policy that leaks into register access would
      // trap illegal before x7 reaches 0x99.
      final program = <int, int>{
        0x00: _csr(0x30a, 13, 1, 0), // CSRRW menvcfg, all ones
        0x04: _csr(0x30a, 0, 2, 6), // read menvcfg -> 0
        0x08: _csr(0x30a, 13, 2, 8), // CSRRS menvcfg, all ones
        0x0c: _csr(0x30a, 13, 3, 9), // CSRRC menvcfg, all ones
        0x10: _csr(0x30a, 14, 2, 22), // CSRRS menvcfg, zero
        0x14: _csr(0x30a, 14, 3, 23), // CSRRC menvcfg, zero
        0x18: _csr(0x30a, 14, 1, 0), // CSRRW menvcfg, zero
        0x1c: _csr(0x30a, 0, 2, 20), // read menvcfg -> 0
        0x20: 0x34151073, // csrw mepc, x10
        0x24: 0x30059073, // csrw mstatus, x11  (MPP=S)
        0x28: 0x30200073, // mret -> S-mode @ 0x40
        0x40: _csr(0x10a, 12, 1, 0), // CSRRW senvcfg, all ones
        0x44: _csr(0x10a, 0, 2, 5), // read senvcfg -> 0
        0x48: _csr(0x10a, 12, 2, 8), // CSRRS senvcfg, all ones
        0x4c: _csr(0x10a, 12, 3, 9), // CSRRC senvcfg, all ones
        0x50: _csr(0x10a, 14, 2, 22), // CSRRS senvcfg, zero
        0x54: _csr(0x10a, 14, 3, 23), // CSRRC senvcfg, zero
        0x58: _csr(0x10a, 14, 1, 0), // CSRRW senvcfg, zero
        0x5c: _csr(0x10a, 0, 2, 21), // read senvcfg -> 0
        0x60: 0x09900393, // addi x7, x0, 0x99
        0x64: 0x00000013, // nop
      };
      await coreTest(
        _memString(program),
        // Both read back 0 (all fields WARL-0); x7=0x99 proves neither access
        // trapped.
        {
          Register.x5: 0x0,
          Register.x6: 0x0,
          Register.x7: 0x99,
          Register.x8: 0x0,
          Register.x9: 0x0,
          Register.x20: 0x0,
          Register.x21: 0x0,
          Register.x22: 0x0,
          Register.x23: 0x0,
        },
        _rc1s(),
        initRegisters: {
          Register.x10: 0x40,
          Register.x11: 0x800,
          Register.x12: -1,
          Register.x13: -1,
          Register.x14: 0,
        },
        nextPc: 0x64,
      );
    },
    timeout: Timeout(Duration(minutes: 6)),
  );
}
