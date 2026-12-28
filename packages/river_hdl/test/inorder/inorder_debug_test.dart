import 'dart:async';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The debug module on its direct DMI port, with the five stage core.
class _Rig {
  final Logic clk;
  final RiverCore core;
  final RiverDebugModule dm;
  final Logic request, write, address, data, ack, memoryData, response;
  final Logic swPending;
  final Map<int, int> program;

  _Rig._(
    this.clk,
    this.core,
    this.dm,
    this.request,
    this.write,
    this.address,
    this.data,
    this.ack,
    this.memoryData,
    this.response,
    this.swPending,
    this.program,
  );

  static Future<_Rig> build(Map<int, int> program) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic()..inject(1);
    final request = Logic()..inject(0), write = Logic()..inject(0);
    final address = Logic(width: 7)..inject(0),
        data = Logic(width: 32)..inject(0);
    final ack = Logic()..inject(0), memoryData = Logic(width: 64)..inject(0);
    final swPending = Logic(name: 'swPendingTb')..inject(0);
    final core = RiverCore(
      RiverCoreConfigV1.fullPipelined(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv64,
          pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
          hasSupervisorUserMemory: true,
          hasMakeExecutableReadable: true,
          pma: const HarborPmaConfig(
            regions: [HarborPmaRegion(start: 0, size: 0x10000)],
          ),
        ),
        clock: const HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(48000000),
        ),
      ),
      withDebug: true,
      debugTriggers: 4,
      swPending: swPending,
      busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
    );
    final dm = RiverDebugModule(
      clk,
      reset,
      Const(0),
      Const(0),
      Const(0),
      Const(1),
      xlen: 64,
      directDmi: true,
      dmiRequest: request,
      dmiWrite: write,
      dmiAddress: address,
      dmiWriteData: data,
      hartHalted: core.output('debug_halted'),
      regReady: core.output('debug_reg_ready'),
      regRdata: core.output('debug_reg_rdata'),
    );
    for (final e in <String, Logic>{
      'clk': clk,
      'reset': reset,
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
    final response = Logic(width: 32);
    Sequential(clk, [
      If(request & ~write, then: [response < dm.dmiRdata]),
    ]);
    await core.build();
    await dm.build();
    final rig = _Rig._(
      clk,
      core,
      dm,
      request,
      write,
      address,
      data,
      ack,
      memoryData,
      response,
      swPending,
      program,
    );
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    await rig.tick();
    await rig.tick();
    reset.inject(0);
    await rig.access(0x10, 1);
    return rig;
  }

  Future<void> tick() async {
    await clk.nextNegedge;
    if (ack.value.toBool()) {
      ack.inject(0);
      return;
    }
    if (!core.output('dataBus_CYC').value.toBool() ||
        !core.output('dataBus_STB').value.toBool()) {
      return;
    }
    final base = core.output('dataBus_ADR').value.toInt() & ~7;
    var word = BigInt.zero;
    for (var i = 0; i < 8; i++) {
      final a = base + i;
      word |=
          BigInt.from(((program[a & ~3] ?? 0x13) >> (8 * (a & 3))) & 255) <<
          (8 * i);
    }
    memoryData.inject(word);
    ack.inject(1);
  }

  Future<void> ticks(int n) async {
    for (var i = 0; i < n; i++) {
      await tick();
    }
  }

  Future<int> access(int addr, [int? value]) async {
    address.inject(addr);
    data.inject(value ?? 0);
    write.inject(value == null ? 0 : 1);
    request.inject(1);
    await tick();
    request.inject(0);
    return value == null ? response.value.toInt() : 0;
  }

  Future<void> halt() async {
    await access(0x10, 0x80000001);
    for (var i = 0; i < 4000; i++) {
      if (((await access(0x11)) & (1 << 9)) != 0) {
        await access(0x10, 1);
        return;
      }
    }
    fail('core did not halt');
  }

  Future<void> waitHalted() async {
    for (var i = 0; i < 4000; i++) {
      if (((await access(0x11)) & (1 << 9)) != 0) return;
    }
    fail('core did not halt');
  }

  Future<int> reg(int number, [int? value]) async {
    if (value != null) await access(0x04, value);
    await access(
      0x17,
      (3 << 20) | (1 << 17) | (value == null ? 0 : 1 << 16) | number,
    );
    for (var i = 0; i < 100; i++) {
      final status = await access(0x16);
      expect((status >> 8) & 7, 0);
      if ((status & (1 << 12)) == 0) return access(0x04);
    }
    fail('abstract command did not finish');
  }

  Future<void> resume() async {
    await access(0x10, 0x40000001);
    for (var i = 0; i < 200; i++) {
      if (((await access(0x11)) & 0x30000) == 0x30000) {
        await access(0x10, 1);
        return;
      }
    }
    fail('resume not acknowledged');
  }

  bool get halted => core.output('debug_halted').value.toBool();
}

int _cause(int dcsr) => (dcsr >> 6) & 7;
const _ebreakm = 1 << 15;

void main() {
  tearDown(Simulator.reset);

  test('five stage debug halt, resume, step and ebreak', () async {
    final rig = await _Rig.build({
      0: 0x00128293, // addi x5, x5, 1
      4: 0x00128293, // addi x5, x5, 1
      8: 0xff9ff06f, // jal x0, -8
      0x20: 0x00100073, // ebreak
    });
    int next(int pc) => pc == 8 ? 0 : pc + 4;
    try {
      await rig.ticks(300);
      await rig.halt();
      final dpc0 = await rig.reg(0x7b1);
      expect([0, 4, 8], contains(dpc0));
      expect(_cause(await rig.reg(0x7b0)), 3, reason: 'halt request cause');
      expect(await rig.reg(0x1005), greaterThan(0), reason: 'the loop ran');

      // Resume runs the loop again.
      await rig.reg(0x1005, 0x100);
      await rig.resume();
      await rig.ticks(300);
      await rig.halt();
      expect(await rig.reg(0x1005), greaterThan(0x100), reason: 'resume ran');

      // A step runs one instruction, then halts with cause 4.
      final d0 = await rig.reg(0x7b1);
      final x5 = await rig.reg(0x1005);
      final dcsr = await rig.reg(0x7b0);
      await rig.reg(0x7b0, dcsr | 4);
      await rig.resume();
      await rig.waitHalted();
      expect(_cause(await rig.reg(0x7b0)), 4, reason: 'step cause');
      expect(await rig.reg(0x7b1), next(d0), reason: 'one step');
      expect(await rig.reg(0x1005), x5 + (d0 == 8 ? 0 : 1));

      // A second step from there.
      final d1 = await rig.reg(0x7b1);
      await rig.resume();
      await rig.waitHalted();
      expect(await rig.reg(0x7b1), next(d1), reason: 'second step');

      // A step onto an ebreak with dcsr.ebreakm halts at the ebreak with
      // cause 1. The step after it must still run one instruction.
      final dcsr1 = await rig.reg(0x7b0);
      await rig.reg(0x7b0, dcsr1 | 4 | _ebreakm);
      await rig.reg(0x7b1, 0x20);
      await rig.resume();
      await rig.waitHalted();
      expect(_cause(await rig.reg(0x7b0)), 1, reason: 'stepped ebreak cause');
      expect(await rig.reg(0x7b1), 0x20, reason: 'dpc is the ebreak');
      await rig.reg(0x7b1, 0);
      final x5b = await rig.reg(0x1005);
      await rig.resume();
      await rig.waitHalted();
      expect(_cause(await rig.reg(0x7b0)), 4, reason: 'step after ebreak');
      expect(await rig.reg(0x7b1), 4, reason: 'one op after the ebreak');
      expect(await rig.reg(0x1005), x5b + 1);

      // With dcsr.ebreakm and no step, an ebreak halts at the ebreak.
      final dcsr2 = await rig.reg(0x7b0);
      await rig.reg(0x7b0, dcsr2 & ~4);
      await rig.reg(0x7b1, 0x20);
      await rig.resume();
      await rig.waitHalted();
      expect(_cause(await rig.reg(0x7b0)), 1, reason: 'ebreak cause');
      expect(await rig.reg(0x7b1), 0x20, reason: 'dpc is the ebreak');

      // Resume after the ebreak runs the loop again.
      await rig.reg(0x7b1, 0);
      final x5c = await rig.reg(0x1005);
      await rig.resume();
      await rig.ticks(300);
      expect(rig.halted, isFalse);
      await rig.halt();
      expect(await rig.reg(0x1005), greaterThan(x5c), reason: 'ran on');
    } finally {
      await Simulator.endSimulation();
      await Simulator.simulationEnded;
    }
  }, timeout: const Timeout(Duration(hours: 1)));

  test(
    'a software interrupt with dcsr.ebreakm traps and does not halt',
    () async {
      // MSI has cause 3, the same code as an ebreak. Only an ebreak may enter
      // debug mode.
      final rig = await _Rig.build({
        0x00: 0x04000293, // addi x5, x0, 0x40
        0x04: 0x30529073, // csrw mtvec, x5
        0x08: 0x00800313, // addi x6, x0, 8
        0x0c: 0x30431073, // csrw mie, x6 (MSIE)
        0x10: 0x30032073, // csrs mstatus, x6 (MIE)
        0x14: 0x00138393, // addi x7, x7, 1
        0x18: 0xffdff06f, // jal x0, -4
        0x40: 0x05a00413, // addi x8, x0, 0x5A
        0x44: 0x0000006f, // jal x0, 0
      });
      try {
        await rig.ticks(300);
        await rig.halt();
        final dcsr = await rig.reg(0x7b0);
        await rig.reg(0x7b0, dcsr | _ebreakm);
        await rig.resume();
        await rig.ticks(50);
        rig.swPending.inject(1);
        var haltedSeen = false;
        for (var i = 0; i < 400; i++) {
          await rig.tick();
          if (rig.halted) haltedSeen = true;
        }
        expect(haltedSeen, isFalse, reason: 'an interrupt is not an ebreak');
        await rig.halt();
        expect(await rig.reg(0x1008), 0x5A, reason: 'the handler ran');
        expect(await rig.reg(0x342), 3, reason: 'mcause low word');
        expect(await rig.access(0x05), 0x80000000, reason: 'interrupt bit');
        expect([0x14, 0x18], contains(await rig.reg(0x341)), reason: 'mepc');
        expect(await rig.reg(0x7b1), 0x44, reason: 'halted in the handler');
      } finally {
        await Simulator.endSimulation();
        await Simulator.simulationEnded;
      }
    },
    timeout: const Timeout(Duration(hours: 1)),
  );
}
