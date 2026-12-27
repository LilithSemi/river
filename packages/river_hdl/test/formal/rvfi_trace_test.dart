import 'dart:async';

import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _xlen = 32;

const _inputs = {
  'commit': 1,
  'retire': 1,
  'trap': 1,
  'insn': 32,
  'mode': 3,
  'pcRdata': _xlen,
  'pcWdata': _xlen,
  'rs1Addr': 5,
  'rs2Addr': 5,
  'rs1Take': 1,
  'rs1Data': _xlen,
  'rs2Take': 1,
  'rs2Data': _xlen,
  'rdEn': 1,
  'rdAddr': 5,
  'rdData': _xlen,
  'readDone': 1,
  'readAddr': _xlen,
  'readData': _xlen,
  'writeDone': 1,
  'writeAddr': _xlen,
  'writeData': _xlen,
  'writeLog2': 3,
};

class _Trace extends Module {
  _Trace(Logic clk, Logic reset, Map<String, Logic> drive) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final i = {
      for (final e in _inputs.entries)
        e.key: addInput(e.key, drive[e.key]!, width: e.value),
    };
    final trace = rvfiTrace(
      clk: clk,
      reset: reset,
      xlen: _xlen,
      commit: i['commit']!,
      retire: i['retire']!,
      trap: i['trap']!,
      insn: i['insn']!,
      mode: i['mode']!,
      pcRdata: i['pcRdata']!,
      pcWdata: i['pcWdata']!,
      rs1Addr: i['rs1Addr']!,
      rs2Addr: i['rs2Addr']!,
      rs1Take: i['rs1Take']!,
      rs1Data: i['rs1Data']!,
      rs2Take: i['rs2Take']!,
      rs2Data: i['rs2Data']!,
      rdEn: i['rdEn']!,
      rdAddr: i['rdAddr']!,
      rdData: i['rdData']!,
      readDone: i['readDone']!,
      readAddr: i['readAddr']!,
      readData: i['readData']!,
      writeDone: i['writeDone']!,
      writeAddr: i['writeAddr']!,
      writeData: i['writeData']!,
      writeLog2: i['writeLog2']!,
    );
    for (final n in RvfiPort.names) {
      addOutput(n, width: trace[n]!.width) <= trace[n]!;
    }
  }
}

void main() {
  tearDown(Simulator.reset);

  // A trapping instruction that writes the register file reports that write.
  test('rvfi reports the rd write of a trapping instruction', () async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic();
    final drive = {
      for (final e in _inputs.entries) e.key: Logic(width: e.value),
    };
    final dut = _Trace(clk, reset, drive);
    await dut.build();
    for (final l in drive.values) {
      l.inject(0);
    }
    reset.inject(1);
    Simulator.setMaxSimTime(1000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);

    // The write comes a cycle before the trap commits.
    drive['rdEn']!.inject(1);
    drive['rdAddr']!.inject(5);
    drive['rdData']!.inject(0x55);
    await clk.nextPosedge;
    drive['rdEn']!.inject(0);
    for (final n in ['commit', 'retire', 'trap']) {
      drive[n]!.inject(1);
    }
    await clk.nextNegedge;
    expect(dut.output('rvfi_valid').value.toInt(), 1);
    expect(dut.output('rvfi_trap').value.toInt(), 1);
    expect(dut.output('rvfi_rd_addr').value.toInt(), 5);
    expect(dut.output('rvfi_rd_wdata').value.toInt(), 0x55);
    await Simulator.endSimulation();
  });
}
