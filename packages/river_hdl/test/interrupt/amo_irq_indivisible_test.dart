import 'dart:async';
import 'dart:io';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// An AMO must be indivisible with respect to an async interrupt.
///
/// #91: the core took a timer interrupt in the middle of a microcoded AMO. The
/// whole read-modify-write runs at mopStep==0, so mopStep alone is not a clean
/// instruction boundary. On silicon the posted write commits, but rd and the PC
/// do not retire, so the instruction runs again and applies the operation twice.
/// A ticket spinlock then skips a ticket and deadlocks. exec.dart:988 now gates
/// the interrupt on `mopStep==0 & ~memRead.en & ~memWrite.en & ~rdWrite.en`.
///
/// [amo_ticket_lost_test] proves the AMO alone keeps its increments, but it runs
/// with `interrupts: []` and never fires one. This test fires a timer interrupt
/// REPEATEDLY, at drifting offsets, while an amoadd loop runs through the REAL
/// D-cache with real memory latency. One run therefore lands the interrupt at
/// many different points of the RMW window. The counter must end at exactly N:
/// less than N is a lost increment, more than N is a split RMW applied twice.
///
///   0x00 csrw mtvec, x5        ; x5 = 0x200
///   0x04 csrw mie, x6          ; x6 = MTIE
///   0x08 csrs mstatus, x7      ; x7 = MIE
///   0x0c addi x28, x0, 1       ; increment
///   0x10 addi x29, x0, N       ; count
///   0x14 loop: amoadd.w x30, x28, (x10)   ; x10 = 0x80001000 (cached)
///   0x18 addi x29, x29, -1
///   0x1c bnez x29, loop
///   0x20 jal x0, 0             ; park
///   0x200 mret                 ; handler
Future<Map<String, int>> runAmoIrq({
  required int n,
  required int memLatency,
  int maxCycles = 80000,
  bool five = false,
}) async {
  await Simulator.reset();

  final config = five
      ? _five()
      : RiverCoreConfigV1.full(
          interrupts: [],
          mmu: HarborMmuConfig(
            mxlen: RiscVMxlen.rv64,
            pagingModes: const [RiscVPagingMode.bare],
            tlbLevels: const [],
            pmp: HarborPmpConfig.none,
          ),
          clock: const HarborClockConfig(
            name: 'sysclk',
            rate: HarborFixedClockRate(48000000),
          ),
        );

  const handlerPc = 0x200;
  const loopPc = 0x14;
  const parkPc = 0x20;
  const counterAddr = 0x80001000;

  final words = <int, int>{
    0x00: 0x30529073, // csrw mtvec, x5
    0x04: 0x30431073, // csrw mie, x6
    0x08: 0x3003a073, // csrs mstatus, x7
    0x0c: 0x00100e13, // addi x28, x0, 1
    0x10: ((n & 0xFFF) << 20) | (29 << 7) | 0x13, // addi x29, x0, N
    0x14: 0x01c52f2f, // amoadd.w x30, x28, (x10)
    0x18: 0xfffe8e93, // addi x29, x29, -1
    0x1c: 0xfe0e9ce3, // bnez x29, -8
    0x20: 0x0000006f, // jal x0, 0 (park)
    handlerPc: 0x30200073, // mret
  };

  final bytes = <int, int>{};
  words.forEach((addr, w) {
    for (var b = 0; b < 4; b++) {
      bytes[addr + b] = (w >> (b * 8)) & 0xFF;
    }
  });
  final maxA = bytes.keys.reduce((a, b) => a > b ? a : b);
  final sb = StringBuffer('@0\n');
  for (var a = 0; a <= maxA + 1; a++) {
    sb.write((bytes[a] ?? 0).toRadixString(16).padLeft(2, '0'));
    sb.write(' ');
  }

  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic();
  final timerIrq = Logic(name: 'timerIrq');

  final addrWidth = config.mxlen.size;
  final wbConfig = WishboneConfig(
    addressWidth: addrWidth,
    dataWidth: config.mxlen.size,
    selWidth: config.mxlen.size ~/ 8,
  );

  final prfSeedMode = Logic(name: 'prfSeedMode');
  final core = RiverCore(
    config,
    busConfig: wbConfig,
    prfSeedMode: prfSeedMode,
    timerPending: timerIrq,
  );

  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;

  await core.build();

  final wavePath = Platform.environment['RIVER_WAVE'];
  if (wavePath != null && wavePath.isNotEmpty) {
    core.dumpWaves(outputPath: wavePath);
  }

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
  final mem = MemoryModel(
    clk,
    reset,
    [wrapWriteForRegisterFile(memWrite)],
    [wrapReadForRegisterFile(memRead, clk: clk, readLatency: memLatency)],
    readLatency: memLatency,
    storage: storage,
  );

  final wbCyc = core.output('dataBus_CYC');
  final wbStb = core.output('dataBus_STB');
  final wbWe = core.output('dataBus_WE');
  final wbAdr = core.output('dataBus_ADR');
  final wbDatMosi = core.output('dataBus_DAT_MOSI');

  memRead.en <= wbCyc & wbStb & ~wbWe;
  memRead.addr <= wbAdr;
  memWrite.en <= wbCyc & wbStb & wbWe;
  memWrite.addr <= wbAdr;
  memWrite.data <= wbDatMosi;

  final wbAckReg = Logic(name: 'wbAck');
  // A line refill holds CYC while the address moves, so the read data of a
  // new address needs the full latency again.
  Logic settled = Const(1);
  if (five && memLatency >= 2) {
    final lastAdr = Logic(name: 'wbLastAdr', width: wbAdr.width);
    final age = Logic(name: 'wbBeatAge', width: 8);
    final same = wbAdr.eq(lastAdr);
    Sequential(clk, [
      lastAdr < wbAdr,
      If(
        ~(wbCyc & wbStb) | ~same,
        then: [age < 0],
        orElse: [
          If(age.lt(255), then: [age < age + 1]),
        ],
      ),
    ]);
    settled = same & age.gte(memLatency - 2);
  }
  final readyForAck = wbWe | (memRead.valid & settled);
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

  final seedGate = Logic(name: 'seedGate');
  core.input('dataBus_ACK').srcConnection! <= wbAckReg & ~seedGate;
  core.input('dataBus_DAT_MISO').srcConnection! <= memRead.data;

  final initRegisters = {
    Register.x5: handlerPc, // mtvec
    Register.x6: 1 << 7, // MTIE
    Register.x7: 1 << 3, // MIE
    Register.x10: counterAddr,
  };

  reset.inject(1);
  timerIrq.inject(0);
  seedGate.inject(1);
  prfSeedMode.inject(1);

  Simulator.registerAction(20, () {
    reset.put(0);
    storage.loadMemString(sb.toString());
  });

  Simulator.setMaxSimTime(40000000);
  unawaited(Simulator.run());

  await clk.nextPosedge;
  for (final regState in initRegisters.entries) {
    core.regWritePort.en.inject(1);
    core.regWritePort.addr.inject(LogicValue.ofInt(regState.key.value, 5));
    core.regWritePort.data.inject(
      LogicValue.ofInt(regState.value, config.mxlen.size),
    );
    await clk.nextPosedge;
  }
  core.regWritePort.en.inject(0);
  seedGate.inject(0);
  prfSeedMode.inject(0);

  while (reset.value.toBool()) {
    await clk.nextPosedge;
  }

  // Fire the timer again and again, with a gap that drifts, so the interrupt
  // lands at many different points of the AMO read-modify-write window. The
  // handler is one mret and cannot clear MTIP itself, so the testbench lowers
  // the line as soon as the handler is reached.
  //
  // The gap must exceed one loop iteration, or a raise keeps landing in the
  // same amoadd and the loop makes no progress. The gap comes from a timed
  // iteration rather than a cycle count, because the cost of a microcode step
  // moves with the core: a gap that held one iteration before microcode
  // prefetch holds about four after, and too few raises then reach the
  // read-modify-write window to prove anything.
  var irqHigh = false;
  var taken = 0;
  var nextRaise = -1;
  var gapIndex = 0;
  var reachedPark = false;
  var atLoop = false;
  var loopEntry = -1;
  var iterLen = 0;
  var loopEntries = 0;

  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;

    final pc = core.pipeline.nextPc.value;
    if (!pc.isValid) continue;
    final p = pc.toInt();

    // Time the second iteration undisturbed, then start raising. The first
    // iteration is cold because it fetches the loop body.
    final onLoop = p == loopPc;
    if (onLoop && !atLoop) {
      loopEntries++;
      if (loopEntries == 3) {
        iterLen = i - loopEntry;
        nextRaise = i;
      }
      loopEntry = i;
    }
    atLoop = onLoop;

    if (!irqHigh && nextRaise >= 0 && i >= nextRaise) {
      timerIrq.inject(1);
      irqHigh = true;
    }

    if (irqHigh && p == handlerPc) {
      timerIrq.inject(0);
      irqHigh = false;
      taken++;
      // A drifting gap (coprime steps) walks the raise point across the whole
      // AMO window instead of locking onto one alignment.
      gapIndex++;
      nextRaise = i + iterLen + (gapIndex * 53) % iterLen;
    }

    if (p == parkPc) {
      reachedPark = true;
      break;
    }
  }

  for (var i = 0; i < 40; i++) {
    await clk.nextPosedge;
  }

  final counter = storage
      .getData(LogicValue.ofInt(counterAddr, config.mxlen.size))
      ?.toInt();
  final x29 = core.regs
      .getData(LogicValue.ofInt(Register.x29.value, 5))
      ?.toInt();
  final x30 = core.regs
      .getData(LogicValue.ofInt(Register.x30.value, 5))
      ?.toInt();

  await Simulator.endSimulation();
  await Simulator.simulationEnded;

  return {
    'reachedPark': reachedPark ? 1 : 0,
    'taken': taken,
    'counter': counter ?? -1,
    'x29': x29 ?? -1,
    'x30': x30 ?? -1,
  };
}

/// The five stage build. Its physical L1s need Sv39 in the config. The PMA
/// memory holds the code and the counter, so the L1s see both.
RiverCoreConfig _five() => RiverCoreConfigV1.fullPipelined(
  interrupts: [],
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
    pma: const HarborPmaConfig(
      regions: [
        HarborPmaRegion(start: 0, size: 0x10000),
        HarborPmaRegion(start: 0x80000000, size: 0x10000),
      ],
    ),
  ),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

void main() {
  for (final (five, memLatency) in [
    (false, 0),
    (false, 4),
    (true, 0),
    (true, 4),
  ]) {
    test(
      'amoadd keeps exactly N increments under repeated timer IRQs '
      '(memLatency=$memLatency${five ? ', five stage' : ''})',
      timeout: Timeout(Duration(minutes: 15)),
      () async {
        const n = 16;
        final r = await runAmoIrq(n: n, memLatency: memLatency, five: five);

        expect(r['reachedPark'], 1, reason: 'core did not reach the park PC');
        // The test is only meaningful if interrupts actually fired.
        expect(
          r['taken'],
          greaterThanOrEqualTo(4),
          reason: 'too few interrupts taken to cover the RMW window',
        );
        expect(r['x29'], 0, reason: 'loop did not run N times');
        expect(
          r['counter'],
          n,
          reason:
              'counter=${r['counter']} after $n amoadd with ${r['taken']} IRQs: '
              'less than $n is a lost increment, more is a split RMW',
        );
        expect(
          r['x30'],
          n - 1,
          reason: 'last amoadd returned the wrong old value',
        );
      },
    );
  }
}
