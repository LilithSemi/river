import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix. The adv7511 display shares the
// i2c bus with the SPD reader, so the dram goes through the River wrapper.
RiverGenIpConfig _estuary() => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: 'kc705',
  bootProgram: 'xipboot',
  devices: parseRiverDevices([
    'flash_0=flash:0x20000000:16M',
    'sram_1=sram:0x08000000:64K',
    'dram_2=dram:0x80000000:1G:train=hw',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    'display=display:0x10006000:out=adv7511',
  ], board: 'kc705'),
  pins: [
    for (final spec in const [
      'clk=AD12 DIFF_SSTL15',
      'clk_n=AD11 DIFF_SSTL15',
      'uart_tx=uart@tx:K24 LVCMOS25',
      'uart_rx=uart@rx:M19 LVCMOS25',
    ])
      PinAssignment.parse(spec),
  ],
);

// [x] and each net that drives it through plain connections.
List<Logic> _chain(Logic x) {
  final out = <Logic>[];
  for (Logic? n = x; n != null && !out.contains(n); n = n.srcConnection) {
    out.add(n);
  }
  return out;
}

void main() {
  tearDownAll(Simulator.reset);

  test('the kc705 ddr3 controller resets in its ddr_clk domain', () async {
    final soc = await _estuary().buildSoC();
    final ddr = soc.subModules.whereType<HarborDdr3>().single;
    final resetNets = _chain(ddr.input('ddr_reset'));
    final clkNets = _chain(ddr.input('ddr_clk'));
    final domains = [
      for (final name in const ['sys', 'bus', 'core', 'ddr'])
        ?soc.clockDomain(name),
    ];
    final owner = domains
        .where((d) => resetNets.any((n) => identical(n, d.reset)))
        .toList();
    expect(owner.map((d) => d.name), ['ddr']);
    expect(owner.single.config.source, HarborClockSource.ddr3Controller);
    expect(clkNets.any((n) => identical(n, owner.single.clk)), isTrue);
    expect(soc.clockDomain('sys')!.config.source, HarborClockSource.ddr3Core);
  });
}
