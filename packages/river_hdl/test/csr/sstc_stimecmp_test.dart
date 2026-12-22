@Timeout(Duration(minutes: 30))
library;

import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

import '../settle.dart';

/// Sstc gives the supervisor its own timer compare. Without it every supervisor
/// tick costs an SBI call into machine-mode firmware, which arms the CLINT and
/// takes a second trap to relay the machine timer back as `mip.STIP`. On Delta
/// that round trip costs more than the tick period, so each re-arm lands in the
/// past and the kernel stops making progress.
///
/// Firmware decides which path to use by setting `menvcfg.STCE` and reading it
/// back, so these cases pin that handshake as much as the comparator: STCE must
/// stick when the hardware can honour it, STIP must follow
/// `time >= stimecmp` once it does, and STIP must stay software-owned while
/// STCE is clear so the relay keeps working.
Future<Map<String, int>> runSstc({
  required Map<int, int> words,
  required int parkPc,
  bool wireTime = true,
  int maxCycles = 4000,
}) async {
  await Simulator.reset();
  final config = RiverCoreConfigV1.full(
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

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final prfSeedMode = Logic(name: 'prfSeedMode');

  // A free-running counter stands in for the CLINT's mtime. genip wires the
  // real one from `mtime_val`; a core built with no time source at all is the
  // [wireTime] false case, where STCE must refuse to stick.
  Logic? timeCnt;
  if (wireTime) {
    timeCnt = Logic(name: 'timeCnt', width: 64);
    Sequential(clk, reset: reset, [timeCnt < timeCnt + 1]);
  }

  final core = RiverCore(
    config,
    busConfig: WishboneConfig(
      addressWidth: config.mxlen.size,
      dataWidth: config.mxlen.size,
      selWidth: config.mxlen.size ~/ 8,
    ),
    prfSeedMode: prfSeedMode,
    timeIn: timeCnt,
  );
  core.input('clk').srcConnection! <= clk;
  core.input('reset').srcConnection! <= reset;
  await core.build();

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

  core.input('dataBus_ACK').srcConnection! <= wbAckReg;
  core.input('dataBus_DAT_MISO').srcConnection! <= memRead.data;

  reset.inject(1);
  prfSeedMode.inject(1);
  Simulator.registerAction(20, () {
    reset.put(0);
    storage.loadMemString(sb.toString());
  });
  Simulator.setMaxSimTime(4000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  prfSeedMode.inject(0);

  while (reset.value.toBool()) {
    await clk.nextPosedge;
  }

  var reachedPark = false;
  for (var i = 0; i < maxCycles; i++) {
    await clk.nextPosedge;
    final pc = core.pipeline.nextPc.value;
    if (!pc.isValid) continue;
    if (pc.toInt() == parkPc) {
      reachedPark = true;
      break;
    }
  }
  await settleCommit(clk);

  int reg(Register r) =>
      core.regs.getData(LogicValue.ofInt(r.value, 5))?.toInt() ?? -1;

  final out = {
    'reachedPark': reachedPark ? 1 : 0,
    'x28': reg(Register.x28),
    'x29': reg(Register.x29),
    'x30': reg(Register.x30),
  };

  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return out;
}

// Encodings used below, all M-mode:
//   addi x5, x0, 1          0x00100293
//   slli x5, x5, 63         0x03f29293
//   csrs menvcfg, x5        0x30a2a073
//   csrr x28, menvcfg       0x30a02e73
//   srli x28, x28, 63       0x03fe5e13
//   addi x6, x0, 1          0x00100313
//   addi x6, x0, -1         0xfff00313
//   csrw stimecmp, x6       0x14d31073
//   csrr x30, stimecmp      0x14d02f73
//   csrr x29, mip           0x34402ef3
//   srli x29, x29, 5        0x005ede93
//   andi x29, x29, 1        0x001efe93
//   addi x5, x0, 32         0x02000293
//   csrs mip, x5            0x3442a073
//   jal x0, 0               0x0000006f
const kNop = 0x00000013;

void main() {
  test('menvcfg.STCE sticks and a past stimecmp raises mip.STIP', () async {
    const parkPc = 0x34;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        0x00: 0x00100293,
        0x04: 0x03f29293,
        0x08: 0x30a2a073,
        0x0c: 0x00100313, // stimecmp = 1, already behind the counter
        0x10: 0x14d31073,
        0x14: 0x14d02f73, // x30 = stimecmp
        0x18: kNop,
        0x1c: kNop,
        0x20: 0x34402ef3, // x29 = mip
        0x24: 0x005ede93,
        0x28: 0x001efe93, // x29 = mip.STIP
        0x2c: 0x30a02e73, // x28 = menvcfg
        0x30: 0x03fe5e13, // x28 = menvcfg.STCE
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 'core did not reach the park PC');
    expect(r['x28'], 1, reason: 'menvcfg.STCE did not read back set');
    expect(r['x30'], 1, reason: 'stimecmp did not round-trip');
    expect(r['x29'], 1, reason: 'a passed stimecmp must raise mip.STIP');
  });

  test('a future stimecmp leaves mip.STIP clear', () async {
    const parkPc = 0x30;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        0x00: 0x00100293,
        0x04: 0x03f29293,
        0x08: 0x30a2a073,
        0x0c: 0xfff00313, // stimecmp = all ones, unreachable
        0x10: 0x14d31073,
        0x14: kNop,
        0x18: kNop,
        0x1c: 0x34402ef3,
        0x20: 0x005ede93,
        0x24: 0x001efe93, // x29 = mip.STIP
        0x28: 0x30a02e73,
        0x2c: 0x03fe5e13, // x28 = menvcfg.STCE
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 'core did not reach the park PC');
    expect(r['x28'], 1, reason: 'menvcfg.STCE did not read back set');
    expect(r['x29'], 0, reason: 'a future stimecmp must leave STIP clear');
  });

  test('m-mode still owns mip.STIP while menvcfg.STCE is clear', () async {
    const parkPc = 0x20;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        // No write to menvcfg: this is the relay path firmware uses on a core
        // without Sstc, which must keep working on one that has it.
        0x00: 0x02000293, // x5 = 1 << 5
        0x04: 0x3442a073, // csrs mip, x5
        0x08: 0x34402ef3,
        0x0c: 0x005ede93,
        0x10: 0x001efe93, // x29 = mip.STIP
        0x14: 0x30a02e73,
        0x18: 0x03fe5e13, // x28 = menvcfg.STCE
        0x1c: kNop,
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 'core did not reach the park PC');
    expect(r['x28'], 0, reason: 'STCE must stay clear with no write to it');
    expect(r['x29'], 1, reason: 'software must still be able to set STIP');
  });

  test('menvcfg.STCE refuses to stick with no time source', () async {
    const parkPc = 0x18;
    final r = await runSstc(
      parkPc: parkPc,
      wireTime: false,
      words: {
        0x00: 0x00100293,
        0x04: 0x03f29293,
        0x08: 0x30a2a073, // try to enable Sstc
        0x0c: 0x30a02e73,
        0x10: 0x03fe5e13, // x28 = menvcfg.STCE
        0x14: kNop,
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 'core did not reach the park PC');
    // A core with no time source cannot honour a supervisor compare, so it must
    // report the feature absent and leave firmware on the relay path.
    expect(r['x28'], 0, reason: 'STCE must read back clear with no mtime');
  });

  // S-mode access. Firmware probes Sstc by setting STCE and reading it back,
  // but the kernel below it reaches stimecmp directly, so the gate has to hold
  // on the real access path as well as on the enable bit.
  //
  // More encodings:
  //   addi x7, x0, 512        0x20000393
  //   addi x9, x0, 1          0x00100493
  //   slli x9, x9, 11         0x00b49493
  //   addi x10, x0, 256       0x10000513
  //   csrw mtvec, x7          0x30539073
  //   csrw mstatus, x9        0x30049073
  //   csrw mepc, x10          0x34151073
  //   mret                    0x30200073
  //   csrr x28, mcause        0x34202e73
  //   addi x29, x0, 1         0x00100e93

  test('an s-mode stimecmp read traps while menvcfg.STCE is clear', () async {
    const parkPc = 0x208;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        0x00: 0xfff00313, // x6 = -1
        0x04: 0x14d31073, // stimecmp = -1, legal from m-mode
        0x08: 0x20000393, // x7 = 0x200, the m-mode handler
        0x0c: 0x00100493,
        0x10: 0x00b49493, // x9 = MPP=S
        0x14: 0x10000513, // x10 = 0x100
        0x18: 0x30539073,
        0x1c: 0x30049073,
        0x20: 0x34151073,
        0x24: 0x30200073, // mret into s-mode
        0x100: 0x14d02f73, // x30 = stimecmp, illegal from s-mode here
        0x104: 0x0000006f, // park, reached only if the read was allowed
        0x200: 0x34202e73, // x28 = mcause
        0x204: 0x00100e93, // x29 = 1, handler entered
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 's-mode stimecmp read did not trap');
    expect(r['x29'], 1, reason: 'the m-mode handler did not run');
    expect(r['x28'], 2, reason: 'mcause must report an illegal instruction');
  });

  test('an s-mode stimecmp read works once menvcfg.STCE is set', () async {
    const parkPc = 0x104;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        0x00: 0x00100293,
        0x04: 0x03f29293,
        0x08: 0x30a2a073, // menvcfg.STCE = 1
        0x0c: 0xfff00313, // x6 = -1
        0x10: 0x14d31073, // stimecmp = -1, nothing pending
        0x14: 0x20000393,
        0x18: 0x00100493,
        0x1c: 0x00b49493,
        0x20: 0x10000513,
        0x24: 0x30539073,
        0x28: 0x30049073,
        0x2c: 0x34151073,
        0x30: 0x30200073, // mret into s-mode
        0x100: 0x14d02f73, // x30 = stimecmp, now legal
        parkPc: 0x0000006f,
        0x200: 0x34202e73, // x28 = mcause, only on an unexpected trap
        0x204: 0x00100e93,
        0x208: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 's-mode stimecmp read trapped');
    expect(r['x29'], 0, reason: 'the m-mode handler must not run');
    expect(r['x30'], -1, reason: 'stimecmp must read back what m-mode armed');
  });

  // Delivery. The bit rising in mip is not the property Linux depends on: it
  // needs the comparator alone to put the hart in its S-mode handler, with no
  // software write to STIP and no relay from machine mode.
  //
  // More encodings:
  //   addi x11, x0, 1         0x00100593
  //   slli x11, x11, 63       0x03f59593
  //   csrs menvcfg, x11       0x30a5a073
  //   addi x12, x0, 2000      0x7d000613
  //   csrw stimecmp, x12      0x14d61073
  //   addi x5, x0, 32         0x02000293
  //   csrw mideleg, x5        0x30329073
  //   addi x6, x0, 32         0x02000313
  //   csrw mie, x6            0x30431073
  //   csrw stvec, x7          0x10539073
  //   addi x9, x9, 2          0x00248493
  //   csrr x28, scause        0x14202e73
  //   andi x28, x28, 63       0x03fe7e13
  //   csrr x30, scause        0x14202f73
  //   srli x30, x30, 63       0x03ff5f13

  test('the comparator alone delivers a supervisor timer interrupt', () async {
    const parkPc = 0x214;
    final r = await runSstc(
      parkPc: parkPc,
      words: {
        0x00: 0x00100593,
        0x04: 0x03f59593,
        0x08: 0x30a5a073, // menvcfg.STCE = 1
        0x0c: 0x7d000613,
        0x10: 0x14d61073, // stimecmp = 2000, ahead of the counter for now
        0x14: 0x02000293,
        0x18: 0x30329073, // delegate the s timer
        0x1c: 0x02000313,
        0x20: 0x30431073, // mie.STIE
        0x24: 0x20000393,
        0x28: 0x10539073, // stvec = 0x200
        0x2c: 0x00100493,
        0x30: 0x00b49493,
        0x34: 0x00248493, // x9 = MPP=S, SIE=1
        0x38: 0x30049073,
        0x3c: 0x10000513,
        0x40: 0x34151073, // mepc = 0x100
        0x44: 0x30200073, // mret
        0x100: 0x0000006f, // s-mode spin, nothing here writes mip
        0x200: 0x14202e73,
        0x204: 0x03fe7e13, // x28 = scause cause code
        0x208: 0x14202f73,
        0x20c: 0x03ff5f13, // x30 = scause interrupt bit
        0x210: 0x00100e93, // x29 = 1, handler entered
        parkPc: 0x0000006f,
      },
    );
    expect(r['reachedPark'], 1, reason: 'the s-mode handler never ran');
    expect(r['x29'], 1, reason: 'the s-mode handler never ran');
    expect(r['x30'], 1, reason: 'scause must mark an interrupt');
    expect(r['x28'], 5, reason: 'scause must report the supervisor timer');
  });
}
