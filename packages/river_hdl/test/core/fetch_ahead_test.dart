import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// A lockstep fetch unit with fetchAhead against a memory model that counts
/// reads. Each case steps the unit one instruction at a time, as the core does.
class _Rig {
  _Rig(this.latency);

  final int latency;
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic()..inject(1);
  final enable = Logic()..inject(0);
  final flush = Logic()..inject(0);
  final fault = Logic()..inject(0);
  final pc = Logic(width: 64)..inject(0);
  final port = DataPortInterface(64, 64);
  final bytes = <int, int>{};
  final faulting = <int>{};
  final reads = <int>[];
  late final FetchUnit fetch;

  int word(int addr) {
    var v = BigInt.zero;
    for (var i = 7; i >= 0; i--) {
      v = (v << 8) | BigInt.from(bytes[addr + i] ?? 0);
    }
    return v.toSigned(64).toInt();
  }

  /// Puts [sizes] instructions at [addr]. Instruction i carries [tag] + i.
  List<({int pc, int instr, bool compressed})> program(
    int addr,
    List<int> sizes, {
    int tag = 0,
  }) {
    final out = <({int pc, int instr, bool compressed})>[];
    var a = addr;
    for (var i = 0; i < sizes.length; i++) {
      final n = tag + i;
      final instr = sizes[i] == 2
          ? ((n << 2) | 1) & 0xFFFF
          : ((n << 20) | 0x13);
      for (var b = 0; b < sizes[i]; b++) {
        bytes[a + b] = (instr >> (8 * b)) & 0xFF;
      }
      out.add((pc: a, instr: instr, compressed: sizes[i] == 2));
      a += sizes[i];
    }
    return out;
  }

  Future<void> start() async {
    port.done.inject(0);
    port.valid.inject(0);
    port.data.inject(0);
    fetch = FetchUnit(
      clk,
      reset,
      enable,
      pc,
      port,
      hasCompressed: true,
      fetchAhead: true,
      flush: flush,
      fault: fault,
    );
    await fetch.build();
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    unawaited(_memory());
    await clk.nextNegedge;
    reset.inject(0);
  }

  Future<void> _memory() async {
    var held = 0;
    var addr = -1;
    while (true) {
      await clk.nextNegedge;
      port.done.inject(0);
      port.valid.inject(0);
      fault.inject(0);
      final en = port.en.value.isValid && port.en.value.toBool();
      if (!en) {
        held = 0;
        continue;
      }
      final a = port.addr.value.toInt();
      held = a == addr ? held + 1 : 1;
      addr = a;
      if (held < latency) continue;
      reads.add(a);
      final bad = faulting.contains(a);
      port.data.inject(word(a));
      port.valid.inject(bad ? 0 : 1);
      fault.inject(bad ? 1 : 0);
      port.done.inject(1);
      held = 0;
      addr = -1;
    }
  }

  /// Fetches the instruction at [at], holds it [hold] cycles, then retires it.
  Future<({int instr, int pc, bool compressed, bool fault})> step(
    int at, {
    int hold = 3,
    bool flushAtEnd = false,
  }) async {
    pc.inject(at);
    await clk.nextNegedge;
    enable.inject(1);
    for (var i = 0; ; i++) {
      await clk.nextNegedge;
      if (fetch.done.value.toBool()) break;
      if (i > 200) fail('no delivery for pc $at');
    }
    final r = (
      instr: fetch.result.value.toInt(),
      pc: fetch.pcOut.value.toInt(),
      compressed: fetch.compressed.value.toBool(),
      fault: fetch.fetchFault.value.toBool(),
    );
    for (var i = 0; i < hold; i++) {
      await clk.nextNegedge;
      expect(fetch.done.value.toBool(), isTrue);
      expect(fetch.result.value.toInt(), r.instr);
    }
    if (flushAtEnd) flush.inject(1);
    await clk.nextNegedge;
    flush.inject(0);
    enable.inject(0);
    return r;
  }

  Future<void> stop() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  }
}

void main() {
  tearDown(Simulator.reset);

  for (final latency in [1, 2, 6]) {
    for (final hold in [0, 1, 4, 12]) {
      test('a mixed stream is exact, latency $latency hold $hold', () async {
        final rig = _Rig(latency);
        final sizes = [4, 2, 4, 4, 2, 2, 4, 2, 4, 4, 4, 2, 4, 2, 2, 2, 4, 4];
        final prog = rig.program(0x1000, sizes);
        await rig.start();
        try {
          for (final want in prog) {
            final got = await rig.step(want.pc, hold: hold);
            expect(got.pc, want.pc);
            expect(got.instr, want.instr, reason: 'pc ${want.pc}');
            expect(got.compressed, want.compressed);
            expect(got.fault, isFalse);
          }
          // 58 bytes are 8 words. No word is read two times.
          expect(rig.reads.toSet().length, rig.reads.length);
          expect(rig.reads.length, lessThanOrEqualTo(9));
        } finally {
          await rig.stop();
        }
      });
    }
  }

  test('a jump away and back still delivers the right words', () async {
    final rig = _Rig(2);
    final a = rig.program(0x2000, [4, 4, 2, 4, 2, 4]);
    final b = rig.program(0x8000, [2, 4, 4, 4], tag: 100);
    await rig.start();
    try {
      for (final want in [a[0], a[1], b[0], b[1], a[2], a[3], b[3], a[5]]) {
        final got = await rig.step(want.pc);
        expect(got.pc, want.pc);
        expect(got.instr, want.instr);
      }
    } finally {
      await rig.stop();
    }
  });

  test('a flush makes the next fetch read memory again', () async {
    final rig = _Rig(2);
    final old = rig.program(0x3000, [4, 4, 4, 4]);
    await rig.start();
    try {
      expect((await rig.step(old[0].pc, hold: 10)).instr, old[0].instr);
      final fresh = rig.program(0x3000, [4, 4, 4, 4], tag: 500);
      expect(
        (await rig.step(old[1].pc, hold: 10, flushAtEnd: true)).instr,
        old[1].instr,
      );
      expect((await rig.step(fresh[2].pc)).instr, fresh[2].instr);
      expect((await rig.step(fresh[3].pc)).instr, fresh[3].instr);
      expect((await rig.step(fresh[0].pc)).instr, fresh[0].instr);
    } finally {
      await rig.stop();
    }
  });

  test('a failed read ahead is silent until the PC gets there', () async {
    final rig = _Rig(2);
    final prog = rig.program(0x4000, [4, 4, 4, 4]);
    rig.faulting.add(0x4008);
    await rig.start();
    try {
      for (final want in prog.take(2)) {
        final got = await rig.step(want.pc, hold: 10);
        expect(got.instr, want.instr);
        expect(got.fault, isFalse);
      }
      final got = await rig.step(prog[2].pc);
      expect(got.fault, isTrue);
      expect(got.pc, prog[2].pc);
    } finally {
      await rig.stop();
    }
  });

  for (final latency in [1, 2, 6]) {
    for (final hold in [0, 1, 4, 12]) {
      test(
        'an instruction across a page edge, latency $latency hold $hold',
        () async {
          final rig = _Rig(latency);
          final prog = rig.program(0x4ff4, [4, 4, 2, 4, 2, 4, 4]);
          expect(prog[3].pc, 0x4ffe);
          await rig.start();
          try {
            for (var pass = 0; pass < 3; pass++) {
              for (final want in prog) {
                final got = await rig.step(want.pc, hold: hold);
                expect(got.pc, want.pc);
                expect(got.instr, want.instr, reason: 'pc ${want.pc}');
                expect(got.fault, isFalse);
              }
            }
          } finally {
            await rig.stop();
          }
        },
      );
    }
  }

  for (final latency in [1, 2, 6]) {
    for (final hold in [0, 1, 4, 12]) {
      test('a flush on an instruction across two words, latency $latency '
          'hold $hold', () async {
        final rig = _Rig(latency);
        final prog = rig.program(0x5000, [4, 2, 4, 4, 2, 4]);
        expect(prog[2].pc, 0x5006);
        await rig.start();
        try {
          await rig.step(prog[0].pc, hold: hold);
          await rig.step(prog[1].pc, hold: hold);
          final across = await rig.step(
            prog[2].pc,
            hold: hold,
            flushAtEnd: true,
          );
          expect(across.instr, prog[2].instr);
          for (final want in prog.skip(3)) {
            final got = await rig.step(want.pc, hold: hold);
            expect(got.pc, want.pc);
            expect(got.instr, want.instr, reason: 'pc ${want.pc}');
          }
          expect(rig.reads, isNot(contains(0)));
        } finally {
          await rig.stop();
        }
      });
    }
  }

  test('the read ahead stays inside the page', () async {
    final rig = _Rig(1);
    final prog = rig.program(0x4ff8, [4, 4, 4]);
    await rig.start();
    try {
      await rig.step(prog[0].pc, hold: 10);
      await rig.step(prog[1].pc, hold: 10);
      expect(rig.reads, [0x4ff8]);
      expect((await rig.step(prog[2].pc)).instr, prog[2].instr);
      expect(rig.reads.take(2), [0x4ff8, 0x5000]);
    } finally {
      await rig.stop();
    }
  });
}
