import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The MMU alone with identifier tags on its data translation cache. The
/// data port reads one page again and again while satp changes, and the
/// test counts the walks.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  // The satp changes at the cycles 60, 120 and 180: a new identifier, the
  // first identifier again, then a new root for the same identifier.
  Future<int> countWalks({required int entries, required bool global}) async {
    final clk = SimpleClockGenerator(20).clk;
    final reset = Logic(name: 'reset');
    final dportEn = Logic(name: 'dportEn');
    final satpRoot = Logic(name: 'satpRoot', width: 64);
    final satpAsid = Logic(name: 'satpAsid', width: 16);
    final ackSrc = Logic(name: 'ackSrc');
    final misoSrc = Logic(name: 'misoSrc', width: 64);
    final mmu = RiverMmu(
      clk,
      reset,
      Const(0),
      Const(0, width: 64),
      dportEn,
      Const(0x20000, width: 64),
      Const(0),
      Const(0, width: 64),
      Const(3, width: 3),
      ackSrc,
      misoSrc,
      mmuConfig: HarborMmuConfig(
        mxlen: RiscVMxlen.rv64,
        pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
        tlbLevels: const [],
        pmp: HarborPmpConfig.none,
      ),
      busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
      satpMode: Const(8, width: 4),
      satpRoot: satpRoot,
      satpAsid: satpAsid,
      privMode: Const(1, width: 3),
      dataTlbEntries: entries,
    );
    await mmu.build();
    // Two root tables point to the same next table. The leaf has A and D
    // set, so the walker writes nothing.
    final leaf = 0xC0CF | (global ? 0x20 : 0);
    Logic memData(Logic a) => mux(
      a.eq(0x10000) | a.eq(0x40000),
      Const(0x4401, width: 64),
      mux(
        a.eq(0x11000),
        Const(0x4801, width: 64),
        mux(
          a.eq(0x12100),
          Const(leaf, width: 64),
          mux(a.eq(0x30000), Const(0xCAFEF00D, width: 64), Const(0, width: 64)),
        ),
      ),
    );
    misoSrc <= memData(mmu.wbAdr);
    final ackReg = Logic(name: 'ackReg');
    Sequential(clk, [
      If(
        reset,
        then: [ackReg < 0],
        orElse: [ackReg < mmu.wbCyc & mmu.wbStb & ~ackReg],
      ),
    ]);
    ackSrc <= ackReg;
    reset.inject(1);
    dportEn.inject(0);
    satpRoot.inject(0x10);
    satpAsid.inject(1);
    Simulator.setMaxSimTime(20000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
    dportEn.inject(1);
    var walks = 0;
    var prevRoot = false;
    for (var i = 0; i < 240; i++) {
      await clk.nextPosedge;
      if (i == 60) satpAsid.inject(2);
      if (i == 120) satpAsid.inject(1);
      if (i == 180) satpRoot.inject(0x40);
      final adr = mmu.wbAdr.value;
      final atRoot =
          mmu.wbStb.value.toInt() == 1 &&
          adr.isValid &&
          (adr.toInt() == 0x10000 || adr.toInt() == 0x40000);
      if (atRoot && !prevRoot) walks++;
      prevRoot = atRoot;
      final done = mmu.dportDone.value;
      if (done.isValid && done.toBool()) {
        expect(mmu.dportValid.value.toBool(), isTrue);
        expect(mmu.dportRdata.value.toInt(), 0xCAFEF00D);
      }
    }
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    return walks;
  }

  for (final entries in [1, 4]) {
    test('$entries entries: a new identifier misses a page', () async {
      // One walk for each identifier change and one for the new root.
      expect(await countWalks(entries: entries, global: false), 4);
    });

    test('$entries entries: a global page hits for each identifier', () async {
      // The first walk, and one for the new root.
      expect(await countWalks(entries: entries, global: true), 2);
    });
  }
}
