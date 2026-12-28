import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/if_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _wordBytes = 8;

int _addi(int rd, int imm) => ((imm & 0xfff) << 20) | (rd << 7) | 0x13;
int _cli(int rd, int imm) =>
    0x4001 | ((imm >> 5 & 1) << 12) | (rd << 7) | ((imm & 0x1f) << 2);

int _beq(int imm) {
  final i = imm & 0x1fff;
  return ((i >> 12 & 1) << 31) |
      ((i >> 5 & 0x3f) << 25) |
      ((i >> 1 & 0xf) << 8) |
      ((i >> 11 & 1) << 7) |
      0x63;
}

int _jal(int rd, int imm) {
  final i = imm & 0x1fffff;
  return ((i >> 20 & 1) << 31) |
      ((i >> 1 & 0x3ff) << 21) |
      ((i >> 11 & 1) << 20) |
      ((i >> 12 & 0xff) << 12) |
      (rd << 7) |
      0x6f;
}

int _jalr(int rd, int rs1) => (rs1 << 15) | (rd << 7) | 0x67;

int _cj(int imm) {
  final i = imm & 0xfff;
  final bits =
      ((i >> 11 & 1) << 10) |
      ((i >> 4 & 1) << 9) |
      ((i >> 8 & 3) << 7) |
      ((i >> 10 & 1) << 6) |
      ((i >> 6 & 1) << 5) |
      ((i >> 7 & 1) << 4) |
      ((i >> 1 & 7) << 1) |
      (i >> 5 & 1);
  return 0xa001 | (bits << 2);
}

int _cbeqz(int rs1p, int imm) {
  final i = imm & 0x1ff;
  return 0xc001 |
      ((i >> 8 & 1) << 12) |
      ((i >> 3 & 3) << 10) |
      (rs1p << 7) |
      ((i >> 6 & 3) << 5) |
      ((i >> 1 & 3) << 3) |
      ((i >> 5 & 1) << 2);
}

const _cjr = 0x8082;
const _cjalr = 0x9082;

/// A program image: instructions at byte addresses, packed into 8-byte
/// words. Gaps hold c.nop.
class _Prog {
  final halves = <int, int>{};
  final at = <int, int>{};

  void put(int pc, int instr) {
    at[pc] = instr;
    halves[pc] = instr & 0xffff;
    if (instr & 3 == 3) halves[pc + 2] = instr >> 16 & 0xffff;
  }

  /// Puts [instrs] in a row from [pc]. Returns the pc after the last one.
  int run(int pc, List<int> instrs) {
    for (final i in instrs) {
      put(pc, i);
      pc += i & 3 == 3 ? 4 : 2;
    }
    return pc;
  }

  int word(int addr) {
    var w = 0;
    for (var h = 0; h < 4; h++) {
      w |= (halves[addr + 2 * h] ?? 0x0001) << (16 * h);
    }
    return w;
  }
}

class _Got {
  final int cycle, pc, instr;
  final bool compressed, predTaken, fault, accessFault;
  final int predTarget, tval;
  _Got(
    this.cycle,
    this.pc,
    this.instr,
    this.compressed,
    this.predTaken,
    this.predTarget,
    this.fault,
    this.accessFault,
    this.tval,
  );
  @override
  String toString() =>
      '@$cycle pc=${pc.toRadixString(16)} '
      'i=${instr.toRadixString(16)} pt=$predTaken f=$fault';
}

/// The controls for one cycle.
class _Ctl {
  bool redirect = false, trap = false, hold = false;
  int redirectPc = 0, trapPc = 0;
}

/// A single-outstanding fetch port model. It takes a request when it sees
/// en, answers [latency] cycles later with a one-cycle done, and ignores the
/// port in the done cycle, like the MMU. It fails the test when the address
/// changes while a request waits.
class _Rig {
  final _Prog prog;
  final int Function(int addr) latency;
  final Set<int> pageFault, accessFault;
  final int startPc;
  final int? lineBytes;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final port = DataPortInterface(64, 64);
  final faultIn = Logic();
  final accessIn = Logic();
  final redirectGo = Logic();
  final redirectPc = Logic(width: 64);
  final trapTake = Logic();
  final trapPc = Logic(width: 64);
  final pcHold = Logic();
  late InOrderIfStage dut;

  final got = <_Got>[];
  final requests = <int>[];
  var cycle = 0;
  var busy = false, inDone = false, doneNow = false;
  var remaining = 0, capAddr = 0;

  _Rig(
    this.prog, {
    this.latency = _one,
    this.pageFault = const {},
    this.accessFault = const {},
    this.startPc = 0,
    this.lineBytes,
  });

  static int _one(int _) => 1;

  Future<void> start() async {
    reset.inject(1);
    for (final l in [
      port.done,
      port.valid,
      port.data,
      faultIn,
      accessIn,
      redirectGo,
      redirectPc,
      trapTake,
      trapPc,
      pcHold,
    ]) {
      l.inject(0);
    }
    dut = InOrderIfStage(
      clk,
      reset,
      Const(startPc, width: 64),
      port,
      redirectGo: redirectGo,
      redirectPc: redirectPc,
      trapTake: trapTake,
      trapPc: trapPc,
      pcHold: pcHold,
      fault: faultIn,
      accessFault: accessIn,
      cacheLineBytes: lineBytes,
    );
    await dut.build();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    reset.put(0);
  }

  Future<void> stop() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  }

  bool _b(Logic l) => l.value.toBool();
  int _i(Logic l) => l.value.toInt();

  /// Runs [n] cycles. [drive] sets the controls of each cycle.
  Future<void> run(int n, [void Function(int cycle, _Ctl ctl)? drive]) async {
    for (var k = 0; k < n; k++, cycle++) {
      var done = false;
      if (busy) {
        remaining--;
        done = remaining == 0;
      }
      final pf = done && pageFault.contains(capAddr);
      final af = done && accessFault.contains(capAddr);
      port.done.put(done ? 1 : 0);
      port.valid.put(done && !pf && !af ? 1 : 0);
      port.data.put(done ? prog.word(capAddr) : 0);
      faultIn.put(pf ? 1 : 0);
      accessIn.put(af ? 1 : 0);

      doneNow = done;
      final ctl = _Ctl();
      drive?.call(cycle, ctl);
      redirectGo.put(ctl.redirect ? 1 : 0);
      redirectPc.put(ctl.redirectPc);
      trapTake.put(ctl.trap ? 1 : 0);
      trapPc.put(ctl.trapPc);
      pcHold.put(ctl.hold ? 1 : 0);
      _checkPortIndependent(ctl);

      final v = dut.valid.value;
      expect(v.isValid, isTrue, reason: 'valid is X at cycle $cycle');
      if (v.toBool() && !ctl.hold && !ctl.redirect && !ctl.trap) {
        got.add(
          _Got(
            cycle,
            _i(dut.pc),
            _i(dut.instr),
            _b(dut.isCompressed),
            _b(dut.predTaken),
            _i(dut.predTarget),
            _b(dut.fetchFault),
            _b(dut.fetchAccessFault),
            _i(dut.fetchFaultTval),
          ),
        );
      }

      final en = _b(port.en);
      if (done) {
        busy = false;
        inDone = true;
      } else if (busy) {
        expect(en, isTrue, reason: 'en dropped at cycle $cycle');
        expect(
          _i(port.addr),
          capAddr,
          reason: 'addr changed while waiting at cycle $cycle',
        );
      } else if (inDone) {
        inDone = false;
      }
      if (!busy && !done && en) {
        capAddr = _i(port.addr);
        expect(capAddr % _wordBytes, 0, reason: 'unaligned fetch');
        requests.add(capAddr);
        busy = true;
        remaining = latency(capAddr);
      }
      await clk.nextNegedge;
    }
  }

  /// The port en and addr must not change when the redirect, trap or hold
  /// inputs change in the same cycle.
  void _checkPortIndependent(_Ctl ctl) {
    final en = port.en.value;
    final addr = port.addr.value;
    for (final (l, v, name) in [
      (redirectGo, ctl.redirect, 'redirectGo'),
      (trapTake, ctl.trap, 'trapTake'),
      (pcHold, ctl.hold, 'pcHold'),
    ]) {
      l.put(v ? 0 : 1);
      expect(port.en.value, en, reason: 'en follows $name at $cycle');
      expect(port.addr.value, addr, reason: 'addr follows $name at $cycle');
      l.put(v ? 1 : 0);
    }
  }

  List<int> get pcs => [for (final g in got) g.pc];
}

/// Straight run of mixed 16 and 32-bit instructions with no control flow.
/// Index 2 is a 32-bit instruction at offset 6 that straddles a word.
List<int> _straight() => [
  _cli(10, 1),
  _cli(11, 2),
  _cli(12, 3),
  _addi(13, 4),
  _addi(14, 5),
  _cli(15, 6),
  _addi(16, 7),
  _cli(17, 8),
  _cli(18, 9),
  _addi(19, 10),
  _cli(20, 11),
  _addi(21, 12),
  _addi(22, 13),
  _cli(23, 14),
  _addi(24, 15),
  _addi(25, 16),
];

List<(int, int)> _expected(int pc, List<int> instrs) {
  final out = <(int, int)>[];
  for (final i in instrs) {
    out.add((pc, i));
    pc += i & 3 == 3 ? 4 : 2;
  }
  return out;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('emits SystemVerilog', () async {
    final rig = _Rig(_Prog(), lineBytes: 8);
    await rig.start();
    await rig.stop();
    final sv = SynthBuilder(rig.dut, SystemVerilogSynthesizer())
        .synthesisResults
        .expand((r) => r.toSynthFileContents())
        .map((r) => r.contents)
        .join("\n");
    expect(sv, contains('module InOrderIfStage'));
    expect(sv, contains('CompressedFetchBuffer'));
  });

  for (final lat in [1, 3]) {
    test('straight mixed run is in order at latency $lat', () async {
      final prog = _Prog();
      final s = _straight();
      prog.run(0, s);
      final rig = _Rig(prog, latency: (_) => lat);
      await rig.start();
      try {
        await rig.run(80);
        final exp = _expected(0, s);
        expect(rig.got.length, greaterThanOrEqualTo(exp.length));
        for (var i = 0; i < exp.length; i++) {
          expect((rig.got[i].pc, rig.got[i].instr), exp[i], reason: 'i=$i');
          expect(rig.got[i].compressed, s[i] & 3 != 3);
          expect(rig.got[i].predTaken, isFalse);
          expect(rig.got[i].fault, isFalse);
        }
        expect(rig.got[3].pc, 6, reason: 'word-straddling addi');
      } finally {
        await rig.stop();
      }
    });
  }

  for (final (name, s) in [
    ('mixed', [..._straight(), ..._straight()]),
    ('32-bit', [for (var i = 0; i < 24; i++) _addi(i + 1, i)]),
  ]) {
    test('one $name instruction per cycle at latency 1', () async {
      final prog = _Prog();
      prog.run(0, s);
      final rig = _Rig(prog);
      await rig.start();
      try {
        await rig.run(60);
        final first = rig.got.first.cycle;
        for (var i = 0; i < s.length; i++) {
          expect(rig.got[i].cycle, first + i, reason: 'gap before $i');
        }
      } finally {
        await rig.stop();
      }
    });
  }

  test('backward beq predicts taken', () async {
    final prog = _Prog();
    prog.run(0x40, [_cli(10, 1), _addi(11, 2)]);
    // 0x46 straddles a word. It branches back to 0x40.
    prog.put(0x46, _beq(-6));
    final rig = _Rig(prog, startPc: 0x40, latency: (_) => 3);
    await rig.start();
    try {
      await rig.run(40);
      expect(rig.pcs.take(5), [0x40, 0x42, 0x46, 0x40, 0x42]);
      final b = rig.got[2];
      expect(b.predTaken, isTrue);
      expect(b.predTarget, 0x40);
    } finally {
      await rig.stop();
    }
  });

  test('forward beq is not predicted', () async {
    final prog = _Prog();
    prog.run(0x80, [_beq(0x40), _cli(12, 3), _cli(13, 4)]);
    final rig = _Rig(prog, startPc: 0x80);
    await rig.start();
    try {
      await rig.run(20);
      expect(rig.pcs.take(3), [0x80, 0x84, 0x86]);
      expect(rig.got[0].predTaken, isFalse);
      expect(rig.got[0].predTarget, 0xc0);
    } finally {
      await rig.stop();
    }
  });

  test('backward c.beqz predicts taken', () async {
    final prog = _Prog();
    prog.run(0x20, [_cli(10, 1), _cbeqz(1, -2)]);
    final rig = _Rig(prog, startPc: 0x20);
    await rig.start();
    try {
      await rig.run(20);
      expect(rig.pcs.take(4), [0x20, 0x22, 0x20, 0x22]);
      expect(rig.got[2].cycle - rig.got[1].cycle - 1, 2, reason: "bubbles");
      expect(rig.got[1].predTaken, isTrue);
      expect(rig.got[1].predTarget, 0x20);
    } finally {
      await rig.stop();
    }
  });

  test('jal and c.j redirect at predecode, jalr and c.jr do not', () async {
    final prog = _Prog();
    prog.run(0x0, [_cli(10, 1), _jal(1, 0x100)]);
    prog.run(0x102, [_cj(0x40)]);
    prog.run(0x142, [_jalr(0, 1), _cli(11, 2), _cjr, _cli(12, 3)]);
    final rig = _Rig(prog, latency: (_) => 3);
    await rig.start();
    try {
      await rig.run(60);
      expect(rig.pcs.take(6), [0x0, 0x2, 0x102, 0x142, 0x146, 0x148]);
      expect(rig.got[1].predTaken, isTrue);
      expect(rig.got[1].predTarget, 0x102);
      expect(rig.got[2].predTaken, isTrue);
      expect(rig.got[2].predTarget, 0x142);
      expect(rig.got[3].predTaken, isFalse);
      expect(rig.got[5].predTaken, isFalse);
    } finally {
      await rig.stop();
    }
  });

  test('redirect drops queued words and resumes at redirectPc', () async {
    final prog = _Prog();
    prog.run(0, _straight());
    prog.run(0x206, [_addi(5, 1), _cli(6, 2), _addi(7, 3)]);
    final rig = _Rig(prog);
    await rig.start();
    try {
      await rig.run(8);
      final before = rig.got.length;
      expect(before, greaterThan(1));
      await rig.run(1, (_, c) {
        c.redirect = true;
        c.redirectPc = 0x206;
      });
      expect(rig.got.length, before, reason: 'nothing goes into ID');
      await rig.run(20);
      expect(rig.pcs.skip(before).take(3), [0x206, 0x20a, 0x20c]);
    } finally {
      await rig.stop();
    }
  });

  test('redirect during a long miss drops the stale response', () async {
    final prog = _Prog();
    prog.run(0, _straight());
    prog.run(0x300, [_cli(5, 1), _cli(6, 2)]);
    final rig = _Rig(prog, latency: (a) => a == 0x10 ? 20 : 1);
    await rig.start();
    try {
      var redirected = false;
      await rig.run(60, (cyc, c) {
        if (!redirected && rig.busy && rig.capAddr == 0x10) {
          redirected = true;
          c.redirect = true;
          c.redirectPc = 0x300;
        }
      });
      expect(redirected, isTrue);
      final pcs = rig.pcs;
      final i = pcs.indexOf(0x300);
      expect(i, greaterThan(0));
      expect(pcs.sublist(0, i).every((p) => p < 0x10), isTrue);
      expect(pcs.where((p) => p >= 0x10 && p < 0x18), isEmpty);
      expect(pcs.sublist(i, i + 2), [0x300, 0x302]);
    } finally {
      await rig.stop();
    }
  });

  test('trapTake beats redirectGo in the same cycle', () async {
    final prog = _Prog();
    prog.run(0, _straight());
    prog.run(0x400, [_cli(5, 1)]);
    prog.run(0x500, [_cli(6, 2)]);
    final rig = _Rig(prog);
    await rig.start();
    try {
      await rig.run(6);
      final before = rig.got.length;
      await rig.run(1, (_, c) {
        c.redirect = true;
        c.redirectPc = 0x400;
        c.trap = true;
        c.trapPc = 0x500;
      });
      await rig.run(15);
      expect(rig.pcs[before], 0x500);
      expect(rig.pcs, isNot(contains(0x400)));
    } finally {
      await rig.stop();
    }
  });

  for (final lat in [1, 3]) {
    test('pcHold keeps the pc with no duplicate or drop, lat $lat', () async {
      final prog = _Prog();
      final s = [..._straight(), ..._straight()];
      prog.run(0, s);
      final rig = _Rig(prog, latency: (_) => lat);
      await rig.start();
      try {
        int? held;
        await rig.run(160, (cyc, c) {
          c.hold = cyc % 7 < 3 || (cyc > 40 && cyc < 52);
          if (c.hold) {
            final pc = rig.dut.pc.value.toInt();
            if (rig.dut.valid.value.toBool()) {
              if (held != null) expect(pc, held, reason: 'pc moved in hold');
              held = pc;
            }
          } else {
            held = null;
          }
        });
        expect([
          for (final g in rig.got.take(s.length)) (g.pc, g.instr),
        ], _expected(0, s));
      } finally {
        await rig.stop();
      }
    });
  }

  test('pcHold on a predicted branch delivers it once', () async {
    final prog = _Prog();
    prog.run(0x40, [_cli(10, 1), _beq(-2), _cli(11, 2)]);
    final rig = _Rig(prog, startPc: 0x40);
    await rig.start();
    try {
      await rig.run(30, (cyc, c) {
        final atBranch =
            rig.dut.valid.value.toBool() && rig.dut.pc.value.toInt() == 0x42;
        c.hold = atBranch && cyc < 12;
      });
      expect(rig.pcs.take(5), [0x40, 0x42, 0x40, 0x42, 0x40]);
    } finally {
      await rig.stop();
    }
  });

  test('32-bit instruction across a line boundary with a miss', () async {
    final prog = _Prog();
    prog.run(0x8, [_cli(10, 1), _cli(11, 2), _cli(12, 3)]);
    prog.put(0xe, _addi(13, 4));
    prog.run(0x12, [_cli(14, 5), _addi(15, 6)]);
    for (final line in [16, 8]) {
      await Simulator.reset();
      final rig = _Rig(
        prog,
        startPc: 0x8,
        lineBytes: line,
        latency: (a) => a == 0x10 ? 20 : 1,
      );
      await rig.start();
      try {
        await rig.run(60);
        expect(rig.pcs.take(6), [0x8, 0xa, 0xc, 0xe, 0x12, 0x14]);
        expect(rig.got[3].instr, _addi(13, 4));
      } finally {
        await rig.stop();
      }
    }
  });

  test('page fault is a tagged instruction, once, then fetch stops', () async {
    final prog = _Prog();
    prog.run(0, [_cli(10, 1), _cli(11, 2), _cli(12, 3), _cli(13, 4)]);
    prog.run(0x600, [_cli(5, 1)]);
    final rig = _Rig(prog, pageFault: {0x8});
    await rig.start();
    try {
      await rig.run(30);
      expect(rig.pcs, [0, 2, 4, 6, 8]);
      final f = rig.got.last;
      expect(f.fault, isTrue);
      expect(f.accessFault, isFalse);
      expect(f.tval, 8);
      expect(f.predTaken, isFalse);
      final reqs = rig.requests.length;
      await rig.run(20);
      expect(rig.requests.length, reqs, reason: 'no fetch after a fault');
      await rig.run(1, (_, c) {
        c.trap = true;
        c.trapPc = 0x600;
      });
      await rig.run(10);
      final after = rig.got.skipWhile((g) => !g.fault).skip(1).toList();
      expect(after.first.pc, 0x600);
      expect(after.first.fault, isFalse);
    } finally {
      await rig.stop();
    }
  });

  test('access fault on the upper half of a straddle', () async {
    final prog = _Prog();
    prog.run(0, [_cli(10, 1), _cli(11, 2), _cli(12, 3)]);
    prog.put(6, _addi(13, 4));
    final rig = _Rig(prog, accessFault: {0x8}, latency: (_) => 3);
    await rig.start();
    try {
      await rig.run(40);
      expect(rig.pcs, [0, 2, 4, 6]);
      final f = rig.got.last;
      expect(f.fault, isTrue);
      expect(f.accessFault, isTrue);
      expect(f.tval, 8);
    } finally {
      await rig.stop();
    }
  });

  test('redirectGo beats a predicted-taken head', () async {
    final prog = _Prog();
    prog.run(0x40, [_cli(10, 1), _beq(-2), _cli(11, 2)]);
    prog.run(0x800, [_cli(5, 1), _cli(6, 2)]);
    final rig = _Rig(prog, startPc: 0x40);
    await rig.start();
    try {
      var fired = false;
      await rig.run(30, (_, c) {
        final d = rig.dut;
        if (!fired &&
            d.valid.value.toBool() &&
            d.pc.value.toInt() == 0x42 &&
            d.predTaken.value.toBool()) {
          fired = true;
          c.redirect = true;
          c.redirectPc = 0x800;
        }
      });
      expect(fired, isTrue);
      expect(rig.pcs.take(3), [0x40, 0x800, 0x802]);
    } finally {
      await rig.stop();
    }
  });

  for (final lat in [1, 3]) {
    test('redirect in the response cycle, lat $lat', () async {
      final prog = _Prog();
      prog.run(0, [..._straight(), ..._straight()]);
      prog.run(0x900, [_cli(5, 1), _addi(6, 2), _cli(7, 3)]);
      final rig = _Rig(prog, latency: (_) => lat);
      await rig.start();
      try {
        var at = -1;
        await rig.run(40, (cyc, c) {
          if (at < 0 && cyc > 6 && rig.doneNow) {
            at = rig.got.length;
            c.redirect = true;
            c.redirectPc = 0x900;
          }
        });
        expect(at, greaterThan(0));
        expect(rig.pcs.skip(at).take(3), [0x900, 0x902, 0x906]);
      } finally {
        await rig.stop();
      }
    });
  }

  test('c.jalr is never predicted', () async {
    final prog = _Prog();
    prog.run(0x10, [_cli(10, 1), _cjalr, _cli(11, 2)]);
    final rig = _Rig(prog, startPc: 0x10);
    await rig.start();
    try {
      await rig.run(20);
      expect(rig.pcs.take(3), [0x10, 0x12, 0x14]);
      expect(rig.got[1].predTaken, isFalse);
      expect(rig.got[1].compressed, isTrue);
    } finally {
      await rig.stop();
    }
  });

  test('a fault under pcHold goes to ID once', () async {
    final prog = _Prog();
    prog.run(0, [_cli(10, 1), _cli(11, 2), _cli(12, 3), _cli(13, 4)]);
    final rig = _Rig(prog, pageFault: {0x8}, latency: (_) => 3);
    await rig.start();
    try {
      var held = 0;
      await rig.run(50, (_, c) {
        final d = rig.dut;
        if (held < 6 && d.valid.value.toBool() && d.fetchFault.value.toBool()) {
          held++;
          c.hold = true;
        }
      });
      expect(held, 6);
      expect(rig.pcs, [0, 2, 4, 6, 8]);
      expect(rig.got.last.fault, isTrue);
      expect(rig.got.last.tval, 8);
    } finally {
      await rig.stop();
    }
  });

  // A redirect at every cycle offset, so it lands on an idle port, a request
  // in flight and a response cycle.
  for (final (lat, span) in [(1, 14), (3, 16), (20, 30)]) {
    test('no stale instruction after a redirect, lat $lat', () async {
      final prog = _Prog();
      final s = [..._straight(), ..._straight()];
      prog.run(0, s);
      final t = [_cli(5, 1), _cli(6, 2), _cli(7, 3), _addi(8, 4), _cli(9, 5)];
      prog.run(0x700, t);
      final exp = _expected(0, s);
      var inDone = 0, inFlight = 0;
      final gaps = <int>[];
      for (var off = 0; off < span; off++) {
        await Simulator.reset();
        final rig = _Rig(prog, latency: (a) => a == 0x8 ? lat : 1);
        await rig.start();
        try {
          var at = -1, atCycle = -1;
          await rig.run(off + 3 * lat + 30, (cyc, c) {
            if (cyc == off + 2) {
              at = rig.got.length;
              atCycle = cyc;
              if (rig.doneNow) inDone++;
              if (rig.port.en.value.toBool() && !rig.doneNow) inFlight++;
              c.redirect = true;
              c.redirectPc = 0x700;
            }
          });
          expect(at, greaterThanOrEqualTo(0));
          for (var i = 0; i < at; i++) {
            expect(
              (rig.got[i].pc, rig.got[i].instr),
              exp[i],
              reason: 'off=$off',
            );
          }
          expect(
            [for (final g in rig.got.skip(at).take(t.length)) (g.pc, g.instr)],
            _expected(0x700, t),
            reason: 'off=$off',
          );
          gaps.add(rig.got[at].cycle - atCycle - 1);
        } finally {
          await rig.stop();
        }
      }
      expect(inDone, greaterThan(0), reason: 'no redirect in a done cycle');
      expect(inFlight, greaterThan(0), reason: 'no redirect in flight');
      print('lat $lat redirect bubbles: $gaps');
      if (lat == 1) {
        expect(gaps.reduce((a, b) => a < b ? a : b), 2);
        expect(gaps.every((g) => g <= 3), isTrue);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }

  test('bad parameters throw ArgumentError', () {
    InOrderIfStage make(DataPortInterface p, {int depth = 4, int? line}) =>
        InOrderIfStage(
          Logic(),
          Logic(),
          Const(0, width: 64),
          p,
          redirectGo: Logic(),
          redirectPc: Logic(width: 64),
          trapTake: Logic(),
          trapPc: Logic(width: 64),
          pcHold: Logic(),
          fault: Logic(),
          accessFault: Logic(),
          queueDepth: depth,
          cacheLineBytes: line,
        );
    Matcher names(String n) =>
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', n));
    expect(
      () => make(DataPortInterface(64, 64), depth: 3),
      names('queueDepth'),
    );
    expect(
      () => make(DataPortInterface(64, 64), depth: 1),
      names('queueDepth'),
    );
    expect(
      () => make(DataPortInterface(64, 64), line: 12),
      names('cacheLineBytes'),
    );
    expect(
      () => make(DataPortInterface(64, 64), line: 4),
      names('cacheLineBytes'),
    );
    expect(() => make(DataPortInterface(16, 64)), names('fetchPort'));
    expect(() => make(DataPortInterface(64, 32)), names('fetchPort'));
  });
}
