import 'dart:async';
import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../settle.dart';

/// Ssaia gives the hart the indirect CSRs of an IMSIC. The core sends each
/// *ireg and *topei access out on its IMSIC port and waits for the answer, so
/// the Ssaia tests put a small IMSIC model with random latency on that port.

/// One interrupt file of the bench IMSIC, with 63 identities.
class BenchFile {
  int eidelivery = 0;
  int eithreshold = 0;
  int eip = 0;
  int eie = 0;

  int get topei {
    final ready = eip & eie;
    for (var i = 1; i < 64; i++) {
      if (eithreshold != 0 && i >= eithreshold) break;
      if ((ready >> i) & 1 == 1) return (i << 16) | i;
    }
    return 0;
  }

  bool get pending => eidelivery == 1 && topei != 0;
}

typedef ImsicAccess = ({int level, int op, int isel, int wdata});

class ImsicBench {
  final files = [BenchFile(), BenchFile()];
  final log = <ImsicAccess>[];
  int protocolErrors = 0;
  final Random rng;

  /// The access with this log index finds the IMSIC in reset. It answers
  /// illegal and the file of the access goes back to its reset state.
  int? imsicResetAt;

  ImsicBench(int seed) : rng = Random(seed);

  // Returns the value before the op, or null for an illegal register.
  int? apply(ImsicAccess a) {
    final f = files[a.level];
    if (imsicResetAt == log.length - 1) {
      files[a.level] = BenchFile();
      return null;
    }
    if (a.op == RiverImsicCsrInterface.opTopeiRead) return f.topei;
    if (a.op == RiverImsicCsrInterface.opTopeiClaim) {
      final t = f.topei;
      if (t != 0) f.eip &= ~(1 << (t >> 16));
      return t;
    }
    int? old;
    void Function(int)? store;
    final mask63 = (1 << 63) - 1;
    if (a.isel == 0x70) {
      old = f.eidelivery;
      store = (v) => f.eidelivery = v & 1;
    } else if (a.isel == 0x72) {
      old = f.eithreshold;
      store = (v) => f.eithreshold = v & 0x3F;
    } else if (a.isel == 0x71 || (a.isel >= 0x73 && a.isel <= 0x7F)) {
      old = 0;
    } else if (a.isel.isOdd) {
      // RV64 has no odd eip or eie register.
      return null;
    } else if (a.isel == 0x80) {
      old = f.eip;
      store = (v) => f.eip = v & mask63 & ~1;
    } else if (a.isel == 0xC0) {
      old = f.eie;
      store = (v) => f.eie = v & mask63 & ~1;
    } else {
      old = 0;
    }
    final next = switch (a.op) {
      RiverImsicCsrInterface.opWrite => a.wdata,
      RiverImsicCsrInterface.opSet => old | a.wdata,
      RiverImsicCsrInterface.opClear => old & ~a.wdata,
      _ => old,
    };
    store?.call(next);
    return old;
  }
}

/// Runs [words] on rc1-f until the PC reaches [parkPc] and returns x0 to x31
/// as 'x0' to 'x31', and 'reachedPark'.
///
/// With [tiedOff] the core gets the tie-off port and no bench. With
/// [coreResetAt] the core reset goes high for 4 cycles when the bench takes
/// the access with that log index. [afterPark] runs with the Debug Module
/// ports of the core before the simulation ends.
///
/// With [harbor] the port goes to a real one-hart [HarborImsic] on the core
/// clock and [bench] is not used. [coreResetAt] then counts the requests that
/// the IMSIC takes. The result also has the IMSIC counts 'illegal',
/// 'aborted' and 'putBack'.
Future<Map<String, int>> runAia({
  required Map<int, int> words,
  required int parkPc,
  required ImsicBench bench,
  int maxCycles = 6000,
  bool randomLatency = true,
  bool tiedOff = false,
  bool harbor = false,
  int? coreResetAt,
  Future<void> Function(RiverCore core, Logic clk)? afterPark,
  RiverPipelineStages stages = RiverPipelineStages.single,
}) async {
  await Simulator.reset();
  final config = RiverCoreConfigV1.fullPipelined(
    stages: stages,
    aia: true,
    interrupts: [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      // The five stage pipeline needs the physical caches, which need paging.
      pagingModes: stages == RiverPipelineStages.single
          ? const [RiscVPagingMode.bare]
          : const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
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
  final midReset = Logic(name: 'midReset');
  final prfSeedMode = Logic(name: 'prfSeedMode');
  final imsic = tiedOff
      ? RiverImsicCsrInterface.tiedOff(64)
      : RiverImsicCsrInterface(64);

  final withDebug = afterPark != null;
  final core = RiverCore(
    config,
    busConfig: WishboneConfig(
      addressWidth: config.mxlen.size,
      dataWidth: config.mxlen.size,
      selWidth: config.mxlen.size ~/ 8,
    ),
    prfSeedMode: prfSeedMode,
    imsic: imsic,
    withDebug: withDebug,
  );
  core.input('clk').srcConnection! <= clk;
  // The memory model clears its storage on reset, so a reset in the middle
  // of a run goes to the core only.
  core.input('reset').srcConnection! <= reset | midReset;
  await core.build();

  // The IMSIC resets with the SoC only, so a core reset leaves its files.
  final HarborImsic? dut = harbor
      ? HarborImsic(
          harts: 1,
          levels: HarborImsicLevels.supervisorAndMachine,
          xlen: 64,
          sBase: 0x28000000,
          mBase: 0x24000000,
          sameClock: true,
        )
      : null;
  if (dut != null) {
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= reset;
    for (final e in dut.inputs.entries) {
      if (e.key.startsWith('bus_') || e.key.startsWith('mbus_')) {
        dut.input(e.key).srcConnection! <= Const(0, width: e.value.width);
      }
    }
    for (final (port, l) in [
      ('core_reset', imsic.coreReset),
      ('req_valid', imsic.reqValid),
      ('req_level', imsic.reqLevel),
      ('req_op', imsic.reqOp),
      ('req_isel', imsic.reqIsel),
      ('req_wdata', imsic.reqWdata),
      ('resp_ready', imsic.respReady),
    ]) {
      dut.input('csr0_$port').srcConnection! <= l;
    }
    imsic.reqReady <= dut.output('csr0_req_ready');
    imsic.respValid <= dut.output('csr0_resp_valid');
    imsic.respRdata <= dut.output('csr0_resp_rdata');
    imsic.respIllegal <= dut.output('csr0_resp_illegal');
    imsic.seip <= dut.seip;
    imsic.meip <= dut.meip!;
    await dut.build();
  }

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
      reset | midReset,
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
  core.input('dataBus_ACK').srcConnection! <= wbAckReg;
  core.input('dataBus_DAT_MISO').srcConnection! <= memRead.data;

  if (withDebug) {
    for (final p in [
      'debug_halt_req',
      'debug_resume_req',
      'debug_reg_read',
      'debug_reg_write',
      'debug_reg_addr',
      'debug_reg_wdata',
    ]) {
      core.input(p).inject(0);
    }
  }

  // The bench follows the Harbor IMSIC CSR port: a request phase on
  // req_valid and req_ready, then a response phase on resp_valid and
  // resp_ready. Each phase has a random latency. The bench changes its
  // outputs at the falling edge, so the core samples stable values at the
  // rising edge. While core_reset is high the bench drops what it holds and
  // takes nothing, as the Harbor IMSIC does.
  if (!tiedOff && !harbor) {
    imsic.reqReady.inject(0);
    imsic.respValid.inject(0);
    imsic.respRdata.inject(0);
    imsic.respIllegal.inject(0);
    imsic.seip.inject(bench.files[0].pending ? 1 : 0);
    imsic.meip.inject(bench.files[1].pending ? 1 : 0);
  }
  midReset.inject(0);

  bool high(Logic l) => l.value.isValid && l.value.toBool();
  var running = true;
  // 0 request phase, 1 waiting to answer, 2 answer on the port, 3 taken.
  var phase = 0;
  var delay = 0;
  var resetCycles = 0;
  int? answer;
  Future<void> benchLoop() async {
    while (running) {
      await clk.nextNegedge;
      if (!running) break;
      if (resetCycles > 0) {
        resetCycles--;
        midReset.put(resetCycles > 0 ? 1 : 0);
      }
      if (high(imsic.coreReset)) {
        imsic.reqReady.put(0);
        imsic.respValid.put(0);
        imsic.respIllegal.put(0);
        phase = 0;
      } else {
        switch (phase) {
          case 0:
            // The core samples at the next rising edge the req_ready put
            // here.
            if (high(imsic.respReady)) bench.protocolErrors++;
            final ready = !randomLatency || bench.rng.nextInt(3) == 0;
            imsic.reqReady.put(ready ? 1 : 0);
            if (ready && high(imsic.reqValid)) {
              final access = (
                level: imsic.reqLevel.value.toInt(),
                op: imsic.reqOp.value.toInt(),
                isel: imsic.reqIsel.value.toInt(),
                wdata: imsic.reqWdata.value.toBigInt().toSigned(64).toInt(),
              );
              bench.log.add(access);
              answer = bench.apply(access);
              phase = 1;
              delay = randomLatency ? bench.rng.nextInt(5) : 0;
              if (coreResetAt == bench.log.length - 1) resetCycles = 5;
            }
          case 1:
            imsic.reqReady.put(0);
            if (high(imsic.reqValid)) bench.protocolErrors++;
            if (delay > 0) {
              delay--;
            } else {
              imsic.respValid.put(1);
              imsic.respRdata.put(
                LogicValue.ofBigInt(
                  BigInt.from(answer ?? 0).toUnsigned(64),
                  64,
                ),
              );
              imsic.respIllegal.put(answer == null ? 1 : 0);
              // With resp_ready already high the next rising edge takes it.
              phase = high(imsic.respReady) ? 3 : 2;
            }
          case 2:
            if (high(imsic.respReady)) {
              // The core takes the response at the next rising edge.
              phase = 3;
            }
          case 3:
            imsic.respValid.put(0);
            imsic.respIllegal.put(0);
            phase = 0;
        }
      }
      imsic.seip.put(bench.files[0].pending ? 1 : 0);
      imsic.meip.put(bench.files[1].pending ? 1 : 0);
    }
  }

  // With the Harbor IMSIC this only checks that the core holds a request
  // until it is taken, and makes the core reset.
  Future<void> harborLoop() async {
    var takes = 0;
    var waiting = false;
    while (running) {
      await clk.nextNegedge;
      if (!running) break;
      if (resetCycles > 0) {
        resetCycles--;
        midReset.put(resetCycles > 0 ? 1 : 0);
      }
      final inReset = high(imsic.coreReset);
      if (waiting && !inReset && !high(imsic.reqValid)) {
        bench.protocolErrors++;
      }
      final valid = high(imsic.reqValid) && !inReset;
      final take = valid && high(imsic.reqReady);
      waiting = valid && !take;
      if (take) {
        if (coreResetAt == takes) resetCycles = 5;
        takes++;
      }
    }
  }

  reset.inject(1);
  prfSeedMode.inject(1);
  Simulator.registerAction(20, () {
    reset.put(0);
    storage.loadMemString(sb.toString());
  });
  Simulator.setMaxSimTime(40000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  prfSeedMode.inject(0);
  if (harbor) {
    unawaited(harborLoop());
  } else if (!tiedOff) {
    unawaited(benchLoop());
  }

  while (reset.value.toBool()) {
    await clk.nextPosedge;
  }

  var reachedPark = false;
  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;
    final pc = core.pipeline.nextPc.value;
    if (!pc.isValid) continue;
    if (pc.toInt() == parkPc && !high(midReset)) {
      reachedPark = true;
      break;
    }
  }
  await settleCommit(clk);
  if (reachedPark && afterPark != null) await afterPark(core, clk);
  running = false;

  int reg(int r) => core.regs.getData(LogicValue.ofInt(r, 5))?.toInt() ?? -1;

  final out = {
    'reachedPark': reachedPark ? 1 : 0,
    for (var r = 0; r < 32; r++) 'x$r': reg(r),
    if (dut != null) ...{
      'illegal': dut.illegalCsrCount.value.toInt(),
      'aborted': dut.abortedCsrCount.value.toInt(),
      'putBack': dut.putBackCount.value.toInt(),
    },
  };

  expect(bench.protocolErrors, 0, reason: 'the core broke the port protocol');
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return out;
}

/// Holds debug_halt_req until the core reports it is halted.
Future<void> debugHalt(RiverCore core, Logic clk) async {
  await clk.nextNegedge;
  core.input('debug_halt_req').put(1);
  for (var i = 0; i < 2000; i++) {
    await clk.nextNegedge;
    if (core.output('debug_halted').value.toBool()) {
      core.input('debug_halt_req').put(0);
      return;
    }
  }
  fail('the core did not halt');
}

/// One abstract register access, as the Debug Module does it: the request
/// stays high until debug_reg_ready, then drops after that clock edge. The
/// Debug Module needs one more edge before it can start the next command.
Future<({int data, bool error})> debugAccess(
  RiverCore core,
  Logic clk,
  int regno, {
  int? write,
}) async {
  await clk.nextNegedge;
  core.input('debug_reg_addr').put(regno);
  core
      .input('debug_reg_wdata')
      .put(LogicValue.ofBigInt(BigInt.from(write ?? 0).toUnsigned(64), 64));
  final req = core.input(write == null ? 'debug_reg_read' : 'debug_reg_write');
  req.put(1);
  for (var i = 0; i < 2000; i++) {
    await clk.nextNegedge;
    if (core.output('debug_reg_ready').value.toBool()) {
      final data = core
          .output('debug_reg_rdata')
          .value
          .toBigInt()
          .toSigned(64)
          .toInt();
      final error = core.output('debug_reg_error').value.toBool();
      await clk.nextPosedge;
      req.put(0);
      await clk.nextPosedge;
      return (data: data, error: error);
    }
  }
  fail('the abstract access to 0x${regno.toRadixString(16)} never finished');
}

// Encoders for the few instructions these programs use.
int _i(int op, int f3, int rd, int rs1, int imm) =>
    ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
int addi(int rd, int rs1, int imm) => _i(0x13, 0, rd, rs1, imm);
int slli(int rd, int rs1, int sh) => _i(0x13, 1, rd, rs1, sh);
int csrrw(int rd, int csr, int rs1) => _i(0x73, 1, rd, rs1, csr);
int csrrs(int rd, int csr, int rs1) => _i(0x73, 2, rd, rs1, csr);
int csrrc(int rd, int csr, int rs1) => _i(0x73, 3, rd, rs1, csr);
int csrrwi(int rd, int csr, int uimm) => _i(0x73, 5, rd, uimm, csr);
int csrrsi(int rd, int csr, int uimm) => _i(0x73, 6, rd, uimm, csr);
int csrrci(int rd, int csr, int uimm) => _i(0x73, 7, rd, uimm, csr);
int csrr(int rd, int csr) => csrrs(rd, csr, 0);
int csrw(int csr, int rs1) => csrrw(0, csr, rs1);
int _b(int f3, int rs1, int rs2, int off) =>
    (((off >> 12) & 1) << 31) |
    (((off >> 5) & 0x3F) << 25) |
    (rs2 << 20) |
    (rs1 << 15) |
    (f3 << 12) |
    (((off >> 1) & 0xF) << 8) |
    (((off >> 11) & 1) << 7) |
    0x63;
int beq(int rs1, int rs2, int off) => _b(0, rs1, rs2, off);
int bne(int rs1, int rs2, int off) => _b(1, rs1, rs2, off);
const park = 0x0000006f;
const mret = 0x30200073;
const nop = 0x00000013;

const siselect = 0x150, sireg = 0x151, stopei = 0x15C, stopi = 0xDB0;
const miselect = 0x350, mireg = 0x351, mtopei = 0x35C, mtopi = 0xFB0;
const mtvec = 0x305, stvec = 0x105, mstatus = 0x300, mepc = 0x341;
const mcause = 0x342, scause = 0x142, mie = 0x304, mideleg = 0x303;
const mip = 0x344, mvien = 0x308, mvip = 0x309;

/// Lays out [code] from address 0 and adds an M-mode trap handler at 0x200
/// that puts mcause in x28 and x31 = 1, then parks at 0x208.
Map<int, int> program(List<int> code, {Map<int, int> extra = const {}}) => {
  0x00: addi(5, 0, 0x200),
  0x04: csrw(mtvec, 5),
  for (var i = 0; i < code.length; i++) 0x08 + 4 * i: code[i],
  0x200: csrr(28, mcause),
  0x204: addi(31, 0, 1),
  0x208: park,
  ...extra,
};

/// Like [program], but the handler counts traps in x31, puts mcause in x28
/// and returns to the instruction after the one that trapped.
Map<int, int> skipProgram(List<int> code, {Map<int, int> extra = const {}}) => {
  0x00: addi(5, 0, 0x200),
  0x04: csrw(mtvec, 5),
  for (var i = 0; i < code.length; i++) 0x08 + 4 * i: code[i],
  0x200: csrr(28, mcause),
  0x204: addi(31, 31, 1),
  0x208: csrr(27, mepc),
  0x20c: addi(27, 27, 4),
  0x210: csrw(mepc, 27),
  0x214: mret,
  ...extra,
};

/// The PC of the last word of [code] in [program] or [skipProgram].
int lastPc(List<int> code) => 0x08 + 4 * (code.length - 1);

/// Code that drops to S-mode at 0x100.
const toSupervisor = <int>[
  0x00100493, // addi x9, x0, 1
  0x00b49493, // slli x9, x9, 11, MPP = S
  0x10000513, // addi x10, x0, 0x100
  0x30049073, // csrw mstatus, x9
  0x34151073, // csrw mepc, x10
  mret,
];

const lvlS = 0, lvlM = 1;
const opRd = RiverImsicCsrInterface.opRead;
const opWr = RiverImsicCsrInterface.opWrite;
const opSet = RiverImsicCsrInterface.opSet;
const opClr = RiverImsicCsrInterface.opClear;
const opTRd = RiverImsicCsrInterface.opTopeiRead;
const opTClaim = RiverImsicCsrInterface.opTopeiClaim;
