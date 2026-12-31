import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

void main() {
  _cpuFlagTests();

  group('ECP5 speed grade', () {
    test('parses and forwards each supported grade', () {
      for (final grade in ['6', '7', '8']) {
        final target =
            Target.parse('ecp5:lfe5u-85f:CABGA381:speed=$grade') as FpgaTarget;
        final harbor =
            target.toHarborTarget(topCell: 'TopCell', frequency: 60000000)
                as HarborFpgaTarget;
        expect(target.speedGrade, grade);
        expect(harbor.speedGrade, grade);
      }
    });

    test('parses nofsm on ecp5 with a speed grade in any order', () {
      for (final spec in [
        'ecp5:lfe5u-85f:CABGA381:speed=7:nofsm',
        'ecp5:lfe5u-85f:CABGA381:nofsm:speed=7',
      ]) {
        final target = Target.parse(spec) as FpgaTarget;
        final harbor =
            target.toHarborTarget(topCell: 'TopCell', frequency: 60000000)
                as HarborFpgaTarget;
        expect(target.noFsm, isTrue);
        expect(target.speedGrade, '7');
        expect(harbor.noFsm, isTrue);
      }
      expect(
        (Target.parse('ecp5:lfe5u-85f:CABGA381') as FpgaTarget).noFsm,
        isFalse,
      );
      expect(
        () => Target.parse('ecp5:lfe5u-85f:CABGA381:nofsm:nofsm'),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects invalid grades and other vendors', () {
      for (final spec in [
        'ecp5:lfe5u-85f:CABGA381:speed=5',
        'ecp5:lfe5u-85f:CABGA381:speed=9',
        'ecp5:lfe5u-85f:CABGA381:speed=fast',
        'spartan7:xc7s50:csga324:speed=8',
        'ice40:up5k:sg48:speed=8',
      ]) {
        expect(() => Target.parse(spec), throwsA(isA<FormatException>()));
      }
    });
  });

  group('Target.parse - optional Spartan-7 mapping cost', () {
    test('parses an explicit positive LUT6 cost', () {
      final target = Target.parse('spartan7:xc7s50:csga324:lut6cost=5');
      expect(target, isA<FpgaTarget>());
      expect((target as FpgaTarget).xilinxLut6Cost, 5);
    });

    test('parses a Spartan-7 speed grade and rejects others', () {
      final target =
          Target.parse('spartan7:xc7k325t:ffg900:speed=2') as FpgaTarget;
      expect(target.speedGrade, '2');
      expect(target.xilinxLut6Cost, isNull);
      for (final spec in [
        'spartan7:xc7k325t:ffg900:speed=4',
        'spartan7:xc7k325t:ffg900:speed=x',
      ]) {
        expect(() => Target.parse(spec), throwsA(isA<FormatException>()));
      }
    });

    test('parses nofsm with other options in any order', () {
      final a =
          Target.parse('spartan7:xc7a200t:sbg484:speed=1:nofsm') as FpgaTarget;
      expect(a.noFsm, isTrue);
      expect(a.speedGrade, '1');
      final b =
          Target.parse('spartan7:xc7s50:csga324:nofsm:lut6cost=3')
              as FpgaTarget;
      expect(b.noFsm, isTrue);
      expect(b.xilinxLut6Cost, 3);
      expect(
        (Target.parse('spartan7:xc7s50:csga324') as FpgaTarget).noFsm,
        isFalse,
      );
    });

    test('rejects a repeated option', () {
      for (final spec in [
        'spartan7:xc7s50:csga324:nofsm:nofsm',
        'spartan7:xc7s50:csga324:speed=1:speed=2',
      ]) {
        expect(() => Target.parse(spec), throwsA(isA<FormatException>()));
      }
    });

    test('keeps the three-component Spartan-7 default', () {
      final target = Target.parse('spartan7:xc7s50:csga324') as FpgaTarget;
      expect(target.xilinxLut6Cost, isNull);
    });

    test('rejects unknown, zero, negative, and nonnumeric options', () {
      for (final spec in [
        'spartan7:xc7s50:csga324:other=5',
        'spartan7:xc7s50:csga324:lut6cost=0',
        'spartan7:xc7s50:csga324:lut6cost=-1',
        'spartan7:xc7s50:csga324:lut6cost=many',
      ]) {
        expect(() => Target.parse(spec), throwsA(isA<FormatException>()));
      }
    });

    test('other FPGA vendors retain the three-component grammar', () {
      for (final spec in [
        'ecp5:lfe5u-25f:CSFBGA285:lut6cost=5',
        'ice40:up5k:sg48:lut6cost=5',
      ]) {
        expect(() => Target.parse(spec), throwsA(isA<FormatException>()));
      }
    });
  });

  group('FpgaTarget Xilinx LUT mapping option', () {
    test('forwards the optional LUT6 cost to Harbor Spartan-7', () {
      const target = FpgaTarget(
        vendor: 'spartan7',
        device: 'xc7s50',
        package: 'csga324',
        xilinxLut6Cost: 3,
      );
      final harborTarget =
          target.toHarborTarget(topCell: 'TopCell', frequency: 100000000)
              as HarborFpgaTarget;
      expect(harborTarget.xilinxLut6Cost, 3);
      expect(
        harborTarget.generateYosysTcl('TopCell'),
        contains('setattr -mod -set abc9_lut 3 =LUT6'),
      );
    });

    test('null leaves the standard Harbor mapping selected', () {
      const target = FpgaTarget(
        vendor: 'spartan7',
        device: 'xc7s50',
        package: 'csga324',
      );
      final harborTarget =
          target.toHarborTarget(topCell: 'TopCell', frequency: 100000000)
              as HarborFpgaTarget;
      expect(harborTarget.xilinxLut6Cost, isNull);
      expect(
        harborTarget.generateYosysTcl('TopCell'),
        contains('synth_xilinx -top TopCell -flatten\n'),
      );
    });

    test('rejects non-positive costs and non-Spartan-7 targets', () {
      expect(
        () => FpgaTarget(
          vendor: 'spartan7',
          device: 'xc7s50',
          package: 'csga324',
          xilinxLut6Cost: 0,
        ),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => FpgaTarget(
          vendor: 'ecp5',
          device: 'lfe5u-25f',
          package: 'CSFBGA285',
          xilinxLut6Cost: 3,
        ),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('River devices', () {
    test('the device set has the Harbor and the River types', () {
      final set = riverDeviceSet();
      for (final t in const [
        'uart',
        'dram',
        'debug-jtag',
        'flash-firmware',
        'usb-dfu',
        'psram',
      ]) {
        expect(set.devices.map((d) => d.type), contains(t));
      }
    });

    test('debug-jtag takes no address and defaults to no triggers', () {
      final d = parseRiverDevices(['debug-jtag']).single;
      expect(d.type, 'debug-jtag');
      expect(d.address, isNull);
      expect(d.get<int>('triggers'), 0);
      expect(d.get<bool>('rcp'), isFalse);
    });

    test('debug-jtag params', () {
      final d = parseRiverDevices([
        'debug-jtag:triggers=4,rcp=true,rcp-addr=0x10020000',
      ]).single;
      expect(d.get<int>('triggers'), 4);
      expect(d.get<bool>('rcp'), isTrue);
      expect(d.get<int>('rcp-addr'), 0x10020000);
    });

    test('usb-dfu with mode', () {
      final d = parseRiverDevices(['usb-dfu:0x0C000000:mode=software']).single;
      expect(d.address, 0x0C000000);
      expect(d.get<String>('mode'), 'software');
      expect(
        parseRiverDevices(['usb-dfu:0x0C000000']).single.get<String>('mode'),
        'hardware',
      );
    });

    test('flash-firmware offset and path (addr is the flash offset)', () {
      final d = parseRiverDevices([
        'flash-firmware:0x100000:path=weir-fsbl.bin',
      ]).single;
      expect(d.address, 0x100000);
      expect(d.get<String?>('path'), 'weir-fsbl.bin');
    });

    test('names default to the type and a count', () {
      final d = parseRiverDevices([
        'uart:0x10000000',
        'uart:0x10001000',
        'console=uart:0x10002000',
      ]);
      expect(d.map((s) => s.name), ['uart0', 'uart1', 'console']);
    });

    test('bad values throw a FormatException', () {
      for (final text in const [
        'usb-dfu:0x0C000000:mode=bogus',
        'dram:0x80000000:256M:train=bogus',
        'dram:0x80000000:256M:nonsense=1',
        'uart:0x10000000:ns16550a',
        'uart:0x10000000:iface=pmod@ja',
        'no-such-type:0x1000',
      ]) {
        expect(
          () => parseRiverDevices([text]),
          throwsFormatException,
          reason: text,
        );
      }
    });

    test('the board gives the dram and flash part', () {
      final d = parseRiverDevices([
        'flash:0x20000000:16M',
        'dram:0x80000000:256M',
      ], board: 'arty-s7-50');
      expect(d[0].get<String?>('part'), 's25fl128s');
      expect(d[1].get<String?>('part'), 'arty-s7');
    });
  });

  group('River device checks', () {
    List<HarborDeviceIssue> check(List<String> texts, {HarborDeviceTarget? t}) {
      final ctx = HarborDeviceContext.fromValues(fabricHz: 1, target: t);
      return riverDeviceSet().check(parseRiverDevices(texts), ctx);
    }

    test('rcp-addr needs rcp', () {
      expect(check(['debug-jtag:rcp-addr=0x10020000']), isNotEmpty);
    });

    test('rcp-addr must be on a 4 KiB boundary', () {
      expect(check(['debug-jtag:rcp=true,rcp-addr=0x10020010']), isNotEmpty);
    });

    test('rcp needs a target with a user chain', () {
      expect(
        check([
          'debug-jtag:rcp=true',
        ], t: const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48')),
        isNotEmpty,
      );
      expect(
        check(
          ['debug-jtag:rcp=true'],
          t: const HarborFpgaTarget.ecp5(
            device: 'lfe5u-25f',
            package: 'CSFBGA285',
          ),
        ),
        isEmpty,
      );
      expect(check(['debug-jtag:rcp=true']), isEmpty);
    });

    test('psram needs a size', () {
      expect(check(['psram:0x30000000']), isNotEmpty);
      expect(check(['psram:0x30000000:8M']), isEmpty);
    });
  });

  group('flash write port', () {
    RiverGenIpConfig cfg(String flash) => RiverGenIpConfig(
      name: 'f',
      cores: const ['rc1-s'],
      devices: parseRiverDevices([
        flash,
        'sram:0x08000000:64K',
        'uart=uart:0x10000000',
      ]),
    );

    List<String> roLabels(List<String>? readOnly) => [
      for (final p in flashLayout(
        const HarborFpgaTarget.ecp5(device: 'lfe5u-85f', package: 'CABGA381'),
        16 << 20,
        readOnly: readOnly,
      ).partitions)
        if (p.osReadOnly) p.label,
    ];

    test('the control window is an io region of the PMA', () {
      final pma = cfg('flash:0x20000000:16M:ctrl=0x10002000').buildPmaConfig();
      final ctrl = pma.regions.singleWhere((r) => r.start == 0x10002000);
      expect(ctrl.size, 0x1000);
      expect(ctrl.memoryType, HarborPmaMemoryType.io);
      expect(ctrl.writable, isTrue);
    });

    test('no ctrl leaves the PMA as it was', () {
      final pma = cfg('flash:0x20000000:16M').buildPmaConfig();
      expect(pma.regions.map((r) => r.start), [
        0x08000000,
        0x10000000,
        0x20000000,
      ]);
    });

    test('a control window on another device is an error', () {
      expect(
        () => cfg('flash:0x20000000:16M:ctrl=0x10000000').buildPmaConfig(),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('river-vars is read-only by default', () {
      expect(roLabels(null), ['river-vars']);
    });

    test('ro replaces the default set', () {
      expect(roLabels(['fpga-bitstream', 'fsbl']), [
        'fpga-bitstream',
        'river-fsbl',
      ]);
      expect(roLabels(['river-firmware']), ['river-firmware']);
      expect(roLabels(const []), isEmpty);
    });

    test('ro does not move a partition', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-85f',
        package: 'CABGA381',
      );
      final a = flashLayout(target, 16 << 20).partitions;
      final b = flashLayout(target, 16 << 20, readOnly: const []).partitions;
      expect(
        [for (final p in b) (p.label, p.offset, p.size)],
        [for (final p in a) (p.label, p.offset, p.size)],
      );
    });

    test('an unknown partition throws and names the labels', () {
      expect(
        () => roLabels(['bootloader']),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            allOf(
              contains('bootloader'),
              contains(
                'fpga-bitstream, river-fsbl, river-firmware, river-vars',
              ),
            ),
          ),
        ),
      );
    });

    test('an ASIC layout has no fpga-bitstream partition', () {
      expect(
        () => flashLayout(null, 16 << 20, readOnly: ['fpga-bitstream']),
        throwsArgumentError,
      );
    });
  });

  group('unit-id device', () {
    RiverGenIpConfig cfg(String target) => RiverGenIpConfig(
      name: 'unit_id_test',
      cores: const ['rc1-n'],
      clockFrequency: 48000000,
      oscFrequencyOverride: 48000000,
      target: Target.parse(target),
      devices: parseRiverDevices([
        'sram:0x80000000:4K',
        'plic=plic:0x04000000',
        'uart=uart:0x10000000',
        'unit-id:0x10003000',
      ]),
    );

    test('the window is an io region of the PMA', () {
      final pma = cfg('spartan7:xc7s50:csga324').buildPmaConfig();
      final region = pma.regions.singleWhere((r) => r.start == 0x10003000);
      expect(region.size, 0x1000);
      expect(region.memoryType, HarborPmaMemoryType.io);
    });

    test('a Xilinx target builds the block and the device tree node', () async {
      final soc = await cfg('spartan7:xc7s50:csga324').buildSoC();
      final unit = soc.peripherals.whereType<HarborUnitId>().single;
      expect(unit.baseAddress, 0x10003000);
      expect(unit.source, HarborUnitIdSource.dna57);
      expect(unit.clockDivide, 4);
      // The block has no interrupt, so the PLIC has source 0 and the uart.
      expect(soc.peripherals.whereType<HarborPlic>().single.sources, 2);
      final dts = soc.generateDts();
      expect(dts, contains('unit-id'));
      expect(dts, contains('harbor,id-source = "dna57";'));
    });

    test('an ECP5 target is an error that names the cause', () {
      expect(
        cfg('ecp5:lfe5u-85f:CABGA381').buildSoC(),
        throwsA(
          isA<Error>().having(
            (e) => e.toString(),
            'message',
            contains('the target has no unit ID source'),
          ),
        ),
      );
    });
  });

  group('--board (HarborBoard wiring)', () {
    RiverGenIpConfig cfg() => RiverGenIpConfig(
      name: 'b',
      cores: const ['rc1-s'],
      boardName: 'arty-s7-50',
      devices: parseRiverDevices(['uart=uart:0x10000000']),
    );

    test('board synthesises the target when --target is unset', () {
      final t = cfg().effectiveTarget;
      expect(t, isA<FpgaTarget>());
      final f = t as FpgaTarget;
      expect(f.vendor, 'spartan7');
      expect(f.device, 'xc7s50');
      expect(f.package, 'csga324');
    });

    test('explicit --target wins over the board target', () {
      final config = RiverGenIpConfig(
        name: 'b',
        cores: const ['rc1-s'],
        boardName: 'arty-s7-50',
        target: Target.parse('ecp5:lfe5u-25f:CSFBGA285'),
        devices: parseRiverDevices(['uart=uart:0x10000000']),
      );
      expect((config.effectiveTarget as FpgaTarget).vendor, 'ecp5');
    });

    test('board catalog uart_tx is in the pin map', () {
      expect(cfg().fpgaPinMap, contains('uart_tx'));
    });

    test('board catalog clk is a simple (non-device) pin in fpgaPinMap', () {
      final config = cfg();
      final clk = config.effectivePins.firstWhere(
        (p) => p.externalName == 'clk',
      );
      expect(clk.isDevicePin, isFalse);
      expect(config.fpgaPinMap['clk'], startsWith('R2'));
    });

    test('explicit --pin overrides the board catalog entry', () {
      final config = RiverGenIpConfig(
        name: 'b',
        cores: const ['rc1-s'],
        boardName: 'arty-s7-50',
        pins: [PinAssignment.parse('clk=Z99')],
        devices: parseRiverDevices(['uart=uart:0x10000000']),
      );
      expect(config.fpgaPinMap['clk'], 'Z99');
    });

    test('ULX3S exposes the opt-in ESP32 reset output', () async {
      final config = RiverGenIpConfig(
        name: 'ulx3s_esp32_reset_test',
        cores: const ['rc1-s'],
        boardName: 'ulx3s-85f',
        pins: [PinAssignment.parse('wifi_en=F1')],
        devices: parseRiverDevices(['uart=uart:0x10000000']),
      );
      final soc = await config.buildSoC();
      expect(soc.outputs, contains('wifi_en'));
      expect(config.fpgaPinMap['wifi_en'], 'F1');
    });

    test('spi device iface=pmod@ja binds the four SPI pads to JA sites', () {
      final config = RiverGenIpConfig(
        name: 'b',
        cores: const ['rc1-s'],
        boardName: 'arty-s7-50',
        devices: parseRiverDevices([
          'spi=spi:0x10001000:iface=pmod@ja',
        ], board: 'arty-s7-50'),
      );
      // The Digilent Pmod-SPI JA sites: JA1=L17 cs, JA2=L18 mosi,
      // JA3=M14 miso, JA4=N14 sck.
      final byName = {for (final p in config.effectivePins) p.externalName: p};
      expect(byName['spi_cs']?.deviceName, 'spi');
      expect(byName['spi_cs']?.portName, 'spi_cs_n');
      expect(config.fpgaPinMap['spi_cs'], startsWith('L17'));
      expect(config.fpgaPinMap['spi_mosi'], startsWith('L18'));
      expect(config.fpgaPinMap['spi_miso'], startsWith('M14'));
      expect(config.fpgaPinMap['spi_sck'], startsWith('N14'));
    });

    test('sdio cd reaches the Harbor config and defaults to high', () async {
      Future<HarborSdioConfig?> sdioConfig(String options) async {
        final config = RiverGenIpConfig(
          name: 'sdio_cd_test',
          cores: const ['rc1-n'],
          clockFrequency: 48000000,
          oscFrequencyOverride: 48000000,
          devices: parseRiverDevices([
            'sram:0x80000000:4K',
            'uart=uart:0x10000000',
            'sdio=sdio:0x10001000:dma=true,dmashared=true$options',
          ]),
        );
        expect(config.devices.last.values['dmashared'], isTrue);
        final soc = await config.buildSoC();
        return soc.peripherals.whereType<HarborSdioController>().single.config;
      }

      final low = await sdioConfig(',cd=low');
      expect(low?.cardDetectActiveLow, isTrue);
      expect(low?.cardDetectBroken, isFalse);

      final broken = await sdioConfig(',cdbroken=true');
      expect(broken?.cardDetectBroken, isTrue);

      final standard = await sdioConfig('');
      expect(standard?.cardDetectActiveLow, isFalse);
      expect(standard?.cardDetectBroken, isFalse);
    });

    test(
      'spi dma=true adds a second fabric master + harbor,dma DT prop',
      () async {
        final config = RiverGenIpConfig(
          name: 'dma_spi_soc',
          cores: const ['rc1-n'],
          clockFrequency: 48000000,
          oscFrequencyOverride: 48000000,
          // 4K = 1024 words on this 32-bit bus, the most HarborSram builds
          // without a `target`. These tests assert fabric wiring, not capacity.
          devices: parseRiverDevices([
            'sram:0x80000000:4K',
            'uart=uart:0x10000000',
            'spi=spi:0x10001000:sdcard=true,dma=true',
          ]),
        );
        final soc = await config.buildSoC();
        expect(soc.masters.length, equals(2), reason: 'core + spi dma master');

        await soc.build();
        expect(soc.generateDts(), contains('harbor,dma'));
      },
    );

    test('spi without dma stays a single-master, no harbor,dma prop', () async {
      final config = RiverGenIpConfig(
        name: 'pio_spi_soc',
        cores: const ['rc1-n'],
        clockFrequency: 48000000,
        oscFrequencyOverride: 48000000,
        devices: parseRiverDevices([
          'sram:0x80000000:4K',
          'uart=uart:0x10000000',
          'spi=spi:0x10001000:sdcard=true',
        ]),
      );
      final soc = await config.buildSoC();
      expect(soc.masters.length, equals(1), reason: 'core only');
      await soc.build();
      expect(soc.generateDts(), isNot(contains('harbor,dma')));
    });
  });
}

void _cpuFlagTests() {
  group('cpu device tree flags', () {
    Future<String> dts(String core) async {
      final config = RiverGenIpConfig(
        name: 'cpu_flag_soc',
        cores: [core],
        clockFrequency: 48000000,
        oscFrequencyOverride: 48000000,
        devices: parseRiverDevices([
          'sram:0x80000000:4K',
          'uart=uart:0x10000000',
        ]),
      );
      final soc = await config.buildSoC();
      await soc.build();
      return soc.generateDts();
    }

    test('an rc1-f cpu node has the store bus error flag', () async {
      expect(await dts('rc1-f'), contains('lilith,store-bus-error-irq;'));
    });

    test('an rc1-ma cpu node has no store bus error flag', () async {
      expect(
        await dts('rc1-ma'),
        isNot(contains('lilith,store-bus-error-irq')),
      );
    });
  });
}
