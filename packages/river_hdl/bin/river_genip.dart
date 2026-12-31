import 'dart:io' show Platform, Directory, File, exit, stderr;

import 'package:args/args.dart';
import 'package:harbor/harbor.dart' show HarborBoard, HarborFabricPipeline;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:river_hdl/river_hdl.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'name',
      abbr: 'n',
      help: 'SoC top module name',
      defaultsTo: 'river_soc',
    )
    ..addMultiOption(
      'core',
      abbr: 'c',
      help:
          'Core model, optionally with its clock: rc1-f or rc1-f@core1. A '
          'core with no clock uses "core", or "bus" when there is no "core".',
      defaultsTo: ['rc1-mi'],
    )
    ..addOption(
      'interconnect',
      abbr: 'i',
      help: 'Bus protocol',
      defaultsTo: 'wishbone',
      allowed: ['wishbone', 'axi', 'tilelink'],
    )
    ..addOption(
      'clock-freq',
      help:
          'One frequency (Hz) for the core, the bus and the devices. The '
          'short form of --clock bus:freq=HZ.',
      defaultsTo: '48000000',
    )
    ..addMultiOption(
      'clock',
      splitCommas: false,
      help:
          'A clock domain: name:freq=HZ, or name:from=CLOCK[,mul=N][,div=N] '
          'for a clock related to another. Both take gate, always-on and '
          'scale=1/2/4. "bus" is required. Cores use "core" and devices use '
          '"periph" when these exist, else "bus". A device picks another with '
          'clock=<name>, for example --clock periph:freq=25000000 and '
          '-d uart=uart:0x10000000:clock=periph.',
    )
    ..addOption(
      'osc-freq',
      help:
          'External oscillator frequency (Hz). Defaults to the --board '
          'figure, or 12 MHz when no board is given.',
    )
    ..addMultiOption(
      'device',
      abbr: 'd',
      // Params use commas (key=val,key=val), so do NOT split values on commas;
      // each device is its own -d flag.
      splitCommas: false,
      help:
          'A device in the SoC: [name=]type[:addr][:size][:key=val,...]. '
          'Without a name, the name is the type and a count, such as uart0. '
          'Memory types (sram/flash/dram/sdram/psram) need addr+size. MMIO '
          'peripherals (uart/clint/plic/gpio/...) need an addr. usb-dfu, '
          'debug-jtag and flash-firmware drive a subsystem. Examples: '
          'sram:0x08000000:64K | uart=uart:0x10000000 | '
          'dram:0x80000000:256M:part=arty-s7,train=hw | '
          'usb-dfu:0x0C000000:mode=software | debug-jtag | '
          'flash-firmware:0x100000:path=weir-fsbl.bin',
    )
    ..addOption(
      'target',
      abbr: 't',
      help:
          'Target (FPGA: ecp5:dev:pkg, ice40:dev:pkg, '
          'spartan7:dev:pkg[:lut6cost=N]; ASIC: sky130:hd, '
          'gf180mcu:3v3; SIM: verilator, verilator:trace)',
    )
    ..addOption(
      'board',
      abbr: 'b',
      help:
          'FPGA board from the Harbor catalog (${HarborBoard.byName.keys.join(', ')}): '
          'supplies the target (when --target is unset) and the board standard '
          'pins (clk/uart/...), so those need not be given as --target/--pin. '
          '--pin still overrides individual signals.',
    )
    ..addOption(
      'pdk-root',
      help: 'PDK installation root (required for ASIC targets)',
    )
    ..addMultiOption(
      'pad',
      help: 'ASIC pad: name[[bit]]:kind:edge:position[:width[:enable]]',
    )
    ..addOption(
      'pad-io-pair-signals',
      help: 'Signal pads on a pad ring side for each more I/O supply pair',
      defaultsTo: '8',
    )
    ..addOption('fab-slot', help: 'Fab slot for the pad ring, for example 1x1')
    ..addMultiOption(
      'pin',
      abbr: 'p',
      help: 'Pin assignment (name=device@port:pin or name=pin)',
    )
    // Diagnostic, kept global (a build-wide bring-up switch, not board tuning).
    ..addFlag(
      'ddr-single-word',
      help:
          'Diagnostic: the "ddrtest" boot program writes/reads ONLY the first '
          'DRAM word (isolates a broken read path from BL8 DM-mask clobber).',
      defaultsTo: false,
    )
    ..addOption('maskrom-path', help: 'Maskrom binary to bake into SRAM init')
    ..addOption(
      'boot-program',
      help:
          'Bake a built-in program into the boot ROM (SRAM systems: skip '
          'cache-as-RAM, run from ROM, use RAM directly). "hello" prints a '
          'banner; "monitor" loads payloads into RAM over the UART; "hexdump" '
          'hex-dumps two flash windows over the UART (the bitstream preamble at '
          'offset 0 and the firmware slot at 0x100000) straight from ROM, with '
          'no flash-write or maskrom-copy dependency (a SILENT-bring-up probe). '
          '"bundleselftest" mirrors the maskrom flash->SRAM copy+jump from ROM '
          'with per-boundary checkpoints (A/F:/B/S:/C/J) so one boot localizes '
          'whether the flash read, the copy, or the jump is what breaks.',
      allowed: [
        'hello',
        'monitor',
        'hexdump',
        'bundleselftest',
        'trapwfi',
        'ddrtest',
        'ddrprobe',
        'dramexec',
        'dramping',
        'dramstress',
        'dramstress64',
        'dramstresshi',
        'xipboot',
        'flashboot',
      ],
    )
    ..addOption(
      'fabric-pipeline',
      allowed: [for (final p in HarborFabricPipeline.values) p.name],
      help:
          'Register stages of an AXI4 fabric. The default comes from the '
          'target.',
    )
    ..addOption(
      'address-width',
      help:
          'Bits of a bus address. The default is the smallest width that '
          'holds each device, and 32 or more',
    )
    ..addOption(
      'revision',
      help:
          'Chip revision, 0 to 255, in the rc1-n impId and the RCP chip ID '
          'word',
    )
    ..addOption(
      'build-version',
      help:
          'Build version that the boot ROM records after its program. The '
          'nix builds pass the flakever version',
      defaultsTo: 'unknown',
    )
    ..addOption(
      'build-path',
      help:
          'Store path of the generated IP, recorded in the boot ROM after the '
          'build version. The nix builds pass \$out',
      defaultsTo: '',
    )
    ..addOption(
      'output',
      abbr: 'o',
      help: 'Output directory',
      defaultsTo: 'output',
    )
    ..addOption(
      'log',
      help: 'Log level',
      allowed: Level.LEVELS.map((v) => v.name.toLowerCase()).toList(),
    )
    ..addFlag('help', abbr: 'h', help: 'Print usage');

  final args = parser.parse(arguments);

  if (args.flag('help')) {
    print('Usage: ${path.basename(Platform.script.toFilePath())} [options]');
    print('');
    print('River SoC IP generator');
    print('');
    print('Options:');
    print(parser.usage);
    return;
  }

  // An unquoted `--pin 'x=G4 LVCMOS15'` splits in two, and the IO standard
  // would be lost.
  if (args.rest.isNotEmpty) {
    stderr.writeln('Error: unknown arguments: ${args.rest.join(' ')}');
    exit(64);
  }

  Logger.root.onRecord.listen((record) {
    print('${record.level.name}: ${record.time}: ${record.message}');
  });

  if (args.option('log') != null) {
    Logger.root.level = Level.LEVELS.firstWhere(
      (v) => v.name.toLowerCase() == args.option('log'),
    );
  }

  final clockSpecs = args.multiOption('clock').map(RiverClockSpec.parse);
  if (clockSpecs.isNotEmpty && args.wasParsed('clock-freq')) {
    throw const FormatException('Give --clock or --clock-freq, not both');
  }
  final plan = RiverClockPlan(
    clockSpecs.isNotEmpty
        ? clockSpecs
        : [
            RiverClockSpec(
              name: 'bus',
              freq: int.parse(args.option('clock-freq')!),
            ),
          ],
  );

  final cores = <String>[];
  final coreClocks = <String>{};
  for (final spec in args.multiOption('core')) {
    final at = spec.indexOf('@');
    final model = at < 0 ? spec : spec.substring(0, at);
    if (!_coreModels.contains(model)) {
      throw FormatException(
        'Core "$model" is not one of ${_coreModels.join(', ')}',
      );
    }
    cores.add(model);
    coreClocks.add(
      at < 0
          ? (plan.specs.containsKey('core') ? 'core' : 'bus')
          : spec.substring(at + 1),
    );
  }
  if (coreClocks.length > 1) {
    throw FormatException(
      'The cores use more than one clock (${coreClocks.join(', ')}), but '
      'genip builds one core clock',
    );
  }
  final clocks = plan.lower(
    coreClock: coreClocks.single,
    devices: parseRiverDevices(
      args.multiOption('device'),
      board: args.option('board'),
    ),
  );
  for (final note in clocks.notes) {
    print('note: $note');
  }

  final config = RiverGenIpConfig(
    name: args.option('name')!,
    cores: cores,
    interconnect: args.option('interconnect')!,
    clockFrequency: clocks.coreHz,
    clocks: clocks.clocks,
    gatedClocks: clocks.gated,
    oscFrequencyOverride: args.option('osc-freq') == null
        ? null
        : int.parse(args.option('osc-freq')!),
    devices: clocks.devices,
    target: args.option('target') != null
        ? Target.parse(args.option('target')!)
        : null,
    boardName: args.option('board'),
    pins: args.multiOption('pin').map(PinAssignment.parse).toList(),
    maskromPath: args.option('maskrom-path'),
    pdkRoot: args.option('pdk-root'),
    pads: args.multiOption('pad'),
    fabSlot: args.option('fab-slot'),
    padIoPairSignals: int.parse(args.option('pad-io-pair-signals')!),
    bootProgram: args.option('boot-program'),
    ddrSingleWord: args.flag('ddr-single-word'),
    fabricPipeline: args.option('fabric-pipeline') == null
        ? null
        : HarborFabricPipeline.values.byName(args.option('fabric-pipeline')!),
    addressWidthOverride: args.option('address-width') == null
        ? null
        : int.parse(args.option('address-width')!),
    revision: args.option('revision') == null
        ? null
        : int.parse(args.option('revision')!),
    buildVersion: args.option('build-version')!,
    buildPath: args.option('build-path')!,
  );

  print('Generating SoC: ${config.name}');
  print('  Cores: ${config.cores.join(', ')}');
  print('  Interconnect: ${config.interconnect}');
  print('  Clock: ${config.clockFrequency} Hz');
  for (final name in config.usedClocks) {
    print('  Clock $name: ${config.clocks[name]} Hz');
  }
  print('  Memories: ${config.memories.length}');
  print('  Devices: ${config.devices.length}');
  if (config.boardName case final b?) {
    print('  Board: $b');
  }
  if (config.effectiveTarget case final t?) {
    switch (t) {
      case FpgaTarget():
        print('  Target: ${t.vendor} ${t.device} (${t.package})');
      case AsicTarget():
        print('  Target: ${t.pdk} (${t.variant})');
      case SimTarget():
        print('  Target: verilator (sim${t.trace ? ', trace' : ''})');
    }
  }

  final soc = await config.buildSoC();
  final outputDir = Directory(args.option('output')!);
  await soc.generateAll(outputDir);

  // Bundled flash firmware: emit the firmware bytes as a standalone file to be
  // flashed at the firmware offset (the maskrom copies it from there to SRAM).
  if (config.flashFirmwarePath != null) {
    final firmware = await File(config.flashFirmwarePath!).readAsBytes();
    final fwPath = path.join(outputDir.path, 'firmware.bin');
    await File(fwPath).writeAsBytes(firmware);
    print(
      '  Flash firmware (external): ${config.flashFirmwarePath} -> $fwPath '
      '(${firmware.length} bytes, flash offset '
      '0x${config.flashFirmwareOffset.toRadixString(16)})',
    );
  } else if (config.flashFirmware != null) {
    final firmware = await config.buildFlashFirmwareImage();
    final fwPath = path.join(outputDir.path, 'firmware.bin');
    await File(fwPath).writeAsBytes(firmware);
    print(
      '  Flash firmware: ${config.flashFirmware} -> $fwPath '
      '(${firmware.length} bytes, flash offset '
      '0x${config.flashFirmwareOffset.toRadixString(16)})',
    );
  }

  print('Done: ${args.option('output')}');
}

const _coreModels = ['rc1-n', 'rc1-mi', 'rc1-s', 'rc1-ma', 'rc1-f'];
