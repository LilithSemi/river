import 'dart:io';

import 'package:harbor/harbor.dart'
    show HarborAxi4Exclusive, HarborDdr3, HarborSram;
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix.
RiverGenIpConfig _estuary(List<String> cores) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: cores,
  interconnect: 'axi',
  clockFrequency: 75000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: 'kc705',
  bootProgram: 'xipboot',
  devices: parseRiverDevices([
    'flash=flash:0x20000000:16M',
    'sram=sram:0x08000000:64K',
    'dram=dram:0x80000000:1G:train=hw',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    'reset=reset:0x10003000',
    'watchdog=watchdog:0x10004000',
    'sdio=sdio:0x10001000:dma=true,samplefall=false',
    'debug-jtag:triggers=4,rcp=true',
    'eth0=ethernet:0x10002000:phy=gmii,tx-clock=eth_tx',
  ], board: 'kc705'),
  pins: [
    for (final spec in const [
      'clk=AD12 DIFF_SSTL15',
      'clk_n=AD11 DIFF_SSTL15',
      'uart_tx=uart@tx:K24 LVCMOS25',
      'uart_rx=uart@rx:M19 LVCMOS25',
      'sdio_sd_clk=AB23 LVCMOS25',
      'sdio_sd_cmd=AB22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat0=AC20 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat1=AA23 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat2=AA22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat3=AC21 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_cd=AA21 LVCMOS25 PULLTYPE=PULLUP',
    ])
      PinAssignment.parse(spec),
  ],
);

// The DTS, the top SystemVerilog, the DDR3 and SRAM slaves and the manual
// master of each hart of one generated build.
Future<
  ({
    String dts,
    String top,
    HarborDdr3 ddr,
    HarborSram sram,
    List<String?> hartMasters,
  })
>
_generate(List<String> cores) async {
  final dir = Directory.systemTemp.createTempSync('river_two_core_');
  try {
    final soc = await _estuary(cores).buildSoC();
    await soc.generateAll(dir);
    return (
      dts: File('${dir.path}/estuary_v1.dts').readAsStringSync(),
      top: File('${dir.path}/rtl/estuary_v1.sv').readAsStringSync(),
      ddr: soc.peripherals.whereType<HarborDdr3>().single,
      sram: soc.peripherals.whereType<HarborSram>().single,
      hartMasters: [for (final h in soc.docFacts().harts) h.master],
    );
  } finally {
    dir.deleteSync(recursive: true);
    await Simulator.reset();
  }
}

int _cpuCount(String dts) =>
    RegExp(r'\bcpu@[0-9a-f]+\s*\{').allMatches(dts).length;

void main() {
  test('the kc705 estuary generates with two rc1-f cores', () async {
    final out = await _generate(const ['rc1-f', 'rc1-f']);
    expect(_cpuCount(out.dts), 2);
    expect(out.top, contains('RiverSnoopStage'));
    // Each core has its own slot, on its own master ID run.
    final HarborAxi4Exclusive monitor = out.ddr.exclusive!;
    expect(monitor.slots, 2);
    expect([for (final r in monitor.runs) r.$2], [1, 1]);
    expect(out.sram.exclusive, monitor);
    expect(out.hartMasters, ['snoop.core0_down', 'snoop.core1_down']);
    // Only hart 0 has the debug ports, so no debug input is left open.
    expect(out.top, isNot(contains('.debug_halt_req()')));
    expect(out.top, isNot(contains('.debug_reg_write()')));
  }, timeout: const Timeout(Duration(hours: 2)));

  test('the kc705 estuary generates with one rc1-f core', () async {
    final out = await _generate(const ['rc1-f']);
    expect(_cpuCount(out.dts), 1);
    expect(out.ddr.exclusive, isNull);
    expect(out.sram.exclusive, isNull);
    expect(out.hartMasters, ['river_core']);
  }, timeout: const Timeout(Duration(hours: 2)));
}
