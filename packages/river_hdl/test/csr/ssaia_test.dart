@Timeout(Duration(minutes: 60))
library;

import 'package:test/test.dart';

import 'ssaia_bench.dart';

void main() {
  test('sireg reads go out on the port with level S', () async {
    final bench = ImsicBench(1)..files[0].eidelivery = 1;
    final code = [
      addi(5, 0, 0x70),
      csrw(siselect, 5),
      csrr(28, sireg),
      addi(29, 0, 1),
      park,
    ];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x28'], 1, reason: 'sireg must return eidelivery');
    expect(bench.log, [(level: lvlS, op: opRd, isel: 0x70, wdata: 0)]);
  });

  test('csrs and csrc on sireg are set and clear with the rs1 mask', () async {
    final bench = ImsicBench(2);
    final code = [
      addi(5, 0, 0xC0),
      csrw(siselect, 5),
      addi(6, 0, 0x30),
      addi(7, 0, 0x10),
      csrrs(29, sireg, 6),
      csrrc(30, sireg, 7),
      csrr(28, sireg),
      park,
    ];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29'], 0, reason: 'csrrs returns the value before the set');
    expect(r['x30'], 0x30, reason: 'csrrc returns the value before the clear');
    expect(r['x28'], 0x20);
    expect(bench.log, [
      (level: lvlS, op: opSet, isel: 0xC0, wdata: 0x30),
      (level: lvlS, op: opClr, isel: 0xC0, wdata: 0x10),
      (level: lvlS, op: opRd, isel: 0xC0, wdata: 0),
    ]);
  });

  test('mireg from M-mode goes out with level M', () async {
    final bench = ImsicBench(3)..files[1].eithreshold = 5;
    final code = [addi(5, 0, 0x72), csrw(miselect, 5), csrr(28, mireg), park];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x28'], 5);
    expect(bench.log, [(level: lvlM, op: opRd, isel: 0x72, wdata: 0)]);
  });

  test('mireg from S-mode traps illegal and sends nothing', () async {
    final bench = ImsicBench(4);
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program(
        [addi(5, 0, 0x70), csrw(miselect, 5), ...toSupervisor],
        extra: {0x100: csrr(29, mireg), 0x104: park},
      ),
    );
    expect(r['reachedPark'], 1, reason: 'the S-mode mireg read did not trap');
    expect(r['x31'], 1);
    expect(r['x28'], 2, reason: 'mcause must be illegal instruction');
    expect(bench.log, isEmpty);
  });

  test('siselect 0x30 reads zero locally and sends nothing', () async {
    final bench = ImsicBench(5);
    final code = [
      addi(29, 0, -1),
      addi(5, 0, 0x30),
      csrw(siselect, 5),
      csrr(29, sireg),
      csrw(sireg, 5),
      csrr(30, siselect),
      park,
    ];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29'], 0, reason: 'iprio reads zero');
    expect(r['x30'], 0x30, reason: 'siselect must hold its value');
    expect(bench.log, isEmpty);
  });

  test('siselect 0x20 makes a sireg access trap illegal', () async {
    final bench = ImsicBench(6);
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program([
        addi(5, 0, 0x20),
        csrw(siselect, 5),
        csrr(29, sireg),
        park,
      ]),
    );
    expect(r['reachedPark'], 1, reason: 'the sireg read did not trap');
    expect(r['x31'], 1);
    expect(r['x28'], 2);
    expect(bench.log, isEmpty);
  });

  test('stopei read does not claim, csrrw stopei claims', () async {
    final bench = ImsicBench(7);
    bench.files[0]
      ..eie = 0xE
      ..eip = 0xC;
    final code = [
      csrr(28, stopei),
      csrrw(29, stopei, 0),
      csrr(30, stopei),
      park,
    ];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x28'], (2 << 16) | 2);
    expect(r['x29'], (2 << 16) | 2, reason: 'claim returns the old value');
    expect(r['x30'], (3 << 16) | 3, reason: 'next identity after the claim');
    expect(bench.log.map((a) => a.op).toList(), [opTRd, opTClaim, opTRd]);
    expect(bench.log.every((a) => a.level == lvlS), isTrue);
    expect(bench.files[0].eip, 0x8);
  });

  test('an illegal response traps illegal instruction', () async {
    final bench = ImsicBench(8);
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program([
        addi(5, 0, 0x81),
        csrw(siselect, 5),
        csrr(29, sireg),
        park,
      ]),
    );
    expect(r['reachedPark'], 1, reason: 'the illegal response did not trap');
    expect(r['x31'], 1);
    expect(r['x28'], 2);
    expect(bench.log, [(level: lvlS, op: opRd, isel: 0x81, wdata: 0)]);
  });

  test('seip takes a supervisor external interrupt in S-mode', () async {
    final bench = ImsicBench(9);
    bench.files[0]
      ..eidelivery = 1
      ..eie = 0x20
      ..eip = 0x20;
    final r = await runAia(
      parkPc: 0x30c,
      bench: bench,
      words: program(
        [
          addi(5, 0, 0x300),
          csrw(stvec, 5),
          addi(5, 0, 0x200),
          csrw(mideleg, 5),
          csrw(mie, 5),
          // MPP = S and SIE = 1.
          0x00100493, // addi x9, x0, 1
          0x00b49493, // slli x9, x9, 11
          addi(9, 9, 2),
          0x10000513, // addi x10, x0, 0x100
          0x30049073, // csrw mstatus, x9
          0x34151073, // csrw mepc, x10
          mret,
        ],
        extra: {
          0x100: park,
          0x300: csrr(29, scause),
          0x304: csrr(30, stopei),
          0x308: addi(8, 0, 1),
          0x30c: park,
        },
      ),
    );
    expect(r['reachedPark'], 1, reason: 'the S-mode handler never ran');
    expect(r['x31'], 0, reason: 'no M-mode trap expected');
    expect(r['x29'], (1 << 63) | 9, reason: 'scause must be S external');
    expect(r['x30'], (5 << 16) | 5);
  });

  test('meip takes a machine external interrupt in M-mode', () async {
    final bench = ImsicBench(10);
    bench.files[1]
      ..eidelivery = 1
      ..eie = 0x8
      ..eip = 0x8;
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program([
        addi(5, 0, 1),
        slli(5, 5, 11),
        csrw(mie, 5),
        addi(5, 0, 8),
        csrrs(0, mstatus, 5),
        park,
      ]),
    );
    expect(r['reachedPark'], 1, reason: 'the M-mode handler never ran');
    expect(r['x31'], 1);
    expect(r['x28'], (1 << 63) | 11, reason: 'mcause must be M external');
  });

  test('stopi and mtopi report the top pending enabled interrupt', () async {
    final bench = ImsicBench(11);
    bench.files[0]
      ..eidelivery = 1
      ..eie = 0x2
      ..eip = 0x2;
    bench.files[1]
      ..eidelivery = 1
      ..eie = 0x2
      ..eip = 0x2;
    final code = [
      csrr(8, stopi),
      csrr(9, mtopi),
      addi(5, 0, 0x200),
      csrw(mideleg, 5),
      addi(6, 0, 1),
      slli(6, 6, 11),
      addi(6, 6, 0x200),
      csrw(mie, 6),
      csrr(28, stopi),
      csrr(29, mtopi),
      park,
    ];
    final r = await runAia(
      parkPc: 0x08 + 4 * (code.length - 1),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x8'], 0, reason: 'nothing enabled yet');
    expect(r['x9'], 0, reason: 'nothing enabled yet');
    expect(r['x28'], (9 << 16) | 1, reason: 'stopi IID 9, IPRIO 1');
    expect(r['x29'], (11 << 16) | 1, reason: 'mtopi IID 11, IPRIO 1');
  });

  test(
    '200 sireg accesses with random latency all return the right value',
    () async {
      final bench = ImsicBench(12);
      // x6 counts down from 200. Each pass writes x6 << 1 to eie0, reads it
      // back and counts a mismatch in x9.
      final words = program([
        addi(5, 0, 0xC0),
        csrw(siselect, 5),
        addi(6, 0, 200),
        addi(9, 0, 0),
        // 0x18: loop
        slli(7, 6, 1),
        csrw(sireg, 7),
        csrr(8, sireg),
        beq(8, 7, 8),
        addi(9, 9, 1),
        addi(6, 6, -1),
        bne(6, 0, -24),
        park,
      ]);
      final r = await runAia(
        parkPc: 0x08 + 4 * 11,
        bench: bench,
        words: words,
        maxCycles: 200000,
      );
      expect(r['reachedPark'], 1);
      expect(r['x31'], 0, reason: 'no trap expected');
      expect(r['x9'], 0, reason: 'a read returned a wrong value');
      expect(r['x8'], 2);
      expect(bench.log.length, 400);
      expect(bench.log.where((a) => a.op == opRd).length, 200);
    },
  );
}
