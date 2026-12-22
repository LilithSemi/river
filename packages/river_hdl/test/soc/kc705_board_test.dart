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

  test(
    'an explicit kc705 target takes the board clock and keeps its speed',
    () {
      final t =
          withTarget(
                'spartan7:xc7k325t:ffg900:speed=2',
                'kc705',
              ).effectiveTarget!
              as FpgaTarget;
      expect(t.clockNPortName, 'clk_n');
      expect(t.speedGrade, '2');
      final h =
          t.toHarborTarget(topCell: 'x', frequency: 75000000)
              as HarborFpgaTarget;
      expect(h.clockNPortName, 'clk_n');
      expect(h.speedGrade, '2');
    },
  );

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

  test('the harbor family follows the part prefix', () {
    HarborFpgaTarget harbor(String part, String pkg) =>
        FpgaTarget(
              vendor: 'spartan7',
              device: part,
              package: pkg,
            ).toHarborTarget(topCell: 'x', frequency: 75000000)
            as HarborFpgaTarget;
    final k = harbor('xc7k325t', 'ffg900');
    expect(k.name, startsWith('kintex7-'));
    expect(k.smallPart, isFalse);
    final s = harbor('xc7s50', 'csga324');
    expect(s.name, startsWith('spartan7-'));
    expect(s.smallPart, isTrue);
    final a = harbor('XC7A35T', 'cpg236');
    expect(a.name, startsWith('artix7-'));
    expect(a.smallPart, isFalse);
  });

  test('the kc705 board build is a kintex7 target', () {
    final h =
        (_kc705().effectiveTarget! as FpgaTarget).toHarborTarget(
              topCell: 'estuary_v1',
              frequency: 75000000,
            )
            as HarborFpgaTarget;
    expect(h.name, 'kintex7-xc7k325t');
  });

  test('a kintex7 target with a lut6 cost throws', () {
    expect(
      () => const FpgaTarget(
        vendor: 'spartan7',
        device: 'xc7k325t',
        package: 'ffg900',
        xilinxLut6Cost: 5,
      ).toHarborTarget(topCell: 'x', frequency: 75000000),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('an unknown xilinx part prefix throws', () {
    expect(
      () => const FpgaTarget(
        vendor: 'spartan7',
        device: 'xc7z020',
        package: 'clg400',
      ).toHarborTarget(topCell: 'x', frequency: 75000000),
      throwsA(isA<UnsupportedError>()),
    );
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

  test('the dram register page is io and not memory or a dma target', () async {
    final cfg = _kc705(
      extra: [
        Device.parse('dram:0x80000000:1G:kc705:train=hw'),
        Device.parse('sdio:0x10001000:dma=true'),
      ],
    );
    const gib = 0x40000000;
    final pma = cfg.buildPmaConfig();
    final mem = pma.lookup(0x80000000)!;
    expect(mem.size, gib - 4096);
    final page = pma.lookup(0x80000000 + gib - 4096)!;
    expect(page.memoryType, HarborPmaMemoryType.io);
    expect(page.size, 4096);
    final soc = await cfg.buildSoC();
    await soc.build();
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('a dram without an spd source keeps its full size', () {
    final cfg = _kc705();
    final m = MemoryRegion.parse('0x80000000:256M:dram');
    expect(cfg.usableSize(m), m.size);
  });

  test('a simulation target keeps the full dram size', () {
    final cfg = RiverGenIpConfig(
      name: 'estuary_v1',
      cores: const ['rc1-f'],
      interconnect: 'axi',
      clockFrequency: 75000000,
      boardName: 'kc705',
      target: const SimTarget(),
      devices: [
        Device.parse('sram:0x08000000:64K'),
        Device.parse('dram:0x80000000:1G:kc705:train=hw'),
      ],
    );
    const gib = 0x40000000;
    final pma = cfg.buildPmaConfig();
    expect(pma.lookup(0x80000000)!.size, gib);
    expect(
      pma.lookup(0x80000000 + gib - 4096)!.memoryType,
      isNot(HarborPmaMemoryType.io),
    );
  });

  test('a runtime trained dram with no board keeps its full size', () {
    final cfg = _kc705(
      extra: [Device.parse('dram:0x80000000:256M:train=runtime')],
    );
    const size = 0x10000000;
    final pma = cfg.buildPmaConfig();
    expect(pma.lookup(0x80000000)!.size, size);
    expect(pma.lookup(0x80000000 + size - 4096)!.size, size);
  });
}
