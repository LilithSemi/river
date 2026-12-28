import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../mmu/paged_bus_harness.dart';
import 'two_core_harness.dart';

int _lui(int rd, int imm) => ((imm & 0xfffff) << 12) | (rd << 7) | 0x37;
int _alu(int f3, int rd, int rs1, int imm) =>
    ((imm & 0xfff) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x13;
int _xor(int rd, int rs1, int rs2) =>
    (rs2 << 20) | (rs1 << 15) | (4 << 12) | (rd << 7) | 0x33;
int _branch(int f3, int rs1, int rs2, int off) =>
    (((off >> 12) & 1) << 31) |
    (((off >> 5) & 0x3f) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (f3 << 12) |
    (((off >> 1) & 0xf) << 8) |
    (((off >> 11) & 1) << 7) |
    0x63;
int _amoD(int funct5, int rd, int rs2, int rs1) =>
    (funct5 << 27) | (rs2 << 20) | (rs1 << 15) | (3 << 12) | (rd << 7) | 0x2f;
int _csr(int f3, int csr, int rs1) =>
    (csr << 20) | (rs1 << 15) | (f3 << 12) | 0x73;

const _t0 = 5, _t1 = 6, _t2 = 7, _s0 = 8, _s1 = 9, _a0 = 10, _a1 = 11;
const _a2 = 12, _s2 = 18, _t3 = 28, _t4 = 29, _t5 = 30, _t6 = 31;
const _mret = 0x30200073;
const _jalSelf = 0x0000006f;

/// Hart 1 walks to a leaf with A clear while hart 0 swaps that leaf with
/// amoswap. Hart 0 counts each swap that gives back a value it did not
/// write last. A walker that writes the leaf back with A set puts an old
/// value in memory, so hart 0 sees it.
void main() {
  tearDown(Simulator.reset);

  const loops = 16;
  const pte = 0xA020;

  test('a page walk does not lose a PTE swap of the other hart', () async {
    final hart0 = [
      _lui(_a1, 0xA),
      rvAddi(_a1, _a1, 0x20),
      _lui(_t1, 1),
      rvAddi(_t1, _t1, 0x007),
      _lui(_t2, 1),
      rvAddi(_t2, _t2, 0x407),
      _xor(_t5, _t1, _t2),
      rvAddi(_t3, _t1, 0),
      rvAddi(_t4, _t2, 0),
      rvAddi(_s0, 0, loops),
      rvAddi(_s1, 0, 0),
      // loop:
      _amoD(0x01, _t0, _t4, _a1),
      _alu(7, _t0, _t0, -193),
      _branch(0, _t0, _t3, 8),
      rvAddi(_s1, _s1, 1),
      rvAddi(_t3, _t4, 0),
      _xor(_t4, _t4, _t5),
      rvAddi(_s0, _s0, -1),
      _branch(1, _s0, 0, -28),
      _lui(_a2, 6),
      rvSd(_s1, _a2, 0),
      _jalSelf,
    ];
    final hart1 = [
      rvAddi(_t0, 0, 1),
      _alu(1, _t0, _t0, 63),
      rvAddi(_t0, _t0, 8),
      rvCsrw(rvCsrSatp, _t0),
      _lui(_t0, 2),
      rvAddi(_t0, _t0, -0x800),
      _csr(3, 0x300, _t0),
      _lui(_t0, 1),
      rvAddi(_t0, _t0, -0x800),
      _csr(2, 0x300, _t0),
      _lui(_t0, 1),
      rvAddi(_t0, _t0, 0x44),
      _csr(1, 0x341, _t0),
      rvAddi(_t0, _t0, 0x24),
      _csr(1, 0x305, _t0),
      rvAddi(_s2, 0, 0),
      _mret,
      // 0x1044, S-mode:
      rvAddi(_s0, 0, loops),
      _lui(_a0, 4),
      rvSfenceVma,
      rvLd(_a1, _a0, 0),
      rvAddi(_s0, _s0, -1),
      _branch(1, _s0, 0, -12),
      _lui(_a2, 6),
      rvSd(_s2, _a2, 8),
      _jalSelf,
      // 0x1068, M-mode page fault handler: set A atomically, as Linux does.
      rvAddi(_s2, _s2, 1),
      _lui(_t6, 0xA),
      rvAddi(_t6, _t6, 0x20),
      rvAddi(_t5, 0, 0x40),
      _amoD(0x08, 0, _t5, _t6),
      _mret,
    ];
    final run = await runTwoCores(
      hart0,
      hart1,
      endPc0: 0x54,
      endPc1: 0x1064,
      maxCycles: 60000,
      preload: {
        0x8000: 0x2401,
        0x9000: 0x2801,
        // Hart 1 code at VA 0x1000: V R X A D.
        0xA008: 0x4CB,
        // The data page at VA 0x4000: V R W, A and D clear.
        pte: 0x1007,
        // The results at VA 0x6000: V R W A D.
        0xA030: 0x18C7,
      },
    );
    // ignore: avoid_print
    print(
      'RESULT pte race: ${run.cycles} cycles, reached ${run.reached}, '
      'lost ${run.word(0x6000)}, hart 1 faults ${run.word(0x6008)}, '
      'pte 0x${run.word(pte).toRadixString(16)}',
    );
    expect(run.reached, [true, true], reason: 'a hart did not finish');
    expect(run.word(0x6000), 0, reason: 'swaps lost to the walker');
    expect(run.word(pte) & ~0xC0, 0x1007);
  }, timeout: Timeout(Duration(minutes: 120)));
}
