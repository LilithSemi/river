import 'dart:async';

import 'package:river/river.dart';
import 'package:river_adl/river_adl.dart' as adl;
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _uartBase = 0x10000000;
const _clintBase = 0x02000000;
const _romBase = RiverGenIpConfig.bootRomBase;
const _handlerAddr = _romBase + 8;

/// One simulator time unit is 1 ns.
const _sysHz = 50000000;
const _sysPeriod = 20;

const _baud = 312500;
const _bitTime = 1000000000 ~/ _baud;

/// The time from the release of reset to the timer interrupt.
const _timerDelay = 100000;

/// Sets the UART divisor, sends 0x55, reads the line status, and sets the
/// machine timer. The handler is at [_handlerAddr].
class _Program extends adl.Module {
  @override
  final RiscVIsaConfig isa;

  _Program({
    required this.isa,
    required int uartDivisor,
    required int timerTicks,
  }) {
    final main = label('main');
    jal(main);
    final pad = label('pad');
    jal(pad);
    final handlerSpin = label('handler_spin');
    jal(handlerSpin);

    placeLabel(main);
    csrrw(CsrAddress.mtvec.address, li(_handlerAddr));

    final uart = li(_uartBase);
    sb(uart, li(0x80), offset: 3);
    sb(uart, li(uartDivisor), offset: 0);
    sb(uart, zero, offset: 1);
    sb(uart, li(0x03), offset: 3);
    sb(uart, li(0x55), offset: 0);
    lbu(uart, offset: 5);

    final cmp = li(_clintBase + 0x4000);
    sw(cmp, zero, offset: 4);
    sw(cmp, li(timerTicks));

    csrrs(CsrAddress.mie.address, li(1 << 7));
    csrrs(CsrAddress.mstatus.address, li(1 << 3));
    final spin = label('spin');
    jal(spin);
  }
}

typedef _Result = ({
  String dts,
  List<int> txEdges,
  int? firstTick,
  int? cmpTick,
  int? pendingRise,
  int? handlerTime,
  int? uartReadCycles,
  int? timeAtPending,
});

/// Builds the SoC with genip and runs the program. With [periphPeriod] the
/// UART and the CLINT are on a `periph` clock of that period.
Future<_Result> _run({int? periphPeriod}) async {
  final periphHz = periphPeriod == null ? null : 1000000000 ~/ periphPeriod;
  final px = periphHz == null ? '' : ':clock=periph';
  final config = RiverGenIpConfig(
    name: 'periph_soc',
    cores: const ['rc1-s'],
    clockFrequency: _sysHz,
    oscFrequencyOverride: _sysHz,
    clocks: {'periph': ?periphHz},
    target: const SimTarget(),
    bootImage: const [0],
    devices: parseRiverDevices([
      'sram:0x80000000:4K',
      'clint=clint:0x02000000$px',
      'plic=plic:0x0C000000',
      'uart=uart:0x10000000$px',
    ]),
  );

  // The numbers that software takes from the generated configuration.
  final uartHz = config.uartClockFrequency;
  final timebase = config.timebaseFrequency;
  final timerTicks = timebase ~/ 1000000 * _timerDelay ~/ 1000;

  final probe = await config.buildSoC();
  final isa = probe.subModules.whereType<RiverCore>().single.config.isa;
  await Simulator.reset();
  final program = _Program(
    isa: isa,
    uartDivisor: uartHz ~/ (16 * _baud),
    timerTicks: timerTicks,
  );
  await program.build();

  final soc = await RiverGenIpConfig(
    name: config.name,
    cores: config.cores,
    clockFrequency: config.clockFrequency,
    oscFrequencyOverride: config.oscFrequencyOverride,
    clocks: config.clocks,
    target: config.target,
    bootImage: program.generateBinary(),
    devices: config.devices,
  ).buildSoC();
  final dts = soc.generateDts();

  final clk = SimpleClockGenerator(_sysPeriod).clk;
  final reset = Logic(name: 'tb_reset');
  soc.port('clk').getsLogic(clk);
  soc.port('reset').getsLogic(reset);
  soc.port('uart_rx').getsLogic(Const(1));
  if (periphPeriod != null) {
    soc.port('periph_clk').getsLogic(SimpleClockGenerator(periphPeriod).clk);
  }
  await soc.build();

  final core = soc.subModules.whereType<RiverCore>().single;
  final clint = soc.subModules.whereType<HarborClint>().single;
  final tx = soc.output('uart_tx');
  final pending = core.input('timerPending');
  final mtime = clint.output('mtime_val');
  final coreTime = core.input('timeIn');

  final txEdges = <int>[];
  tx.changed.listen((e) {
    if (e.previousValue.isValid && e.newValue.isValid) {
      txEdges.add(Simulator.time);
    }
  });
  int? firstTick;
  int? cmpTick;
  mtime.changed.listen((e) {
    if (!e.newValue.isValid) return;
    final v = e.newValue.toInt();
    if (v == 1) firstTick ??= Simulator.time;
    if (v == timerTicks) cmpTick ??= Simulator.time;
  });
  int? pendingRise;
  int? timeAtPending;
  pending.changed.listen((e) {
    if (e.newValue.isValid && e.newValue.toInt() == 1 && pendingRise == null) {
      pendingRise = Simulator.time;
      timeAtPending = coreTime.value.isValid ? coreTime.value.toInt() : null;
    }
  });

  reset.inject(1);
  Simulator.setMaxSimTime(4 * _timerDelay);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  reset.inject(0);

  // The register port of the UART, on the fabric clock.
  final uart = soc.subModules.whereType<HarborUart>().single;
  final cyc = uart.tryInput('bus_CYC');
  final stb = uart.tryInput('bus_STB');
  final we = uart.tryInput('bus_WE');
  final ack = uart.tryOutput('bus_ACK');
  bool high(Logic l) => l.value.isValid && l.value.toInt() == 1;

  int? handlerTime;
  int? uartReadCycles;
  var readCount = 0;
  for (var i = 0; i < 2 * _timerDelay ~/ _sysPeriod; i++) {
    await clk.nextPosedge;
    if (uartReadCycles == null &&
        cyc != null &&
        stb != null &&
        we != null &&
        ack != null &&
        high(cyc) &&
        high(stb) &&
        !high(we)) {
      readCount++;
      if (high(ack)) uartReadCycles = readCount;
    }
    final pc = core.pipeline.nextPc.value;
    if (pc.isValid && pc.toInt() == _handlerAddr) {
      handlerTime = Simulator.time;
      break;
    }
  }
  await Simulator.endSimulation();

  return (
    dts: dts,
    txEdges: txEdges,
    firstTick: firstTick,
    cmpTick: cmpTick,
    pendingRise: pendingRise,
    handlerTime: handlerTime,
    uartReadCycles: uartReadCycles,
    timeAtPending: timeAtPending,
  );
}

void _check(_Result r, {required int periphPeriod}) {
  final hz = 1000000000 ~/ periphPeriod;
  final ticks = hz ~/ 1000000 * _timerDelay ~/ 1000;
  // ignore: avoid_print
  print(
    'periph period $periphPeriod: tx edges ${r.txEdges}, mtime 1 at '
    '${r.firstTick}, mtime $ticks at ${r.cmpTick}, pending at '
    '${r.pendingRise} with time CSR ${r.timeAtPending}, handler at '
    '${r.handlerTime}, uart read ${r.uartReadCycles} sys cycles',
  );

  // 0x55 changes the line at each bit: start, 8 data bits, stop.
  expect(r.txEdges, hasLength(10));
  for (var i = 1; i < r.txEdges.length; i++) {
    expect(r.txEdges[i] - r.txEdges[i - 1], equals(_bitTime));
  }

  // mtime adds one for each cycle of the device clock.
  expect(r.cmpTick! - r.firstTick!, equals((ticks - 1) * periphPeriod));
  expect(r.cmpTick, inInclusiveRange(_timerDelay, _timerDelay + 1000));
  // The compare lands on a device clock edge, then two flops on the core clock
  // pass the level. One core period is slack.
  final late = r.pendingRise! - r.cmpTick!;
  expect(late, inInclusiveRange(0, periphPeriod + 3 * _sysPeriod));
  expect(r.handlerTime, greaterThan(r.pendingRise!));
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  const long = Timeout(Duration(minutes: 60));

  test('uart and clint on the fabric clock', () async {
    final r = await _run();
    _check(r, periphPeriod: _sysPeriod);
    expect(r.dts, contains('timebase-frequency = <50000000>;'));
    expect(r.dts, isNot(contains('<25000000>')));
  }, timeout: long);

  test('uart and clint on a 25 MHz clock, core at 50 MHz', () async {
    final r = await _run(periphPeriod: 40);
    _check(r, periphPeriod: 40);
    expect(r.dts, contains('timebase-frequency = <25000000>;'));
    final uartNode = r.dts.substring(r.dts.indexOf('ns16550a@10000000'));
    expect(
      uartNode.substring(0, uartNode.indexOf('};')),
      contains('clock-frequency = <25000000>;'),
    );
    // The time CSR is a past value of mtime, late by a few ticks.
    final ticks = 2500;
    expect(r.timeAtPending, inInclusiveRange(ticks - 12, ticks));
  }, timeout: long);

  test('uart and clint on a 20 MHz clock, core at 50 MHz', () async {
    final r = await _run(periphPeriod: 50);
    _check(r, periphPeriod: 50);
    expect(r.dts, contains('timebase-frequency = <20000000>;'));
  }, timeout: long);
}
