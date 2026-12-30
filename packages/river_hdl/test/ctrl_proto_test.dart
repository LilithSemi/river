import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _base = 0x10010000;

var _running = false;

// TCK and clk have unrelated periods, so each byte crosses a real CDC path.
const _clkPeriod = 6;

// A clock of an even [period] with its first rising edge at
// [offset] + [period] / 2.
Logic _clock(int period, int offset) {
  final c = Logic(name: 'tck_gen');
  c.put(0);
  void edge(int t, int v) => Simulator.registerAction(t, () {
    c.put(v);
    edge(t + period ~/ 2, 1 - v);
  });
  edge(offset + period ~/ 2, 1);
  return c;
}

class _Harness {
  final RiverCtrlProto dut;
  final Logic clk;
  final Logic tck;
  final int tckPeriod;
  final Logic reset = Logic(name: 'reset_drv');
  final Logic por = Logic(name: 'por_drv');
  final Map<String, Logic> _bus = {};
  final Map<String, Logic> _jtag = {};

  _Harness(this.dut, this.clk, this.tck, this.tckPeriod) {
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= reset;
    dut.input('por').srcConnection! <= por;
    dut.input('bscan_tck').srcConnection! <= tck;
    for (final p in ['tdi', 'sel', 'shift', 'capture', 'update']) {
      final l = Logic(name: 'drv_$p');
      dut.input('bscan_$p').srcConnection! <= l;
      _jtag[p] = l;
    }
    for (final e in dut.inputs.entries) {
      if (!e.key.startsWith('bus_')) continue;
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      dut.input(e.key).srcConnection! <= l;
      _bus[e.key.substring(4)] = l;
    }
  }

  int get _wordBytes => dut.bus.dataIn.width ~/ 8;

  static Future<_Harness> start({
    int tckPeriod = 14,
    int tckOffset = 0,
    int dataWidth = 32,
    int? chipId,
  }) async {
    final dut = RiverCtrlProto(
      chipId: chipId,
      baseAddress: _base,
      socName: 'delta-v1',
      coreType: 1,
      hartCount: 1,
      fabricKind: HarborFabricKind.wishbone,
      busAddressWidth: 32,
      busDataWidth: dataWidth,
    );
    final h = _Harness(
      dut,
      SimpleClockGenerator(_clkPeriod).clk,
      _clock(tckPeriod, tckOffset),
      tckPeriod,
    );
    await dut.build();
    for (final l in [...h._bus.values, ...h._jtag.values]) {
      l.inject(0);
    }
    h.reset.inject(1);
    h.por.inject(1);
    Simulator.setMaxSimTime(100000000);
    unawaited(Simulator.run());
    _running = true;
    await h.cycles(10);
    h.reset.inject(0);
    h.por.inject(0);
    await h.settle();
    return h;
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  // Long enough for the reset release and for a byte to cross both ways.
  Future<void> settle() => cycles(4 * tckPeriod ~/ _clkPeriod + 12);

  Future<void> pulse(Logic l) async {
    await clk.nextPosedge;
    l.inject(1);
    await cycles(3);
    l.inject(0);
    await settle();
  }

  // One 32-bit access in the lane of [addr] on a bus of any width.
  Future<int> _access(int addr, int data, bool write) async {
    final lane = addr % _wordBytes;
    await clk.nextPosedge;
    _bus['ADR']!.inject(_base + addr - lane);
    _bus['DAT_MOSI']!.inject(BigInt.from(data) << (8 * lane));
    _bus['SEL']!.inject(0xF << lane);
    _bus['WE']!.inject(write ? 1 : 0);
    _bus['CYC']!.inject(1);
    _bus['STB']!.inject(1);
    for (var i = 0; i < 100; i++) {
      await clk.nextNegedge;
      if (dut.output('bus_ACK').value.toBool()) {
        final v = dut.output('bus_DAT_MISO').value;
        await clk.nextPosedge;
        _bus['CYC']!.inject(0);
        _bus['STB']!.inject(0);
        _bus['WE']!.inject(0);
        if (!v.isValid) return -1;
        return ((v.toBigInt() >> (8 * lane)) & BigInt.from(0xFFFFFFFF)).toInt();
      }
    }
    throw StateError('no ack at 0x${addr.toRadixString(16)}');
  }

  Future<int> read(int addr) => _access(addr, 0, false);
  Future<void> write(int addr, int data) => _access(addr, data, true);

  /// Runs one DR scan with [word] in and returns the captured word. The
  /// inputs change on the falling edge of TCK, as a TAP does.
  Future<int> scan(int word, {void Function(int bit)? onBit}) async {
    await tck.nextNegedge;
    _jtag['sel']!.inject(1);
    _jtag['capture']!.inject(1);
    await tck.nextNegedge;
    _jtag['capture']!.inject(0);
    _jtag['shift']!.inject(1);
    var captured = 0;
    for (var i = 0; i < 32; i++) {
      if (i > 0) await tck.nextNegedge;
      onBit?.call(i);
      _jtag['tdi']!.inject((word >> i) & 1);
      captured |= dut.output('bscan_tdo').value.toInt() << i;
    }
    await tck.nextNegedge;
    _jtag['shift']!.inject(0);
    _jtag['update']!.inject(1);
    await tck.nextNegedge;
    _jtag['update']!.inject(0);
    _jtag['sel']!.inject(0);
    return captured;
  }

  Future<int> sendByte(int b) => scan(1 | b << 1);
}

int _free(int captured) => (captured >> 9) & 0x3FF;

void main() {
  tearDown(() async {
    if (_running) await Simulator.endSimulation();
    _running = false;
    await Simulator.reset();
  });

  for (final width in [32, 64]) {
    test('CHIPID reads the chip ID on a $width-bit bus', () async {
      final h = await _Harness.start(dataWidth: width, chipId: 0x00010103);
      expect(await h.read(RiverCtrlProto.regChipId), 0x00010103);
      expect(await h.read(RiverCtrlProto.regVersion), RiverCtrlProto.version);
    });
  }

  test('a chip ID above 24 bits throws', () async {
    await expectLater(
      _Harness.start(chipId: 0x01000000),
      throwsArgumentError,
    );
    await _Harness.start(chipId: 0xFFFFFF);
  });

  test('without a chip ID the CHIPID word reads 0', () async {
    final h = await _Harness.start();
    expect(await h.read(RiverCtrlProto.regChipId), 0);
    expect(
      h.dut.svdPeripheral.registers!.registers.map((r) => r.name),
      isNot(contains('CHIPID')),
    );
  });

  for (final width in [32, 64]) {
    test('the register map matches the bus on a $width-bit bus', () async {
      final h = await _Harness.start(dataWidth: width, chipId: 0x00010103);
      final map = h.dut.svdPeripheral.registers!;
      expect(map.check(), isEmpty);
      for (final r in map.registers) {
        if (!r.readable || r.readHook || r.count > 1) continue;
        var expected = BigInt.zero;
        for (final f in r.fields) {
          if (f.access.readable) expected |= f.resetBits;
        }
        expect(await h.read(r.offset), expected.toInt(), reason: r.name);
      }
    });
  }

  test('MAGIC and VERSION read back', () async {
    final h = await _Harness.start();
    expect(await h.read(RiverCtrlProto.regMagic), 0x31504352);
    expect(await h.read(RiverCtrlProto.regVersion), 1);
  });

  test('a host byte shows in RXDATA and the read pops it', () async {
    final h = await _Harness.start();
    await h.sendByte(0x5A);
    await h.settle();
    expect(await h.read(RiverCtrlProto.regRxData), 0x15A);
    expect((await h.read(RiverCtrlProto.regRxData)) & 0x100, 0);
  });

  test('a TXDATA byte goes out in the next capture', () async {
    final h = await _Harness.start();
    await h.write(RiverCtrlProto.regTxData, 0xA5);
    await h.settle();
    final first = await h.scan(0);
    expect(first & 1, 1);
    expect((first >> 1) & 0xFF, 0xA5);
    expect(first >> 20, 0xC7A);
    final second = await h.scan(0);
    expect(second & 1, 0);
    expect(second >> 20, 0xC7A);
  });

  test(
    'the free count falls per unread byte and a full FIFO drops bytes',
    timeout: const Timeout(Duration(minutes: 30)),
    () async {
      final h = await _Harness.start();
      for (var i = 0; i < 512; i++) {
        expect(_free(await h.sendByte(i & 0xFF)), 512 - i, reason: 'scan $i');
      }
      expect(_free(await h.sendByte(0xEE)), 0);
      expect(_free(await h.scan(0)), 0);
      await h.settle();
      expect((await h.read(RiverCtrlProto.regLevels)) & 0x3FF, 512);
      expect(await h.read(RiverCtrlProto.regRxData), 0x100);
    },
  );

  test(
    'MODE survives reset and clears on por, STAGE clears on reset',
    () async {
      final h = await _Harness.start();
      await h.scan(1 << 9);
      await h.settle();
      expect(await h.read(RiverCtrlProto.regMode), 1);
      expect((await h.scan(0) >> 19) & 1, 1);
      await h.write(RiverCtrlProto.regStage, 3);
      expect(await h.read(RiverCtrlProto.regStage), 3);
      await h.pulse(h.reset);
      expect(await h.read(RiverCtrlProto.regMode), 1);
      expect(await h.read(RiverCtrlProto.regStage), 0);
      await h.scan(1 << 10);
      await h.settle();
      expect(await h.read(RiverCtrlProto.regMode), 0);
      await h.scan(1 << 9);
      await h.settle();
      expect(await h.read(RiverCtrlProto.regMode), 1);
      await h.pulse(h.por);
      expect(await h.read(RiverCtrlProto.regMode), 0);
    },
  );

  for (final (bit, name) in [(11, 'core'), (12, 'soc')]) {
    test('bit $bit gives one $name reset pulse of one clk cycle, no other '
        'pulse, and MODE survives', () async {
      final h = await _Harness.start();
      await h.scan(1 << 9);
      await h.settle();
      await h.write(RiverCtrlProto.regStage, 3);
      var core = 0;
      var soc = 0;
      final sub = h.clk.negedge.listen((_) {
        if (h.dut.coreResetReq.value.toBool()) core++;
        if (h.dut.socResetReq.value.toBool()) soc++;
      });
      await h.scan(1 << bit);
      await h.settle();
      await sub.cancel();
      expect((core, soc), bit == 11 ? (1, 0) : (0, 1));
      expect(await h.read(RiverCtrlProto.regMode), 1);
      // The core reset clears STAGE. The SoC reset clears it through the
      // bus reset, which this harness does not drive.
      expect(await h.read(RiverCtrlProto.regStage), bit == 11 ? 0 : 3);
    });
  }

  test('the RX interrupt follows the FIFO', () async {
    final h = await _Harness.start();
    await h.write(RiverCtrlProto.regIrqEn, 1);
    expect(h.dut.irq.value.toBool(), isFalse);
    await h.sendByte(0x11);
    await h.sendByte(0x22);
    await h.settle();
    expect(h.dut.irq.value.toBool(), isTrue);
    expect(await h.read(RiverCtrlProto.regIrqSt) & 1, 1);
    expect(await h.read(RiverCtrlProto.regRxData), 0x111);
    expect(h.dut.irq.value.toBool(), isTrue);
    expect(await h.read(RiverCtrlProto.regRxData), 0x122);
    await h.cycles(2);
    expect(h.dut.irq.value.toBool(), isFalse);
  });

  test('the DT and ACPI nodes carry the compatible, reg and interrupt', () {
    final dut = RiverCtrlProto(
      baseAddress: _base,
      socName: 'delta-v1',
      coreType: 1,
      hartCount: 1,
      fabricKind: HarborFabricKind.wishbone,
      busAddressWidth: 32,
      busDataWidth: 32,
    );
    expect(dut.dtNode.compatible, [RiverCtrlProto.compatible]);
    expect(dut.dtNode.reg.start, _base);
    expect(dut.dtNode.reg.size, 0x1000);
    final dts = HarborDeviceTreeGenerator(
      model: 'test',
      compatible: 'test',
      peripherals: [dut],
      interrupts: {
        dut: [5],
      },
    ).generate();
    expect(dts, contains('compatible = "river,ctrl-proto"'));
    expect(dts, contains('reg = <0x10010000 0x1000>'));
    expect(dts, contains('interrupts = <0x5>'));

    expect(dut.acpiDevice.hid, 'PRP0001');
    final asl = HarborAcpiGenerator(
      oemId: 'TEST',
      oemTableId: 'TEST',
      peripherals: [dut],
      interrupts: {
        dut: [5],
      },
    ).generate();
    expect(asl, contains('"PRP0001"'));
    expect(asl, contains('"river,ctrl-proto"'));
    expect(asl, contains('0x10010000'));
    expect(asl, contains('Interrupt (ResourceConsumer'));
  });

  test('three TX bytes come out in order, then a scan is empty', () async {
    final h = await _Harness.start();
    for (final b in [0x11, 0x22, 0x33]) {
      await h.write(RiverCtrlProto.regTxData, b);
    }
    await h.settle();
    for (final b in [0x11, 0x22, 0x33]) {
      final c = await h.scan(0);
      expect(c & 1, 1);
      expect((c >> 1) & 0xFF, b);
    }
    expect((await h.scan(0)) & 1, 0);
  });

  // TCK is faster than clk, and each reset request pulse drives `reset` for
  // 4 clk cycles, as the SoC soft reset does. The TCK offsets 0 to 3 give
  // each phase of TCK against clk on the integer time grid. TCK runs free
  // across the reset, so these tests guard the behaviour and do not
  // reproduce the case where TCK stops.
  for (final bit in [11, 12]) {
    for (var offset = 0; offset < 4; offset++) {
      test('one bit $bit scan gives one reset and MODE survives it '
          '(TCK offset $offset)', () async {
        final h = await _Harness.start(tckPeriod: 4, tckOffset: offset);
        final want = bit == 11 ? h.dut.coreResetReq : h.dut.socResetReq;
        final other = bit == 11 ? h.dut.socResetReq : h.dut.coreResetReq;
        var pulses = 0;
        var others = 0;
        final sub = h.clk.negedge.listen((_) {
          if (other.value.toBool()) others++;
          if (!want.value.toBool()) return;
          pulses++;
          h.reset.inject(1);
          unawaited(h.cycles(4).then((_) => h.reset.inject(0)));
        });
        for (final b in [9, 10, 9]) {
          await h.scan(1 << b);
          await h.settle();
        }
        expect(await h.read(RiverCtrlProto.regMode), 1);
        for (var i = 1; i <= 2; i++) {
          await h.scan(1 << bit);
          for (var s = 0; s < 4; s++) {
            await h.settle();
          }
          expect(pulses, i);
          expect(await h.read(RiverCtrlProto.regMode), 1);
        }
        expect(others, 0);
        await sub.cancel();
      });
    }
  }

  test(
    'a 64-bit bus puts each register in its lane, TX free and the '
    'half-empty interrupt follow TXDATA and a full TX FIFO drops writes',
    () async {
      final h = await _Harness.start(dataWidth: 64);
      expect(await h.read(RiverCtrlProto.regMagic), 0x31504352);
      expect(await h.read(RiverCtrlProto.regVersion), 1);
      expect(await h.read(RiverCtrlProto.regCore), 0x101);
      expect(await h.read(RiverCtrlProto.regTransports), 1);
      await h.write(RiverCtrlProto.regMode, 1);
      expect(await h.read(RiverCtrlProto.regMode), 1);
      expect(await h.read(RiverCtrlProto.regMemSizeHi), 0);
      await h.write(RiverCtrlProto.regStage, 2);
      expect(await h.read(RiverCtrlProto.regStage), 2);
      expect(await h.read(RiverCtrlProto.regMemSizeLo), 0);

      int txFree(int levels) => (levels >> 16) & 0x3FF;
      await h.write(RiverCtrlProto.regIrqEn, 2);
      expect(txFree(await h.read(RiverCtrlProto.regLevels)), 512);
      expect(await h.read(RiverCtrlProto.regIrqSt) & 2, 2);
      expect(h.dut.irq.value.toBool(), isTrue);
      for (var i = 0; i < 257; i++) {
        await h.write(RiverCtrlProto.regTxData, (i + 1) & 0xFF);
      }
      expect(txFree(await h.read(RiverCtrlProto.regLevels)), 255);
      expect(await h.read(RiverCtrlProto.regIrqSt) & 2, 0);
      expect(h.dut.irq.value.toBool(), isFalse);
      for (var i = 257; i < 512; i++) {
        await h.write(RiverCtrlProto.regTxData, (i + 1) & 0xFF);
      }
      expect(txFree(await h.read(RiverCtrlProto.regLevels)), 0);
      await h.write(RiverCtrlProto.regTxData, 0xEE);
      expect(txFree(await h.read(RiverCtrlProto.regLevels)), 0);
      // The TX free check after the scan shows the drop. A write past full
      // that got in would leave TX free at 0 after one byte goes out.
      final c = await h.scan(0);
      expect(c & 1, 1);
      expect((c >> 1) & 0xFF, 0x01);
      await h.settle();
      expect(txFree(await h.read(RiverCtrlProto.regLevels)), 1);
    },
  );

  // A soft reset during a scan must not shift the host word out of
  // line. A command bit in the wrong place would be a false command.
  for (final bit in [2, 9, 20, 31]) {
    test(
      'a soft reset at scan bit $bit makes no false byte or command',
      () async {
        final h = await _Harness.start();
        var pulses = 0;
        final sub = h.clk.negedge.listen((_) {
          if (h.dut.coreResetReq.value.toBool()) pulses++;
          if (h.dut.socResetReq.value.toBool()) pulses++;
        });
        await h.scan(1 << 9);
        await h.settle();
        expect(await h.read(RiverCtrlProto.regMode), 1);
        await h.scan(
          0x1FF,
          onBit: (i) {
            if (i != bit) return;
            h.reset.inject(1);
            unawaited(h.cycles(4).then((_) => h.reset.inject(0)));
          },
        );
        for (var s = 0; s < 3; s++) {
          await h.settle();
        }
        final rx = await h.read(RiverCtrlProto.regRxData);
        expect(
          rx == 0 || rx == 0x1FF,
          isTrue,
          reason: 'RXDATA 0x${rx.toRadixString(16)}',
        );
        expect((await h.read(RiverCtrlProto.regRxData)) & 0x100, 0);
        expect(await h.read(RiverCtrlProto.regMode), 1);
        expect(pulses, 0);
        await sub.cancel();
      },
    );
  }
}
