@Timeout(Duration(minutes: 60))
library;

import 'package:test/test.dart';

import 'ssaia_bench.dart';

void main() {
  test('the csrr*i forms on sireg send the uimm', () async {
    final bench = ImsicBench(21);
    final code = [
      addi(5, 0, 0x72),
      csrw(siselect, 5),
      csrrwi(29, sireg, 5),
      csrrsi(30, sireg, 0x10),
      csrrci(26, sireg, 1),
      csrrsi(8, sireg, 0),
      csrrci(9, sireg, 0),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29'], 0);
    expect(r['x30'], 5);
    expect(r['x26'], 0x15);
    expect(r['x8'], 0x14, reason: 'csrrsi with uimm 0 is a read');
    expect(r['x9'], 0x14, reason: 'csrrci with uimm 0 is a read');
    expect(bench.log, [
      (level: lvlS, op: opWr, isel: 0x72, wdata: 5),
      (level: lvlS, op: opSet, isel: 0x72, wdata: 0x10),
      (level: lvlS, op: opClr, isel: 0x72, wdata: 1),
      (level: lvlS, op: opRd, isel: 0x72, wdata: 0),
      (level: lvlS, op: opRd, isel: 0x72, wdata: 0),
    ]);
    expect(bench.files[0].eithreshold, 0x14);
  });

  test('every write form of stopei and mtopei claims', () async {
    final bench = ImsicBench(22);
    bench.files[0]
      ..eie = 0x1E
      ..eip = 0x1C;
    bench.files[1]
      ..eie = 0x40
      ..eip = 0x40;
    final code = [
      addi(5, 0, 1),
      csrrs(29, stopei, 5),
      csrrc(30, stopei, 5),
      csrrsi(26, stopei, 0),
      csrrwi(25, stopei, 0),
      csrr(8, mtopei),
      csrrw(9, mtopei, 0),
      csrr(24, mtopei),
      park,
    ];
    final r = await runAia(
      parkPc: lastPc(code),
      bench: bench,
      words: program(code),
    );
    int id(int i) => (i << 16) | i;
    expect(r['reachedPark'], 1);
    expect(r['x31'], 0, reason: 'no trap expected');
    expect(r['x29'], id(2), reason: 'csrrs with rs1 not x0 claims');
    expect(r['x30'], id(3), reason: 'csrrc with rs1 not x0 claims');
    expect(r['x26'], id(4), reason: 'csrrsi with uimm 0 only reads');
    expect(r['x25'], id(4), reason: 'csrrwi claims');
    expect(r['x8'], id(6));
    expect(r['x9'], id(6));
    expect(r['x24'], 0);
    expect(bench.log.map((a) => (a.level, a.op)).toList(), [
      (lvlS, opTClaim),
      (lvlS, opTClaim),
      (lvlS, opTRd),
      (lvlS, opTClaim),
      (lvlM, opTRd),
      (lvlM, opTClaim),
      (lvlM, opTRd),
    ]);
    expect(bench.files[0].eip, 0);
    expect(bench.files[1].eip, 0);
  });

  test('odd iprio and U-mode siselect trap, 0x71 goes to the port', () async {
    final bench = ImsicBench(23);
    final r = await runAia(
      parkPc: 0x104,
      bench: bench,
      words: skipProgram(
        [
          addi(29, 0, -1),
          addi(5, 0, 0x31),
          csrw(siselect, 5),
          csrr(29, sireg),
          addi(5, 0, 0x71),
          csrw(siselect, 5),
          addi(30, 0, -1),
          csrr(30, sireg),
          // MPP = U.
          csrw(mstatus, 0),
          addi(10, 0, 0x100),
          csrw(mepc, 10),
          mret,
        ],
        extra: {0x100: csrr(26, siselect), 0x104: park},
      ),
    );
    expect(r['reachedPark'], 1);
    expect(r['x31'], 2, reason: 'iprio 0x31 and the U-mode access trap');
    expect(r['x28'], 2, reason: 'mcause must be illegal instruction');
    expect(r['x29'], -1, reason: 'the trapped read must not write rd');
    expect(r['x30'], 0, reason: '0x71 is reserved and reads zero');
    expect(bench.log, [(level: lvlS, op: opRd, isel: 0x71, wdata: 0)]);
  });
}
