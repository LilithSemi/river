import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// The SBI supervisor-timer relay. Weir has no Sstc, so `set_timer` arms the
/// CLINT machine timer and the M-mode timer trap relays it to S-mode by setting
/// `mip.STIP`. Linux takes scause 5, and its handler calls `set_timer` again,
/// which clears `mip.STIP` and re-arms. If that clear does not stick, the
/// handler returns onto a still-pending STIP and the hart retakes the same trap
/// forever. On Delta silicon that is 19400 traps a second, every one scause 5,
/// and the boot never finishes.
///
/// `mip` has a hardware writer that runs every cycle (csr.dart drives
/// `mipBd.wrEn` to a constant 1 and rebuilds the word from a backdoor read), so
/// a software clear and that echo share one register. These cases cover the set,
/// the delivery to S-mode, and both clear paths: S-mode through the `sip` alias
/// and M-mode through `mip` itself.
Future<Map<String, int>> runCsrTest({
  required String memString,
  required Map<Register, int> initRegisters,
  int? handlerPc,
  int? smodePc,
  int maxCycles = 2500,
}) async {
  await Simulator.reset();
  final config = RiverCoreConfigV1.full(
    interrupts: [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
    ),
    clock: const HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(48000000),
    ),
  );

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final prfSeedMode = Logic(name: 'prfSeedMode');
  final core = RiverCore(
    config,
    busConfig: WishboneConfig(
      addressWidth: config.mxlen.size,
      dataWidth: config.mxlen.size,
      selWidth: config.mxlen.size ~/ 8,
    ),
    prfSeedMode: prfSeedMode,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  await core.build();

  final storage = SparseMemoryStorage(
    addrWidth: config.mxlen.size,
    dataWidth: config.mxlen.size,
    alignAddress: (addr) => addr,
    onInvalidRead: (addr, dataWidth) =>
        LogicValue.filled(dataWidth, LogicValue.zero),
  );
  final memRead = DataPortInterface(config.mxlen.size, config.mxlen.size);
  final memWrite = DataPortInterface(config.mxlen.size, config.mxlen.size);
  // ignore: unused_local_variable
  final mem = MemoryModel(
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
  memRead.en <= wbCyc & wbStb & ~wbWe;
  memRead.addr <= core.output('dataBus_ADR');
  memWrite.en <= wbCyc & wbStb & wbWe;
  memWrite.addr <= core.output('dataBus_ADR');
  memWrite.data <= core.output('dataBus_DAT_MOSI');

  final wbAckReg = Logic(name: 'wbAck');
  Sequential(clk, [
    If(
      reset,
      then: [wbAckReg < 0],
      orElse: [
        If(
          wbCyc & wbStb & ~wbAckReg & (wbWe | memRead.valid),
          then: [wbAckReg < 1],
          orElse: [wbAckReg < 0],
        ),
      ],
    ),
  ]);

  final seedGate = Logic(name: 'seedGate');
  core.input('dataBus_ACK').srcConnection! <= wbAckReg & ~seedGate;
  core.input('dataBus_DAT_MISO').srcConnection! <= memRead.data;

  reset.inject(1);
  seedGate.inject(1);
  prfSeedMode.inject(1);

  Simulator.registerAction(20, () {
    reset.put(0);
    storage.loadMemString(memString);
  });
  Simulator.setMaxSimTime(4000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;

  // x1 absorbs a lost first write. The register file drops the first write this
  // loop issues, so a real seed in that slot vanishes and the program then runs
  // with a zero where it expected a value.
  final seeds = {Register.x1: 0, ...initRegisters};
  for (final regState in seeds.entries) {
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

  int reg(Register r) =>
      core.regs.getData(LogicValue.ofInt(r.value, 5))?.toInt() ?? -1;

  // Fail loudly rather than running a program whose inputs went missing.
  final badSeeds = initRegisters.entries
      .where((e) => reg(e.key) != e.value)
      .map((e) => '${e.key.name}=${reg(e.key)} want ${e.value}')
      .toList();

  var entries = 0;
  var reachedSmode = false;
  var wasAtHandler = false;
  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;
    final pc = core.pipeline.nextPc.value;
    if (!pc.isValid) continue;
    final p = pc.toInt();
    if (smodePc != null && p == smodePc) reachedSmode = true;
    final atHandler = handlerPc != null && p == handlerPc;
    if (atHandler && !wasAtHandler) entries++;
    wasAtHandler = atHandler;
  }

  final out = {
    'entries': entries,
    'reachedSmode': reachedSmode ? 1 : 0,
    'x27': reg(Register.x27),
    'x28': reg(Register.x28),
    'x29': reg(Register.x29),
    'x30': reg(Register.x30),
    'badSeeds': badSeeds.length,
  };

  await Simulator.endSimulation();
  await Simulator.simulationEnded;

  expect(badSeeds, isEmpty, reason: 'register seeding failed');
  return out;
}

String _encode(Map<int, int> words) {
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
  return sb.toString();
}

/// M-mode setup, mret into an S-mode spin, and an S-mode handler. [clearStip]
/// picks whether the handler clears the pending bit before it returns.
String relayProgram({required bool clearStip}) => _encode({
  0x00: 0x00000013, // nop (warmup)
  0x04: 0x00000013, // nop
  0x08: 0x30329073, // csrw mideleg, x5   delegate the S timer
  0x0c: 0x30431073, // csrw mie, x6       STIE
  0x10: 0x10539073, // csrw stvec, x7     S handler base
  0x14: 0x30049073, // csrw mstatus, x9   MPP=S, SIE=1
  0x18: 0x34151073, // csrw mepc, x10     S-mode spin
  0x1c: 0x34442073, // csrs mip, x8       set STIP
  0x20: 0x30200073, // mret
  0x100: 0x0000006f, // j 0x100           S-mode spin, this is sepc
  0x200: 0x14202e73, // csrr x28, scause
  0x204: 0x14102ef3, // csrr x29, sepc
  0x208: 0x001f0f13, // addi x30, x30, 1  handler entry count
  0x20c: clearStip
      ? 0x14443073 // csrc sip, x8        clear the pending bit
      : 0x00000013, // nop                leave it pending
  0x210: 0x10200073, // sret
});

/// The sequence Linux actually runs on every tick: its handler masks sie.STIE
/// and leaves STIP pending, relying on the mask to stop re-entry, then calls
/// set_timer later to clear and re-arm. If the mask does not take, the handler
/// is re-entered the instant it returns and never reaches set_timer.
String maskStieProgram() => _encode({
  0x00: 0x00000013, // nop (warmup)
  0x04: 0x00000013, // nop
  0x08: 0x30329073, // csrw mideleg, x5
  0x0c: 0x30431073, // csrw mie, x6       STIE
  0x10: 0x10539073, // csrw stvec, x7
  0x14: 0x30049073, // csrw mstatus, x9   MPP=S, SIE=1
  0x18: 0x34151073, // csrw mepc, x10
  0x1c: 0x34442073, // csrs mip, x8       set STIP
  0x20: 0x30200073, // mret
  0x100: 0x0000006f, // j 0x100           S-mode spin
  0x200: 0x14202e73, // csrr x28, scause
  0x204: 0x14102ef3, // csrr x29, sepc
  0x208: 0x001f0f13, // addi x30, x30, 1  handler entry count
  0x20c: 0x10443073, // csrc sie, x8      mask STIE, STIP stays pending
  0x210: 0x10200073, // sret
});

/// Set and clear `mip.STIP` from M-mode with no interrupt enabled, reading the
/// register back after each. This is the write path the SBI timer call uses.
String mipClearProgram() => _encode({
  0x00: 0x00000013, // nop (warmup)
  0x04: 0x00000013, // nop
  0x08: 0x34442073, // csrs mip, x8     set STIP
  0x0c: 0x34402df3, // csrr x27, mip    readback after set
  0x10: 0x34443073, // csrc mip, x8     clear STIP
  0x14: 0x34402e73, // csrr x28, mip    readback after clear
  0x18: 0x00000013, // nop
  0x1c: 0x00000013, // nop
  0x20: 0x0000006f, // j 0x20           park
});

void main() {
  const stip = 1 << 5;
  final relaySeeds = {
    Register.x5: stip, // mideleg
    Register.x6: stip, // mie.STIE
    Register.x7: 0x200, // stvec
    Register.x8: stip, // the STIP bit
    Register.x9: (1 << 11) | (1 << 1), // mstatus MPP=S, SIE=1
    Register.x10: 0x100, // mepc
  };

  test(
    'a delegated timer interrupt reaches S-mode as scause 5',
    timeout: Timeout(Duration(minutes: 6)),
    () async {
      final result = await runCsrTest(
        memString: relayProgram(clearStip: false),
        initRegisters: relaySeeds,
        handlerPc: 0x200,
        smodePc: 0x100,
        maxCycles: 2000,
      );

      expect(
        result['entries'],
        greaterThan(0),
        reason: 'STIP never vectored to stvec',
      );
      // Do not assert the PC reached the spin. STIP stays pending here, so the
      // core is redirected before it fetches there, and sepc proves the entry.
      // RV64 scause: interrupt bit 63, cause 5 (supervisor timer).
      expect(
        result['x28'],
        (1 << 63) | 5,
        reason: 'wrong scause for the supervisor timer',
      );
      expect(
        result['x29'],
        0x100,
        reason: 'sepc must be the interrupted S-mode PC',
      );
    },
  );

  test(
    'clearing STIP through sip stops the interrupt re-firing',
    timeout: Timeout(Duration(minutes: 6)),
    () async {
      final result = await runCsrTest(
        memString: relayProgram(clearStip: true),
        initRegisters: relaySeeds,
        handlerPc: 0x200,
        smodePc: 0x100,
        maxCycles: 2500,
      );

      expect(
        result['entries'],
        greaterThan(0),
        reason: 'the handler never ran, so the clear is untested',
      );
      expect(
        result['entries'],
        1,
        reason:
            'handler ran ${result['entries']} times: clearing the pending bit '
            'did not stop the interrupt re-firing',
      );
    },
  );

  test(
    'masking sie.STIE stops the interrupt re-firing with STIP still pending',
    timeout: Timeout(Duration(minutes: 6)),
    () async {
      final result = await runCsrTest(
        memString: maskStieProgram(),
        initRegisters: relaySeeds,
        handlerPc: 0x200,
        smodePc: 0x100,
        maxCycles: 2500,
      );

      expect(
        result['entries'],
        greaterThan(0),
        reason: 'the handler never ran, so the mask is untested',
      );
      // This is what Linux does on every tick. If the mask does not take, the
      // hart re-enters the handler forever and never reaches sbi_set_timer,
      // which is the Delta storm: thousands of scause-5 traps a second while
      // the firmware's set_timer counter shows only tens.
      expect(
        result['entries'],
        1,
        reason:
            'handler ran ${result['entries']} times: masking sie.STIE did not '
            'stop re-entry while STIP stayed pending',
      );
    },
  );

  test(
    'STIP set then cleared from M-mode reads back clear',
    timeout: Timeout(Duration(minutes: 6)),
    () async {
      final result = await runCsrTest(
        memString: mipClearProgram(),
        initRegisters: {Register.x8: stip},
        maxCycles: 1200,
      );

      expect(
        result['x27']! & stip,
        stip,
        reason: 'csrs mip did not set STIP, so the clear is untested',
      );
      // The hardware writer rebuilds mip every cycle from a backdoor read. If
      // that echo carries a pre-clear value, this reads back still pending.
      expect(
        result['x28']! & stip,
        0,
        reason:
            'csrc mip left STIP set (mip=0x${result['x28']!.toRadixString(16)})',
      );
    },
  );
}
