import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// mip.SEIP reads as the OR of the software bit and the PLIC line, but the
/// privileged spec keeps the line out of a csrrs/csrrc write. A set or clear of
/// some other mip bit while the line is high must not copy the line into the
/// software bit. If it does, SEIP stays set after the PLIC drops the line, and
/// S-mode takes external interrupts with an empty PLIC.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  const ssip = 1 << 1;
  const stip = 1 << 5;
  const seip = 1 << 9;

  HarborMmuConfig mmu() => HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    hasSupervisorUserMemory: true,
    hasMakeExecutableReadable: true,
  );
  const clock = HarborClockConfig(
    name: 'test',
    rate: HarborFixedClockRate(12000000),
  );

  final configs = <String, RiverCoreConfig Function()>{
    'rc1-s': () => RiverCoreConfigV1.small(
      mmu: mmu(),
      interrupts: [],
      clock: clock,
      resetVector: 0,
    ),
    'rc1-f': () => RiverCoreConfigV1.fullPipelined(
      mmu: mmu(),
      interrupts: [],
      clock: clock,
      resetVector: 0,
      stages: RiverPipelineStages.five,
    ),
    // The serial microcode form of rc1-f.
    'rc1-f serial': () => RiverCoreConfigV1.full(
      mmu: mmu(),
      interrupts: [],
      clock: clock,
      resetVector: 0,
    ),
  };

  String memString(Map<int, int> words) {
    const nop = 0x00000013;
    final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
    final sb = StringBuffer('@0\n');
    for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
      final w = words[addr] ?? nop;
      for (var b = 0; b < 4; b++) {
        sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
        sb.write(' ');
      }
    }
    return sb.toString();
  }

  // Runs [program] with the PLIC line high until the core reaches [dropPc],
  // then low. Returns the register file at [parkPc].
  Future<({Map<int, BigInt> regs, bool parked, bool dropped})> run(
    RiverCoreConfig config,
    Map<int, int> program,
    Map<int, int> regs, {
    required int dropPc,
    required int parkPc,
    int maxCycles = 30000,
  }) async {
    final clk = SimpleClockGenerator(20).clk;
    final reset = Logic();
    final addrWidth = config.mxlen.size;
    final wbConfig = WishboneConfig(
      addressWidth: addrWidth,
      dataWidth: config.mxlen.size,
      selWidth: config.mxlen.size ~/ 8,
    );

    final sei = Logic(name: 'seiLine');
    final prfSeedMode = Logic(name: 'prfSeedMode');
    final core = RiverCore(
      config,
      busConfig: wbConfig,
      prfSeedMode: prfSeedMode,
      supervisorExternalPending: sei,
    );
    core.input('clk').srcConnection! <= clk;
    core.input('reset').srcConnection! <= reset;
    await core.build();

    final storage = SparseMemoryStorage(
      addrWidth: addrWidth,
      dataWidth: config.mxlen.size,
      alignAddress: (addr) => addr,
      onInvalidRead: (addr, dataWidth) =>
          LogicValue.filled(dataWidth, LogicValue.zero),
    );
    final memRead = DataPortInterface(config.mxlen.size, addrWidth);
    final memWrite = DataPortInterface(config.mxlen.size, addrWidth);
    // ignore: unused_local_variable
    final model = MemoryModel(
      clk,
      reset,
      [wrapWriteForRegisterFile(memWrite)],
      [wrapReadForRegisterFile(memRead, clk: clk, readLatency: 0)],
      readLatency: 0,
      storage: storage,
    );

    final wbCyc = core.output('dataBus_CYC');
    final wbStb = core.output('dataBus_STB');
    final wbWe = core.output('dataBus_WE');
    final wbAdr = core.output('dataBus_ADR');

    memRead.en <= wbCyc & wbStb & ~wbWe;
    memRead.addr <= wbAdr;
    memWrite.en <= wbCyc & wbStb & wbWe;
    memWrite.addr <= wbAdr;
    memWrite.data <= core.output('dataBus_DAT_MOSI');

    final seedGate = Logic(name: 'seedGate');
    final wbAckReg = Logic(name: 'wbAck');
    final readyForAck = wbWe | memRead.valid;
    Sequential(clk, [
      If(
        reset,
        then: [wbAckReg < 0],
        orElse: [
          If(
            wbCyc & wbStb & ~wbAckReg & readyForAck,
            then: [wbAckReg < 1],
            orElse: [wbAckReg < 0],
          ),
        ],
      ),
    ]);
    core.input('dataBus_ACK').srcConnection! <= wbAckReg & ~seedGate;
    core.input('dataBus_DAT_MISO').srcConnection! <= memRead.data;

    reset.inject(1);
    seedGate.inject(1);
    prfSeedMode.inject(1);
    sei.inject(1);
    Simulator.registerAction(20, () {
      reset.put(0);
      storage.loadMemString(memString(program));
    });
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());

    for (final entry in regs.entries) {
      await clk.nextPosedge;
      core.regWritePort.en.inject(1);
      core.regWritePort.addr.inject(LogicValue.ofInt(entry.key, 5));
      core.regWritePort.data.inject(
        LogicValue.ofInt(entry.value, config.mxlen.size),
      );
    }
    await clk.nextPosedge;
    core.regWritePort.en.inject(0);
    seedGate.inject(0);
    prfSeedMode.inject(0);
    while (reset.value.toBool()) {
      await clk.nextPosedge;
    }

    var parked = false;
    var dropped = false;
    for (var i = 0; i < maxCycles; i++) {
      await clk.nextPosedge;
      final pc = core.pipeline.nextPc.value;
      if (!pc.isValid) continue;
      if (!dropped && pc.toInt() == dropPc) {
        sei.inject(0);
        dropped = true;
      }
      if (pc.toInt() == parkPc) {
        parked = true;
        break;
      }
    }
    for (var i = 0; i < 20; i++) {
      await clk.nextPosedge;
    }

    final out = <int, BigInt>{};
    for (var r = 1; r < 32; r++) {
      out[r] = core.regs.getData(LogicValue.ofInt(r, 5))!.toBigInt();
    }
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    return (regs: out, parked: parked, dropped: dropped);
  }

  for (final entry in configs.entries) {
    group(entry.key, () {
      test('csrs mip does not latch the PLIC line into SEIP', () async {
        // M-mode with interrupts off, so nothing is taken.
        //   csrr x6,mip       the line is high, so SEIP reads 1
        //   csrs mip,x11      x11 = SSIP
        //   (the line drops at 0x20)
        //   csrr x5,mip       SEIP must read 0, SSIP must read 1
        final program = <int, int>{
          0x00: 0x34402373, // csrr x6,mip
          0x04: 0x3445a073, // csrs mip,x11
          0x30: 0x344022f3, // csrr x5,mip
          0x40: 0x0000006f, // j .
        };
        final r = await run(
          entry.value(),
          program,
          {11: ssip},
          dropPc: 0x20,
          parkPc: 0x40,
        );
        expect(r.parked, isTrue, reason: 'the program did not reach its park');
        expect(r.dropped, isTrue, reason: 'the PLIC line did not drop');
        expect(
          r.regs[6]! & BigInt.from(seip),
          BigInt.from(seip),
          reason: 'csrr mip must show the PLIC line while it is high',
        );
        expect(
          r.regs[5]! & BigInt.from(ssip),
          BigInt.from(ssip),
          reason: 'the csrs did not set SSIP',
        );
        expect(
          r.regs[5]! & BigInt.from(seip),
          BigInt.zero,
          reason:
              'SEIP is still set after the PLIC line dropped. The csrs wrote '
              'the line value into the software SEIP bit.',
        );
      }, timeout: Timeout(Duration(minutes: 10)));

      test('csrc mip does not latch the PLIC line into SEIP', () async {
        //   csrs mip,x11      x11 = STIP, set it first
        //   csrc mip,x12      x12 = STIP, the line is still high
        //   (the line drops at 0x20)
        //   csrr x5,mip       SEIP and STIP must both read 0
        final program = <int, int>{
          0x00: 0x3445a073, // csrs mip,x11
          0x04: 0x34463073, // csrc mip,x12
          0x30: 0x344022f3, // csrr x5,mip
          0x40: 0x0000006f, // j .
        };
        final r = await run(
          entry.value(),
          program,
          {11: stip, 12: stip},
          dropPc: 0x20,
          parkPc: 0x40,
        );
        expect(r.parked, isTrue, reason: 'the program did not reach its park');
        expect(r.dropped, isTrue, reason: 'the PLIC line did not drop');
        expect(
          r.regs[5]! & BigInt.from(stip),
          BigInt.zero,
          reason: 'the csrc did not clear STIP',
        );
        expect(
          r.regs[5]! & BigInt.from(seip),
          BigInt.zero,
          reason:
              'SEIP is still set after the PLIC line dropped. The csrc wrote '
              'the line value into the software SEIP bit.',
        );
      }, timeout: Timeout(Duration(minutes: 10)));
    });
  }
}
