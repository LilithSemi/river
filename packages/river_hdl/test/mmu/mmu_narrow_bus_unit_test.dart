import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The MMU alone on a bus with a 32 bit address. An access to a physical
/// address above the bus must end as a bus error (done, not valid, no page
/// fault) and must put no request on the bus for that address.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  const root = 0x10000;
  const mid = 0x11000;
  const last = 0x12000;
  const high = 0x100000000;
  const va = 0x20000;

  int pointer(int table) => ((table >> 12) << 10) | 1;
  int leaf(int pa) => ((pa >> 12) << 10) | 0xCF;

  /// One access. Returns the done, valid and fault flags of its port and
  /// the addresses of the bus requests.
  Future<({bool done, bool valid, bool fault, int data, List<int> bus})>
  access({
    required bool fetch,
    required int address,
    bool paging = true,
    int satpRoot = root,
    Map<int, int> memory = const {},
  }) async {
    final clk = SimpleClockGenerator(20).clk;
    final reset = Logic(name: 'reset');
    final en = Logic(name: 'en');
    final ackSrc = Logic(name: 'ackSrc');
    final misoSrc = Logic(name: 'misoSrc', width: 64);
    final mmu = RiverMmu(
      clk,
      reset,
      fetch ? en : Const(0),
      Const(address, width: 64),
      fetch ? Const(0) : en,
      Const(address, width: 64),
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
      busConfig: WishboneConfig(addressWidth: 32, dataWidth: 64, selWidth: 8),
      satpMode: Const(paging ? 8 : 0, width: 4),
      satpRoot: Const(satpRoot >> 12, width: 64),
      privMode: Const(paging ? 1 : 3, width: 3),
      translateFetch: true,
    );
    await mmu.build();
    expect(mmu.wbAdr.width, 32);
    Logic memData = Const(0, width: 64);
    for (final MapEntry(:key, :value) in memory.entries) {
      memData = mux(mmu.wbAdr.eq(key), Const(value, width: 64), memData);
    }
    misoSrc <= memData;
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
    en.inject(0);
    Simulator.setMaxSimTime(20000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
    en.inject(1);
    final bus = <int>[];
    var done = false;
    var valid = false;
    var fault = false;
    var data = 0;
    final doneSig = fetch ? mmu.ifetchDone : mmu.dportDone;
    for (var i = 0; i < 80 && !done; i++) {
      await clk.nextPosedge;
      if (mmu.wbStb.value.toBool()) {
        final a = mmu.wbAdr.value.toInt();
        if (bus.isEmpty || bus.last != a) bus.add(a);
      }
      if (doneSig.value.toBool()) {
        done = true;
        valid = (fetch ? mmu.ifetchValid : mmu.dportValid).value.toBool();
        fault = (fetch ? mmu.ifetchFault : mmu.dportFault).value.toBool();
        data = (fetch ? mmu.ifetchRdata : mmu.dportRdata).value.toInt();
      }
    }
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    return (done: done, valid: valid, fault: fault, data: data, bus: bus);
  }

  for (final fetch in [false, true]) {
    final kind = fetch ? 'fetch' : 'data';

    test('$kind: a bare address above the bus is a bus error', () async {
      final r = await access(
        fetch: fetch,
        address: high + 0x3000,
        paging: false,
      );
      expect((r.done, r.valid, r.fault), (true, false, false));
      expect(r.bus, isEmpty);
    });

    test('$kind: a bare address at the top of the bus works', () async {
      final r = await access(
        fetch: fetch,
        address: 0xFFFFFFF8,
        paging: false,
        memory: {0xFFFFFFF8: 0x1234},
      );
      expect((r.done, r.valid, r.fault), (true, true, false));
      expect(r.data, 0x1234);
    });

    test('$kind: a root table above the bus is a bus error', () async {
      final r = await access(fetch: fetch, address: va, satpRoot: high + root);
      expect((r.done, r.valid, r.fault), (true, false, false));
      expect(r.bus, isEmpty);
    });

    test('$kind: a table pointer above the bus is a bus error', () async {
      final r = await access(
        fetch: fetch,
        address: va,
        memory: {root: pointer(high + mid), mid: pointer(last)},
      );
      expect((r.done, r.valid, r.fault), (true, false, false));
      expect(r.bus, [root]);
    });

    test('$kind: a leaf above the bus is a bus error', () async {
      final r = await access(
        fetch: fetch,
        address: va,
        memory: {
          root: pointer(mid),
          mid: pointer(last),
          last + 0x100: leaf(high + 0x30000),
          0x30000: 0xBAD,
        },
      );
      expect((r.done, r.valid, r.fault), (true, false, false));
      expect(r.bus, [root, mid, last + 0x100]);
    });

    test('$kind: a gigabyte leaf above the bus is a bus error', () async {
      final r = await access(
        fetch: fetch,
        address: va,
        memory: {root: leaf(high), va: 0xBAD},
      );
      expect((r.done, r.valid, r.fault), (true, false, false));
      expect(r.bus, [root]);
    });

    test('$kind: a leaf at the top of the bus works', () async {
      final r = await access(
        fetch: fetch,
        address: va + 0xFF8,
        memory: {
          root: pointer(mid),
          mid: pointer(last),
          last + 0x100: leaf(0xFFFFF000),
          0xFFFFFFF8: 0x5678,
        },
      );
      expect((r.done, r.valid, r.fault), (true, true, false));
      expect(r.data, 0x5678);
      expect(r.bus.last, 0xFFFFFFF8);
    });
  }
}
