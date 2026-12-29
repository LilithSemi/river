@Timeout(Duration(minutes: 60))
library;

import 'package:river/river.dart' show RiverPipelineStages;
import 'package:test/test.dart';

import 'ssaia_bench.dart';

/// Ssaia cases on the five stage rc1-f, where the CSR instructions run in the
/// long-op engine.
void main() {
  const five = RiverPipelineStages.five;

  test('csrs and csrc on sireg are set and clear with the rs1 mask', () async {
    final bench = ImsicBench(102);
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
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
      stages: five,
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

  test('stopei read does not claim, csrrw stopei claims', () async {
    final bench = ImsicBench(107);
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
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
      stages: five,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x28'], (2 << 16) | 2);
    expect(r['x29'], (2 << 16) | 2, reason: 'claim returns the old value');
    expect(r['x30'], (3 << 16) | 3, reason: 'next identity after the claim');
    expect(bench.log.map((a) => a.op).toList(), [opTRd, opTClaim, opTRd]);
    expect(bench.files[0].eip, 0x8);
  });

  test('an illegal response traps illegal instruction', () async {
    final bench = ImsicBench(108);
    final r = await runAia(
      parkPc: 0x208,
      bench: bench,
      words: program([
        addi(5, 0, 0x81),
        csrw(siselect, 5),
        csrr(29, sireg),
        park,
      ]),
      stages: five,
    );
    expect(r['reachedPark'], 1, reason: 'the illegal response did not trap');
    expect(r['x31'], 1);
    expect(r['x28'], 2);
    expect(bench.log, [(level: lvlS, op: opRd, isel: 0x81, wdata: 0)]);
  });

  test('seip takes a supervisor external interrupt in S-mode', () async {
    final bench = ImsicBench(109);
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
      stages: five,
    );
    expect(r['reachedPark'], 1, reason: 'the S-mode handler never ran');
    expect(r['x31'], 0, reason: 'no M-mode trap expected');
    expect(r['x29'], (1 << 63) | 9, reason: 'scause must be S external');
    expect(r['x30'], (5 << 16) | 5);
  });

  test('csrrs and csrrc on mip do not store the external SEIP line', () async {
    final bench = ImsicBench(132);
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
      stages: five,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29']! & 0x202, 0x200, reason: 'rd shows the SEIP line');
    expect(r['x8']! & 0x202, 0x002, reason: 'csrrs stored the SEIP line');
    expect(r['x30']! & 0x202, 0x202, reason: 'rd shows the SEIP line');
    expect(r['x9']! & 0x202, 0, reason: 'csrrc stored the SEIP line');
  });

  test('a debugger access to a port CSR is one op', () async {
    final bench = ImsicBench(142);
    bench.files[0]
      ..eidelivery = 1
      ..eie = 0x6
      ..eip = 0x4;
    final results = <String, ({int data, bool error})>{};
    final code = [addi(5, 0, 0xC0), csrw(siselect, 5), park];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
      stages: five,
      afterPark: (core, clk) async {
        await debugHalt(core, clk);
        results['read eie'] = await debugAccess(core, clk, sireg);
        results['write eie'] = await debugAccess(core, clk, sireg, write: 0xE);
        results['write stopei'] = await debugAccess(
          core,
          clk,
          stopei,
          write: 0,
        );
      },
    );
    expect(r['reachedPark'], 1);
    expect(results['read eie'], (data: 0x6, error: false));
    expect(results['write eie']!.error, isFalse);
    expect(bench.files[0].eie, 0xE, reason: 'the debugger write was lost');
    expect(results['write stopei']!.error, isFalse);
    expect(bench.files[0].eip, 0, reason: 'a debugger write must claim');
    expect(bench.log.map((a) => (a.level, a.op)).toList(), [
      (lvlS, opRd),
      (lvlS, opWr),
      (lvlS, opTClaim),
    ]);
  });

  test('with the port tied off sireg and the topei CSRs trap', () async {
    final bench = ImsicBench(41);
    final code = [
      addi(5, 0, 0x70),
      csrw(siselect, 5),
      csrw(miselect, 5),
      addi(8, 0, -1),
      csrr(8, sireg),
      addi(9, 0, -1),
      csrr(9, stopei),
      csrr(26, mireg),
      csrr(25, mtopei),
      addi(5, 0, 0x30),
      csrw(siselect, 5),
      addi(29, 0, -1),
      csrr(29, sireg),
      addi(30, 0, -1),
      csrr(30, stopi),
      // mvien is read-only zero and mvip shows the software bits of mip.
      addi(24, 0, -1),
      csrr(24, mvien),
      addi(6, 0, -1),
      csrw(mvien, 6),
      csrr(23, mvien),
      addi(6, 0, 2),
      csrw(mvip, 6),
      csrr(22, mip),
      csrr(21, mvip),
      addi(6, 0, 0x200),
      csrrs(0, mvip, 6),
      csrr(20, mip),
      csrr(19, mvip),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: skipProgram(code),
      tiedOff: true,
      stages: five,
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 4, reason: 'sireg, stopei, mireg and mtopei trap');
    expect(r['x28'], 2);
    expect(r['x8'], -1);
    expect(r['x9'], -1);
    expect(r['x29'], 0, reason: 'iprio still reads zero');
    expect(r['x30'], 0, reason: 'stopi still works');
    expect(r['x24'], 0);
    expect(r['x23'], 0, reason: 'mvien must stay zero');
    expect(r['x22']! & 0x222, 0x2, reason: 'mvip.SSIP is mip.SSIP');
    expect(r['x21'], 0x2);
    expect(r['x20']! & 0x222, 0x202, reason: 'mvip.SEIP is the software bit');
    expect(r['x19'], 0x202);
  });

  test(
    'mtopei reads the M file and meip takes an M external interrupt',
    () async {
      final bench = ImsicBench(10);
      bench.files[1]
        ..eidelivery = 1
        ..eie = 0x8
        ..eip = 0x8;
      final r = await runAia(
        parkPc: 0x208,
        bench: bench,
        words: program([
          csrr(29, mtopei),
          addi(5, 0, 1),
          slli(5, 5, 11),
          csrw(mie, 5),
          addi(5, 0, 8),
          csrrs(0, mstatus, 5),
          park,
        ]),
        stages: five,
      );
      expect(r['reachedPark'], 1, reason: 'the M-mode handler never ran');
      expect(r['x31'], 1);
      expect(r['x28'], (1 << 63) | 11, reason: 'mcause must be M external');
      expect(r['x29'], (3 << 16) | 3);
      expect(bench.log.map((a) => (a.level, a.op)).toList(), [(lvlM, opTRd)]);
    },
  );
}
