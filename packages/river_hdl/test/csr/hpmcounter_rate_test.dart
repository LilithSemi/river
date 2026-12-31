import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// Drives [RiscVCsrFile] directly to pin what a performance counter counts.
///
/// A core-level test cannot do this. River's csrrs microcode always runs its
/// WriteCsr step, even when rs1 is x0, so a plain `csrr` writes back the value
/// it just read. A module-level test drives the event pulse itself and counts
/// clock edges exactly.
void main() {
  const mhpmcounter3 = 0xB03;
  const mhpmevent3 = 0x323;
  const mhpmcounter4 = 0xB04;
  const mhpmevent4 = 0x324;

  tearDown(() async {
    await Simulator.reset();
  });

  Future<
    ({
      RiscVCsrFile csrs,
      Logic clk,
      Logic hit,
      Logic fill,
      DataPortInterface csrWrite,
    })
  >
  build() async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final mode = Logic(name: 'mode', width: 3);
    final hit = Logic(name: 'icacheHit');
    final fill = Logic(name: 'icacheFill');
    final csrRead = DataPortInterface(64, 12);
    final csrWrite = DataPortInterface(64, 12);

    final csrs = RiscVCsrFile(
      clk,
      reset,
      mode,
      mxlen: RiscVMxlen.rv64,
      misa: RiscVMxlen.rv64.misa,
      hasSupervisor: true,
      hasUser: true,
      hpmCounters: 4,
      hpmEvents: {
        RiscVHpmEvent.icacheAccess: hit,
        RiscVHpmEvent.icacheMiss: fill,
      },
      csrRead: csrRead,
      csrWrite: csrWrite,
    );
    await csrs.build();

    csrRead.en.inject(0);
    csrRead.addr.inject(0);
    csrWrite.en.inject(0);
    csrWrite.addr.inject(0);
    csrWrite.data.inject(0);
    hit.inject(0);
    fill.inject(0);
    mode.inject(3); // machine
    reset.inject(1);
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;

    return (csrs: csrs, clk: clk, hit: hit, fill: fill, csrWrite: csrWrite);
  }

  int read(RiscVCsrFile csrs, int addr) =>
      csrs.getData(LogicValue.ofInt(addr, 12))!.toInt();

  Future<void> writeCsr(
    ({
      RiscVCsrFile csrs,
      Logic clk,
      Logic hit,
      Logic fill,
      DataPortInterface csrWrite,
    })
    h,
    int addr,
    int value,
  ) async {
    h.csrWrite.en.inject(1);
    h.csrWrite.addr.inject(addr);
    h.csrWrite.data.inject(value);
    await h.clk.nextPosedge;
    h.csrWrite.en.inject(0);
    await h.clk.nextPosedge;
  }

  test('the selector write lands in mhpmevent', () async {
    final h = await build();
    await writeCsr(h, mhpmevent3, RiscVHpmEvent.icacheAccess.selector);
    expect(read(h.csrs, mhpmevent3), RiscVHpmEvent.icacheAccess.selector);
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });

  test('a counter counts exactly the pulses of its selected event', () async {
    final h = await build();
    await writeCsr(h, mhpmevent3, RiscVHpmEvent.icacheAccess.selector);

    final start = read(h.csrs, mhpmcounter3);
    // Nine pulses, spaced, so a per-cycle counter cannot pass as a per-event
    // one. The gaps must not count.
    const pulses = 9;
    for (var i = 0; i < pulses; i++) {
      h.hit.inject(1);
      await h.clk.nextPosedge;
      h.hit.inject(0);
      await h.clk.nextPosedge;
      await h.clk.nextPosedge;
    }
    expect(
      read(h.csrs, mhpmcounter3) - start,
      pulses,
      reason: 'the counter must advance once per event pulse',
    );

    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });

  test('two counters select two events independently', () async {
    final h = await build();
    await writeCsr(h, mhpmevent3, RiscVHpmEvent.icacheAccess.selector);
    await writeCsr(h, mhpmevent4, RiscVHpmEvent.icacheMiss.selector);

    final hits = read(h.csrs, mhpmcounter3);
    final fills = read(h.csrs, mhpmcounter4);

    // Five accesses, two of which miss.
    for (var i = 0; i < 5; i++) {
      h.hit.inject(1);
      if (i < 2) h.fill.inject(1);
      await h.clk.nextPosedge;
      h.hit.inject(0);
      h.fill.inject(0);
      await h.clk.nextPosedge;
    }
    // An event reaches its counter two clocks after the pulse.
    await h.clk.nextPosedge;

    expect(read(h.csrs, mhpmcounter3) - hits, 5, reason: 'accesses');
    expect(read(h.csrs, mhpmcounter4) - fills, 2, reason: 'misses');

    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });

  test('an event the core does not drive leaves the counter at zero', () async {
    final h = await build();
    // branchTaken is in the enum and is not wired by this build.
    await writeCsr(h, mhpmevent3, RiscVHpmEvent.branchTaken.selector);
    final start = read(h.csrs, mhpmcounter3);
    for (var i = 0; i < 20; i++) {
      h.hit.inject(1);
      await h.clk.nextPosedge;
    }
    h.hit.inject(0);
    expect(
      read(h.csrs, mhpmcounter3) - start,
      0,
      reason: 'an absent event must not borrow another event pulse',
    );
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });

  test('a counting event adds its value, not one per cycle', () async {
    // A dual-port cache answers two lookups in one cycle, so its access event
    // is a 2-bit count. A counter must add the count, which a one-bit pulse
    // path would flatten to 1 and undercount every double hit.
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final mode = Logic(name: 'mode', width: 3);
    final accesses = Logic(name: 'icacheAccesses', width: 2);
    final csrRead = DataPortInterface(64, 12);
    final csrWrite = DataPortInterface(64, 12);

    final csrs = RiscVCsrFile(
      clk,
      reset,
      mode,
      mxlen: RiscVMxlen.rv64,
      misa: RiscVMxlen.rv64.misa,
      hasSupervisor: true,
      hasUser: true,
      hpmCounters: 4,
      hpmEvents: {RiscVHpmEvent.icacheAccess: accesses},
      csrRead: csrRead,
      csrWrite: csrWrite,
    );
    await csrs.build();

    csrRead.en.inject(0);
    csrRead.addr.inject(0);
    csrWrite.en.inject(0);
    csrWrite.addr.inject(0);
    csrWrite.data.inject(0);
    accesses.inject(0);
    mode.inject(3);
    reset.inject(1);
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;

    csrWrite.en.inject(1);
    csrWrite.addr.inject(mhpmevent3);
    csrWrite.data.inject(RiscVHpmEvent.icacheAccess.selector);
    await clk.nextPosedge;
    csrWrite.en.inject(0);
    await clk.nextPosedge;

    final start = read(csrs, mhpmcounter3);
    // Three cycles of 2 accesses, then two cycles of 1, so 8 in total. A
    // pulse-only path would report 5.
    for (var i = 0; i < 3; i++) {
      accesses.inject(2);
      await clk.nextPosedge;
    }
    for (var i = 0; i < 2; i++) {
      accesses.inject(1);
      await clk.nextPosedge;
    }
    accesses.inject(0);
    await clk.nextPosedge;
    await clk.nextPosedge;

    expect(
      read(csrs, mhpmcounter3) - start,
      8,
      reason: 'the counter must add the event value, not one per active cycle',
    );

    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });

  test('mcountinhibit stops a performance counter', () async {
    final h = await build();
    await writeCsr(h, mhpmevent3, RiscVHpmEvent.icacheAccess.selector);
    await writeCsr(h, 0x320, 1 << 3); // inhibit counter 3

    final start = read(h.csrs, mhpmcounter3);
    for (var i = 0; i < 10; i++) {
      h.hit.inject(1);
      await h.clk.nextPosedge;
    }
    h.hit.inject(0);
    await h.clk.nextPosedge;
    expect(read(h.csrs, mhpmcounter3) - start, 0, reason: 'inhibited');

    // Releasing the inhibit resumes counting from the held value.
    await writeCsr(h, 0x320, 0);
    final held = read(h.csrs, mhpmcounter3);
    for (var i = 0; i < 4; i++) {
      h.hit.inject(1);
      await h.clk.nextPosedge;
      h.hit.inject(0);
      await h.clk.nextPosedge;
    }
    await h.clk.nextPosedge;
    expect(read(h.csrs, mhpmcounter3) - held, 4, reason: 'resumed');

    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  });
}
