import 'dart:math' show max;

import 'package:geyser/geyser.dart'
    show
        GeyserPulse,
        GeyserPulseByte,
        GeyserPulseChannelConfig,
        GeyserPulsePin,
        addGeyser,
        geyserDeviceSize;
import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart' show PortDirection;

import 'ctrl_proto.dart';

/// The base address of the control protocol device when `rcp-addr` is not
/// given.
const riverRcpDefaultAddress = 0x10010000;

/// True when a device of [devices] puts its DMA master on the `dma` fabric
/// channel.
bool riverHasDmaChannel(Iterable<HarborDeviceSpec> devices) => devices.any(
  (d) =>
      (d.type == 'ethernet' ||
          ((d.type == 'spi' || d.type == 'sdio') && d.values['dma'] == true)) &&
      d.values['dmashared'] != true,
);

/// The JTAG debug module. genip connects it to the first core, so the device
/// adds no parts of its own.
class RiverDebugJtagDevice extends HarborDevice {
  @override
  String get type => 'debug-jtag';
  @override
  bool get needsAddress => false;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'triggers',
      doc: 'Number of hardware execute breakpoint triggers.',
      defaultValue: 0,
      min: 0,
    ),
    HarborDeviceParam.flag(
      'userprobe',
      doc: 'Adds the user mode excursion probe to dcsr.',
    ),
    HarborDeviceParam.flag(
      'rcp',
      doc: 'Adds the River control protocol device on JTAG user chain 3.',
    ),
    HarborDeviceParam.integer(
      'rcp-addr',
      doc: 'Base address of the control protocol device.',
    ),
    HarborDeviceParam.integer(
      'rcp-depth',
      doc: 'Bytes in each FIFO of the control protocol device.',
      min: 2,
    ),
    HarborDeviceParam.flag(
      'resethalt',
      doc:
          'Adds resethaltreq. The ndmreset of the debug module resets hart 0 '
          'only. It does not reset the other harts or the platform. When the '
          'bus does not drain, openocd reset halt can report a halt at a pc '
          'that is not the reset vector.',
    ),
  ];

  @override
  int interrupts(HarborDeviceSpec spec) => spec.get<bool>('rcp') ? 1 : 0;

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final rcp = spec.get<bool>('rcp');
    final addr = spec.get<int?>('rcp-addr');
    final target = ctx.target;
    return [
      if (addr != null && !rcp)
        spec.issue('needs rcp=true', key: 'rcp-addr')
      else if ((addr ?? riverRcpDefaultAddress) % RiverCtrlProto.windowBytes !=
          0)
        spec.issue(
          'must be on a 4 KiB boundary, got 0x${addr!.toRadixString(16)}',
          key: 'rcp-addr',
        ),
      if (rcp &&
          target is HarborFpgaTarget &&
          target.vendor != HarborFpgaVendor.openXc7 &&
          target.vendor != HarborFpgaVendor.vivado &&
          target.vendor != HarborFpgaVendor.ecp5)
        spec.issue(
          'needs a target with a JTAG user chain, the Xilinx BSCANE2 or the '
          'ECP5 JTAGG. Got ${target.name}.',
          key: 'rcp',
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      const HarborDeviceParts();
}

/// A firmware image in the flash. The address is the byte offset in the
/// flash. The maskrom copies the image to the SRAM and jumps to it.
class RiverFlashFirmwareDevice extends HarborDevice {
  @override
  String get type => 'flash-firmware';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'path',
      doc: 'Firmware binary to put in the flash. It wins over program.',
    ),
    HarborDeviceParam.string(
      'program',
      doc: 'Built-in firmware program to put in the flash, such as hexdump.',
    ),
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      const HarborDeviceParts();
}

/// The USB DFU subsystem. genip adds it after the other devices, because it
/// needs the SRAM and the usb clock domain.
class RiverUsbDfuDevice extends HarborDevice {
  @override
  String get type => 'usb-dfu';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.enumeration(
      'mode',
      doc:
          'hardware writes the image to the SRAM through a bus master. '
          'software gives the bytes to the maskrom through registers.',
      allowed: ['hardware', 'software'],
      defaultValue: 'hardware',
    ),
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      const HarborDeviceParts();
}

/// An external quad SPI PSRAM, such as the APS6404.
class RiverPsramDevice extends HarborDevice {
  @override
  String get type => 'psram';
  @override
  List<HarborDeviceParam> get params => const [];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => [if (spec.size == null) spec.issue('needs a size', key: 'size')];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final psram = HarborPsramController(
      fabricKind: ctx.fabric,
      config: HarborPsramConfig(size: spec.size!, mode: HarborPsramMode.quad),
      baseAddress: spec.address!,
      busAddressWidth: ctx.busAddressWidth,
      busDataWidth: ctx.busDataWidth,
      name: spec.name,
    );
    // The pads get the device name when a flash or another PSRAM is there.
    final shared =
        ctx.devices
            .where((d) => d.type == 'flash' || d.type == 'psram')
            .length >
        1;
    return HarborDeviceParts(
      peripheral: psram,
      pins: [
        for (final p in const [
          'spi_clk',
          'spi_cs_n',
          'spi_io_out',
          'spi_io_oe',
          'spi_io_in',
        ])
          HarborDevicePin(p, shared ? '${spec.name}_$p' : p),
      ],
    );
  }
}

/// The Harbor DDR3 board of a dram [part]. The dram device takes the same
/// part names.
HarborDdr3Board riverDdr3Board(String part) => switch (part) {
  'arty-s7' => HarborDdr3Board.artyS7(),
  'orangecrab' => HarborDdr3Board.orangeCrab(),
  'kc705' => HarborDdr3Board.kc705(),
  'ax7203' => HarborDdr3Board.ax7203(),
  'nexys-video' => HarborDdr3Board.nexysVideo(),
  _ => throw ArgumentError.value(part, 'part', 'unknown dram part'),
};

/// The window of the i2c controller that a kc705 build adds when the SPD
/// reader and the adv7511 share the i2c bus.
const riverKc705I2cBase = 0x10007000;
const riverKc705I2cSize = 0x1000;

bool _isAdv7511(HarborDeviceSpec d) =>
    d.type == 'display' &&
    d.get<String>('out') == HarborDisplayInterface.adv7511.name;

/// True when the display [d] scans a fabric memory: always for adv7511, and
/// for dvi with memory=.
bool _isFabricScan(HarborDeviceSpec d) =>
    _isAdv7511(d) || (d.type == 'display' && d.get<String?>('memory') != null);

/// The memory device that the fabric display [spec] scans.
HarborDeviceSpec? _scanMemory(
  HarborDeviceSpec spec,
  Iterable<HarborDeviceSpec> devices,
) {
  final name = spec.get<String?>('memory');
  return devices
      .where((d) => name == null ? d.type == 'dram' : d.name == name)
      .firstOrNull;
}

/// The dram whose SPD reader shares the i2c bus of an adv7511 display, or
/// null.
HarborDeviceSpec? _spdShare(HarborDeviceContext ctx) =>
    ctx.target is HarborSimTarget ? null : riverSpdShareDram(ctx.devices);

/// The dram of [devices] whose SPD reader shares the i2c bus of an adv7511
/// display, or null.
HarborDeviceSpec? riverSpdShareDram(Iterable<HarborDeviceSpec> devices) {
  final display = devices.where(_isAdv7511).firstOrNull;
  if (display == null) return null;
  final mem = _scanMemory(display, devices);
  final part = mem?.type == 'dram' ? mem!.get<String?>('part') : null;
  if (part == null) return null;
  try {
    return riverDdr3Board(part).config.spd == null ? null : mem;
  } on ArgumentError {
    return null;
  }
}

/// The display device. `out=adv7511` scans a fabric memory to the KC705
/// ADV7511 at 1024x768 rgb565. The other outputs are the Harbor display.
class RiverDisplayDevice extends HarborDevice {
  final _harbor = HarborDisplayDevice();

  @override
  String get type => _harbor.type;
  @override
  int? get defaultSize => _harbor.defaultSize;
  @override
  // An adv7511 output keeps one more line for the shared i2c controller,
  // also when the dram has no SPD and the build adds no controller.
  int interrupts(HarborDeviceSpec spec) =>
      _harbor.interrupts(spec) + (_isAdv7511(spec) ? 1 : 0);
  @override
  List<HarborDeviceParam> get params => [
    for (final p in _harbor.params)
      if (p.name == 'out')
        HarborDeviceParam.enumeration(
          'out',
          doc:
              'Display output. dvi scans the SDR SDRAM. adv7511 scans the '
              'memory device of memory to the ADV7511.',
          allowed: [
            HarborDisplayInterface.dvi.name,
            HarborDisplayInterface.adv7511.name,
          ],
          defaultValue: HarborDisplayInterface.dvi.name,
        )
      else
        p,
    const HarborDeviceParam.string(
      'memory',
      doc:
          'Memory device that an adv7511 output scans. The default is the '
          'first dram.',
    ),
  ];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    if (!_isFabricScan(spec)) return _harbor.check(spec, ctx);
    final adv = _isAdv7511(spec);
    final out = adv ? 'out=adv7511' : 'out=dvi';
    final fixedRes = adv ? '1024x768' : '640x480';
    final name = spec.get<String?>('memory');
    final mem = _scanMemory(spec, ctx.devices);
    final res = spec.get<String?>('res');
    return [
      if (ctx.devices.isNotEmpty && mem == null)
        spec.issue(
          name == null
              ? '$out needs a dram device to scan, or memory='
              : 'there is no memory device $name',
          key: 'memory',
        ),
      if (mem != null && mem.type != 'dram' && mem.type != 'sram')
        spec.issue('${mem.name} is not a dram or an sram', key: 'memory'),
      if (res != null && res != fixedRes)
        spec.issue('$out runs at $fixedRes', key: 'res'),
      if (spec.get<String>('format') != HarborPixelFormat.rgb565.name)
        spec.issue('$out scans rgb565', key: 'format'),
      if (_spdShare(ctx) != null)
        for (final d in ctx.devices)
          if (d.address != null &&
              d.size != null &&
              d.address! < riverKc705I2cBase + riverKc705I2cSize &&
              riverKc705I2cBase < d.address! + d.size!)
            spec.issue(
              'the device ${d.name} overlaps the shared i2c controller at '
              '0x${riverKc705I2cBase.toRadixString(16)}',
            ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    if (!_isFabricScan(spec)) return _harbor.build(spec, ctx);
    final adv = _isAdv7511(spec);
    final mem = _scanMemory(spec, ctx.devices)!;
    final shared = _spdShare(ctx)?.name == mem.name;
    final addressWidth = ctx.busAddressWidth ?? 32;
    final dataWidth = ctx.busDataWidth ?? 32;
    return HarborDeviceParts(
      extraAtPosition: true,
      extra: (soc) {
        final memory = soc.peripherals
            .where((p) => p.name == mem.name)
            .firstOrNull;
        final ddr = memory is HarborDdr3 ? memory : null;
        // The 8 bit ADV7511 status stays off the pins. Register 0x78 of the
        // display has it, and led[0] shows the ready bit.
        final display = soc.addFabricScanoutDisplay(
          // A DDR3 can keep the top of the dram for its own windows.
          memory: BusAddressRange(mem.address!, ddr?.usableSize ?? mem.size!),
          // TMDS from LVCMOS33 pins runs at the 640x480 bit rate.
          timing: adv
              ? const HarborDisplayTiming.xga1024x768()
              : const HarborDisplayTiming.vga640x480(),
          formats: const [HarborPixelFormat.rgb565],
          baseAddress: spec.address!,
          output: adv
              ? HarborDisplayInterface.adv7511
              : HarborDisplayInterface.dvi,
          adv7511StatusPin: null,
          sharedI2c: shared,
          busAddressWidth: addressWidth,
          busDataWidth: dataWidth,
          name: spec.name,
        );
        if (shared) {
          _shareKc705I2c(
            soc,
            ddr!,
            display,
            busAddressWidth: addressWidth,
            busDataWidth: dataWidth,
          );
        }
        // A geyser drives the board LEDs and takes the ready bit.
        if (adv && !ctx.devices.any((d) => d.type == 'geyser')) {
          _driveBoardLeds(soc, ctx.board, display.adv7511Ready);
        }
      },
    );
  }

  /// Puts the SPD reader of [ddr] and the ADV7511 initializer of [display]
  /// on the arbitrated kc705 i2c bus. The display does not ask for the bus
  /// before the SPD read is done.
  static void _shareKc705I2c(
    HarborSoC soc,
    HarborDdr3 ddr,
    HarborScanoutDisplay display, {
    required int busAddressWidth,
    required int busDataWidth,
  }) {
    final i2c = soc.addSharedI2c(
      baseAddress: riverKc705I2cBase,
      display: null,
      spareMasters: 2,
      devices: kc705I2cDevices,
      busAddressWidth: busAddressWidth,
      busDataWidth: busDataWidth,
    );
    final spdDone = _syncToFabric(soc, ddr.output('spd_done'), 'spd_done');
    final spd = i2c.connectMaster(
      0,
      request: ~spdDone,
      sclOe: _syncToFabric(soc, ddr.output('i2c_scl_oe'), 'spd_scl_oe'),
      sdaOe: _syncToFabric(soc, ddr.output('i2c_sda_oe'), 'spd_sda_oe'),
    );
    ddr.input('i2c_scl_in').srcConnection! <= spd.sclIn;
    ddr.input('i2c_sda_in').srcConnection! <= spd.sdaIn;
    final adv = i2c.connectMaster(
      1,
      request: display.output('adv_i2c_request') & spdDone,
      sclOe: display.output('adv_scl_oe'),
      sdaOe: display.output('adv_sda_oe'),
    );
    display.input('adv_i2c_grant').srcConnection! <= adv.grant;
    display.input('adv_scl_in').srcConnection! <= adv.sclIn;
    display.input('adv_sda_in').srcConnection! <= adv.sdaIn;
  }

  static Logic _syncToFabric(HarborSoC soc, Logic level, String name) {
    final (clk, reset) = soc.defaultClock;
    final sync = soc.addSubModule(HarborCdcSync(name: '${name}_sync'));
    sync.input('async_in').srcConnection! <= level;
    sync.input('dst_clk').srcConnection! <= clk;
    sync.input('dst_reset').srcConnection! <= reset;
    return sync.syncOut;
  }

  /// Drives the `led` vector of [board], if it has one. Bit 0 is [ready].
  static void _driveBoardLeds(HarborSoC soc, HarborBoard? board, Logic ready) {
    final ledPin = RegExp(r'^led\[\d+\]$');
    final width = board?.pins.keys.where(ledPin.hasMatch).length ?? 0;
    if (width == 0) return;
    soc.createPort('led', PortDirection.output, width: width);
    if (width == 1) {
      soc.output('led') <= ready;
      return;
    }
    // Bits 1 and up have no source yet.
    soc.output('led') <= [ready, Const(0, width: width - 1)].rconcat();
  }
}

/// The Harbor dram device. When the SPD reader of the dram shares the i2c
/// bus of an adv7511 display, the dram makes no i2c pads.
class RiverDramDevice extends HarborDevice {
  final _harbor = HarborDramDevice();

  @override
  String get type => _harbor.type;
  @override
  bool get needsAddress => _harbor.needsAddress;
  @override
  int? get defaultSize => _harbor.defaultSize;
  @override
  List<HarborDeviceParam> get params => _harbor.params;
  @override
  int interrupts(HarborDeviceSpec spec) => _harbor.interrupts(spec);
  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => _harbor.check(spec, ctx);

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final parts = _harbor.build(spec, ctx);
    final ddr = parts.peripheral;
    if (_spdShare(ctx)?.name != spec.name || ddr is! HarborDdr3) return parts;
    if (ddr.board.xilinx == null) {
      throw StateError('${spec.name}: the shared SPD i2c needs a Xilinx DDR3');
    }
    return HarborDeviceParts(
      peripheral: ddr,
      clockDomain: parts.clockDomain,
      masters: parts.masters,
      pins: [
        for (final p in parts.pins)
          if (p.port != 'mux_reset_n') p,
      ],
      extra: (soc) => _connectClocks(soc, spec, ctx, ddr),
    );
  }

  /// The Xilinx clock part of the extra of the Harbor dram device, with no
  /// SPD pads.
  static void _connectClocks(
    HarborSoC soc,
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
    HarborDdr3 ddr,
  ) {
    // The ddr domain is the ddr_clk of the SoC DDR3 tree, so the reset of
    // the controller is synchronized to its own clock.
    final ddrDomain = soc.clockDomain('ddr');
    if (ddrDomain == null) {
      throw StateError(
        '${spec.name}: DDR3 needs the ddr clock domain of the SoC DDR3 tree',
      );
    }
    final oscHz = spec.get<int>('oscfreq');
    final separate = oscHz != ctx.oscillatorHz;
    if (separate && !soc.inputs.containsKey('ddr_osc')) {
      soc.createPort('ddr_osc', PortDirection.input);
    }
    final source = soc.input(separate ? 'ddr_osc' : 'clk');
    final ckHz =
        spec.get<int?>('clockfreq') ??
        (separate && oscHz == 100000000 ? 400000000 : 333333333);
    final ckMhz = ddr.ddrCkMhz!;
    final ctrlMhz = ddr.clockHz / 1e6;
    final existing = soc.xilinxDdr3Clocks;
    if (existing != null &&
        ((existing.ddrCkMhz - ckMhz).abs() > 0.01 ||
            (existing.controllerClkMhz - ctrlMhz).abs() > 0.01)) {
      throw StateError(
        '${spec.name}: the SoC DDR3 clock tree runs CK at '
        '${existing.ddrCkMhz} MHz and the controller at '
        '${existing.controllerClkMhz} MHz, the device needs $ckMhz MHz '
        'and $ctrlMhz MHz',
      );
    }
    final tree =
        existing ??
        buildXilinxDdr3ClockTree(
          soc,
          source: source,
          sourceHz: oscHz,
          ddrCkHz: ckHz,
          idelayRefHz: 200000000,
          dqsPhaseDeg: 180.0,
          alignedDqClkDiv: ddr.board.xilinx!.alignedDqClkDiv,
          name: 'ddr3clk',
        );
    ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
    ddr.input('ddr_reset').srcConnection! <= ddrDomain.reset;
    ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
    ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
  }
}

/// The Geyser LED engine on the board LEDs. With no `leds`, it takes the LED
/// channels of the board catalog. A `leds` list puts each pin on its own
/// pixel, which sets the duty from the w byte.
class RiverGeyserDevice extends HarborDevice {
  @override
  String get type => 'geyser';
  @override
  int? get defaultSize => geyserDeviceSize;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'leds',
      doc:
          'Board LED pins, separated by /. name[a-b] gives the pins name[a] '
          'to name[b]. The default is the LED channels of the board.',
    ),
  ];

  /// The pins of the `leds` text, in order.
  static List<String> _ledPins(String text) {
    final range = RegExp(r'^(\w+)\[(\d+)-(\d+)\]$');
    return [
      for (final item in text.split('/'))
        if (range.firstMatch(item) case final m?)
          for (var i = int.parse(m.group(2)!); i <= int.parse(m.group(3)!); i++)
            '${m.group(1)}[$i]'
        else
          item,
    ];
  }

  /// The items of the `leds` text that are a range from a high to a low index.
  static List<String> _reversedRanges(String text) => [
    for (final item in text.split('/'))
      if (RegExp(r'^\w+\[(\d+)-(\d+)\]$').firstMatch(item) case final m?)
        if (int.parse(m.group(1)!) > int.parse(m.group(2)!)) item,
  ];

  static GeyserPulseByte _pulseByte(HarborLedByte b) => switch (b) {
    HarborLedByte.r => GeyserPulseByte.r,
    HarborLedByte.g => GeyserPulseByte.g,
    HarborLedByte.b => GeyserPulseByte.b,
    HarborLedByte.w => GeyserPulseByte.w,
  };

  /// The pulse channels of [spec], the catalog pin of each channel pin and
  /// the pixel count of each channel.
  static List<(GeyserPulseChannelConfig, List<String>, int)> _channels(
    HarborDeviceSpec spec,
    HarborBoard? board,
  ) {
    final leds = spec.get<String?>('leds');
    if (leds != null) {
      final pins = _ledPins(leds);
      return [
        (
          GeyserPulseChannelConfig.pwm([
            for (var i = 0; i < pins.length; i++)
              GeyserPulsePin(i, GeyserPulseByte.w),
          ]),
          pins,
          pins.length,
        ),
      ];
    }
    return [
      for (final c in board?.ledChannels ?? const <HarborBoardLedChannel>[])
        (
          c.config.kind == HarborLedKind.serial
              ? GeyserPulseChannelConfig.serial(activeLow: c.config.activeLow)
              : GeyserPulseChannelConfig.pwm([
                  for (final p in c.config.pwmPins)
                    GeyserPulsePin(
                      p.pixel,
                      _pulseByte(p.byte),
                      maxDuty: p.maxDuty,
                    ),
                ], activeLow: c.config.activeLow),
          c.pins,
          c.pixels,
        ),
    ];
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final board = ctx.board;
    final leds = spec.get<String?>('leds');
    final pins = _channels(spec, board).expand((c) => c.$2).toList();
    final ledPins = <String>{
      ...?board?.gpioGroups[HarborBoardGpioGroup.leds]?.pins,
      for (final c in board?.ledChannels ?? const <HarborBoardLedChannel>[])
        ...c.pins,
    };
    final others = <String>{
      for (final d in ctx.devices)
        if (d.type == type && d.name != spec.name)
          for (final c in _channels(d, board)) ...c.$2,
    };
    final sizeIssue = [
      if (spec.size != null && spec.size != geyserDeviceSize)
        spec.issue(
          'the size is 0x${geyserDeviceSize.toRadixString(16)}, got '
          '0x${spec.size!.toRadixString(16)}',
        ),
    ];
    final addr = spec.address;
    if (addr == null) return sizeIssue;
    final end = addr + geyserDeviceSize;
    // The flash device checks its own write port window.
    final windows = <(String, int, int)>[
      for (final d in ctx.devices)
        if (d.type == 'debug-jtag' && d.values['rcp'] == true)
          (
            d.name,
            d.get<int?>('rcp-addr') ?? riverRcpDefaultAddress,
            RiverCtrlProto.windowBytes,
          ),
    ];
    return [
      if (addr % geyserDeviceSize != 0)
        spec.issue(
          'must be on an 8 KiB boundary, got 0x${addr.toRadixString(16)}',
          key: 'address',
        ),
      for (final (name, start, size) in windows)
        if (addr < start + size && start < end)
          spec.issue(
            'overlaps the control protocol window of $name at '
            '0x${start.toRadixString(16)}',
            key: 'address',
          ),
      ...sizeIssue,
      if (ctx.dmaTargetRanges == null)
        spec.issue('the geyser DMA needs a main memory'),
      if (leds != null)
        for (final r in _reversedRanges(leds))
          spec.issue('$r is a reversed range', key: 'leds'),
      for (final c in _channels(spec, board))
        if (c.$2.length > GeyserPulse.maxPwmPins)
          spec.issue(
            'a channel has at most ${GeyserPulse.maxPwmPins} pins, got '
            '${c.$2.length}',
            key: 'leds',
          ),
      if (board != null &&
          pins.isEmpty &&
          (leds == null || _reversedRanges(leds).isEmpty))
        spec.issue(
          'the board ${board.name} has no LED channels, give leds=',
          key: 'leds',
        ),
      if (board == null) spec.issue('needs a board for the LED pins'),
      for (final p in pins)
        if (board != null && !board.pins.containsKey(p))
          spec.issue('the board ${board.name} has no pin $p', key: 'leds')
        else if (board != null && leds != null && !ledPins.contains(p))
          spec.issue('$p is not an LED pin of ${board.name}', key: 'leds'),
      for (final p in pins)
        if (others.contains(p))
          spec.issue('$p is on another geyser', key: 'leds'),
      if (pins.toSet().length != pins.length)
        spec.issue('a pin is in the list two times', key: 'leds'),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final channels = _channels(spec, ctx.board);
    final dmaRanges = ctx.dmaTargetRanges;
    if (dmaRanges == null) {
      throw StateError('${spec.name}: the geyser DMA needs a main memory');
    }
    final display = ctx.devices.where(_isAdv7511).firstOrNull;
    return HarborDeviceParts(
      extra: (soc) {
        // The DMA only reads, so it goes on the fabric and not through
        // the snoop stage.
        final geyser = addGeyser(
          soc,
          baseAddress: spec.address!,
          clockHz: ctx.clockHz(null),
          channels: [for (final c in channels) c.$1],
          dmaTargetRanges: dmaRanges,
          pixels: channels.fold(1, (n, c) => c.$3 > n ? c.$3 : n),
          fabricKind: ctx.fabric,
          busAddressWidth: ctx.busAddressWidth ?? 32,
          busDataWidth: ctx.busDataWidth ?? 32,
          channel: riverHasDmaChannel(ctx.devices) ? 'dma' : 'primary',
          name: spec.name,
        );
        final outs = <String, Logic>{
          for (final (k, c) in channels.indexed)
            for (final (i, pin) in c.$2.indexed)
              pin: geyser.pulse.output(geyser.ledPorts[k][i]),
        };
        final ready = display == null
            ? null
            : soc.subModules
                  .whereType<HarborScanoutDisplay>()
                  .singleWhere((m) => m.name == display.name)
                  .adv7511Ready;
        _driveLedPins(soc, ctx.board!, outs, ready);
      },
    );
  }

  /// Drives the board pins of [outs]. A pin such as `led[3]` is bit 3 of a
  /// vector port `led` as wide as its highest index plus 1, and a gap is 0.
  /// A pin with no index is a 1-bit port. Bit 0 of `led` is [ready] when no
  /// pin of [outs] drives it.
  static void _driveLedPins(
    HarborSoC soc,
    HarborBoard board,
    Map<String, Logic> outs,
    Logic? ready,
  ) {
    final indexed = RegExp(r'^(\w+)\[(\d+)\]$');
    final vectors = <String, int>{};
    for (final pin in board.pins.keys) {
      final m = indexed.firstMatch(pin);
      if (m == null) continue;
      final width = int.parse(m.group(2)!) + 1;
      vectors.update(m.group(1)!, (n) => max(n, width), ifAbsent: () => width);
    }
    final used = <String>{
      for (final pin in outs.keys) indexed.firstMatch(pin)?.group(1) ?? pin,
      if (ready != null && vectors.containsKey('led')) 'led',
    };
    for (final name in used) {
      if (soc.tryInput(name) != null || soc.tryOutput(name) != null) {
        throw StateError('the LED pin $name is already a top port');
      }
      final width = vectors[name];
      if (width == null) {
        soc.createPort(name, PortDirection.output);
        soc.output(name) <= outs[name]!;
        continue;
      }
      soc.createPort(name, PortDirection.output, width: width);
      soc.output(name) <=
          [
            for (var i = 0; i < width; i++)
              outs['$name[$i]'] ??
                  (name == 'led' && i == 0 ? ready : null) ??
                  Const(0),
          ].rconcat();
    }
  }
}

/// The Harbor devices and the River devices. The River display and dram
/// devices take the place of the Harbor ones.
HarborDeviceSet riverDeviceSet() {
  final set = HarborDeviceSet();
  for (final d in HarborDeviceSet.standard().devices) {
    if (d.type != 'display' && d.type != 'dram') set.register(d);
  }
  return set
    ..register(RiverDisplayDevice())
    ..register(RiverDramDevice())
    ..register(RiverDebugJtagDevice())
    ..register(RiverFlashFirmwareDevice())
    ..register(RiverUsbDfuDevice())
    ..register(RiverPsramDevice())
    ..register(RiverGeyserDevice());
}

/// Parses each `[name=]type[:addr][:size][:k=v,...]` text. The [board]
/// gives the defaults that come from the board. Throws [FormatException]
/// with every issue.
List<HarborDeviceSpec> parseRiverDevices(
  Iterable<String> texts, {
  String? board,
}) {
  final issues = <HarborDeviceIssue>[];
  final ctx = HarborDeviceContext.fromValues(
    board: board == null ? null : HarborBoard.get(board),
    fabricHz: 1,
  );
  final specs = riverDeviceSet().parseAll(texts, ctx, issues);
  if (issues.isNotEmpty) {
    throw FormatException('Device issues:\n${issues.join('\n')}');
  }
  return specs;
}
