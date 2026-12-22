import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

void main() {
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

  group('Device.parse - legacy device forms', () {
    test('type:addr', () {
      final d = Device.parse('uart:0x10000000');
      expect(d.type, 'uart');
      expect(d.name, 'uart');
      expect(d.address, 0x10000000);
      expect(d.size, isNull);
      expect(d.effectiveSize, 0x1000); // uart class default
    });

    test('type:addr:compat', () {
      final d = Device.parse('uart:0x10000000:ns16550a');
      expect(d.type, 'uart');
      expect(d.address, 0x10000000);
      expect(d.compatible, 'ns16550a');
      expect(d.board, isNull);
    });

    test('name=type:addr:compat', () {
      final d = Device.parse('myuart=uart:0x10000000:ns16550a');
      expect(d.name, 'myuart');
      expect(d.type, 'uart');
      expect(d.address, 0x10000000);
      expect(d.compatible, 'ns16550a');
    });

    test('clint with class-default size', () {
      final d = Device.parse('clint:0x02000000');
      expect(d.type, 'clint');
      expect(d.effectiveSize, 0x10000);
    });
  });

  group('Device.parse - memory-backed forms', () {
    test('sram addr:size', () {
      final d = Device.parse('sram:0x08000000:64K');
      expect(d.type, 'sram');
      expect(d.address, 0x08000000);
      expect(d.size, 64 * 1024);
      expect(d.isMemoryBacked, isTrue);
    });

    test('flash addr:size:board', () {
      final d = Device.parse('flash:0x20000000:16M:arty-s7');
      expect(d.type, 'flash');
      expect(d.address, 0x20000000);
      expect(d.size, 16 * 1024 * 1024);
      expect(d.board, 'arty-s7');
      expect(d.flashBoard, isNotNull);
    });

    test('second bare number becomes size', () {
      final d = Device.parse('sram:0x08000000:65536');
      expect(d.address, 0x08000000);
      expect(d.size, 65536);
    });

    test('dram addr:size:board (no params)', () {
      final d = Device.parse('dram:0x80000000:256M:arty-s7');
      expect(d.type, 'dram');
      expect(d.address, 0x80000000);
      expect(d.size, 256 * 1024 * 1024);
      expect(d.board, 'arty-s7');
      expect(d.ddrBoard, isNotNull);
      expect(d.params, isNull);
    });
  });

  group('Device.parse - params', () {
    test('dram with ddr clock params', () {
      final d = Device.parse(
        'dram:0x80000000:256M:arty-s7:clockfreq=200000000',
      );
      expect(d.board, 'arty-s7');
      expect(d.params, isNotNull);
      expect(d.params!.clockFreq, 200000000);
    });

    test('sdram with and without a clock param', () {
      final fast = Device.parse('sdram:0x80000000:32M:clockfreq=100000000');
      expect(fast.board, isNull);
      expect(fast.params!.clockFreq, 100000000);
      expect(Device.parse('sdram:0x80000000:32M').params, isNull);
    });

    test('train=hw|runtime is the only training-related key', () {
      final hw = Device.parse('dram:0x80000000:256M:arty-s7:train=hw');
      expect(hw.params!.runtimeTrain, isFalse);
      final runtime = Device.parse(
        'dram:0x80000000:256M:arty-s7:train=runtime',
      );
      expect(runtime.params!.runtimeTrain, isTrue);
    });

    test('train only accepts hw or runtime', () {
      expect(
        () => Device.parse('dram:0x80000000:256M:arty-s7:train=bogus'),
        throwsA(isA<FormatException>()),
      );
    });

    test('every key the deleted old DDR stack read is now rejected, not '
        'silently ignored', () {
      for (final key in const [
        'trainable=true',
        'cmdslot=2',
        'wrshift=-1',
        'wrbeat=0',
        'readtap=40',
        'readslack=1',
        'readretry=6',
        'window=5',
        'writeverify=true',
        'readlevel=true',
        'selftest=true',
        'laprobe=true',
        'mpr=true',
        'ddr3fast=true',
        'ddr3v2=true',
        'dqsgate=true',
        'readclextra=1',
      ]) {
        expect(
          () => Device.parse('dram:0x80000000:256M:arty-s7:$key'),
          throwsA(isA<FormatException>()),
          reason: '"$key" must be rejected, not parsed-and-ignored',
        );
      }
    });

    test('ctrlgear=2 selects the CK/8 gearbox controller', () {
      final d = Device.parse('dram:0x80000000:256M:arty-s7:ctrlgear=2');
      expect(d.params!.ctrlGear, 2);
    });

    test(
      'ctrlgear absent defaults to null (= gearRatio 1, byte-identical)',
      () {
        final d = Device.parse('dram:0x80000000:256M:arty-s7');
        expect(d.params, isNull);
      },
    );

    test('ctrlgear only accepts 1 or 2', () {
      expect(
        () => Device.parse('dram:0x80000000:256M:arty-s7:ctrlgear=3'),
        throwsA(isA<FormatException>()),
      );
    });

    test('usb-dfu with mode', () {
      final d = Device.parse('usb-dfu:0x0C000000:mode=software');
      expect(d.type, 'usb-dfu');
      expect(d.address, 0x0C000000);
      expect(d.params!.mode, 'software');
    });

    test('flash-firmware offset + path (addr is the flash offset)', () {
      final d = Device.parse('flash-firmware:0x100000:path=weir-fsbl.bin');
      expect(d.type, 'flash-firmware');
      expect(d.address, 0x100000);
      expect(d.params!.path, 'weir-fsbl.bin');
    });

    test('flash with a write port and read-only partitions', () {
      final d = Device.parse(
        'flash:0x20000000:16M:ulx3s:ctrl=0x10002000,ro=fpga-bitstream+fsbl',
      );
      expect(d.board, 'ulx3s');
      expect(d.params!.ctrl, 0x10002000);
      expect(d.params!.readOnly, ['fpga-bitstream', 'fsbl']);
    });

    test('ro=none is an empty list and no ro is null', () {
      expect(Device.parse('flash:0:16M:ro=none').params!.readOnly, isEmpty);
      final d = Device.parse('flash:0:16M:ctrl=0x1000');
      expect(d.params!.readOnly, isNull);
      expect(Device.parse('flash:0:16M').params, isNull);
    });
  });

  group('flash write port', () {
    RiverGenIpConfig cfg(String flash) => RiverGenIpConfig(
      name: 'f',
      cores: const ['rc1-s'],
      devices: [
        Device.parse(flash),
        Device.parse('sram:0x08000000:64K'),
        Device.parse('uart:0x10000000:ns16550a'),
      ],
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
      devices: [
        Device.parse('sram:0x80000000:4K'),
        Device.parse('plic:0x04000000'),
        Device.parse('uart:0x10000000:ns16550a'),
        Device.parse('unit-id:0x10003000'),
      ],
    );

    test('parses as an MMIO device with a 4 KiB window', () {
      final d = Device.parse('unit-id:0x10003000');
      expect(d.type, 'unit-id');
      expect(d.address, 0x10003000);
      expect(d.isMemoryBacked, isFalse);
      expect(d.effectiveSize, 0x1000);
    });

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
      // The block has no interrupt, so it adds no PLIC source.
      expect(soc.peripherals.whereType<HarborPlic>().single.sources, 3);
      final dts = soc.generateDts();
      expect(dts, contains('unit-id'));
      expect(dts, contains('harbor,id-source = "dna57";'));
    });

    test('an ECP5 target is an error that names the cause', () {
      expect(
        cfg('ecp5:lfe5u-85f:CABGA381').buildSoC(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('the target has no unit ID source'),
          ),
        ),
      );
    });
  });

  group('Device.parse - addressless', () {
    test('debug-jtag is type only', () {
      final d = Device.parse('debug-jtag');
      expect(d.type, 'debug-jtag');
      expect(d.address, isNull);
      expect(d.size, isNull);
      expect(d.board, isNull);
      expect(d.params, isNull);
    });
  });

  group('Device.parse - validation', () {
    test('memory-backed type without size throws', () {
      expect(() => Device.parse('sram:0x08000000'), throwsFormatException);
    });

    test('memory-backed type without address throws', () {
      expect(() => Device.parse('dram'), throwsFormatException);
    });

    test('unknown dram board throws', () {
      expect(
        () => Device.parse('dram:0x80000000:128M:no-such-board'),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('dram size mismatch against the part throws', () {
      expect(
        () => Device.parse('dram:0x80000000:64M:arty-s7'),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('bad usb-dfu mode throws', () {
      expect(
        () => Device.parse('usb-dfu:0x0C000000:mode=bogus'),
        throwsFormatException,
      );
    });

    test('unknown param key throws', () {
      expect(
        () => Device.parse('dram:0x80000000:256M:arty-s7:nonsense=1'),
        throwsFormatException,
      );
    });

    test('a bare word in the board slot is treated as a board name', () {
      // `mode` (no '=') is not a param; on a dram it is read as a board name,
      // which is unknown -> ArgumentError. This is why params always need '='.
      expect(
        () => Device.parse('dram:0x80000000:128M:mode'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('DDR clock-tree agreement (buildSoC validation)', () {
    test('two dram controllers disagreeing on clockfreq throws', () {
      final config = RiverGenIpConfig(
        name: 'two_dram',
        cores: const ['rc1-s'],
        devices: [
          Device.parse('dram:0x80000000:256M:arty-s7:clockfreq=200000000'),
          Device.parse('dram:0x90000000:256M:arty-s7:clockfreq=333333333'),
          Device.parse('uart:0x10000000:ns16550a'),
        ],
      );
      expect(config.buildSoC(), throwsA(isA<ArgumentError>()));
    });
  });

  group('--board (HarborBoard wiring)', () {
    RiverGenIpConfig cfg() => RiverGenIpConfig(
      name: 'b',
      cores: const ['rc1-s'],
      boardName: 'arty-s7-50',
      devices: [Device.parse('uart:0x10000000:ns16550a')],
    );

    test('board synthesises the target when --target is unset', () {
      final t = cfg().effectiveTarget;
      expect(t, isA<FpgaTarget>());
      final f = t as FpgaTarget;
      expect(f.vendor, 'spartan7'); // openXc7 board -> spartan7 target path
      expect(f.device, 'xc7s50');
      expect(f.package, 'csga324');
    });

    test('explicit --target wins over the board target', () {
      final config = RiverGenIpConfig(
        name: 'b',
        cores: const ['rc1-s'],
        boardName: 'arty-s7-50',
        target: Target.parse('ecp5:lfe5u-25f:CSFBGA285'),
        devices: [Device.parse('uart:0x10000000:ns16550a')],
      );
      expect((config.effectiveTarget as FpgaTarget).vendor, 'ecp5');
    });

    test('board catalog uart_tx binds to the uart device port', () {
      final tx = cfg().effectivePins.firstWhere(
        (p) => p.externalName == 'uart_tx',
      );
      expect(tx.isDevicePin, isTrue);
      expect(tx.deviceName, 'uart');
      expect(tx.portName, 'tx');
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
        devices: [Device.parse('uart:0x10000000:ns16550a')],
      );
      expect(config.fpgaPinMap['clk'], 'Z99');
    });

    test('ULX3S exposes the opt-in ESP32 reset output', () async {
      final config = RiverGenIpConfig(
        name: 'ulx3s_esp32_reset_test',
        cores: const ['rc1-s'],
        boardName: 'ulx3s-85f',
        pins: [PinAssignment.parse('wifi_en=F1')],
        devices: [Device.parse('uart:0x10000000:ns16550a')],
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
        devices: [Device.parse('spi:0x10001000:iface=pmod@ja')],
      );
      // Each SPI pad is a device pin on the spi controller, at the Digilent
      // Pmod-SPI JA sites (JA1=L17 cs, JA2=L18 mosi, JA3=M14 miso, JA4=N14 sck).
      final byName = {for (final p in config.effectivePins) p.externalName: p};
      expect(byName['spi_cs']?.deviceName, 'spi');
      expect(byName['spi_cs']?.portName, 'spi_cs_n');
      expect(config.fpgaPinMap['spi_cs'], startsWith('L17'));
      expect(config.fpgaPinMap['spi_mosi'], startsWith('L18'));
      expect(config.fpgaPinMap['spi_miso'], startsWith('M14'));
      expect(config.fpgaPinMap['spi_sck'], startsWith('N14'));
    });

    test('sdio cd-inverted reaches Harbor config and defaults off', () async {
      Future<HarborSdioConfig?> sdioConfig(String options) async {
        final config = RiverGenIpConfig(
          name: 'sdio_cd_test',
          cores: const ['rc1-n'],
          clockFrequency: 48000000,
          oscFrequencyOverride: 48000000,
          devices: [
            Device.parse('sram:0x80000000:4K'),
            Device.parse('uart:0x10000000:ns16550a'),
            Device.parse('sdio:0x10001000:dma=true,dmashared=true$options'),
          ],
        );
        expect(config.devices.last.params?.dmaShared, isTrue);
        final soc = await config.buildSoC();
        return soc.peripherals.whereType<HarborSdioController>().single.config;
      }

      final inverted = await sdioConfig(',cd-inverted=true');
      expect(inverted?.cardDetectActiveLow, isTrue);

      final standard = await sdioConfig('');
      expect(standard?.cardDetectActiveLow, isFalse);
    });

    test('spi dma=true adds a second fabric master + harbor,dma DT prop', () async {
      final config = RiverGenIpConfig(
        name: 'dma_spi_soc',
        cores: const ['rc1-n'],
        clockFrequency: 48000000,
        oscFrequencyOverride: 48000000,
        devices: [
          // 4K = 1024 words on this 32-bit bus, the most HarborSram builds
          // without a `target`. These tests assert fabric wiring, not capacity.
          Device.parse('sram:0x80000000:4K'),
          Device.parse('uart:0x10000000:ns16550a'),
          Device.parse('spi:0x10001000:sdcard=true,dma=true'),
        ],
      );
      // The dma param parses off the device string.
      final spiDev = config.devices.firstWhere((d) => d.type == 'spi');
      expect(spiDev.params?.dma, isTrue);

      final soc = await config.buildSoC();
      // Core + the SPI's integrated DMA engine = two bus masters on the fabric.
      expect(soc.masters.length, equals(2), reason: 'core + spi dma master');

      await soc.build();
      // The device tree advertises the integrated DMA so firmware uses the fast
      // DMA_ADDR/LEN/CTRL path instead of byte-by-byte PIO.
      expect(soc.generateDts(), contains('harbor,dma'));
    });

    test('spi without dma stays a single-master, no harbor,dma prop', () async {
      final config = RiverGenIpConfig(
        name: 'pio_spi_soc',
        cores: const ['rc1-n'],
        clockFrequency: 48000000,
        oscFrequencyOverride: 48000000,
        devices: [
          // 4K = 1024 words on this 32-bit bus, the most HarborSram builds
          // without a `target`. These tests assert fabric wiring, not capacity.
          Device.parse('sram:0x80000000:4K'),
          Device.parse('uart:0x10000000:ns16550a'),
          Device.parse('spi:0x10001000:sdcard=true'),
        ],
      );
      final soc = await config.buildSoC();
      expect(soc.masters.length, equals(1), reason: 'core only');
      await soc.build();
      expect(soc.generateDts(), isNot(contains('harbor,dma')));
    });

    test('iface= on a non-spi device throws', () {
      final config = RiverGenIpConfig(
        name: 'b',
        cores: const ['rc1-s'],
        boardName: 'arty-s7-50',
        devices: [Device.parse('uart:0x10000000:iface=pmod@ja')],
      );
      expect(() => config.effectivePins, throwsArgumentError);
    });
  });
}
