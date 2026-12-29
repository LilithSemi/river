@Timeout(Duration(minutes: 60))
library;

import 'package:test/test.dart';

import 'ssaia_bench.dart';

void main() {
  test('mtopi and stopi follow the default priority order', () async {
    final bench = ImsicBench(31);
    for (final f in bench.files) {
      f
        ..eidelivery = 1
        ..eie = 0x2
        ..eip = 0x2;
    }
    final code = [
      // SSIP and STIP.
      addi(5, 0, 0x22),
      csrrs(0, mip, 5),
      addi(6, 0, 1),
      slli(6, 6, 11),
      addi(6, 6, 0x222),
      csrw(mie, 6),
      csrr(8, mtopi),
      addi(6, 0, 0x222),
      csrw(mie, 6),
      csrr(9, mtopi),
      addi(6, 0, 0x22),
      csrw(mie, 6),
      csrr(26, mtopi),
      addi(6, 0, 0x20),
      csrw(mie, 6),
      csrr(25, mtopi),
      addi(6, 0, 0x222),
      csrw(mie, 6),
      csrw(mideleg, 6),
      csrr(24, mtopi),
      csrr(23, stopi),
      addi(6, 0, 0x22),
      csrw(mie, 6),
      csrr(22, stopi),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
    );
    int top(int iid) => (iid << 16) | 1;
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x8'], top(11), reason: 'MEI comes first');
    expect(r['x9'], top(9), reason: 'SEI not delegated is in mtopi');
    expect(r['x26'], top(1), reason: 'SSI comes before STI');
    expect(r['x25'], top(5));
    expect(r['x24'], 0, reason: 'all delegated, mtopi is empty');
    expect(r['x23'], top(9), reason: 'SEI comes first in stopi');
    expect(r['x22'], top(1));
  });

  test('csrrs and csrrc on mip do not store the external SEIP line', () async {
    final bench = ImsicBench(32);
    bench.files[0]
      ..eidelivery = 1
      ..eie = 0x20
      ..eip = 0x20;
    final code = [
      nop,
      nop,
      addi(5, 0, 2),
      csrrs(29, mip, 5),
      addi(6, 0, 0x70),
      csrw(siselect, 6),
      // eidelivery = 0 drops seip.
      csrw(sireg, 0),
      nop,
      nop,
      nop,
      nop,
      csrr(8, mip),
      addi(7, 0, 1),
      csrw(sireg, 7),
      nop,
      nop,
      nop,
      nop,
      csrrc(30, mip, 5),
      csrw(sireg, 0),
      nop,
      nop,
      nop,
      nop,
      csrr(9, mip),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29']! & 0x202, 0x200, reason: 'rd shows the SEIP line');
    expect(r['x8']! & 0x202, 0x002, reason: 'csrrs stored the SEIP line');
    expect(r['x30']! & 0x202, 0x202, reason: 'rd shows the SEIP line');
    expect(r['x9']! & 0x202, 0, reason: 'csrrc stored the SEIP line');
  });

  test('a core reset in the middle of an op drops it cleanly', () async {
    final bench = ImsicBench(33)..files[0].eidelivery = 1;
    final code = [
      addi(5, 0, 0x70),
      csrw(siselect, 5),
      csrr(28, sireg),
      addi(29, 0, 1),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
      coreResetAt: 0,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x28'], 1);
    expect(r['x29'], 1);
    expect(bench.log, [
      (level: lvlS, op: opRd, isel: 0x70, wdata: 0),
      (level: lvlS, op: opRd, isel: 0x70, wdata: 0),
    ], reason: 'the program runs again after the reset and sends one more op');
  });

  test('an IMSIC reset in the middle of an op traps illegal', () async {
    final bench = ImsicBench(34)
      ..files[0].eidelivery = 1
      ..imsicResetAt = 0;
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program([
        addi(5, 0, 0x70),
        csrw(siselect, 5),
        csrr(29, sireg),
        park,
      ]),
    );
    expect(r['reachedPark'], 1, reason: 'the illegal response did not trap');
    expect(r['x31'], 1);
    expect(r['x28'], 2);
    expect(bench.log, [(level: lvlS, op: opRd, isel: 0x70, wdata: 0)]);
    expect(bench.files[0].eidelivery, 0);
  });
}
