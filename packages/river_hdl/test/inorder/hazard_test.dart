import 'package:river_hdl/src/core/inorder/hazard.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

int refFwd(
  int rs,
  bool uses,
  int exRd,
  bool exW,
  int memRd,
  bool memW,
  int wbRd,
  bool wbW,
) {
  if (!uses || rs == 0) return 0;
  if (exW && exRd == rs) return 1;
  if (memW && memRd == rs) return 2;
  if (wbW && wbRd == rs) return 3;
  return 0;
}

/// The brief's reference, qualified by the EX write enable.
bool refLoadUse(
  int rs1,
  bool u1,
  int rs2,
  bool u2,
  int exRd,
  bool exW,
  bool exLoad,
) => exW && exLoad && exRd != 0 && ((u1 && rs1 == exRd) || (u2 && rs2 == exRd));

class _Rig {
  final idRs1 = Logic(width: 5);
  final idRs2 = Logic(width: 5);
  final idUsesRs1 = Logic();
  final idUsesRs2 = Logic();
  final exRd = Logic(width: 5);
  final exWrites = Logic();
  final exIsLoad = Logic();
  final memRd = Logic(width: 5);
  final memWrites = Logic();
  final memAccessWait = Logic();
  final memTrap = Logic();
  final wbRd = Logic(width: 5);
  final wbWrites = Logic();
  final longOpInId = Logic();
  final olderInFlight = Logic();
  final redirect = Logic();
  late final InOrderHazard hz;

  Future<void> start() async {
    for (final l in [
      idRs1,
      idRs2,
      idUsesRs1,
      idUsesRs2,
      exRd,
      exWrites,
      exIsLoad,
      memRd,
      memWrites,
      memAccessWait,
      memTrap,
      wbRd,
      wbWrites,
      longOpInId,
      olderInFlight,
      redirect,
    ]) {
      l.put(0);
    }
    hz = InOrderHazard(
      idRs1: idRs1,
      idRs2: idRs2,
      idUsesRs1: idUsesRs1,
      idUsesRs2: idUsesRs2,
      exRd: exRd,
      exWrites: exWrites,
      exIsLoad: exIsLoad,
      memRd: memRd,
      memWrites: memWrites,
      memAccessWait: memAccessWait,
      memTrap: memTrap,
      wbRd: wbRd,
      wbWrites: wbWrites,
      longOpInId: longOpInId,
      olderInFlight: olderInFlight,
      redirect: redirect,
    );
    await hz.build();
  }

  /// Reads the control outputs as a short string, for compact checks.
  String ctl() =>
      'stallId=${hz.stallId.value.toInt()} '
      'pcHold=${hz.pcHold.value.toInt()} '
      'holdEx=${hz.holdEx.value.toInt()} '
      'flushIfId=${hz.flushIfId.value.toInt()} '
      'flushEx=${hz.flushEx.value.toInt()} '
      'flushMem=${hz.flushMem.value.toInt()}';
}

int _b(bool v) => v ? 1 : 0;

void main() {
  // Every case puts the inputs and reads the outputs. The module is pure
  // combinational, so the values settle on put and no clock is necessary.
  test('forward select over all rs and rd pairs', () async {
    final r = _Rig();
    await r.start();
    var cases = 0;
    for (var rs = 0; rs < 32; rs++) {
      final rs2 = 31 - rs;
      r.idRs1.put(rs);
      r.idRs2.put(rs2);
      for (var rd = 0; rd < 32; rd++) {
        final other = (rd + 1) & 31;
        for (var p = 0; p < 8; p++) {
          final exRd = p & 1 != 0 ? rd : other;
          final memRd = p & 2 != 0 ? rd : other;
          final wbRd = p & 4 != 0 ? rd : other;
          r.exRd.put(exRd);
          r.memRd.put(memRd);
          r.wbRd.put(wbRd);
          for (var f = 0; f < 16; f++) {
            final uses = f & 1 != 0;
            final exW = f & 2 != 0;
            final memW = f & 4 != 0;
            final wbW = f & 8 != 0;
            r.idUsesRs1.put(_b(uses));
            r.idUsesRs2.put(_b(!uses));
            r.exWrites.put(_b(exW));
            r.memWrites.put(_b(memW));
            r.wbWrites.put(_b(wbW));
            final e1 = refFwd(rs, uses, exRd, exW, memRd, memW, wbRd, wbW);
            final e2 = refFwd(rs2, !uses, exRd, exW, memRd, memW, wbRd, wbW);
            final g1 = r.hz.fwdRs1.value.toInt();
            final g2 = r.hz.fwdRs2.value.toInt();
            if (g1 != e1 || g2 != e2) {
              fail(
                'rs=$rs rs2=$rs2 ex=$exRd/$exW mem=$memRd/$memW '
                'wb=$wbRd/$wbW uses=$uses: got $g1/$g2 want $e1/$e2',
              );
            }
            cases++;
          }
        }
      }
    }
    expect(cases, 32 * 32 * 8 * 16);
  });

  test('load-use stall over all rs1, rs2, EX rd and EX flags', () async {
    final r = _Rig();
    await r.start();
    var cases = 0;
    for (var exRd = 0; exRd < 32; exRd++) {
      r.exRd.put(exRd);
      for (var rs1 = 0; rs1 < 32; rs1++) {
        r.idRs1.put(rs1);
        for (var rs2 = 0; rs2 < 32; rs2++) {
          r.idRs2.put(rs2);
          for (var f = 0; f < 16; f++) {
            final u1 = f & 1 != 0;
            final u2 = f & 2 != 0;
            final load = f & 4 != 0;
            final exW = f & 8 != 0;
            r.idUsesRs1.put(_b(u1));
            r.idUsesRs2.put(_b(u2));
            r.exIsLoad.put(_b(load));
            r.exWrites.put(_b(exW));
            final want = refLoadUse(rs1, u1, rs2, u2, exRd, exW, load);
            final stall = r.hz.stallId.value.toBool();
            final bubble = r.hz.flushEx.value.toBool();
            final pcHold = r.hz.pcHold.value.toBool();
            if (stall != want || bubble != want || pcHold != want) {
              fail(
                'rs1=$rs1/$u1 rs2=$rs2/$u2 exRd=$exRd/$exW load=$load: '
                '${r.ctl()} want $want',
              );
            }
            if (r.hz.flushIfId.value.toBool() || r.hz.holdEx.value.toBool()) {
              fail('rs1=$rs1 rs2=$rs2 exRd=$exRd: ${r.ctl()}');
            }
            cases++;
          }
        }
      }
    }
    expect(cases, 32 * 32 * 32 * 16);
  });

  test(
    'a self-dependent load does not stall again on its own bubble',
    () async {
      final r = _Rig();
      await r.start();
      // ld a0, 0(a0) in ID behind a load to a0 in EX.
      r.idRs1.put(10);
      r.idUsesRs1.put(1);
      r.exRd.put(10);
      r.exIsLoad.put(1);
      r.exWrites.put(1);
      expect(r.hz.stallId.value.toInt(), 1);
      expect(r.hz.flushEx.value.toInt(), 1);

      // The bubble that goes into EX keeps the ID payload, but not exWrites.
      r.exWrites.put(0);
      expect(
        r.ctl(),
        'stallId=0 pcHold=0 holdEx=0 flushIfId=0 flushEx=0 '
        'flushMem=0',
      );
    },
  );

  test(
    'a waiting MEM load holds EX and earlier for every rs1 and rs2',
    () async {
      final r = _Rig();
      await r.start();
      r.memWrites.put(1);
      r.idUsesRs1.put(1);
      r.idUsesRs2.put(1);
      for (var rs1 = 0; rs1 < 32; rs1++) {
        r.idRs1.put(rs1);
        for (var rs2 = 0; rs2 < 32; rs2++) {
          r.idRs2.put(rs2);
          for (var memRd = 0; memRd < 32; memRd++) {
            r.memRd.put(memRd);
            for (var f = 0; f < 4; f++) {
              final waitIn = f & 1 != 0;
              final trap = f & 2 != 0;
              r.memAccessWait.put(_b(waitIn));
              r.memTrap.put(_b(trap));
              final wait = waitIn && !trap;
              final e1 = refFwd(rs1, true, 0, false, memRd, true, 0, false);
              final e2 = refFwd(rs2, true, 0, false, memRd, true, 0, false);
              final ok =
                  r.hz.holdEx.value.toBool() == wait &&
                  r.hz.stallId.value.toBool() == wait &&
                  r.hz.pcHold.value.toBool() == wait &&
                  r.hz.flushEx.value.toBool() == trap &&
                  r.hz.flushMem.value.toBool() == trap &&
                  r.hz.bubbleWb.value.toBool() == wait &&
                  !r.hz.redirectGo.value.toBool() &&
                  r.hz.flushIfId.value.toBool() == trap &&
                  r.hz.fwdRs1.value.toInt() == e1 &&
                  r.hz.fwdRs2.value.toInt() == e2;
              if (!ok) {
                fail(
                  'rs1=$rs1 rs2=$rs2 memRd=$memRd wait=$waitIn '
                  'trap=$trap: ${r.ctl()} fwd=${r.hz.fwdRs1.value.toInt()}/'
                  '${r.hz.fwdRs2.value.toInt()} want $e1/$e2',
                );
              }
            }
          }
        }
      }
    },
  );

  test('a waiting MEM load does not kill the instruction held in EX', () async {
    final r = _Rig();
    await r.start();
    r.memAccessWait.put(1);
    // A load-use pair behind the waiting load: EX holds, no bubble.
    r.exRd.put(5);
    r.exWrites.put(1);
    r.exIsLoad.put(1);
    r.idRs1.put(5);
    r.idUsesRs1.put(1);
    expect(
      r.ctl(),
      'stallId=1 pcHold=1 holdEx=1 flushIfId=0 flushEx=0 '
      'flushMem=0',
    );
    // A long op in ID that drains: EX still holds.
    r.idUsesRs1.put(0);
    r.longOpInId.put(1);
    r.olderInFlight.put(1);
    expect(
      r.ctl(),
      'stallId=1 pcHold=1 holdEx=1 flushIfId=0 flushEx=0 '
      'flushMem=0',
    );
    // The data arrives: the hold ends and EX gets the drain bubble.
    r.memAccessWait.put(0);
    expect(
      r.ctl(),
      'stallId=1 pcHold=1 holdEx=0 flushIfId=0 flushEx=1 '
      'flushMem=0',
    );
  });

  test('a branch held in EX redirects only when EX moves', () async {
    final r = _Rig();
    await r.start();
    r.redirect.put(1);
    r.memAccessWait.put(1);
    expect(
      r.ctl(),
      'stallId=1 pcHold=1 holdEx=1 flushIfId=0 flushEx=0 '
      'flushMem=0',
    );
    expect(r.hz.redirectGo.value.toInt(), 0);
    expect(r.hz.bubbleWb.value.toInt(), 1);
    r.memAccessWait.put(0);
    expect(
      r.ctl(),
      'stallId=0 pcHold=0 holdEx=0 flushIfId=1 flushEx=1 '
      'flushMem=0',
    );
    expect(r.hz.redirectGo.value.toInt(), 1);
    expect(r.hz.bubbleWb.value.toInt(), 0);
  });

  test('a MEM trap kills IF, ID and EX', () async {
    final r = _Rig();
    await r.start();
    r.memTrap.put(1);
    expect(r.hz.bubbleWb.value.toInt(), 0);
    expect(
      r.ctl(),
      'stallId=0 pcHold=0 holdEx=0 flushIfId=1 flushEx=1 '
      'flushMem=1',
    );
    // A trapping load never holds, and the trap beats a load-use stall.
    r.memAccessWait.put(1);
    r.exRd.put(3);
    r.exWrites.put(1);
    r.exIsLoad.put(1);
    r.idRs1.put(3);
    r.idUsesRs1.put(1);
    expect(r.hz.holdEx.value.toInt(), 0);
    expect(r.hz.pcHold.value.toInt(), 0);
    expect(r.hz.flushIfId.value.toInt(), 1);
    expect(r.hz.flushEx.value.toInt(), 1);
    expect(r.hz.flushMem.value.toInt(), 1);
  });

  test('long op in ID stalls and drains until older work is idle', () async {
    final r = _Rig();
    await r.start();
    expect(r.hz.stallId.value.toInt(), 0);
    expect(r.hz.drainForLongOp.value.toInt(), 0);

    r.olderInFlight.put(1);
    expect(r.hz.stallId.value.toInt(), 0, reason: 'no long op in ID');
    expect(r.hz.drainForLongOp.value.toInt(), 0);

    r.longOpInId.put(1);
    expect(r.hz.stallId.value.toInt(), 1);
    expect(r.hz.drainForLongOp.value.toInt(), 1);
    expect(r.hz.flushEx.value.toInt(), 1, reason: 'EX gets a bubble');

    r.olderInFlight.put(0);
    expect(r.hz.drainForLongOp.value.toInt(), 0);
    expect(r.hz.stallId.value.toInt(), 0);
    expect(r.hz.flushEx.value.toInt(), 0);
  });

  test('redirect beats a load-use stall for the PC', () async {
    final r = _Rig();
    await r.start();
    expect(
      r.ctl(),
      'stallId=0 pcHold=0 holdEx=0 flushIfId=0 flushEx=0 '
      'flushMem=0',
    );
    r.exRd.put(7);
    r.exWrites.put(1);
    r.exIsLoad.put(1);
    r.idRs2.put(7);
    r.idUsesRs2.put(1);
    expect(
      r.ctl(),
      'stallId=1 pcHold=1 holdEx=0 flushIfId=0 flushEx=1 '
      'flushMem=0',
    );
    r.redirect.put(1);
    expect(
      r.ctl(),
      'stallId=1 pcHold=0 holdEx=0 flushIfId=1 flushEx=1 '
      'flushMem=0',
    );
    r.idUsesRs2.put(0);
    expect(
      r.ctl(),
      'stallId=0 pcHold=0 holdEx=0 flushIfId=1 flushEx=1 '
      'flushMem=0',
    );
  });

  test('a MEM trap beats a redirect from EX', () async {
    final r = _Rig();
    await r.start();
    r.redirect.put(1);
    expect(r.hz.redirectGo.value.toInt(), 1);
    r.memTrap.put(1);
    expect(r.hz.redirectGo.value.toInt(), 0, reason: 'the trap wins the PC');
    expect(
      r.ctl(),
      'stallId=0 pcHold=0 holdEx=0 flushIfId=1 flushEx=1 '
      'flushMem=1',
    );
    // The same with a load-use stall in ID.
    r.exRd.put(4);
    r.exWrites.put(1);
    r.exIsLoad.put(1);
    r.idRs1.put(4);
    r.idUsesRs1.put(1);
    expect(r.hz.redirectGo.value.toInt(), 0);
    expect(r.hz.pcHold.value.toInt(), 0);
    expect(r.hz.flushIfId.value.toInt(), 1);
  });

  test('a MEM access that is not done holds, for a load and a store', () async {
    final r = _Rig();
    await r.start();
    const idle = 'stallId=0 pcHold=0 holdEx=0 flushIfId=0 flushEx=0 flushMem=0';
    const held = 'stallId=1 pcHold=1 holdEx=1 flushIfId=0 flushEx=0 flushMem=0';
    expect(r.hz.bubbleWb.value.toInt(), 0);

    // A load waits for its data, then goes to WB once.
    r.memWrites.put(1);
    r.memAccessWait.put(1);
    expect(r.ctl(), held);
    expect(r.hz.bubbleWb.value.toInt(), 1);
    r.memAccessWait.put(0);
    expect(r.ctl(), idle);
    expect(r.hz.bubbleWb.value.toInt(), 0, reason: 'the load goes to WB once');

    // A store meets a full store buffer and holds in MEM until it is accepted.
    r.memWrites.put(0);
    r.memRd.put(0);
    for (var cycle = 0; cycle < 3; cycle++) {
      r.memAccessWait.put(1);
      expect(r.ctl(), held, reason: 'store not accepted, cycle $cycle');
      expect(r.hz.bubbleWb.value.toInt(), 1, reason: 'no retire yet');
    }
    r.memAccessWait.put(0);
    expect(r.ctl(), idle);
    expect(r.hz.bubbleWb.value.toInt(), 0, reason: 'the store retires once');

    // A faulting access does not wait. It goes to WB for the trap.
    r.memAccessWait.put(1);
    r.memTrap.put(1);
    expect(r.hz.bubbleWb.value.toInt(), 0);
    expect(r.hz.holdEx.value.toInt(), 0);
  });
}
