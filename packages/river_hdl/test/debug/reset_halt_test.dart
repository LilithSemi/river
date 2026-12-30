import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/debug_reset_hold.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _resetVector = 0x100;
const _dmcontrol = 0x10;
const _dmstatus = 0x11;
const _active = 1;
const _ndmreset = 1 << 1;
const _clrResetHalt = 1 << 2;
const _setResetHalt = 1 << 3;
const _ackHaveReset = 1 << 28;
const _resumeReq = 1 << 30;
const _haltReq = 1 << 31;
const _dcsr = 0x7b0;
const _dpc = 0x7b1;

// addi x5, x5, 1 twice, then a jump back to the reset vector.
const _loop = {
  _resetVector: 0x00128293,
  _resetVector + 4: 0x00128293,
  _resetVector + 8: 0xff9ff06f,
};

// addi x5, x5, 1, then an ebreak.
const _ebreak = {_resetVector: 0x00128293, _resetVector + 4: 0x00100073};

// addi x5, x5, 1, sw x5, 0x200(x0), then a jump back to the reset vector.
const _store = {
  _resetVector: 0x00128293,
  _resetVector + 4: 0x20502023,
  _resetVector + 8: 0xff9ff06f,
};

// c.nop, an addi x5, x5, 1 across the word edge, then a c.j to the reset
// vector. The fetch of the second word starts 3 cycles after an ACK.
const _straddle = {_resetVector: 0x82930001, _resetVector + 4: 0xbfed0012};

final _fpga = HarborFpgaTarget(
  name: 'check',
  vendor: HarborFpgaVendor.ecp5,
  device: 'check',
  package: 'check',
);

/// A test master on the debug reset hold of the core. It starts a new
/// request in the cycle after each ACK.
class _HoldRig {
  final Logic clk, reset, debugReset, ack, stb, held;

  // The slave keeps the request and does not ACK it.
  bool stall = false;

  // Requests that the master dropped before the ACK.
  final drops = <int>[];

  int cycle = 0;
  bool sawHeld = false;
  void Function()? _next;
  int? _left;
  int _start = 0;

  _HoldRig._(
    this.clk,
    this.reset,
    this.debugReset,
    this.ack,
    this.stb,
    this.held,
  );

  static Future<_HoldRig> build({required bool fpga}) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset_tb')..inject(1);
    final debugResetNext = Logic(name: 'debug_reset_next')..inject(0);
    final ack = Logic(name: 'ack_tb')..inject(0);
    final top = _HoldTop(clk, reset, debugResetNext, ack, fpga: fpga);
    await top.build();
    final rig = _HoldRig._(
      clk,
      reset,
      debugResetNext,
      ack,
      top.output('stb'),
      top.output('held'),
    );
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    for (var i = 0; i < 3; i++) {
      await clk.nextNegedge;
    }
    reset.inject(0);
    return rig;
  }

  Future<void> tick() async {
    await clk.nextNegedge;
    cycle++;
    _next?.call();
    _next = null;
    if (held.value.toBool()) sawHeld = true;
    if (ack.value.toBool()) {
      ack.inject(0);
      _left = null;
    }
    final request = stb.value.toBool();
    if (_left == null) {
      if (!request) return;
      _start = cycle;
      _left = 1;
    } else if (!request) {
      drops.add(_start);
    }
    // The ACK of a stalled request comes at the negedge after the stall.
    if (stall) {
      _left = 0;
      return;
    }
    if (_left! > 0) {
      _left = _left! - 1;
      return;
    }
    ack.inject(1);
  }

  Future<void> ticks(int n) async {
    for (var i = 0; i < n; i++) {
      await tick();
    }
  }

  // debug_reset takes [value] at the clock edge after the next negedge.
  Future<void> setDebugReset(int value) async {
    _next = () => debugReset.inject(value);
    await tick();
  }

  bool get waiting => _left != null;
}

class _HoldTop extends Module {
  _HoldTop(
    Logic clk,
    Logic reset,
    Logic debugResetNext,
    Logic ack, {
    required bool fpga,
  }) : super(name: 'hold_top') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    ack = addInput('ack', ack);
    final debugReset = flop(
      clk,
      addInput('debug_reset_next', debugResetNext),
      reset: reset,
    );
    final hold = RiverDebugResetHold(clk, reset, debugReset, lateReset: fpga);
    // The core flops take this copy of the reset on an FPGA.
    final coreReset = fpga ? ~flop(clk, ~hold.hartReset) : hold.hartReset;
    final want = Logic(name: 'want');
    final started = Logic(name: 'started');
    final stb = hold.gate(want, started);
    Sequential(clk, reset: coreReset, [want < 1, started < stb & ~ack]);
    hold.idle <= ~stb;
    addOutput('stb') <= stb;
    addOutput('held') <= hold.held;
  }
}

/// An rc1-n core and the debug module on its direct DMI port.
class _Rig {
  final Logic clk;
  final RiverCore core;
  final Logic request, write, address, data, ack, memoryData, response;

  // A reset of the core only, as a SoC reset that the DM survives.
  final Logic socReset;
  final Map<int, int> program;

  // Cycles from a request to its ACK, after the first.
  final int latency;

  // The slave keeps the request and does not ACK it.
  bool stall = false;

  // Requests that the core dropped before the ACK.
  final drops = <int>[];

  // Requests that started while debug_reset was high.
  final lateStarts = <int>[];

  // The slave stalls the request that starts when [starts] gets to this.
  int? stallAt;

  // Requests that started.
  int starts = 0;

  // DMI input changes for the next negedge.
  void Function()? _dmi;

  int? _left;
  int _addr = 0;

  _Rig._(
    this.clk,
    this.core,
    this.request,
    this.write,
    this.address,
    this.data,
    this.ack,
    this.memoryData,
    this.response,
    this.socReset,
    this.program,
    this.latency,
  );

  static Future<_Rig> build({
    required bool resetHaltReq,
    Map<int, int> program = _loop,
    int latency = 0,
    HarborDeviceTarget? target,
  }) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset_tb')..inject(1);
    final request = Logic(name: 'request_tb')..inject(0);
    final write = Logic(name: 'write_tb')..inject(0);
    final address = Logic(name: 'address_tb', width: 7)..inject(0);
    final data = Logic(name: 'data_tb', width: 32)..inject(0);
    final ack = Logic(name: 'ack_tb')..inject(0);
    final memoryData = Logic(name: 'memory_data_tb', width: 32)..inject(0);
    final socReset = Logic(name: 'soc_reset_tb')..inject(0);
    final core = RiverCore(
      RiverCoreConfigV1.nano(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv32,
          pagingModes: const [RiscVPagingMode.bare],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
        ),
        clock: const HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(48000000),
        ),
        resetVector: _resetVector,
      ),
      target: target,
      withDebug: true,
      debugReset: true,
      busConfig: WishboneConfig(addressWidth: 32, dataWidth: 32, selWidth: 4),
    );
    final dm = RiverDebugModule(
      clk,
      reset,
      Const(0),
      Const(0),
      Const(0),
      Const(1),
      xlen: 32,
      directDmi: true,
      dmiRequest: request,
      dmiWrite: write,
      dmiAddress: address,
      dmiWriteData: data,
      hartHalted: core.output('debug_halted'),
      regReady: core.output('debug_reg_ready'),
      regRdata: core.output('debug_reg_rdata'),
      resetHaltReq: resetHaltReq,
      hartInReset: core.output('debug_in_reset'),
    );
    for (final e in <String, Logic>{
      'clk': clk,
      'reset': reset | socReset,
      'debug_reset': dm.ndmreset,
      'debug_halt_req': dm.haltReq,
      'debug_resume_req': dm.resumeReq,
      'debug_reg_read': dm.regRead,
      'debug_reg_write': dm.regWrite,
      'debug_reg_addr': dm.regAddr,
      'debug_reg_wdata': dm.regWdata,
      'dataBus_ACK': ack,
      'dataBus_DAT_MISO': memoryData,
    }.entries) {
      core.input(e.key).srcConnection! <= e.value;
    }
    final response = Logic(name: 'response_tb', width: 32);
    Sequential(clk, [
      If(request & ~write, then: [response < dm.dmiRdata]),
    ]);
    await core.build();
    await dm.build();
    final rig = _Rig._(
      clk,
      core,
      request,
      write,
      address,
      data,
      ack,
      memoryData,
      response,
      socReset,
      program,
      latency,
    );
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    // On an FPGA target the bus is X until the reset copies take reset.
    for (var i = 0; i < 3; i++) {
      await clk.nextNegedge;
    }
    reset.inject(0);
    for (var i = 0; i < 6; i++) {
      await rig.tick();
    }
    await rig.access(_dmcontrol, _active);
    return rig;
  }

  Future<void> tick() async {
    await clk.nextNegedge;
    _dmi?.call();
    _dmi = null;
    if (ack.value.toBool()) {
      ack.inject(0);
      _left = null;
    }
    final stb =
        core.output('dataBus_CYC').value.toBool() &&
        core.output('dataBus_STB').value.toBool();
    if (_left == null) {
      if (!stb) return;
      if (++starts == stallAt) stall = true;
      _addr = core.output('dataBus_ADR').value.toInt() & ~3;
      if (core.input('debug_reset').value.toBool()) lateStarts.add(_addr);
      _left = latency;
    } else if (!stb) {
      // The slave has the request and gives its ACK all the same.
      drops.add(_addr);
    }
    if (stall) return;
    if (_left! > 0) {
      _left = _left! - 1;
      return;
    }
    memoryData.inject(program[_addr] ?? 0x13);
    ack.inject(1);
  }

  Future<void> ticks(int n) async {
    for (var i = 0; i < n; i++) {
      await tick();
    }
  }

  // The DMI inputs change on a negedge, whenever the caller starts.
  Future<int> access(int addr, [int? value]) async {
    _dmi = () {
      address.inject(addr);
      data.inject(value ?? 0);
      write.inject(value == null ? 0 : 1);
      request.inject(1);
    };
    await tick();
    _dmi = () => request.inject(0);
    await tick();
    return value == null ? response.value.toInt() : 0;
  }

  Future<void> waitHalted() async {
    for (var i = 0; i < 4000; i++) {
      if (((await access(_dmstatus)) & (1 << 9)) != 0) return;
    }
    fail('core did not halt');
  }

  Future<void> waitCommand() async {
    for (var i = 0; i < 100; i++) {
      final status = await access(0x16);
      expect((status >> 8) & 7, 0);
      if ((status & (1 << 12)) == 0) return;
    }
    fail('abstract command did not finish');
  }

  Future<int> reg(int number) async {
    await access(0x17, (2 << 20) | (1 << 17) | number);
    await waitCommand();
    return access(0x04);
  }

  Future<void> writeReg(int number, int value) async {
    await access(0x04, value);
    await access(0x17, (2 << 20) | (1 << 17) | (1 << 16) | number);
    await waitCommand();
  }

  Future<void> pulseNdmreset() async {
    await access(_dmcontrol, _ndmreset | _active);
    await ticks(8);
    await access(_dmcontrol, _active);
  }

  Future<void> pulseSocReset() async {
    socReset.inject(1);
    await ticks(4);
    socReset.inject(0);
  }

  Future<int> haveReset() async => ((await access(_dmstatus)) >> 18) & 3;

  bool get waiting => _left != null;

  bool get halted => core.output('debug_halted').value.toBool();
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  test('dmstatus reports hasresethaltreq and havereset after reset', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    expect((await rig.access(_dmstatus)) & (1 << 5), 1 << 5);
    expect(await rig.haveReset(), 3);
    await rig.access(_dmcontrol, _ackHaveReset | _active);
    expect(await rig.haveReset(), 0);
  });

  test('a hart leaving ndmreset with resethaltreq set halts at the reset '
      'vector before its first instruction', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.ticks(200);
    expect(rig.halted, isFalse);
    await rig.access(_dmcontrol, _ackHaveReset | _active);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    await rig.pulseNdmreset();
    await rig.waitHalted();
    expect(await rig.reg(_dpc), _resetVector, reason: 'dpc');
    expect(await rig.reg(0x1005), 0, reason: 'x5 shows no instruction ran');
    expect((await rig.reg(_dcsr) >> 6) & 7, 3, reason: 'dcsr.cause haltreq');
    expect(await rig.haveReset(), 3);
  });

  test('a SoC reset that the DM survives sets havereset', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.ticks(200);
    await rig.access(_dmcontrol, _ackHaveReset | _active);
    expect(await rig.haveReset(), 0);
    await rig.pulseSocReset();
    await rig.ticks(20);
    expect(await rig.access(_dmcontrol) & _active, _active, reason: 'dmactive');
    expect(await rig.haveReset(), 3);
    expect(rig.halted, isFalse);
  });

  test('a SoC reset with resethaltreq set halts the hart at the reset '
      'vector', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.ticks(200);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    await rig.pulseSocReset();
    await rig.waitHalted();
    expect(await rig.reg(_dpc), _resetVector, reason: 'dpc');
    expect(await rig.reg(0x1005), 0, reason: 'x5 shows no instruction ran');
    expect(await rig.haveReset(), 3);
  });

  test('a hart halted out of reset resumes and halts again on an ebreak '
      'with dcsr.ebreakm set', () async {
    final rig = await _Rig.build(resetHaltReq: true, program: _ebreak);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    await rig.pulseNdmreset();
    await rig.waitHalted();
    expect(await rig.reg(_dpc), _resetVector, reason: 'dpc');
    final dcsr = await rig.reg(_dcsr);
    await rig.writeReg(_dcsr, dcsr | (1 << 15));
    await rig.access(_dmcontrol, _resumeReq | _active);
    var resumed = false;
    for (var i = 0; i < 400 && !resumed; i++) {
      resumed = ((await rig.access(_dmstatus)) & (1 << 17)) != 0;
    }
    expect(resumed, isTrue, reason: 'allresumeack');
    await rig.waitHalted();
    expect(await rig.reg(_dpc), _resetVector + 4, reason: 'dpc');
    expect((await rig.reg(_dcsr) >> 6) & 7, 1, reason: 'dcsr.cause ebreak');
    expect(await rig.reg(0x1005), 1, reason: 'x5 shows the addi ran');
  });

  test('clrresethaltreq lets the hart run out of reset', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    await rig.access(_dmcontrol, _clrResetHalt | _active);
    await rig.pulseNdmreset();
    await rig.ticks(300);
    expect(rig.halted, isFalse);
  });

  test('clrresethaltreq wins when both bits are written', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.access(_dmcontrol, _setResetHalt | _clrResetHalt | _active);
    await rig.pulseNdmreset();
    await rig.ticks(300);
    expect(rig.halted, isFalse);
  });

  test('without resetHaltReq the dmstatus bits stay clear', () async {
    final rig = await _Rig.build(resetHaltReq: false);
    final status = await rig.access(_dmstatus);
    expect(status & (1 << 5), 0);
    expect((status >> 18) & 3, 0);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    await rig.pulseNdmreset();
    await rig.ticks(300);
    expect(rig.halted, isFalse);
  });

  test('ndmreset during a late bus access drops no request and starts '
      'none', () async {
    final rig = await _Rig.build(
      resetHaltReq: true,
      program: _store,
      latency: 3,
    );
    await rig.access(_dmcontrol, _setResetHalt | _active);
    for (var offset = 0; offset < 60; offset++) {
      await rig.ticks(40 + offset);
      await rig.pulseNdmreset();
      await rig.waitHalted();
      expect(await rig.reg(_dpc), _resetVector, reason: 'dpc at $offset');
      expect(await rig.reg(0x1005), 0, reason: 'x5 at $offset');
      await rig.access(_dmcontrol, _ackHaveReset | _active);
      await rig.access(_dmcontrol, _resumeReq | _active);
      var resumed = false;
      for (var i = 0; i < 400 && !resumed; i++) {
        resumed = ((await rig.access(_dmstatus)) & (1 << 17)) != 0;
      }
      expect(resumed, isTrue, reason: 'allresumeack at $offset');
    }
    expect(rig.drops, isEmpty, reason: 'requests dropped before the ACK');
    expect(rig.lateStarts, isEmpty, reason: 'requests during debug_reset');
  });

  test('ndmreset on a bus that does not answer resets nothing and does not '
      'halt the hart', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.ticks(50);
    await rig.access(_dmcontrol, _ackHaveReset | _active);
    await rig.access(_dmcontrol, _setResetHalt | _active);
    rig.stall = true;
    for (var i = 0; i < 100 && !rig.waiting; i++) {
      await rig.tick();
    }
    expect(rig.waiting, isTrue, reason: 'a request waits for its ACK');
    await rig.access(_dmcontrol, _ndmreset | _active);
    await rig.ticks(20);
    final status = await rig.access(_dmstatus);
    expect((status >> 18) & 3, 0, reason: 'havereset');
    expect((status >> 12) & 3, 3, reason: 'allunavail and anyunavail');
    await rig.access(_dmcontrol, _active);
    expect(
      ((await rig.access(_dmstatus)) >> 12) & 3,
      0,
      reason: 'unavail after ndmreset clears',
    );
    expect(await rig.haveReset(), 0);
    rig.stall = false;
    await rig.ticks(300);
    expect(rig.halted, isFalse);
    expect(await rig.haveReset(), 0);
  });

  test('a haltreq held across ndmreset halts the hart at the reset '
      'vector', () async {
    final rig = await _Rig.build(resetHaltReq: true);
    await rig.ticks(200);
    await rig.access(_dmcontrol, _haltReq | _ndmreset | _active);
    await rig.ticks(8);
    await rig.access(_dmcontrol, _haltReq | _active);
    await rig.waitHalted();
    expect(await rig.reg(_dpc), _resetVector, reason: 'dpc');
    expect(await rig.reg(0x1005), 0, reason: 'x5 shows no instruction ran');
    expect((await rig.reg(_dcsr) >> 6) & 7, 3, reason: 'dcsr.cause haltreq');
  });

  for (final fpga in [false, true]) {
    final on = fpga ? 'an FPGA' : 'an ASIC';
    for (final gap in [0, 1, 2]) {
      test('a request that starts in the cycle after an ACK $gap cycles '
          'before ndmreset clears is not dropped on $on', () async {
        final rig = await _HoldRig.build(fpga: fpga);
        await rig.ticks(10);
        rig.stall = true;
        await rig.ticks(2);
        expect(rig.waiting, isTrue, reason: 'a request waits for its ACK');
        await rig.setDebugReset(1);
        await rig.ticks(5);
        expect(rig.sawHeld, isFalse, reason: 'held with the bus busy');
        rig.stall = false;
        await rig.ticks(gap);
        await rig.setDebugReset(0);
        await rig.ticks(20);
        expect(rig.sawHeld, gap > 0, reason: 'the hart reset');
        expect(rig.drops, isEmpty, reason: 'requests dropped before the ACK');
        expect(rig.waiting, isTrue, reason: 'requests start after the reset');
      });
    }

    test('short ndmreset pulses next to a fetch drop no request on '
        '$on', () async {
      final rig = await _Rig.build(
        resetHaltReq: true,
        program: _straddle,
        latency: 1,
        target: fpga ? _fpga : null,
      );
      await rig.access(_dmcontrol, _setResetHalt | _active);
      await rig.access(_dmcontrol, _ackHaveReset | _active);
      var resets = 0;
      for (var offset = 0; offset < 60; offset++) {
        await rig.ticks(offset);
        await rig.access(_dmcontrol, _ndmreset | _active);
        await rig.access(_dmcontrol, _active);
        if (await rig.haveReset() == 0) continue;
        resets++;
        await rig.waitHalted();
        expect(await rig.reg(_dpc), _resetVector, reason: 'dpc at $offset');
        // On an FPGA target the addi can write x5 in a short reset.
        if (!fpga) {
          expect(await rig.reg(0x1005), 0, reason: 'x5 at $offset');
        }
        await rig.access(_dmcontrol, _ackHaveReset | _active);
        await rig.access(_dmcontrol, _resumeReq | _active);
        var resumed = false;
        for (var i = 0; i < 400 && !resumed; i++) {
          resumed = ((await rig.access(_dmstatus)) & (1 << 17)) != 0;
        }
        expect(resumed, isTrue, reason: 'allresumeack at $offset');
      }
      expect(resets, greaterThan(0));
      expect(rig.drops, isEmpty, reason: 'requests dropped before the ACK');
      expect(rig.lateStarts, isEmpty, reason: 'requests during debug_reset');
    });
  }
}
