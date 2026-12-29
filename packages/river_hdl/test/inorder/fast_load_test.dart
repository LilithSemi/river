import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// A load hit in the data cache takes one cycle in MEM.
void main() {
  const slow = Timeout(Duration(hours: 1));

  Future<double> pair({required bool use, int stride = 0}) async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 32; i++) {
        p.emit(load(stride * (i % 4), 10, 3, 5)); // ld x5, off(x10)
        p.emit(use ? rtype(0, 5, 5, 0, 6) : rtype(0, 7, 7, 0, 6));
      }
    });
    for (var i = 0; i < 4; i++) {
      b.p.dword(fiveDataBase + stride * i, 21);
    }
    final r = await runFive(
      b.p,
      b.end,
      init: {Register.x10: fiveDataBase, Register.x7: 4},
      expect: {Register.x5: 21, Register.x6: use ? 42 : 8},
    );
    return cpiOf(r, 16, 48) * 2;
  }

  test('a load hit and an independent add take two cycles', () async {
    final c = await pair(use: false);
    print('ld + independent add: $c cycles');
    expect(c, lessThanOrEqualTo(2.1));
  }, timeout: slow);

  test('a load hit then a use costs one bubble', () async {
    final noUse = await pair(use: false);
    final withUse = await pair(use: true);
    print('ld + dependent add: $withUse cycles');
    expect(withUse - noUse, closeTo(1, 0.1));
  }, timeout: slow);

  test('loads to other words of the same page take two cycles each', () async {
    final b = twiceBlock((p) {
      for (var i = 0; i < 32; i++) {
        p.emit(load(8 * (i % 8), 10, 3, 11 + (i % 8)));
      }
    });
    for (var i = 0; i < 8; i++) {
      b.p.dword(fiveDataBase + 8 * i, 0x100 + i);
    }
    final r = await runFive(b.p, b.end, init: {Register.x10: fiveDataBase});
    final c = cpiOf(r, 8, 24);
    print('back to back loads: $c cycles each');
    expect(c, lessThanOrEqualTo(2.1));
    for (var i = 0; i < 8; i++) {
      expect(regOf(r.core, 11 + i), 0x100 + i);
    }
  }, timeout: slow);

  // The store holds the bus for its drain while the next loads are in MEM.
  for (final (what, first) in [
    ('an uncached load', load(0, 25, 3, 5)), // ld x5, 0(x25)
    ('a store', store(128, 25, 10, 3)), // sd x25, 128(x10)
  ]) {
    test('loads after $what take two cycles each', () async {
      final b = twiceBlock((p) {
        p.emit(first);
        for (var i = 0; i < 32; i++) {
          p.emit(load(8 * (i % 8), 10, 3, 11 + (i % 8)));
        }
      });
      for (var i = 0; i < 8; i++) {
        b.p.dword(fiveDataBase + 8 * i, 0x100 + i);
      }
      b.p.dword(0x10008, 0x55);
      final r = await runFive(
        b.p,
        b.end,
        init: {Register.x10: fiveDataBase, Register.x25: 0x10008},
      );
      final c = cpiOf(r, 2, 26);
      print('loads after $what: $c cycles each');
      expect(c, lessThanOrEqualTo(2.1));
      for (var i = 0; i < 8; i++) {
        expect(regOf(r.core, 11 + i), 0x100 + i);
      }
    }, timeout: slow);
  }

  for (final (beat, offset) in [('first', 0), ('last', 24)]) {
    test(
      'a bus error on the $beat beat of a load fill is an access fault',
      () => _fillError(fiveDataBase + offset),
      timeout: slow,
    );
  }

  test('a load outside the cached region takes the old path', () async {
    final p = FiveProg();
    p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10)
    p.emit(rtype(0, 5, 5, 0, 6)); // add x6, x5, x5
    final end = p.emit(nop);
    p.dword(0x10008, 0x55);
    await runFive(
      p,
      end,
      init: {Register.x10: 0x10008},
      expect: {Register.x5: 0x55, Register.x6: 0xAA},
    );
  }, timeout: slow);

  test('a load after a store to the same word gets the stored value', () async {
    final p = FiveProg();
    p.emit(load(0, 10, 3, 5)); // ld x5, 0(x10), fills the line
    p.emit(store(0, 6, 10, 3)); // sd x6, 0(x10)
    p.emit(load(0, 10, 3, 7)); // ld x7, 0(x10)
    p.emit(load(0, 10, 2, 8)); // lw x8, 0(x10)
    final end = p.emit(nop);
    p.dword(fiveDataBase, 1);
    await runFive(
      p,
      end,
      init: {Register.x10: fiveDataBase, Register.x6: 0x1122334455667788},
      expect: {
        Register.x5: 1,
        Register.x7: 0x1122334455667788,
        Register.x8: 0x55667788,
      },
    );
  }, timeout: slow);

  test('registers match rc1-f for a mixed load program', () async {
    final p = FiveProg();
    // The base is x25, so the loads to x5 to x10 do not change it.
    for (var i = 0; i < 6; i++) {
      p.emit(load(i * 8, 25, 3, 5 + i)); // ld x(5+i), 8i(x25)
      p.emit(rtype(0, 5 + i, 20, 0, 20)); // add x20, x20, x(5+i)
      p.emit(store(64 + i * 8, 20, 25, 3)); // sd x20, 64+8i(x25)
      p.emit(load(64 + i * 8, 25, 0, 21)); // lb x21, 64+8i(x25)
      p.emit(rtype(0, 21, 22, 0, 22)); // add x22, x22, x21
    }
    final end = p.emit(nop);
    for (var i = 0; i < 6; i++) {
      p.dword(fiveDataBase + i * 8, 0x81 * (i + 1));
    }
    final regs = <String, List<int>>{};
    for (final (n, cfg) in [('five', fiveConfig()), ('rc1-f', rc1fConfig())]) {
      final r = await runFive(
        p,
        end,
        config: cfg,
        init: {Register.x25: fiveDataBase},
      );
      regs[n] = [for (var i = 5; i < 23; i++) regOf(r.core, i)];
    }
    expect(regs['five'], regs['rc1-f']);
  }, timeout: slow);
}

// A load at fiveDataBase misses, and the bus gives an error for the fill beat
// at [errorAddr]. The handler reads the trap CSRs, then loads from another
// line, so the fast port must work after the error.
Future<void> _fillError(int errorAddr) async {
  await Simulator.reset();
  const handler = 0x400;
  const faultPc = 0x10;
  final image = <int, int>{
    0x00: lui(fiveDataBase >> 12, 10),
    0x04: iimm(0x55, 0, 0, 11), // addi x11, x0, 0x55
    0x08: iimm(handler, 0, 0, 1), // addi x1, x0, handler
    0x0c: csr(0x305, 1, 1, 0), // csrw mtvec, x1
    faultPc: load(0, 10, 3, 11), // ld x11, 0(x10)
    0x14: iimm(0x77, 0, 0, 19), // addi x19, x0, 0x77
    0x18: jal(0, 0),
    handler: csr(0x342, 0, 2, 5), // csrr x5, mcause
    handler + 0x04: csr(0x341, 0, 2, 6), // csrr x6, mepc
    handler + 0x08: csr(0x343, 0, 2, 7), // csrr x7, mtval
    handler + 0x0c: load(64, 10, 3, 12), // ld x12, 64(x10)
    handler + 0x10: load(72, 10, 3, 13), // ld x13, 72(x10)
    handler + 0x14: iimm(0x66, 0, 0, 18), // addi x18, x0, 0x66
    handler + 0x18: jal(0, 0),
  };
  final dwords = <int, int>{
    fiveDataBase: 0xdead,
    fiveDataBase + 64: 0x1111,
    fiveDataBase + 72: 0x2222,
  };
  for (final a in image.keys.map((a) => a & ~7).toSet()) {
    dwords[a] = (image[a] ?? nop) | ((image[a + 4] ?? nop) << 32);
  }

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic()..inject(1);
  final core = RiverCore(
    fiveConfig(),
    busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, useErr: true),
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  final active = core.output('dataBus_CYC') & core.output('dataBus_STB');
  final addr = core.output('dataBus_ADR');
  final bad = addr.eq(errorAddr) & ~core.output('dataBus_WE');
  final response = Logic();
  Sequential(clk, [
    If(reset, then: [response < 0], orElse: [response < active & ~response]),
  ]);
  core.input('dataBus_ACK').srcConnection! <= response & ~bad;
  core.input('dataBus_ERR').srcConnection! <= response & bad;
  Logic data = Const(0, width: 64);
  for (final MapEntry(:key, :value) in dwords.entries) {
    final word = Const(BigInt.from(value).toUnsigned(64), width: 64);
    data = mux(addr.eq(key), word, data);
  }
  core.input('dataBus_DAT_MISO').srcConnection! <= data;
  await core.build();

  Module? l1;
  void find(Module m) {
    if (m.definitionName == 'RiverPhysicalL1') l1 = m;
    m.subModules.forEach(find);
  }

  find(core);
  final loadError = l1!.output('load_error');

  Simulator.setMaxSimTime(200000);
  unawaited(Simulator.run());
  try {
    await clk.nextNegedge;
    reset.inject(0);
    var fastErrors = 0;
    var done = false;
    for (var i = 0; i < 4000 && !done; i++) {
      await clk.nextNegedge;
      final e = loadError.value;
      if (e.isValid && e.toBool()) fastErrors++;
      done = regOf(core, 18) == 0x66;
    }
    expect(done, isTrue, reason: 'the handler did not end');
    expect(fastErrors, 1, reason: 'the fast port gives the error');
    expect(regOf(core, 5), 5, reason: 'mcause');
    expect(regOf(core, 6), faultPc, reason: 'mepc');
    expect(regOf(core, 7), fiveDataBase, reason: 'mtval');
    expect(regOf(core, 11), 0x55, reason: 'a load that faults keeps rd');
    expect(
      regOf(core, 19),
      0,
      reason: 'the op after the fault must not retire',
    );
    expect(regOf(core, 12), 0x1111);
    expect(regOf(core, 13), 0x2222);
  } finally {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
  }
}
