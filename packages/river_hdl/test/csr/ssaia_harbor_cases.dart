import 'package:river/river.dart' show RiverPipelineStages;
import 'package:test/test.dart';

import 'ssaia_bench.dart';

/// Sets eidelivery to 1 and eie to [bits] in one file, then sets the same
/// bits of eip with csrrs. x27 gets eip before the set. The select CSR holds
/// 0x80 after.
List<int> _arm(int select, int reg, int bits) => [
  addi(5, 0, 0x70),
  csrw(select, 5),
  addi(6, 0, 1),
  csrw(reg, 6),
  addi(5, 0, 0xC0),
  csrw(select, 5),
  addi(6, 0, bits),
  csrw(reg, 6),
  addi(5, 0, 0x80),
  csrw(select, 5),
  csrrs(27, reg, 6),
];

/// The Ssaia cases with the core port on a real Harbor IMSIC.
void harborCases(RiverPipelineStages stages) {
  test('csrrs sets eip, and a stopei and mtopei claim clear it', () async {
    final code = [
      ..._arm(siselect, sireg, 0xC),
      csrr(8, stopei),
      csrrw(9, stopei, 0),
      csrr(10, stopei),
      csrr(11, sireg),
      ..._arm(miselect, mireg, 0x30),
      csrr(12, mtopei),
      csrrw(13, mtopei, 0),
      csrr(14, mtopei),
      csrr(15, mireg),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: ImsicBench(0),
      words: program(code),
      harbor: true,
      stages: stages,
      maxCycles: 12000,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x27'], 0, reason: 'csrrs returns eip before the set');
    expect(r['x8'], (2 << 16) | 2);
    expect(r['x9'], (2 << 16) | 2, reason: 'the claim returns the old value');
    expect(r['x10'], (3 << 16) | 3, reason: 'next identity after the claim');
    expect(r['x11'], 0x8, reason: 'the claim cleared eip bit 2');
    expect(r['x12'], (4 << 16) | 4);
    expect(r['x13'], (4 << 16) | 4, reason: 'the claim returns the old value');
    expect(r['x14'], (5 << 16) | 5, reason: 'next identity after the claim');
    expect(r['x15'], 0x20, reason: 'the claim cleared eip bit 4');
    expect(r['illegal'], 0);
  });

  test('a core reset in the middle of a claim loses no identity', () async {
    // Requests 0 to 2 arm the machine file, request 3 is the claim.
    final code = [
      ..._arm(miselect, mireg, 0xC),
      csrrw(29, mtopei, 0),
      csrr(30, mtopei),
      csrr(28, mireg),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: ImsicBench(0),
      words: program(code),
      harbor: true,
      coreResetAt: 3,
      stages: stages,
      maxCycles: 12000,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    // The claim runs before the IMSIC sees the abort, so it puts the
    // identity back.
    expect(r['aborted'], 1, reason: 'the reset did not abort the claim');
    expect(r['putBack'], 1, reason: 'the claimed identity was not put back');
    expect(r['x29'], (2 << 16) | 2, reason: 'identity 2 was lost');
    expect(r['x30'], (3 << 16) | 3);
    expect(r['x28'], 0x8);
    expect(r['illegal'], 0);
  });
}
