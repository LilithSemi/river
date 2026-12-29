@Timeout(Duration(minutes: 60))
library;

import 'package:test/test.dart';

import 'ssaia_bench.dart';

void main() {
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
    'a debugger access to a port CSR is one op with its own result',
    () async {
      final bench = ImsicBench(42);
      bench.files[0]
        ..eidelivery = 1
        ..eie = 0x6
        ..eip = 0x4;
      bench.files[1]
        ..eie = 0x8
        ..eip = 0x8;
      final results = <String, ({int data, bool error})>{};
      var idleLog = -1;
      final code = [addi(5, 0, 0xC0), csrw(siselect, 5), park];
      final r = await runAia(
        parkPc: lastPc(code),
        bench: bench,
        words: program(code),
        afterPark: (core, clk) async {
          await debugHalt(core, clk);
          results['read eie'] = await debugAccess(core, clk, sireg);
          // The regno stays on sireg while the debugger is idle.
          for (var i = 0; i < 50; i++) {
            await clk.nextNegedge;
          }
          idleLog = bench.log.length;
          results['write eie'] = await debugAccess(
            core,
            clk,
            sireg,
            write: 0xE,
          );
          results['read stopei'] = await debugAccess(core, clk, stopei);
          results['write stopei'] = await debugAccess(
            core,
            clk,
            stopei,
            write: 0,
          );
          results['write siselect'] = await debugAccess(
            core,
            clk,
            siselect,
            write: 0x81,
          );
          results['read odd eie'] = await debugAccess(core, clk, sireg);
          results['read mtopei'] = await debugAccess(core, clk, mtopei);
        },
      );
      expect(r['reachedPark'], 1);
      expect(results['read eie'], (data: 0x6, error: false));
      expect(idleLog, 1, reason: 'an idle regno must not send more ops');
      expect(results['write eie']!.error, isFalse);
      expect(bench.files[0].eie, 0xE, reason: 'the debugger write was lost');
      expect(results['read stopei'], (data: (2 << 16) | 2, error: false));
      expect(results['write stopei']!.error, isFalse);
      expect(bench.files[0].eip, 0, reason: 'a debugger write must claim');
      expect(results['write siselect']!.error, isFalse);
      expect(results['read odd eie']!.error, isTrue);
      expect(results['read mtopei'], (data: (3 << 16) | 3, error: false));
      expect(bench.log.map((a) => (a.level, a.op)).toList(), [
        (lvlS, opRd),
        (lvlS, opWr),
        (lvlS, opTRd),
        (lvlS, opTClaim),
        (lvlS, opRd),
        (lvlM, opTRd),
      ]);
      expect(bench.log[1].wdata, 0xE);
      expect(bench.log[4].isel, 0x81);
    },
  );
}
