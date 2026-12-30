import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/boards.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _kc705({List<String> extra = const []}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  boardName: 'kc705',
  devices: parseRiverDevices([
    'sram:0x08000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    ...extra,
  ], board: 'kc705'),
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
    devices: parseRiverDevices(['sram:0x08000000:64K']),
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
    final cfg = _kc705(extra: ['dram:0x80000000:1G:train=hw']);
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
      extra: ['dram:0x80000000:1G:train=hw', 'sdio:0x10001000:dma=true'],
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

  test('a dram part without an spd source keeps its full size', () {
    final cfg = _kc705();
    final m = parseRiverDevices(['dram:0x80000000:256M:part=arty-s7']).single;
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
      devices: parseRiverDevices([
        'sram:0x08000000:64K',
        'dram:0x80000000:1G:train=hw',
      ], board: 'kc705'),
    );
    const gib = 0x40000000;
    final pma = cfg.buildPmaConfig();
    expect(pma.lookup(0x80000000)!.size, gib);
    expect(
      pma.lookup(0x80000000 + gib - 4096)!.memoryType,
      isNot(HarborPmaMemoryType.io),
    );
  });

  test('a runtime trained dram keeps a register page', () {
    final cfg = _kc705(
      extra: ['dram:0x80000000:256M:part=arty-s7,train=runtime'],
    );
    const size = 0x10000000;
    final pma = cfg.buildPmaConfig();
    expect(pma.lookup(0x80000000)!.size, size - 4096);
    final page = pma.lookup(0x80000000 + size - 4096)!;
    expect(page.memoryType, HarborPmaMemoryType.io);
  });

  // The argv of the KC705 preset with the five stage core.
  test(
    'the five stage preset has no boot rom region and a BTB core gets one',
    () {
      final clocks =
          RiverClockPlan([RiverClockSpec(name: 'bus', freq: 75000000)]).lower(
            coreClock: 'bus',
            devices: parseRiverDevices([
              'flash_0=flash:0x20000000:16M:ctrl=0x10009000',
              'sram_1=sram:0x08000000:64K',
              'dram_2=dram:0x80000000:1G:train=hw',
              'clint=clint:0x02000000',
              'plic=plic:0x04000000',
              'uart=uart:0x10000000',
              'reset=reset:0x10003000',
              'watchdog=watchdog:0x10004000',
              'sdio=sdio:0x10001000:dma=true,samplefall=false',
              'debug-jtag:triggers=4,rcp=true',
              'eth0=ethernet:0x10002000:phy=gmii,tx-clock=eth_tx,ref-clock=eth_ref',
              'display=display:0x10006000:out=adv7511',
            ], board: 'kc705'),
          );
      final cfg = RiverGenIpConfig(
        name: 'estuary_v1',
        cores: const ['rc1-f'],
        interconnect: 'axi',
        clockFrequency: clocks.coreHz,
        clocks: clocks.clocks,
        gatedClocks: clocks.gated,
        oscFrequencyOverride: 200000000,
        devices: clocks.devices,
        target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
        boardName: 'kc705',
        bootProgram: 'xipboot',
      );
      final core = cfg.buildCoreConfig(
        HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(cfg.clockFrequency),
        ),
        'rc1-f',
      );
      expect(core.branchTargetBuffer, isFalse);
      expect(core.resetVector, 0x10000);
      expect(core.mmu.pma.lookup(0x10000), isNull);

      // A core with the branch target buffer needs the boot rom region.
      final rom = cfg.buildPmaConfig(bootRomRegion: true).lookup(0x10000);
      expect(rom, isNotNull, reason: 'the boot rom needs a pma region');
      expect(rom!.executable, isTrue);
      expect(rom.writable, isFalse);
      expect(rom.memoryType, HarborPmaMemoryType.io);
      final btb = RiverCoreConfigV1.fullPipelined(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: core.mxlen,
          pagingModes: const [RiscVPagingMode.bare],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
          pma: cfg.buildPmaConfig(bootRomRegion: true),
        ),
        clock: core.clock,
        resetVector: 0x10000,
      ).copyWith(branchTargetBuffer: true, returnAddressStack: true);
      expect(btb.branchTargetBuffer, isTrue);
    },
  );
}
