import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/boards.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _kc705({List<Device> extra = const []}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  boardName: 'kc705',
  devices: [
    Device.parse('sram:0x08000000:64K'),
    Device.parse('clint:0x02000000'),
    Device.parse('plic:0x04000000'),
    Device.parse('uart:0x10000000:ns16550a'),
    ...extra,
  ],
);

void main() {
  tearDown(() async => Simulator.reset());

  test('the kc705 target has the differential clock and speed grade 2', () {
    final t = _kc705().effectiveTarget! as FpgaTarget;
    expect(t.clockNPortName, 'clk_n');
    expect(t.speedGrade, '2');
    final h =
        t.toHarborTarget(topCell: 'estuary_v1', frequency: 75000000)
            as HarborFpgaTarget;
    expect(h.clockNPortName, 'clk_n');
    expect(h.speedGrade, '2');
  });

  RiverGenIpConfig withTarget(String target, String board) => RiverGenIpConfig(
    name: 'x',
    cores: const ['rc1-f'],
    interconnect: 'axi',
    clockFrequency: 75000000,
    target: Target.parse(target),
    boardName: board,
    devices: [Device.parse('sram:0x08000000:64K')],
  );

  test('an explicit kc705 target takes the board clock and keeps its speed', () {
    final t =
        withTarget('spartan7:xc7k325t:ffg900:speed=2', 'kc705').effectiveTarget!
            as FpgaTarget;
    expect(t.clockNPortName, 'clk_n');
    expect(t.speedGrade, '2');
    final h =
        t.toHarborTarget(topCell: 'x', frequency: 75000000) as HarborFpgaTarget;
    expect(h.clockNPortName, 'clk_n');
    expect(h.speedGrade, '2');
  });

  test('an explicit target without a speed takes the board speed grade', () {
    final t =
        withTarget('spartan7:xc7k325t:ffg900', 'kc705').effectiveTarget!
            as FpgaTarget;
    expect(t.speedGrade, '2');
  });

  test('an arty board target has no differential clock', () {
    final t =
        withTarget(
              'spartan7:xc7s50:csga324:lut6cost=5',
              'arty-s7-50',
            ).effectiveTarget!
            as FpgaTarget;
    expect(t.clockNPortName, isNull);
    expect(t.speedGrade, '1');
    expect(t.xilinxLut6Cost, 5);
  });

  test('a target of another device than the board stays unchanged', () {
    final cfg = withTarget('spartan7:xc7k325t:ffg900:speed=3', 'arty-s7-50');
    expect(identical(cfg.effectiveTarget, cfg.target), isTrue);
  });

  test('the kc705 flash board has the N25Q128 pins of the Harbor board', () {
    final f = FlashBoard.byName['kc705']!;
    final b = HarborBoard.get('kc705');
    for (final p in [
      'spi_cs_n',
      'spi_io[0]',
      'spi_io[1]',
      'spi_io[2]',
      'spi_io[3]',
    ]) {
      expect(f.pins[p], b.pins[p], reason: p);
    }
  });

  test('the kc705 DDR board uses the Harbor SODIMM config and pins', () {
    final d = DdrBoard.byName['kc705']!;
    expect(d.config, const HarborDdrConfig.kc705());
    final want = Map.fromEntries(
      HarborBoard.get(
        'kc705',
      ).pins.entries.where((e) => e.key.startsWith('sdram_')),
    );
    expect(d.pins, want);
  });

  test('a kc705 SoC with DRAM builds the IBUFDS and the SPD pads', () async {
    final cfg = _kc705(
      extra: [Device.parse('dram:0x80000000:1G:kc705:train=hw')],
    );
    final soc = await cfg.buildSoC();
    await soc.build();
    final sv = soc.dumpSystemVerilog();
    expect(sv, contains('sysclk_ibufds'));
    expect(sv, contains('HarborOpenDrainPad'));
    for (final p in ['clk_n', 'i2c_scl', 'i2c_sda', 'i2c_mux_reset_n']) {
      expect(
        soc.tryInput(p) ?? soc.tryOutput(p) ?? soc.tryInOut(p),
        isNotNull,
        reason: p,
      );
    }
  }, timeout: const Timeout(Duration(minutes: 30)));
}
