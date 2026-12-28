import 'package:river/river.dart';

import 'ctrl_proto.dart';

/// The base address of the control protocol device when `rcp-addr` is not
/// given.
const riverRcpDefaultAddress = 0x10010000;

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
          target.vendor != HarborFpgaVendor.vivado)
        spec.issue(
          'needs a Xilinx target, which has the BSCANE2 for JTAG user chain '
          '3. Got ${target.name}.',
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

/// The Harbor devices and the River devices.
HarborDeviceSet riverDeviceSet() => HarborDeviceSet.standard()
  ..register(RiverDebugJtagDevice())
  ..register(RiverFlashFirmwareDevice())
  ..register(RiverUsbDfuDevice())
  ..register(RiverPsramDevice());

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
