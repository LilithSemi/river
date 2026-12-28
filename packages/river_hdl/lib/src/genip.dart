import 'dart:io';
import 'dart:typed_data';

import 'package:rohd/rohd.dart' show Logic, Const, LogicConcat;
import 'package:river/river.dart';
import 'package:river_adl/river_adl.dart' as adl;
import 'package:river_maskrom/river_maskrom.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import 'boards.dart';
import 'clock_gate.dart';
import 'core.dart';
import 'core/debug_subsystem.dart';
import 'ctrl_proto.dart';
import 'dma_snoop_stage.dart';
import 'time_crossing.dart';
import 'usb_dfu_subsystem.dart';

/// How the USB DFU subsystem is integrated.
enum UsbDfuMode {
  /// Hardware RAM-sink integration: a second bus master ([UsbDfuRamSink]) DMAs
  /// the downloaded firmware into an on-chip SRAM through a [HarborCdcFifo].
  /// The SoC fabric arbitrates it with the core. The maskrom polls image_ready
  /// and then jumps. This costs the most area of the two modes.
  hardware,

  /// Lean software/CAR integration: only the PHY + [UsbEp0Engine] + a small
  /// MMIO slave ([RiverDfuSubsystemSw]). The maskrom reads received bytes over
  /// MMIO and stores them into Cache-as-RAM itself. No RAM-sink, no CDC FIFO,
  /// no arbiter, no second master, no SRAM region. Light.
  software,
}

/// Structured `key=val,...` params carried by a [Device] spec (e.g.
/// `dram:0x...:arty-s7:train=runtime,clockfreq=200000000`). Every field is
/// nullable: null means "not set", so genip falls back to the board default then
/// a literal default.
class DeviceParams {
  // --- DDR controller tuning (`dram` devices) ---

  /// `train=runtime` exposes the HarborDdr3 knob-ABI window so the FSBL sweep
  /// engine drives calibration; `train=hw` (default, absent) keeps the
  /// controller's internal cal FSM. The only training-related key: there is
  /// one DDR3 stack now, so there is nothing else to train.
  final bool? runtimeTrain;

  /// DDR3 controller-logic gearing. 1 (absent) = the controller runs on CK/4
  /// (byte-identical to today). 2 = the CK/8 gearbox controller: the DDR MMCM
  /// emits CLKOUT5 as CK/8, HarborDdr3 interposes the fabric 2:1 gearbox, and
  /// the congestion-limited command scheduler gets timing margin on a dense
  /// open-tools part while DDR CK stays at full speed. Xilinx only; the ECP5
  /// PHY needs gearRatio 1 (HarborDdr3 rejects anything else for it).
  final int? ctrlGear;

  /// Requests the DRAM port holds in flight on an AXI4 or TileLink fabric.
  /// Absent uses the Harbor default of 8. An in-order core issues one request
  /// at a time, so a small value removes queue and CDC storage it cannot use.
  final int? outstanding;

  /// DRAM clock-domain (CDC) frequency in Hz. Above the oscillator PLLs the
  /// `ddr` domain to a higher DLL-off / DLL-on rate than the core drives.
  /// On an `sdram` device it moves the controller from the system clock to
  /// its own PLL output at this frequency.
  final int? clockFreq;

  /// Separate oscillator (Hz) sourcing the DDR3 clock tree. When set genip mints
  /// the top-level `ddr_osc` pin (site via `--pin ddr_osc=<pad>`).
  final int? oscFreq;

  // --- usb-dfu device ---

  /// DFU integration style: `hardware` (RAM-sink DMA + 2nd master) or `software`
  /// (lean MMIO slave, maskrom stores into Cache-as-RAM).
  final String? mode;

  // --- flash-firmware device ---

  /// External firmware binary bundled into flash (takes precedence over program).
  final String? path;

  /// Built-in firmware program baked into flash (e.g. `hexdump`).
  final String? program;

  // --- spi/sdio device ---

  /// Board connector this device's pads bind to (e.g. `iface=pmod@ja`). Resolved
  /// against the selected [HarborBoard]'s `interfaces` catalog, so the SoC need
  /// not hand-enter the connector's pin sites. Used by the `spi` device.
  final String? iface;

  /// An SD/MMC card is wired to this SPI controller (CS0, SPI mode). genip then
  /// has Harbor emit an `mmc-spi-slot` device-tree child so Linux binds the
  /// in-tree `mmc_spi` driver and exposes a mountable block device.
  final bool? sdcard;

  /// Number of hardware execute-breakpoint triggers on a `debug-jtag` device.
  /// 0/absent = none (byte-identical to before). OpenOCD programs these over
  /// JTAG so it can breakpoint even hot, I-cached code without patching it.
  final int? triggers;

  /// debug-jtag `userprobe=true`: build the sticky user-mode excursion probe
  /// and report it in dcsr's reserved field. Off by default and byte identical
  /// when off. A diagnostic build option, not a production one.
  final bool? userProbe;

  /// debug-jtag `rcp=true`: add the River control protocol device on JTAG
  /// user chain 3.
  final bool? rcp;

  /// Base address of the control protocol device, from `rcp-addr=<hex>`.
  final int? rcpAddr;

  /// Give this `spi` device an integrated DMA engine: a second fabric master
  /// that streams SD bytes straight to memory (no per-byte CPU poll). absent/
  /// false = byte-identical slave-only PIO. Firmware finds it via the device's
  /// `dma` device-tree/ACPI property.
  final bool? dma;

  /// Put the DMA master on the PRIMARY fabric channel (shared crossbar with the
  /// core) instead of its own `dma` channel. The separate channel lifts the
  /// wide DMA leg off the primary crossbar, but on a small device it adds a
  /// second crossbar plus a converge arbiter that becomes the routing hotspot;
  /// sharing is the topology that provably closes on xc7s50. Costs DMA/CPU
  /// fabric contention. absent/false = the separate `dma` channel.
  final bool? dmaShared;

  /// Sample the SDIO read DAT lines on the SD clock FALLING edge (half a period
  /// later) instead of the rising edge. Gives the card-to-host round-trip more
  /// settle time, the fix for marginal read capture at speed on a real board.
  /// It is also a runtime CTRL[8] bit, so this only sets the reset default.
  /// absent/false = rising-edge sample (the standard host default).
  final bool? sampleFall;

  /// Invert the physical SDIO card-detect input before STATUS[0]. Set for
  /// sockets whose detect contact is low when a card is inserted.
  final bool? cdInverted;

  /// Pin count of a `gpio` device. Absent uses a small default, because every
  /// pin costs three registers plus its own interrupt logic.
  final int? pins;

  // --- flash device ---

  /// Base address of the flash write port, a 4 KiB register window. Absent
  /// builds a read-only flash with no second slave port.
  final int? ctrl;

  /// Labels of the partitions the operating system sees as read-only, from
  /// `ro=fsbl+vars`. Empty for `ro=none`. Null keeps the layout defaults.
  final List<String>? readOnly;

  /// Name of the clock domain of the device, from `clock=<name>`. Null is the
  /// `sys` clock. The name must be a clock of [RiverGenIpConfig.clocks].
  final String? clock;

  // --- ethernet device ---

  /// PHY interface of an `ethernet` device, from `phy=<mode>`. Only `gmii`
  /// is supported.
  final String? phy;

  // --- display device ---

  /// Output of a `display` device, from `out=adv7511`. Null is the sdram
  /// scanout of the ULX3S.
  final String? out;

  const DeviceParams({
    this.runtimeTrain,
    this.ctrlGear,
    this.outstanding,
    this.clockFreq,
    this.oscFreq,
    this.mode,
    this.path,
    this.program,
    this.iface,
    this.sdcard,
    this.triggers,
    this.userProbe,
    this.rcp,
    this.rcpAddr,
    this.dma,
    this.dmaShared,
    this.sampleFall,
    this.cdInverted,
    this.pins,
    this.ctrl,
    this.readOnly,
    this.clock,
    this.phy,
    this.out,
  });

  /// A copy with a new [clock] and [clockFreq]. Null clears each.
  DeviceParams withClock({String? clock, int? clockFreq}) => DeviceParams(
    runtimeTrain: runtimeTrain,
    ctrlGear: ctrlGear,
    outstanding: outstanding,
    clockFreq: clockFreq,
    oscFreq: oscFreq,
    mode: mode,
    path: path,
    program: program,
    iface: iface,
    sdcard: sdcard,
    triggers: triggers,
    userProbe: userProbe,
    rcp: rcp,
    rcpAddr: rcpAddr,
    dma: dma,
    dmaShared: dmaShared,
    sampleFall: sampleFall,
    cdInverted: cdInverted,
    pins: pins,
    ctrl: ctrl,
    readOnly: readOnly,
    clock: clock,
    phy: phy,
    out: out,
  );

  /// Accepted param keys (case-insensitive), for error messages. An unknown
  /// key throws, including every key the old (now-deleted) DDR stack read:
  /// `trainable`, `cmdslot`, `wrshift`, `wrbeat`, `readtap`, `readslack`,
  /// `readretry`, `window`, `writeverify`, `readlevel`, `selftest`, `laprobe`,
  /// `mpr`, `ddr3fast`, `ddr3v2`, `dqsgate`, `readclextra`.
  static const _keys = [
    'train',
    'ctrlgear',
    'outstanding',
    'clockfreq',
    'oscfreq',
    'mode',
    'path',
    'program',
    'iface',
    'sdcard',
    'triggers',
    'userprobe',
    'rcp',
    'rcp-addr',
    'dma',
    'dmashared',
    'samplefall',
    'cd-inverted',
    'pins',
    'ctrl',
    'ro',
    'clock',
    'phy',
    'out',
  ];

  static bool _parseBool(String v) {
    switch (v.toLowerCase()) {
      case 'true':
      case '1':
        return true;
      case 'false':
      case '0':
        return false;
      default:
        throw FormatException(
          'Device param bool must be true/false/1/0, got: $v',
        );
    }
  }

  /// Parses `key=val,key=val,...` into a [DeviceParams]. Keys are
  /// case-insensitive. Unknown keys throw. Int values use [int.parse], so a
  /// negative value parses correctly. Split on the first `=`, so a path may
  /// contain `=`.
  static DeviceParams parse(String s) {
    bool? runtimeTrain;
    int? ctrlGear;
    int? outstanding;
    int? clockFreq;
    int? oscFreq;
    String? mode;
    String? path;
    String? program;
    String? iface;
    bool? sdcard;
    int? triggers;
    bool? userProbe;
    bool? rcp;
    int? rcpAddr;
    int? pins;
    bool? dma;
    bool? dmaShared;
    bool? sampleFall;
    bool? cdInverted;
    int? ctrl;
    List<String>? readOnly;
    String? clock;
    String? phy;
    String? out;
    for (final pair in s.split(',')) {
      final eq = pair.indexOf('=');
      if (eq < 0) {
        throw FormatException('Device param must be key=val, got: $pair');
      }
      final key = pair.substring(0, eq).trim().toLowerCase();
      final val = pair.substring(eq + 1).trim();
      switch (key) {
        case 'train':
          if (val != 'hw' && val != 'runtime') {
            throw FormatException('train must be hw|runtime, got: $val');
          }
          runtimeTrain = val == 'runtime';
        case 'ctrlgear':
          ctrlGear = int.parse(val);
          if (ctrlGear != 1 && ctrlGear != 2) {
            throw FormatException('ctrlgear must be 1 or 2, got: $val');
          }
        case 'outstanding':
          outstanding = int.parse(val);
          if (outstanding < 1) {
            throw FormatException('outstanding must be 1 or more, got: $val');
          }
        case 'clockfreq':
          clockFreq = int.parse(val);
        case 'oscfreq':
          oscFreq = int.parse(val);
        case 'mode':
          if (val != 'hardware' && val != 'software') {
            throw FormatException(
              'Device param mode must be hardware/software, got: $val',
            );
          }
          mode = val;
        case 'path':
          path = val;
        case 'program':
          program = val;
        case 'iface':
          iface = val;
        case 'sdcard':
          sdcard = _parseBool(val);
        case 'triggers':
          triggers = int.parse(val);
        case 'userprobe':
          userProbe = _parseBool(val);
        case 'rcp':
          if (val != 'true' && val != 'false') {
            throw FormatException(
              'rcp must be rcp=true or rcp=false, got: $val',
            );
          }
          rcp = val == 'true';
        case 'rcp-addr':
          if (!RegExp(r'^0[xX][0-9a-fA-F]+$').hasMatch(val)) {
            throw FormatException(
              'rcp-addr must be hex with a 0x prefix, got: $val',
            );
          }
          rcpAddr = int.parse(val);
        case 'pins':
          pins = int.parse(val);
        case 'dma':
          dma = _parseBool(val);
        case 'dmashared':
          dmaShared = _parseBool(val);
        case 'samplefall':
          sampleFall = _parseBool(val);
        case 'cd-inverted':
          cdInverted = _parseBool(val);
        case 'ctrl':
          ctrl = int.parse(val);
        case 'ro':
          readOnly = val == 'none' ? const [] : val.split('+');
        case 'clock':
          if (!RiverGenIpConfig.clockNameRe.hasMatch(val)) {
            throw FormatException('clock must be a clock name, got: $val');
          }
          clock = val;
        case 'phy':
          phy = val.toLowerCase();
        case 'out':
          if (val != 'adv7511') {
            throw FormatException('out must be adv7511, got: $val');
          }
          out = val;
        default:
          throw FormatException(
            'Unknown device param "$key"; accepted: ${_keys.join(', ')}',
          );
      }
    }
    return DeviceParams(
      runtimeTrain: runtimeTrain,
      ctrlGear: ctrlGear,
      outstanding: outstanding,
      clockFreq: clockFreq,
      oscFreq: oscFreq,
      mode: mode,
      path: path,
      program: program,
      iface: iface,
      sdcard: sdcard,
      triggers: triggers,
      userProbe: userProbe,
      rcp: rcp,
      rcpAddr: rcpAddr,
      dma: dma,
      dmaShared: dmaShared,
      sampleFall: sampleFall,
      cdInverted: cdInverted,
      pins: pins,
      ctrl: ctrl,
      readOnly: readOnly,
      clock: clock,
      phy: phy,
      out: out,
    );
  }
}

/// Deprecated alias, retained while [MemoryRegion.ddrParams] still uses this name.
typedef DdrRegionParams = DeviceParams;

/// Target-aware flash partition layout. Pure, so the DT `fixed-partitions` node
/// and xipboot's jump target computed from it stay in agreement across call
/// sites. An FPGA reserves slot 0 for the config bitstream (master-SPI self-boot
/// from flash); an ASIC has no fabric to configure, so the FSBL is the reset
/// payload at offset 0.
///
/// [readOnly] names the partitions the operating system sees as read-only and
/// replaces the default, which is `river-vars`. A label can drop its `river-`
/// prefix. An unknown label throws.
({int fsblOffset, int firmwareOffset, List<HarborFlashPartition> partitions})
flashLayout(Object? target, int flashSize, {List<String>? readOnly}) {
  // The uncompressed 7-series bitstream size is FIXED per device (the full
  // configuration memory), design-independent. Round the reserved slot up to
  // 1 MiB so the FSBL clears it.
  const bitstreamBytes = <String, int>{'xc7s50': 2192012, 'xc7k325t': 11443612};
  final isFpga = target is HarborFpgaTarget;
  final bitSlot = isFpga
      ? (((bitstreamBytes[target.device] ?? 0x300000) + 0xfffff) & ~0xfffff)
      : 0;
  final fsblOffset = bitSlot;
  const fsblSize = 0x100000; // 1 MiB, generous for the XIP FSBL
  final firmwareOffset = fsblOffset + fsblSize;
  const firmwareSize = 0x200000;
  // The firmware keeps the EFI variables here. Two copies of the store and
  // the keys for secure boot fit in four 64 KiB blocks.
  final varsOffset = firmwareOffset + firmwareSize;
  const varsSize = 0x40000;
  if (varsOffset + varsSize > flashSize) {
    throw ArgumentError.value(
      flashSize,
      'flashSize',
      'too small for the partitions, which end at ${varsOffset + varsSize}',
    );
  }
  final defaults = [
    if (isFpga)
      HarborFlashPartition(label: 'fpga-bitstream', offset: 0, size: bitSlot),
    HarborFlashPartition(
      label: 'river-fsbl',
      offset: fsblOffset,
      size: fsblSize,
    ),
    HarborFlashPartition(
      label: 'river-firmware',
      offset: firmwareOffset,
      size: firmwareSize,
    ),
    HarborFlashPartition(
      label: 'river-vars',
      offset: varsOffset,
      size: varsSize,
      osReadOnly: true,
    ),
  ];
  final labels = [for (final p in defaults) p.label];
  final ro = <String>{};
  for (final name in readOnly ?? const <String>[]) {
    final label = labels.contains(name) ? name : 'river-$name';
    if (!labels.contains(label)) {
      throw ArgumentError.value(
        name,
        'readOnly',
        'unknown flash partition, known: ${labels.join(', ')}',
      );
    }
    ro.add(label);
  }
  return (
    fsblOffset: fsblOffset,
    firmwareOffset: firmwareOffset,
    partitions: readOnly == null
        ? defaults
        : [
            for (final p in defaults)
              HarborFlashPartition(
                label: p.label,
                offset: p.offset,
                size: p.size,
                osReadOnly: ro.contains(p.label),
              ),
          ],
  );
}

class MemoryRegion {
  final int address;
  final int size;
  final String type;

  /// Board name for off-chip memory (`dram` regions): selects the DDR part
  /// configuration and pad constraint table from [DdrBoard.byName].
  final String? board;

  /// Per-region DDR tuning knobs (`dram` regions only). Null when the spec
  /// carried no params field. Each set field overrides the board default.
  final DdrRegionParams? ddrParams;

  const MemoryRegion({
    required this.address,
    required this.size,
    required this.type,
    this.board,
    this.ddrParams,
  });

  static MemoryRegion parse(String spec) {
    final parts = spec.split(':');
    if (parts.length < 3 || parts.length > 5) {
      throw FormatException(
        'Memory format: addr:size:type[:board][:key=val,...], got: $spec',
      );
    }
    // parts[3..] may carry a board name (no '=') and/or a params field (has
    // '='), in either combination up to two extra fields.
    String? board;
    DdrRegionParams? ddrParams;
    for (final extra in parts.skip(3)) {
      if (extra.contains('=')) {
        ddrParams = DdrRegionParams.parse(extra);
      } else {
        board = extra;
      }
    }
    final region = MemoryRegion(
      address: int.parse(parts[0]),
      size: _parseSize(parts[1]),
      type: parts[2],
      board: board,
      ddrParams: ddrParams,
    );
    if (region.type == 'dram' && region.board != null) {
      final board = DdrBoard.byName[region.board];
      if (board == null) {
        throw ArgumentError(
          'Unknown dram board "${region.board}"; '
          'known: ${DdrBoard.byName.keys.join(', ')}',
        );
      }
      if (board.config.size != region.size) {
        throw ArgumentError(
          'dram size ${region.size} does not match the ${region.board} '
          'part (${board.config.size} bytes)',
        );
      }
    }
    return region;
  }

  /// The DDR board definition, when this is a board-qualified `dram` region.
  /// Board-less `dram` keeps the legacy on-chip placeholder.
  DdrBoard? get ddrBoard => type == 'dram' ? DdrBoard.byName[board] : null;

  /// The flash board definition, when this is a board-qualified `flash` region.
  FlashBoard? get flashBoard =>
      type == 'flash' && board != null ? FlashBoard.byName[board] : null;
}

class DeviceEntry {
  final String name;
  final String type;
  final int address;
  final String? compatible;

  /// Trailing `key=val` tuning params carried over from the unified device, so
  /// peripheral construction can read them (e.g. the `spi` device's `sdcard`).
  final DeviceParams? params;

  const DeviceEntry({
    required this.name,
    required this.type,
    required this.address,
    this.compatible,
    this.params,
  });

  /// Parses `[name=]type:addr[:compat]`.
  ///
  /// Examples:
  /// - `uart:0x10000000`, name defaults to type
  /// - `myuart=uart:0x10000000:ns16550a`, explicit name
  static DeviceEntry parse(String spec) {
    String? name;
    var rest = spec;
    final eq = spec.indexOf('=');
    if (eq > 0 && spec.indexOf(':') > eq) {
      name = spec.substring(0, eq);
      rest = spec.substring(eq + 1);
    }
    final parts = rest.split(':');
    if (parts.length < 2) {
      throw FormatException(
        'Device format: [name=]type:addr[:compat], got: $spec',
      );
    }
    return DeviceEntry(
      name: name ?? parts[0],
      type: parts[0],
      address: int.parse(parts[1]),
      compatible: parts.length > 2 ? parts[2] : null,
    );
  }

  static const _defaultCompat = {
    'uart': 'ns16550a',
    'clint': 'riscv,clint0',
    'plic': 'riscv,plic0',
    'sram': 'river,sram',
    'flash': 'river,flash',
    'psram': 'river,psram',
    'dram': 'river,dram',
    'sdram': 'river,sdram',
    'gpio': 'river,gpio',
  };

  static const _defaultSizes = {
    'clint': 0x10000,
    'plic': 0x4000000,
    'uart': 0x1000,
    'gpio': 0x1000,
  };

  String get effectiveCompat =>
      compatible ?? _defaultCompat[type] ?? 'river,$type';
  int get effectiveSize => _defaultSizes[type] ?? 0x1000;
}

/// A unified addressed thing in the SoC, replacing the old separate
/// [MemoryRegion] and [DeviceEntry]. One of:
/// - a sized memory-backed region (`sram`/`flash`/`dram`): needs addr + size,
///   may carry a `board` and (dram) tuning params.
/// - a fixed-function MMIO peripheral (`uart`/`clint`/`plic`/`gpio`): needs an
///   addr, size defaults from the peripheral class.
/// - a pseudo-device that drives an integration (`usb-dfu`, `debug-jtag`,
///   `flash-firmware`): `buildSoC` detects these and wires the subsystem.
class Device {
  final String name;
  final String type;

  /// Bus base address. Null for addressless devices (`debug-jtag`). For
  /// `flash-firmware` this is the flash byte offset, not an absolute address.
  final int? address;

  /// Address-window size. Null uses the type's class default (fixed
  /// peripherals). Required for the memory-backed types.
  final int? size;

  /// Board name (`dram`/`flash`): selects the DdrBoard/FlashBoard config + pads.
  final String? board;

  /// Devicetree `compatible` override (currently inert, kept for the
  /// `uart:addr:compat` back-compat form).
  final String? compatible;

  /// Trailing `key=val,...` tuning params.
  final DeviceParams? params;

  const Device({
    required this.name,
    required this.type,
    this.address,
    this.size,
    this.board,
    this.compatible,
    this.params,
  });

  /// Memory-backed types: they require a user-chosen size and address.
  static const _memBacked = {'sram', 'flash', 'psram', 'dram', 'sdram'};

  /// Class-default window sizes for fixed MMIO peripherals.
  static const _defaultSizes = {
    'clint': 0x10000,
    'plic': 0x4000000,
    'uart': 0x1000,
    'gpio': 0x1000,
    'usb-dfu': 0x1000,
  };

  static final _numberRe = RegExp(r'^0[xX][0-9a-fA-F]+$|^[0-9]+$');

  static bool _looksLikeSize(String s) {
    final u = s.toUpperCase();
    return (u.endsWith('K') || u.endsWith('M') || u.endsWith('G')) &&
        _numberRe.hasMatch(u.substring(0, u.length - 1));
  }

  /// Parses `[name=]type[:addr][:size][:board|compat][:key=val,...]`.
  ///
  /// The colon parts after the type are classified by shape, not position.
  /// A `key=val` blob is params. A size-suffixed number is size. A bare number
  /// is address (first) then size. A known board name is board. Anything else
  /// is compatible. Examples:
  /// - `uart:0x10000000:ns16550a` (addr + compat, the legacy device form)
  /// - `sram:0x08000000:64K` (addr + size, a legacy memory region)
  /// - `dram:0x80000000:256M:arty-s7:train=runtime` (addr+size+board+params)
  /// - `debug-jtag` (type only, addressless)
  /// - `usb-dfu:0x0C000000:mode=software`
  /// - `flash-firmware:0x100000:path=weir.bin` (addr field is the flash offset)
  /// - `uart:0x10000000:ns16550a,clock=periph` (compat, then params)
  static Device parse(String spec) {
    String? name;
    var rest = spec;
    final eq = spec.indexOf('=');
    final colon = spec.indexOf(':');
    // `name=` prefix only when the first '=' precedes the first ':'. A later
    // '=' belongs to a params blob (`type:...:key=val`).
    if (eq > 0 && (colon < 0 || colon > eq)) {
      name = spec.substring(0, eq);
      rest = spec.substring(eq + 1);
    }
    final parts = rest.split(':');
    final type = parts[0];
    int? address;
    int? size;
    String? board;
    String? compatible;
    DeviceParams? params;
    // `word,key=val` in one part is a word and then the params. The word
    // can have commas, as in `riscv,clint0`, and ends before the first `=`.
    final tokens = <String>[];
    for (final part in parts.skip(1)) {
      final eq = part.indexOf('=');
      final cut = eq < 0 ? -1 : part.lastIndexOf(',', eq);
      if (cut > 0) {
        tokens
          ..add(part.substring(0, cut))
          ..add(part.substring(cut + 1));
      } else {
        tokens.add(part);
      }
    }
    for (final tok in tokens) {
      if (tok.contains('=')) {
        params = DeviceParams.parse(tok);
      } else if (_looksLikeSize(tok)) {
        size = _parseSize(tok);
      } else if (_numberRe.hasMatch(tok)) {
        if (address == null) {
          address = int.parse(tok);
        } else {
          size ??= _parseSize(tok);
        }
      } else if (type == 'dram' || type == 'flash') {
        // A plain word on a board-qualified region is the board name. An unknown
        // one is caught by _validate rather than silently becoming compat.
        board = tok;
      } else {
        compatible = tok;
      }
    }
    final dev = Device(
      // The board presets name the first MAC pins `eth0_*`.
      name: name ?? (type == 'ethernet' ? 'eth0' : type),
      type: type,
      address: address,
      size: size,
      board: board,
      compatible: compatible,
      params: params,
    );
    _validate(dev, spec);
    return dev;
  }

  static void _validate(Device d, String spec) {
    final phy = d.params?.phy;
    if (d.type == 'ethernet') {
      if (d.address == null) {
        throw FormatException(
          'Device "ethernet" needs an address '
          '(ethernet:addr:phy=gmii), got: $spec',
        );
      }
      if (phy != 'gmii') {
        throw FormatException(
          'Device "ethernet" needs phy=gmii, the only PHY interface genip '
          'supports, got: ${phy == null ? 'no phy' : 'phy=$phy'} in $spec',
        );
      }
    } else if (phy != null) {
      throw FormatException(
        'Device "${d.type}" does not take phy=. Only ethernet does, got: $spec',
      );
    }
    if (d.params?.out != null && d.type != 'display') {
      throw FormatException(
        'Device "${d.type}" does not take out=. Only display does, got: $spec',
      );
    }
    if (d.params?.out != null && d.address == null) {
      throw FormatException(
        'Device "display" with out=${d.params!.out} needs an address, '
        'got: $spec',
      );
    }
    if ((d.type == 'reset' || d.type == 'watchdog') && d.address == null) {
      throw FormatException(
        'Device "${d.type}" needs an address (${d.type}:addr), got: $spec',
      );
    }
    if (_memBacked.contains(d.type)) {
      if (d.address == null || d.size == null) {
        throw FormatException(
          'Device "${d.type}" needs an address and size '
          '(type:addr:size[:board][:key=val,...]), got: $spec',
        );
      }
    }
    if (d.type == 'dram' && d.board != null) {
      final b = DdrBoard.byName[d.board];
      if (b == null) {
        throw ArgumentError(
          'Unknown dram board "${d.board}"; '
          'known: ${DdrBoard.byName.keys.join(', ')}',
        );
      }
      if (b.config.size != d.size) {
        throw ArgumentError(
          'dram size ${d.size} does not match the ${d.board} '
          'part (${b.config.size} bytes)',
        );
      }
    }
  }

  /// The DDR board definition, when this is a board-qualified `dram` device.
  DdrBoard? get ddrBoard => type == 'dram' ? DdrBoard.byName[board] : null;

  /// The flash board definition, when this is a board-qualified `flash` device.
  FlashBoard? get flashBoard =>
      type == 'flash' && board != null ? FlashBoard.byName[board] : null;

  /// The bus window size: the explicit [size] or the peripheral class default.
  int get effectiveSize => size ?? _defaultSizes[type] ?? 0x1000;

  /// True when this device is a sized, memory-backed region (`sram`/`flash`/
  /// `dram`) rather than an MMIO peripheral or a pseudo-device.
  bool get isMemoryBacked => _memBacked.contains(type);
}

/// Target for RTL generation, either FPGA or ASIC.
///
/// FPGA format: `ecp5:lfe5u-45f:CABGA381` or `ice40:up5k:sg48`
/// ASIC format: `sky130:hd` or `gf180mcu:3v3`
// TODO: replace with the harbor target class
sealed class Target {
  const Target();

  static Target parse(String spec) {
    final parts = spec.split(':');
    // Verilator simulation target: `verilator`, optionally `verilator:trace`.
    // It has no device or package, so it is handled before the
    // vendor:device:package arity check below.
    if (parts[0] == 'verilator' || parts[0] == 'sim') {
      // `verilator[:trace][:threads=N]`. threads is the run-time thread count
      // of the Verilated model; omit it for the single-threaded default.
      var simThreads = 1;
      for (final p in parts) {
        if (p.startsWith('threads=')) {
          simThreads = int.parse(p.substring('threads='.length));
        }
      }
      return SimTarget(trace: parts.contains('trace'), threads: simThreads);
    }
    if (parts.length < 2) {
      throw FormatException(
        'Target format: vendor:device[:package], got: $spec',
      );
    }
    switch (parts[0]) {
      case 'ecp5':
      case 'ice40':
      case 'spartan7':
        final isSpartan7 = parts[0] == 'spartan7';
        final isEcp5 = parts[0] == 'ecp5';
        if (parts.length != 3 &&
            !((isSpartan7 || isEcp5) && parts.length == 4)) {
          throw FormatException(
            'FPGA target format: vendor:device:package'
            '${isSpartan7
                ? '[:lut6cost=N|:speed=N]'
                : isEcp5
                ? '[:speed=N]'
                : ''}, got: $spec',
          );
        }
        int? lut6Cost;
        String? speedGrade;
        if (parts.length == 4) {
          const prefix = 'lut6cost=';
          final option = parts[3];
          if (isEcp5 && option.startsWith('speed=')) {
            speedGrade = option.substring('speed='.length);
            if (!const ['6', '7', '8'].contains(speedGrade)) {
              throw FormatException('ECP5 speed must be 6, 7, or 8: $option');
            }
          } else if (isSpartan7 && option.startsWith('speed=')) {
            speedGrade = option.substring('speed='.length);
            if (!const ['1', '2', '3'].contains(speedGrade)) {
              throw FormatException(
                'Spartan-7 speed must be 1, 2, or 3: $option',
              );
            }
          } else if (isSpartan7 && option.startsWith(prefix)) {
            lut6Cost = int.tryParse(option.substring(prefix.length));
            if (lut6Cost == null || lut6Cost <= 0) {
              throw FormatException(
                'lut6cost must be a positive integer: $option',
              );
            }
          } else {
            throw FormatException('Unknown FPGA target option: $option');
          }
        }
        return FpgaTarget(
          vendor: parts[0],
          device: parts[1],
          package: parts[2],
          xilinxLut6Cost: lut6Cost,
          speedGrade: speedGrade,
        );
      case 'sky130':
        return AsicTarget(
          pdk: 'sky130',
          variant: parts.length > 1 ? parts[1] : 'hd',
        );
      case 'gf180mcu':
        return AsicTarget(
          pdk: 'gf180mcu',
          variant: parts.length > 1 ? parts[1] : '3v3',
        );
      default:
        throw UnsupportedError('Unknown target vendor: ${parts[0]}');
    }
  }

  HarborDeviceTarget toHarborTarget({
    required String topCell,
    required int frequency,
    Map<String, String> pins = const {},
    Map<String, String> extraConstraints = const {},
    String? pdkRoot,
  });
}

// TODO: replace with the harbor target class
class FpgaTarget extends Target {
  final String vendor;
  final String device;
  final String package;

  /// Explicit ECP5 timing grade; null retains the generic target default.
  final String? speedGrade;

  /// The N side of a differential board clock, or null for a single ended one.
  final String? clockNPortName;

  /// Optional ABC9 LUT6 area cost for the openXC7 Xilinx synthesis flow.
  ///
  /// Null leaves Harbor's default Xilinx mapping unchanged. Only Spartan-7
  /// targets accept this setting.
  final int? xilinxLut6Cost;

  const FpgaTarget({
    required this.vendor,
    required this.device,
    required this.package,
    this.xilinxLut6Cost,
    this.speedGrade,
    this.clockNPortName,
  }) : assert(
         xilinxLut6Cost == null || (vendor == 'spartan7' && xilinxLut6Cost > 0),
       );

  @override
  HarborDeviceTarget toHarborTarget({
    required String topCell,
    required int frequency,
    Map<String, String> pins = const {},
    Map<String, String> extraConstraints = const {},
    String? pdkRoot,
  }) {
    switch (vendor) {
      case 'ecp5':
        return HarborFpgaTarget.ecp5(
          device: device,
          package: package,
          speedGrade: speedGrade ?? '6',
          frequency: frequency,
          pinMap: pins,
          extraConstraints: extraConstraints,
        );
      case 'ice40':
        return HarborFpgaTarget.ice40(
          device: device,
          package: package,
          frequency: frequency,
          pinMap: pins,
          extraConstraints: extraConstraints,
        );
      case 'spartan7':
        // Xilinx 7-series through the open-source openXC7 flow (yosys
        // synth_xilinx + nextpnr-xilinx + prjxray). The part prefix picks the
        // Harbor family. The vendor string stays spartan7 for every family.
        final prefix = device.toLowerCase();
        if (prefix.startsWith('xc7s')) {
          return HarborFpgaTarget.spartan7(
            device: device,
            package: package,
            clockNPortName: clockNPortName,
            speedGrade: speedGrade ?? '1',
            frequency: frequency,
            pinMap: pins,
            extraConstraints: extraConstraints,
            useOpenXc7: true,
            useHimbaechel: true,
            xilinxLut6Cost: xilinxLut6Cost,
          );
        }
        if (xilinxLut6Cost != null && !prefix.startsWith('xc7s')) {
          throw UnsupportedError(
            'The LUT6 cost option is only for Spartan-7 parts: $device',
          );
        }
        if (prefix.startsWith('xc7a')) {
          return HarborFpgaTarget.artix7(
            device: device,
            package: package,
            clockNPortName: clockNPortName,
            speedGrade: speedGrade ?? '1',
            frequency: frequency,
            pinMap: pins,
            extraConstraints: extraConstraints,
            useOpenXc7: true,
            useHimbaechel: true,
          );
        }
        if (prefix.startsWith('xc7k')) {
          return HarborFpgaTarget.kintex7(
            device: device,
            package: package,
            clockNPortName: clockNPortName,
            speedGrade: speedGrade ?? '1',
            frequency: frequency,
            pinMap: pins,
            extraConstraints: extraConstraints,
            useOpenXc7: true,
            useHimbaechel: true,
          );
        }
        throw UnsupportedError('Unsupported Xilinx device: $device');
      default:
        throw UnsupportedError('Unknown FPGA vendor: $vendor');
    }
  }
}

/// Verilator simulation target. Selected with `--target verilator` (or
/// `verilator:trace`). It maps to Harbor's [HarborSimTarget], which drives the
/// Verilator build emission in `HarborSoC.generateAll` (the C++ harness
/// `sim/main.cpp`, the Verilator `Makefile`, and the remote_bitbang OpenOCD
/// config). Un-Verilatable vendor IP (the DDR PHY, config-JTAG primitives)
/// swaps to a behavioral body under this target, and the debug TAP is exposed
/// as real top-level pins for the harness to bit-bang, so no config-JTAG tunnel.
class SimTarget extends Target {
  /// Emit FST waveform tracing (opt-in; a large run-time cost).
  final bool trace;

  /// Verilator `--trace-depth`, ignored when [trace] is false.
  final int traceDepth;

  /// Optimisation level for Verilator and the generated C++.
  final int optLevel;

  /// Extra Verilator warnings to suppress on top of Harbor's defaults.
  final List<String> extraWarningsOff;

  /// Run-time thread count of the Verilated model (`--threads`). 1 keeps the
  /// single-threaded model; above 1 partitions the sim across host threads.
  final int threads;

  const SimTarget({
    this.trace = false,
    this.traceDepth = 99,
    this.optLevel = 3,
    this.extraWarningsOff = const [],
    this.threads = 1,
  });

  @override
  HarborDeviceTarget toHarborTarget({
    required String topCell,
    required int frequency,
    // Verilator has no pins, constraints, or PDK; those are ignored.
    Map<String, String> pins = const {},
    Map<String, String> extraConstraints = const {},
    String? pdkRoot,
  }) => HarborSimTarget(
    topCell: topCell,
    frequency: frequency,
    trace: trace,
    traceDepth: traceDepth,
    optLevel: optLevel,
    extraWarningsOff: extraWarningsOff,
    threads: threads,
  );
}

// TODO: replace with the harbor target class
class AsicTarget extends Target {
  final String pdk;
  final String variant;

  const AsicTarget({required this.pdk, required this.variant});

  PdkProvider _createProvider(String pdkRoot) {
    switch (pdk) {
      case 'sky130':
        final sky130Variant =
            {
              'hd': Sky130Variant.hd,
              'hs': Sky130Variant.hs,
              'ms': Sky130Variant.ms,
              'ls': Sky130Variant.ls,
              'lp': Sky130Variant.lp,
              'hdll': Sky130Variant.hdll,
            }[variant] ??
            Sky130Variant.hd;
        return Sky130Provider(pdkRoot: pdkRoot, variant: sky130Variant);
      case 'gf180mcu':
        final voltage = variant == '5v0'
            ? Gf180mcuVoltage.v5_0
            : Gf180mcuVoltage.v3_3;
        return Gf180mcuProvider(pdkRoot: pdkRoot, voltage: voltage);
      default:
        throw UnsupportedError('Unknown PDK: $pdk');
    }
  }

  @override
  HarborDeviceTarget toHarborTarget({
    required String topCell,
    required int frequency,
    Map<String, String> pins = const {},
    Map<String, String> extraConstraints = const {},
    String? pdkRoot,
  }) {
    if (pdkRoot == null) {
      throw ArgumentError('ASIC target requires --pdk-root');
    }
    return HarborAsicTarget(
      provider: _createProvider(pdkRoot),
      topCell: topCell,
      frequency: frequency,
    );
  }
}

/// Pin assignment: maps an external signal name to a device port and FPGA pin.
///
/// Format: `external_name=device@port:fpga_pin`
///
/// Example: `--pin uart_tx=uart@tx:B6`
class PinAssignment {
  /// External signal name (used in constraint file and SoC top-level port).
  final String externalName;

  /// Device name (as given in --device).
  final String deviceName;

  /// Port name on the device.
  final String portName;

  /// FPGA physical pin (e.g., `B6`, `A9`).
  final String fpgaPin;

  const PinAssignment({
    required this.externalName,
    required this.deviceName,
    required this.portName,
    required this.fpgaPin,
  });

  /// Parses `external_name=device@port:fpga_pin`.
  static PinAssignment parse(String spec) {
    final eq = spec.indexOf('=');
    if (eq < 0) {
      throw FormatException('Pin format: name=device@port:pin, got: $spec');
    }
    final externalName = spec.substring(0, eq);
    final rest = spec.substring(eq + 1);

    final at = rest.indexOf('@');
    if (at < 0) {
      // Simple format: name=pin (for clk, etc.)
      return PinAssignment(
        externalName: externalName,
        deviceName: '',
        portName: '',
        fpgaPin: rest,
      );
    }

    final deviceName = rest.substring(0, at);
    final afterAt = rest.substring(at + 1);
    final colon = afterAt.indexOf(':');
    if (colon < 0) {
      throw FormatException('Pin format: name=device@port:pin, got: $spec');
    }
    return PinAssignment(
      externalName: externalName,
      deviceName: deviceName,
      portName: afterAt.substring(0, colon),
      fpgaPin: afterAt.substring(colon + 1),
    );
  }

  bool get isDevicePin => deviceName.isNotEmpty;
}

class RiverGenIpConfig {
  final String name;
  final List<String> cores;
  final String interconnect;
  final int clockFrequency;

  /// The clocks other than `sys`, as name to frequency in Hz. A device uses
  /// one with `clock=<name>`. `fabric` optionally sets the AXI fabric clock.
  final Map<String, int> clocks;

  /// The [clocks] that go through a clock gate. `core` and `bus` always do.
  final Set<String> gatedClocks;

  /// The oscillator frequency as given on the command line. Null means "not
  /// set", so [oscFrequency] takes the board's own figure.
  final int? oscFrequencyOverride;

  /// The unified `--device` list: every addressed thing in the SoC (memory-backed
  /// regions, MMIO peripherals, and the usb-dfu/debug-jtag/flash-firmware
  /// pseudo-devices). [memories] and [mmioDevices] are typed views over this.
  final List<Device> devices;
  final Target? target;

  /// Optional board name (`--board arty-s7-50`): pulls the FPGA target identity
  /// (when [target] is unset) and the board's standard pin catalog (clk/uart/...)
  /// from the Harbor [HarborBoard.byName] registry, so a build need not hand-enter
  /// the target and boilerplate `--pin`s. Explicit `--pin` still overrides.
  final String? boardName;

  final List<PinAssignment> pins;
  final String? maskromPath;
  final String? pdkRoot;

  /// Bakes a built-in boot program directly into an on-chip boot ROM at
  /// [bootRomBase] and boots from it. This is the "skip cache-as-RAM" path
  /// for SRAM-class systems: the program runs straight from the boot ROM and
  /// uses the data RAM directly, with no copy/training bootstrap.
  ///
  /// Programs: `hello` ([RiverHelloWorld] bring-up smoke test), `monitor`
  /// ([RiverSerialMonitor], loads payloads into RAM over the UART), and
  /// `hexdump` ([RiverFlashHexdump], dumps two flash windows over the UART
  /// straight from ROM, a SILENT-bring-up probe with no flash/maskrom
  /// dependency).
  final String? bootProgram;

  /// When false, restrict the core to bare (no-paging) mode (machine-mode
  /// bring-up). Defaults to the full-MMU build.
  final bool enableMmu;

  /// Address of the on-chip boot ROM (maskrom / boot demo).
  static const int bootRomBase = 0x00010000;

  /// Address of the i2c controller that a kc705 build adds when the SPD
  /// reader and the adv7511 share the i2c bus. Its window is
  /// [kc705I2cSize] bytes.
  static const int kc705I2cBase = 0x10007000;
  static const int kc705I2cSize = 0x1000;

  /// Diagnostic: the baked `ddrtest` writes/reads ONLY the first DRAM word
  /// (isolates a broken read path from BL8-line DM-mask clobber).
  final bool ddrSingleWord;

  /// Bits of a bus address. Null takes [busAddressWidth] from the devices.
  final int? addressWidthOverride;

  /// Register stages of an AXI4 fabric. Null takes the target default.
  final HarborFabricPipeline? fabricPipeline;

  const RiverGenIpConfig({
    required this.name,
    required this.cores,
    this.interconnect = 'wishbone',
    this.clockFrequency = 48000000,
    this.clocks = const {},
    this.gatedClocks = const {},
    this.bootImage,
    this.oscFrequencyOverride,
    this.devices = const [],
    this.target,
    this.boardName,
    this.pins = const [],
    this.maskromPath,
    this.pdkRoot,
    this.bootProgram,
    this.enableMmu = true,
    this.ddrSingleWord = false,
    this.addressWidthOverride,
    this.fabricPipeline,
  });

  /// A program image for the boot ROM, in place of a built-in boot program.
  /// A test uses it to run its own code on a generated SoC.
  final List<int>? bootImage;

  // --- Clocks ---

  /// The form of a clock name.
  static final clockNameRe = RegExp(r'^[a-z][a-z0-9_]*$');

  /// Clock names that genip makes itself.
  static const _reservedClocks = {
    'mem',
    'usb',
    'core',
    'bus',
    'eth_tx',
    'eth_ref',
  };

  /// Device types that accept `clock=<name>`.
  static const clockedTypes = {'uart', 'sdio', 'clint'};

  /// The clock domain of a device with [params], or null for `sys`.
  String? clockDomainOf(DeviceParams? params) {
    final name = params?.clock;
    return name == null || name == 'sys' ? null : name;
  }

  /// The frequency in Hz of the clock of a device with [params].
  int clockHzOf(DeviceParams? params) {
    final name = clockDomainOf(params);
    return name == null ? clockFrequency : clocks[name]!;
  }

  /// The clock of the first UART. A boot program makes its divisor from it.
  int get uartClockFrequency => clockHzOf(_firstDeviceOfType('uart')?.params);

  /// The rate of mtime. The CLINT adds one for each cycle of its clock.
  int get timebaseFrequency => clockHzOf(_firstDeviceOfType('clint')?.params);

  /// The clocks other than `sys` that a device uses, in the order of [clocks].
  List<String> get usedClocks => [
    for (final name in clocks.keys)
      if (name == 'fabric' ||
          devices.any((d) => clockDomainOf(d.params) == name))
        name,
  ];

  void _validateClocks() {
    for (final name in clocks.keys) {
      if (name == 'sys' ||
          _reservedClocks.contains(name) ||
          !clockNameRe.hasMatch(name)) {
        throw ArgumentError('Clock name "$name" is not legal');
      }
    }
    for (final d in devices) {
      final name = d.params?.clock;
      if (name == null) continue;
      if (!clockedTypes.contains(d.type)) {
        throw ArgumentError(
          'Device "${d.name}": type "${d.type}" does not take clock=. '
          'Types that take it: ${clockedTypes.join(', ')}.',
        );
      }
      if (name != 'sys' && !clocks.containsKey(name)) {
        throw ArgumentError(
          'Device "${d.name}": clock "$name" is not defined. '
          'Defined clocks: ${['sys', ...clocks.keys].join(', ')}. '
          'Add --clock $name=<Hz>.',
        );
      }
    }
  }

  // --- Typed views over the unified [devices] list ---

  /// Types that are not addPeripheral MMIO slaves: the memory-backed regions and
  /// the pseudo-devices that drive a subsystem integration instead.
  static const _pseudoTypes = {'usb-dfu', 'debug-jtag', 'flash-firmware'};

  /// The memory-backed regions (`sram`/`flash`/`dram`), preserving `--device`
  /// order, as [MemoryRegion] value objects so the memory build loop and the
  /// region getters read them unchanged.
  List<MemoryRegion> get memories => [
    for (final d in devices)
      if (d.isMemoryBacked)
        MemoryRegion(
          address: d.address!,
          size: d.size!,
          type: d.type,
          board: d.board,
          ddrParams: d.params,
        ),
  ];

  /// The fixed-function MMIO peripherals (`uart`/`clint`/`plic`/`gpio`/...): every
  /// device that is neither memory-backed nor a pseudo-device. This is what the
  /// peripheral loop, PLIC source count, and pin binding iterate.
  List<DeviceEntry> get mmioDevices => [
    for (final d in devices)
      if (!d.isMemoryBacked && !_pseudoTypes.contains(d.type))
        DeviceEntry(
          name: d.name,
          type: d.type,
          address: d.address!,
          compatible: d.compatible,
          params: d.params,
        ),
  ];

  /// True when the SoC has an `ethernet` device.
  bool get hasEthernet => _firstDeviceOfType('ethernet') != null;

  /// The GMII TX clock of the ethernet MAC.
  static const ethTxClockHz = 125000000;

  /// The IDELAYCTRL reference clock of the ethernet MAC.
  static const ethRefClockHz = 200000000;

  static const _gmiiPins = [
    'gmii_gtx_clk',
    'gmii_tx_clk',
    'gmii_txd',
    'gmii_tx_en',
    'gmii_tx_er',
    'gmii_rx_clk',
    'gmii_rxd',
    'gmii_rx_dv',
    'gmii_rx_er',
    'gmii_crs',
    'gmii_col',
    'mdc',
    'mdio',
  ];

  Device? _firstDeviceOfType(String type) {
    for (final d in devices) {
      if (d.type == type) return d;
    }
    return null;
  }

  // --- usb-dfu (derived from a `usb-dfu` device) ---

  /// True when a `usb-dfu` device is present: integrate the USB DFU subsystem.
  bool get usbDfu => _firstDeviceOfType('usb-dfu') != null;

  /// DFU integration style, from the `usb-dfu` device's `mode` param (default
  /// [UsbDfuMode.hardware], the heavy RAM-sink path).
  UsbDfuMode get usbDfuMode =>
      _firstDeviceOfType('usb-dfu')?.params?.mode == 'software'
      ? UsbDfuMode.software
      : UsbDfuMode.hardware;

  /// MMIO base of the DFU status/control block: the `usb-dfu` device address, or
  /// the default free window clear of flash/clint/plic/uart/sram.
  int get dfuStatusBase => _firstDeviceOfType('usb-dfu')?.address ?? 0x0C000000;

  /// CONTROL register (write 1 -> usb_enable). Word offset 1.
  int get dfuControlAddr => dfuStatusBase + 0x04;

  /// STATUS register (bit0 = image_ready). Word offset 0.
  int get dfuStatusAddr => dfuStatusBase + 0x00;

  /// ENTRY register (RAM entry address). Word offset 2.
  int get dfuEntryAddr => dfuStatusBase + 0x08;

  /// RXDATA register (captured download byte) in [UsbDfuMode.software].
  int get dfuRxDataAddr => dfuStatusBase + 0x08;

  // --- debug-jtag (derived from a `debug-jtag` device) ---

  /// True when a `debug-jtag` device is present: wire the JTAG debug subsystem
  /// (TAP+DTM+DM+SBA) as a second fabric master and build the core with debug.
  bool get enableDebug => _firstDeviceOfType('debug-jtag') != null;

  /// Number of hardware execute-breakpoint triggers requested on the debug-jtag
  /// device (`debug-jtag:triggers=N`). 0 when absent.
  int get debugTriggers =>
      _firstDeviceOfType('debug-jtag')?.params?.triggers ?? 0;

  /// Sticky user-mode excursion probe requested on the debug-jtag device
  /// (`debug-jtag:userprobe=true`). False when absent.
  bool get userModeProbe =>
      _firstDeviceOfType('debug-jtag')?.params?.userProbe ?? false;

  /// True for `debug-jtag:rcp=true`: add a [RiverCtrlProto] device.
  bool get enableRcp => _firstDeviceOfType('debug-jtag')?.params?.rcp ?? false;

  /// Base address of the [RiverCtrlProto] device.
  int get rcpAddress =>
      _firstDeviceOfType('debug-jtag')?.params?.rcpAddr ?? 0x10010000;

  // --- flash-firmware (derived from a `flash-firmware` device) ---

  /// Built-in firmware program baked into flash (the device `program` param).
  String? get flashFirmware =>
      _firstDeviceOfType('flash-firmware')?.params?.program;

  /// External firmware binary bundled into flash (the device `path` param). Takes
  /// precedence over [flashFirmware].
  String? get flashFirmwarePath =>
      _firstDeviceOfType('flash-firmware')?.params?.path;

  /// Byte offset into the SPI flash where the bundled firmware lives (the
  /// `flash-firmware` device address). Default 1 MiB, clear of the bitstream.
  int get flashFirmwareOffset =>
      _firstDeviceOfType('flash-firmware')?.address ?? 0x100000;

  // --- DDR clock/datapath (derived from the `dram` devices) ---
  // Whole-SoC aggregates: the single-controller RTL stays byte-identical to the
  // old global flags.

  /// True when any `dram` device is present. One DDR3 stack now serves every
  /// board-backed `dram` device, so this is just "is there one at all".
  bool get hasDdrDevice => devices.any((d) => d.type == 'dram');

  /// The product name of the SoC. `delta_v1` gives `Delta V1`.
  String get displayName => name
      .split('_')
      .where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');

  /// The product name of a core. `rc1-f` gives `River RC1.f`.
  static String coreDisplayName(String core) {
    final dash = core.indexOf('-');
    if (dash < 0) return 'River ${core.toUpperCase()}';
    return 'River ${core.substring(0, dash).toUpperCase()}'
        '.${core.substring(dash + 1)}';
  }

  /// DRAM clock-domain (CDC) frequency: the first `dram` device that sets one.
  int? get ddrClockFrequency {
    for (final d in devices) {
      if (d.type == 'dram' && d.params?.clockFreq != null) {
        return d.params!.clockFreq;
      }
    }
    return null;
  }

  /// Frequency of the `mem` clock domain of the SDR SDRAM: the first `sdram`
  /// device that sets `clockfreq`. Null keeps the SDRAM on the system clock.
  int? get sdramClockFrequency {
    for (final d in devices) {
      if (d.type == 'sdram' && d.params?.clockFreq != null) {
        return d.params!.clockFreq;
      }
    }
    return null;
  }

  /// Separate DDR3 oscillator (mints the shared `ddr_osc` pin): the first `dram`
  /// device that sets one.
  int? get ddrOscFrequency {
    for (final d in devices) {
      if (d.type == 'dram' && d.params?.oscFreq != null) {
        return d.params!.oscFreq;
      }
    }
    return null;
  }

  void _validateResetDevices() {
    final resets = mmioDevices.where((d) => d.type == 'reset').length;
    if (resets > 1) {
      throw ArgumentError('A SoC takes one reset device, got $resets');
    }
    final w = mmioDevices.where((d) => d.type == 'watchdog').firstOrNull;
    if (w != null && resets == 0) {
      throw ArgumentError(
        'Device "${w.name}": a watchdog needs a reset device, so an expiry '
        'resets the SoC',
      );
    }
  }

  /// The clock-tree params (`clockfreq`/`oscfreq`) mint one shared `ddr_osc`
  /// pin and one DDR3 clock tree, so every `dram` controller shares them. Two
  /// disagreeing `dram` devices would silently get the first one's clock, so
  /// throw instead. Per-region tuning (`ctrlgear`/`train`) may still differ.
  /// Independent per-controller trees are future work.
  void _validateDdrClockAgreement() {
    final drams = [
      for (final d in devices)
        if (d.type == 'dram') d,
    ];
    if (drams.length < 2) return;
    bool differ<T>(T Function(Device) sel) => drams.map(sel).toSet().length > 1;
    if (differ((d) => d.params?.clockFreq) ||
        differ((d) => d.params?.oscFreq)) {
      throw ArgumentError(
        'Multiple dram devices must agree on the shared-clock-tree params '
        '(clockfreq/oscfreq): they mint one shared ddr_osc pin and one DDR3 '
        'clock tree. Per-controller tuning (ctrlgear/train) may still differ; '
        'independent per-controller clock trees are not yet supported.',
      );
    }
  }

  /// The first `flash` memory region (the SPI NOR XIP window), or null.
  MemoryRegion? get flashRegion {
    for (final mem in memories) {
      if (mem.type == 'flash') return mem;
    }
    return null;
  }

  /// The first `sram` region (the bundled-firmware copy target), or null.
  MemoryRegion? get sramRegion => dfuRamRegion;

  /// The SRAM region the DFU image is downloaded into (= the RAM-sink loadBase
  /// and the maskrom jump target). Picks the first `sram` region.
  MemoryRegion? get dfuRamRegion {
    for (final mem in memories) {
      if (mem.type == 'sram') return mem;
    }
    return null;
  }

  static RiverCoreConfig _fullPipelinedFive({
    required int hartId,
    required HarborMmuConfig mmu,
    required List<InterruptController> interrupts,
    required HarborClockConfig clock,
    required int resetVector,
  }) => RiverCoreConfigV1.fullPipelined(
    hartId: hartId,
    mmu: mmu,
    interrupts: interrupts,
    clock: clock,
    resetVector: resetVector,
    stages: RiverPipelineStages.five,
  );

  static const _coreModels = {
    'rc1-n': RiverCoreConfigV1.nano,
    'rc1-mi': RiverCoreConfigV1.micro,
    'rc1-s': RiverCoreConfigV1.small,
    'rc1-ma': RiverCoreConfigV1.macro,
    // River Core V1 Full: the full ISA with the F/D FPU. This is the core the
    // Delta SoC family carries, so a stock rv64gc/lp64d NixOS runs.
    'rc1-f': RiverCoreConfigV1.full,
    'rc1-f-p5x': _fullPipelinedFive,
  };

  RiscVMxlen get mxlen {
    final primaryCore = cores.first;
    switch (primaryCore) {
      case 'rc1-n':
      case 'rc1-mi':
        return RiscVMxlen.rv32;
      default:
        return RiscVMxlen.rv64;
    }
  }

  /// Bytes of [m] that are memory. A DRAM controller with runtime training or
  /// an SPD source keeps its last [HarborDdr3.trainReserve] bytes for a
  /// register page. A region with no DDR board, and a simulation target, have
  /// no such page.
  int usableSize(MemoryRegion m) {
    final board = m.ddrBoard;
    if (board == null || effectiveTarget is SimTarget) return m.size;
    final hasPage =
        (m.ddrParams?.runtimeTrain ?? false) || board.config.spd != null;
    return hasPage ? m.size - HarborDdr3.trainReserve : m.size;
  }

  /// Physical memory attributes, derived from the device map rather than any
  /// flag: the SoC already knows which regions are memory-backed and which are
  /// MMIO. The physical L1 path allocates ONLY inside explicit readable,
  /// idempotent RAM and bypasses unknown regions, so a platform describing no
  /// PMAs would silently bypass its caches.
  ///
  /// Flash is readable and executable but not writable, and it is not
  /// cacheable, so each access is one beat at the flash controller.
  /// Pseudo-devices are deliberately absent: `flash-firmware` names an offset
  /// INSIDE a flash region, so emitting a window for it would overlap.
  HarborPmaConfig buildPmaConfig() {
    final regions = <HarborPmaRegion>[
      for (final m in memories)
        if (m.type == 'flash')
          // The flash controller has a register port, which takes one beat
          // for each request and refuses a burst. A cache line refill is a
          // burst, so the XIP window must not be cacheable.
          HarborPmaRegion(
            start: m.address,
            size: m.size,
            memoryType: HarborPmaMemoryType.io,
            writable: false,
          )
        else
          HarborPmaRegion.memory(start: m.address, size: usableSize(m)),
      for (final m in memories)
        if (usableSize(m) != m.size)
          HarborPmaRegion.io(
            start: m.address + usableSize(m),
            size: m.size - usableSize(m),
            accessWidths: mxlen == RiscVMxlen.rv64
                ? const [1, 2, 4, 8]
                : const [1, 2, 4],
          ),
      for (final m in memories)
        if (m.type == 'flash' && m.ddrParams?.ctrl != null)
          // The flash write port, a 4 KiB register window.
          HarborPmaRegion.io(
            start: m.ddrParams!.ctrl!,
            size: 0x1000,
            accessWidths: mxlen == RiscVMxlen.rv64
                ? const [1, 2, 4, 8]
                : const [1, 2, 4],
          ),
      if (enableRcp)
        HarborPmaRegion.io(
          start: rcpAddress,
          size: RiverCtrlProto.windowBytes,
          accessWidths: mxlen == RiscVMxlen.rv64
              ? const [1, 2, 4, 8]
              : const [1, 2, 4],
        ),
      for (final d in mmioDevices)
        HarborPmaRegion.io(
          start: d.address,
          size: d.effectiveSize,
          // An XLEN-matched bus can present any width at a peripheral.
          accessWidths: mxlen == RiscVMxlen.rv64
              ? const [1, 2, 4, 8]
              : const [1, 2, 4],
        ),
    ]..sort((a, b) => a.start.compareTo(b.start));
    final pma = HarborPmaConfig(regions: regions);
    final errors = pma.validate();
    if (errors.isNotEmpty) {
      throw ArgumentError('Overlapping PMA regions: ${errors.join("; ")}');
    }
    return pma;
  }

  RiverCoreConfig buildCoreConfig(
    HarborClockConfig clock,
    String coreModel, {
    int hartId = 0,
  }) {
    // When [enableMmu] is false, restrict the core to bare (no-paging) mode so
    // `HarborMmuConfig.hasPaging` is false: the core/MMU gate off the entire
    // Sv39 page-table-walk datapath + satp/SUM/MXR hookups, leaving only the
    // bare bus arbiter. Used for machine-mode bring-up bitstreams.
    final pagingOn = enableMmu && mxlen == RiscVMxlen.rv64;
    final mmu = HarborMmuConfig(
      mxlen: mxlen,
      pagingModes: pagingOn
          ? const [RiscVPagingMode.bare, RiscVPagingMode.sv39]
          : const [RiscVPagingMode.bare],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
      pma: buildPmaConfig(),
      hasSupervisorUserMemory: pagingOn,
      hasMakeExecutableReadable: pagingOn,
    );

    final factory = _coreModels[coreModel];
    if (factory == null) {
      throw UnsupportedError('Unknown core model: $coreModel');
    }

    final resetVector =
        (maskromPath != null ||
            bootProgram != null ||
            bootImage != null ||
            usbDfu ||
            flashFirmware != null ||
            flashFirmwarePath != null)
        ? bootRomBase
        : (memories.isNotEmpty ? memories.first.address : 0);
    // Use the ECP5 RAM output register for the full core.
    if ((coreModel == 'rc1-f' || coreModel == 'rc1-f-p5x') &&
        effectiveTarget is FpgaTarget &&
        (effectiveTarget as FpgaTarget).vendor == 'ecp5') {
      return RiverCoreConfigV1.fullPipelined(
        hartId: hartId,
        mmu: mmu,
        interrupts: [],
        clock: clock,
        resetVector: resetVector,
        regfileReadLatency: 2,
        stages: coreModel == 'rc1-f'
            ? RiverPipelineStages.single
            : RiverPipelineStages.five,
      );
    }
    return factory(
      hartId: hartId,
      mmu: mmu,
      interrupts: [],
      clock: clock,
      resetVector: resetVector,
    );
  }

  /// The smallest bus address width that holds each device, and 32 or more.
  /// A core gives an access fault for a physical address above it.
  int get busAddressWidth {
    var top = BigInt.from(bootRomBase + 0x10000);
    for (final d in devices) {
      // The address of a flash-firmware device is an offset in the flash.
      if (d.address == null || d.type == 'flash-firmware') continue;
      final end = BigInt.from(d.address!) + BigInt.from(d.effectiveSize);
      if (end > top) top = end;
    }
    final needed = (top - BigInt.one).bitLength;
    final width = addressWidthOverride ?? (needed < 32 ? 32 : needed);
    if (width < needed || width > mxlen.size) {
      throw ArgumentError(
        'A bus address of $width bits does not fit: the devices need '
        '$needed and the core has ${mxlen.size}',
      );
    }
    return width;
  }

  /// [fullAddress] gives the address the width of the core. Two-stage
  /// translation needs it.
  WishboneConfig buildBusConfig({bool fullAddress = false}) => WishboneConfig(
    addressWidth: fullAddress ? mxlen.size : busAddressWidth,
    dataWidth: mxlen.size,
    selWidth: mxlen.size ~/ 8,
    // The core raises an access fault from ERR, so the fabric must carry it.
    // Without ERR the fabric reports a bus error as an ordinary ACK.
    useErr: true,
  );

  /// The bus fabric Harbor builds, from `--interconnect`. Register ports follow
  /// the kind: Wishbone classic cycles, AXI4-Lite, or TL-UL.
  HarborFabricKind get fabricKind => switch (interconnect) {
    'wishbone' => HarborFabricKind.wishbone,
    'axi' => HarborFabricKind.axi4,
    'tilelink' => HarborFabricKind.tilelink,
    _ => throw ArgumentError('Unknown interconnect "$interconnect"'),
  };

  /// Outstanding depth for a DMA memory master. Wishbone carries one transfer
  /// at a time, so the fabric rejects anything deeper; AXI4 and TileLink
  /// pipeline, which is where the ADMA gets its throughput back.
  int get dmaOutstanding => fabricKind == HarborFabricKind.wishbone ? 1 : 4;

  /// The resolved Harbor board, when `--board` names one.
  HarborBoard? get board =>
      boardName != null ? HarborBoard.get(boardName!) : null;

  /// The external oscillator frequency. An explicit `--osc-freq` wins, else the
  /// selected board supplies its own, else 12 MHz. Taking the board figure
  /// matters: an Arty S7 runs a 100 MHz oscillator, and 12 MHz cannot reach the
  /// PLLE2 VCO band, so a board build with the old default threw in the PLL.
  int get oscFrequency =>
      oscFrequencyOverride ?? board?.oscillatorHz ?? 12000000;

  /// The effective FPGA/ASIC target: the explicit `--target`, else one
  /// synthesised from the `--board` identity (so the board can stand in for
  /// `--target`). The synthesised target routes through the same [FpgaTarget]
  /// path as `--target`, so the generated RTL is identical.
  Target? get effectiveTarget {
    final explicit = target;
    final b = board;
    if (explicit != null) {
      if (explicit is FpgaTarget &&
          explicit.vendor == 'spartan7' &&
          b != null &&
          b.device == explicit.device) {
        return FpgaTarget(
          vendor: explicit.vendor,
          device: explicit.device,
          package: explicit.package,
          xilinxLut6Cost: explicit.xilinxLut6Cost,
          speedGrade: explicit.speedGrade ?? b.speedGrade,
          clockNPortName: b.clockNPortName,
        );
      }
      return explicit;
    }
    if (b == null) return null;
    final vendor = switch (b.vendor) {
      HarborFpgaVendor.ice40 => 'ice40',
      HarborFpgaVendor.ecp5 => 'ecp5',
      HarborFpgaVendor.vivado => 'spartan7',
      HarborFpgaVendor.openXc7 => 'spartan7',
      HarborFpgaVendor.cyclone4 => throw UnsupportedError(
        'Unsupported FPGA vendor: cyclone4',
      ),
    };
    final xilinx = vendor == 'spartan7';
    return FpgaTarget(
      vendor: vendor,
      device: b.device,
      package: b.package,
      speedGrade: xilinx ? b.speedGrade : null,
      clockNPortName: xilinx ? b.clockNPortName : null,
    );
  }

  /// A board catalog entry turned into a [PinAssignment]. A key shaped like
  /// `<device>_<port>` whose `<device>` matches an MMIO device binds to that
  /// device port (like `--pin uart_tx=uart@tx:<site>`). Anything else is a simple
  /// pin (constraint only, e.g. `clk`, `ddr_osc`). The value is the catalog
  /// `"SITE [IO_TYPE] [ATTR]"` string.
  PinAssignment _boardPinAssignment(String signal, String site) {
    final us = signal.indexOf('_');
    if (us > 0) {
      final devName = signal.substring(0, us);
      final port = signal.substring(us + 1);
      // genip exposes the ethernet pins itself, so their catalog entries are
      // only constraints. The reset controller has no pins, and a board
      // `reset_n` pin is the SoC reset pin.
      if (mmioDevices.any(
        (d) => d.name == devName && d.type != 'ethernet' && d.type != 'reset',
      )) {
        return PinAssignment(
          externalName: signal,
          deviceName: devName,
          portName: port,
          fpgaPin: site,
        );
      }
    }
    return PinAssignment(
      externalName: signal,
      deviceName: '',
      portName: '',
      fpgaPin: site,
    );
  }

  /// The user `--pin` assignments plus the board catalog pins for any signal the
  /// user did not already assign (explicit `--pin` wins). Board device-convention
  /// entries become device bindings, the rest are simple constraint pins.
  List<PinAssignment> get effectivePins {
    final b = board;
    final catalog = b == null
        ? pins
        : [
            for (final e in b.pins.entries)
              if (!{for (final p in pins) p.externalName}.contains(e.key))
                _boardPinAssignment(e.key, e.value),
            ...pins,
          ];
    return [...catalog, ..._ifacePins];
  }

  /// SPI role -> the HarborSpiController pad each connector role drives. The
  /// board connector bakes the wiring convention (e.g. Digilent Pmod-SPI), so
  /// this is a fixed role vocabulary the `spi` device consumes.
  static const _spiIfaceRoleToPort = {
    'cs': 'spi_cs_n',
    'mosi': 'spi_mosi',
    'miso': 'spi_miso',
    'sck': 'spi_clk',
  };

  /// Device-bound pin assignments synthesised from a device's `iface=<name>`.
  /// Each `spi` device with an interface binds its four pads to the named board
  /// connector's `cs`/`mosi`/`miso`/`sck` sites. The external pin name is
  /// prefixed with the device name so it never collides with the config-flash
  /// SPI pads (which also expose `spi_cs_n`).
  List<PinAssignment> get _ifacePins {
    final out = <PinAssignment>[];
    for (final dev in devices) {
      final ifaceName = dev.params?.iface;
      if (ifaceName == null) continue;
      if (dev.type != 'spi') {
        throw ArgumentError(
          'iface= is only supported on `spi` devices, not "${dev.type}"',
        );
      }
      final b = board;
      if (b == null) {
        throw ArgumentError(
          'device "${dev.name}" has iface=$ifaceName but no --board is set to '
          'resolve the connector; add board=<name> to the SoC',
        );
      }
      final conn = b.interfaces[ifaceName];
      if (conn == null) {
        throw ArgumentError(
          'board "${b.name}" has no interface "$ifaceName"; '
          'known: ${b.interfaces.keys.join(', ')}',
        );
      }
      _spiIfaceRoleToPort.forEach((role, port) {
        final site = conn[role];
        if (site == null) {
          throw ArgumentError(
            'interface "$ifaceName" on board "${b.name}" is missing the SPI '
            'role "$role" (need cs/mosi/miso/sck)',
          );
        }
        out.add(
          PinAssignment(
            externalName: '${dev.name}_$role',
            deviceName: dev.name,
            portName: port,
            fpgaPin: site,
          ),
        );
      });
    }
    return out;
  }

  Map<String, String> get fpgaPinMap => {
    for (final p in effectivePins) p.externalName: p.fpgaPin,
    // Board-qualified dram/flash regions bring their whole pad constraint
    // table. HarborDdr3's controller/PHY stack always programs the DRAM DLL
    // on (Ddr3ModeRegisters hardcodes DLL_EN, no CK-dependent branch), so DQS
    // is always the true-differential SSTL135D_I pad ([DdrBoard.pinsFor]'s
    // `dllOn: true` shape. nextpnr derives the _n complement itself).
    for (final mem in memories)
      if (mem.ddrBoard != null) ...mem.ddrBoard!.pinsFor(dllOn: true),
    for (final mem in memories)
      if (mem.ddrBoard != null) ...mem.ddrBoard!.vccioPins,
    for (final mem in memories)
      if (mem.ddrBoard != null) ...mem.ddrBoard!.gndPins,
    for (final mem in memories)
      if (mem.flashBoard != null) ...mem.flashBoard!.pins,
  };

  HarborDeviceTarget? buildTarget() => effectiveTarget?.toHarborTarget(
    topCell: name,
    // The `clk` pin is the external oscillator, so its LPF FREQUENCY constraint
    // must be the oscillator frequency, NOT the post-PLL system frequency. A wrong
    // input frequency makes nextpnr derive the PLL VCO for the wrong band (e.g.
    // 24 MHz in -> VCO 300 MHz, out of range), so the PLL never locks and the
    // silicon stays in reset.
    frequency: oscFrequency,
    pins: fpgaPinMap,
    pdkRoot: pdkRoot,
  );

  /// Builds the bundled flash firmware image for the primary core, for emitting
  /// as a standalone `firmware.bin` (flashed at [flashFirmwareOffset]).
  Future<Uint8List> buildFlashFirmwareImage() async {
    final coreClock = HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(clockFrequency),
    );
    final primaryConfig = buildCoreConfig(coreClock, cores.first);
    return buildFlashFirmware(primaryConfig);
  }

  Future<HarborSoC> buildSoC() async {
    if (cores.length < 2) return _buildSoC();
    // With more than one core the memories need an exclusive monitor and the
    // ID width of the finished fabric, but they are built before the last
    // masters. A first build that stops before the fabric gives both.
    final probe = await _buildSoC(probe: true);
    final shape = probe.memoryBusShape();
    // Without a reservation slot for each core, an SC is a plain write and
    // is not atomic across the harts.
    if ((shape.exclusive?.runs.length ?? 0) < cores.length) {
      throw StateError(
        'each of the ${cores.length} cores needs an exclusive reservation '
        'slot, but the memory monitor is ${shape.exclusive}',
      );
    }
    return _buildSoC(memoryShape: shape);
  }

  Future<HarborSoC> _buildSoC({
    ({int idWidth, HarborAxi4Exclusive? exclusive})? memoryShape,
    bool probe = false,
  }) async {
    _validateClocks();
    _validateDdrClockAgreement();
    _validateResetDevices();
    // Single-oscillator Xilinx DDR3 (e.g. the Arty S7, one 100 MHz R2 osc): a
    // second PLL on the raw clock pin cannot share the pin's one dedicated
    // clock-capable route on openXC7. Harbor buffers the oscillator once and
    // feeds separate core and DDR PLLs from that shared buffer. A separate
    // `ddr_osc` pin has no contention and keeps its own core clock generation.
    // ECP5 has no such restriction
    // (nextpnr-ecp5 lets two EHXPLLL instances share one input pad), so the
    // ECP5 DDR tree (built inline per dram device below) never shares the core
    // clock this way.
    // Under Verilator there is no vendor MMCM/PLL to build the DDR3 clock tree
    // (BUFG/PLLE2_ADV/EHXPLLL have no sim model), and the behavioral DRAM runs
    // off the plain bus clock, so never hang the core clock off a DDR tree in
    // sim: fall back to the behavioral clock generation like a boardless SoC.
    final isXilinxTarget =
        effectiveTarget is FpgaTarget &&
        (effectiveTarget as FpgaTarget).vendor == 'spartan7';
    final useDdr3TreeCoreClk =
        isXilinxTarget &&
        hasDdrDevice &&
        ddrOscFrequency == null &&
        effectiveTarget is! SimTarget;
    // DDR controller gearing (shared Xilinx tree): the CK/8 gearbox controller
    // when any dram device sets ctrlgear=2. One tree serves every controller,
    // so they use one gearRatio (the per-device HarborDdr3 controllerGearRatio
    // matches it). ECP5 always runs gearRatio 1 (HarborDdr3 enforces this), so
    // this only matters for the Xilinx tree.
    final ddrGearRatio = memories
        .where((m) => m.ddrBoard != null)
        .map((m) => m.ddrParams?.ctrlGear ?? 1)
        .fold<int>(1, (a, b) => b > a ? b : a);
    final ddrAlignedDiv = memories
        .where((m) => m.ddrBoard != null)
        .any((m) => _ddr3AlignedDiv(m.ddrBoard!.config));
    final xilinxDdr3Tree = useDdr3TreeCoreClk
        ? XilinxDdr3TreeSpec(
            sourceHz: oscFrequency,
            ddrCkHz: ddrClockFrequency ?? 333333333,
            coreClkHz: clockFrequency,
            dqsPhaseDeg: 180.0,
            ddrGearRatio: ddrGearRatio,
            alignedDqClkDiv: ddrAlignedDiv,
          )
        : null;
    final coreClock = HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(clockFrequency),
    );

    final coreConfigs = cores.indexed
        .map((e) => buildCoreConfig(coreClock, e.$2, hartId: e.$1))
        .toList();
    final busConfig = buildBusConfig(
      fullAddress: coreConfigs.any((c) => c.hasHypervisor),
    );
    final target = buildTarget();
    _validateRcp(target);
    final rcpResetRequest = enableRcp ? Logic(name: 'rcp_reset_request') : null;

    // The PLIC context plan: one context per privilege level that claims
    // interrupts, machine first then supervisor, hart by hart. A hart without
    // the S extension gets only its machine context.
    //
    // This ONE list decides three things that must agree: how many contexts the
    // PLIC is built with, which core input each `ext_irq_<N>` drives, and the
    // `interrupts-extended` pairs in the device tree. Deriving them separately
    // is how the sources came to dangle in the first place.
    final interruptContexts = <HarborInterruptContext>[
      for (final c in coreConfigs) ...[
        HarborInterruptContext.machine(c.hartId),
        if (c.hasSupervisor) HarborInterruptContext.supervisor(c.hartId),
      ],
    ];

    // Every board-backed `dram` device provides its own DDR clock tree. The
    // core uses `sys`; `fabric` can use a separate generated clock.

    final hasDmaChannel = mmioDevices.any(
      (dev) =>
          (dev.type == 'ethernet' ||
              ((dev.type == 'spi' || dev.type == 'sdio') &&
                  (dev.params?.dma ?? false))) &&
          !(dev.params?.dmaShared ?? false),
    );
    final multiCore = coreConfigs.length > 1;

    final soc = HarborSoC(
      name: name,
      model: displayName,
      manufacturer: 'Lilith Semiconductor',
      compatible: 'lilith,${name.replaceAll('_', '-')}',
      fabricKind: fabricKind,
      // Exclusive access needs one fabric, also with a DMA channel.
      fabricTopology: multiCore && hasDmaChannel
          ? HarborFabricTopology.crossbar
          : null,
      fabricClockDomain: 'bus',
      localResetDomains: const {'bus'},
      acpiOemId: 'LILSMI',
      acpiOemTableId: 'RIVER',
      interruptContexts: interruptContexts,
      // An FPGA target normally resets only at configuration (power-on). A
      // `reset_n=<pad>` pin (e.g. a board RESET button) adds an active-low
      // external reset ORed into that POR, so a press restarts the SoC. The
      // pad is constrained by the generic pin loop; here we just enable the port.
      externalReset: pins.any((p) => p.externalName == 'reset_n'),
      softReset: mmioDevices.any((d) => d.type == 'reset'),
      resetRequest: rcpResetRequest,
      cpus: coreConfigs.indexed
          .map(
            (e) => HarborCpu(
              model: coreDisplayName(cores[e.$1]),
              compatible: ['lilith,river-${cores[e.$1].replaceAll('-', '')}'],
              hartId: e.$2.hartId,
              isa: e.$2.isa.dtIsaString,
              isaBase: e.$2.isa.dtIsaBase,
              isaExtensions: e.$2.isa.dtIsaExtensions,
              clockFrequency: clockFrequency,
              // The CLINT adds one to mtime for each cycle of its own clock.
              timebaseFrequency: timebaseFrequency,
              mmu: e.$2.mmu.hasPaging ? 'riscv,sv39' : null,
            ),
          )
          .toList(),
      target: target,
      xilinxDdr3Tree: xilinxDdr3Tree,
      clocks: [
        // System/bus domain: PLL from the osc down to the core clock. This is
        // [defaultClock], so every master/peripheral lands here by default.
        // Every DDR tree (Xilinx MMCM or ECP5 EHXPLLL) is built inline per
        // dram device further below and never through this declarative list,
        // so `sys` is always its own standalone domain here. The single-osc
        // Xilinx case shares the DDR MMCM's spare CLKOUT (providedByDdr3Tree)
        // instead of a second contending MMCM on the same pin.
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(clockFrequency),
          sourceFrequency: oscFrequency,
          source: useDdr3TreeCoreClk
              ? HarborClockSource.ddr3Core
              : HarborClockSource.pll,
        ),
        // USB full-speed domain: the RAW oscillator, passed straight through
        // (isPrimary). The 48 MHz osc is already the SoC `clk`, handed to the USB
        // engine while the core runs on the PLL-divided `sys`. Only when USB DFU
        // is integrated.
        if (usbDfu)
          HarborClockConfig(
            name: 'usb',
            rate: HarborFixedClockRate(oscFrequency),
            isPrimary: true,
          ),
        // SDRAM domain: a second PLL on the oscillator, with its own lock and
        // reset. A sim build has no SDRAM clock, its memory model runs on the
        // bus clock.
        if (sdramClockFrequency != null && target is HarborFpgaTarget)
          HarborClockConfig(
            name: 'mem',
            rate: HarborFixedClockRate(sdramClockFrequency!),
            sourceFrequency: oscFrequency,
          ),
        // The ethernet TX clock gets its own PLL. The IDELAYCTRL reference is
        // the buffered oscillator when it is 200 MHz, and a PLL output if not.
        if (hasEthernet) ...[
          HarborClockConfig(
            name: 'eth_tx',
            rate: const HarborFixedClockRate(ethTxClockHz),
            sourceFrequency: oscFrequency,
          ),
          HarborClockConfig(
            name: 'eth_ref',
            rate: const HarborFixedClockRate(ethRefClockHz),
            sourceFrequency: oscFrequency,
          ),
        ],
        // One domain for each named clock that a device uses. A gated clock
        // is made as `<name>_src`, and its gate drives `<name>` below.
        for (final name in usedClocks)
          HarborClockConfig(
            name: gatedClocks.contains(name) ? '${name}_src' : name,
            rate: HarborFixedClockRate(clocks[name]!),
            sourceFrequency: oscFrequency,
          ),
      ],
    );

    if (board?.name == 'ulx3s-85f' &&
        target is HarborFpgaTarget &&
        target.vendor == HarborFpgaVendor.ecp5 &&
        pins.any((pin) => pin.externalName == 'wifi_en' && !pin.isDevicePin)) {
      // The ULX3S bring-up configuration holds the onboard ESP32 in reset.
      soc.addOutput('wifi_en') <= Const(0);
    }

    final sourceDomain = soc.clockDomain('sys')!;
    final fabricSourceDomain = clocks.containsKey('fabric')
        ? soc.clockDomain('fabric')!
        : sourceDomain;
    for (final domainName in ['bus', 'core']) {
      final clockSource = domainName == 'bus'
          ? fabricSourceDomain
          : sourceDomain;
      final frequency = domainName == 'bus'
          ? (clocks['fabric'] ?? clockFrequency)
          : clockFrequency;
      final gate = HarborTargetClockBuffer(
        clockSource.bufferInput ?? clockSource.clk,
        target: target ?? const HarborSimTarget(),
        name: '${domainName}_gate',
      );
      soc.addClockDomainFromNet(
        HarborClockConfig.fixed(name: domainName, frequency: frequency),
        gate.clockBufferOutput,
        locked: clockSource.locked ?? Const(1),
        phaseAlignedWith: domainName == 'bus' && clocks.containsKey('fabric')
            ? 'fabric'
            : 'sys',
      );
    }

    // The enable of a gate stays high until a power controller drives it.
    for (final name in usedClocks.where(gatedClocks.contains)) {
      final source = soc.clockDomain('${name}_src')!;
      final gate = soc.addSubModule(
        RiverClockGate(
          target: target ?? const HarborSimTarget(),
          name: '${name}_gate',
          frequencyHz: clocks[name],
        ),
      );
      gate.port('clk').getsLogic(source.bufferInput ?? source.clk);
      gate.port('enable').getsLogic(Const(1));
      soc.addClockDomainFromNet(
        HarborClockConfig.fixed(name: name, frequency: clocks[name]!),
        gate.gatedClock,
        locked: source.locked ?? Const(1),
      );
    }

    // The CLINT (if present) drives each hart's machine timer/software interrupt
    // lines. The core is built before the peripherals, so make a net per hart
    // now, feed it to the core, and connect the CLINT output to it after the
    // peripheral loop below.
    final hasClint = mmioDevices.any((d) => d.type == 'clint');
    final coreTimerNets = <Logic>[];
    final coreSwNets = <Logic>[];
    final coreTimeNets = <Logic>[];

    // The PLIC (if present) drives each hart's machine EXTERNAL interrupt line
    // (mip.MEIP). Same shape as the CLINT nets above: make a net per hart now,
    // feed it to the core, and connect the PLIC `ext_irq_<hart>` output to it
    // after the peripheral loop below. Without this the core has no external
    // interrupt input at all, so a device interrupt can never reach software.
    final hasPlic = mmioDevices.any((d) => d.type == 'plic');
    final coreExtNets = <Logic>[];
    // The supervisor-external counterpart (mip.SEIP), one per hart that has the
    // S extension. An S-mode OS claims from its OWN PLIC context, so this is a
    // second line and not a copy of the machine one.
    final coreSeiNets = <int, Logic>{};

    // A DMA master writes main memory behind the core, so the data cache of
    // the core needs a snoop. The core is built first, so these nets carry
    // the line invalidates to it from the stage built after the peripherals.
    bool isDmaMaster(DeviceEntry dev) =>
        dev.type == 'sdio' ||
        dev.type == 'ethernet' ||
        (dev.type == 'spi' && (dev.params?.dma ?? false));
    final hasDmaMaster = mmioDevices.any(isDmaMaster);
    // With more than one core, the writes of each core also go through the
    // snoop to the data caches of the other cores.
    ({Logic valid, Logic addr, Logic hold}) invalNetsOf(String prefix) => (
      valid: Logic(name: '${prefix}_inval_valid'),
      addr: Logic(name: '${prefix}_inval_addr', width: busConfig.addressWidth),
      hold: Logic(name: '${prefix}_inval_hold'),
    );
    final invalNets = [
      for (var i = 0; i < coreConfigs.length; i++)
        multiCore
            ? invalNetsOf('core$i')
            : (hasDmaMaster ? invalNetsOf('dma') : null),
    ];
    final snoopCores = <RiverCore>[];
    // The snoop nets and the debug halt and resume lines have no crossing
    // between the bus clock and the core clock yet.
    if (clocks.containsKey('fabric') && (hasDmaMaster || enableDebug)) {
      throw ArgumentError(
        'The core and the bus have different clocks, but the DMA snoop and '
        'the debug module do not cross clocks yet. Give the core and the bus '
        'one source, or remove the DMA devices and debug-jtag.',
      );
    }
    if (clocks.containsKey('fabric') && multiCore) {
      throw ArgumentError(
        'The core and the bus have different clocks, but the snoop between '
        'the cores does not cross clocks. Give the core and the bus one '
        'source.',
      );
    }

    RiverCore? debugCore;
    var hartIndex = 0;
    for (final coreConfig in coreConfigs) {
      Logic? timerNet;
      Logic? swNet;
      Logic? timeNet;
      if (hasClint) {
        timerNet = Logic(name: 'core${hartIndex}_timer_pending');
        swNet = Logic(name: 'core${hartIndex}_sw_pending');
        // The 64-bit CLINT mtime, fed to the core's `time` CSR (rdtime).
        timeNet = Logic(name: 'core${hartIndex}_time', width: 64);
        coreTimerNets.add(timerNet);
        coreSwNets.add(swNet);
        coreTimeNets.add(timeNet);
      }
      Logic? extNet;
      Logic? seiNet;
      if (hasPlic) {
        extNet = Logic(name: 'core${hartIndex}_ext_pending');
        coreExtNets.add(extNet);
        if (coreConfig.hasSupervisor) {
          seiNet = Logic(name: 'core${hartIndex}_sei_pending');
          coreSeiNets[coreConfig.hartId] = seiNet;
        }
      }
      // The debug module connects to hart 0 only.
      final coreDebug = enableDebug && hartIndex == 0;
      final core = RiverCore(
        coreConfig,
        busConfig: busConfig,
        target: target,
        withDebug: coreDebug,
        debugTriggers: coreDebug ? debugTriggers : 0,
        userProbe: coreDebug && userModeProbe,
        srcIrqs: extNet == null ? const {} : {'extPending': extNet},
        supervisorExternalPending: seiNet,
        timerPending: timerNet,
        swPending: swNet,
        timeIn: timeNet,
        fabricKind: fabricKind,
        crossFabricClock: clocks.containsKey('fabric'),
        invalValid: invalNets[hartIndex]?.valid,
        invalAddr: invalNets[hartIndex]?.addr,
        invalHold: invalNets[hartIndex]?.hold,
        sharedMemory: multiCore,
      );
      if (core.hasDataSnoop) snoopCores.add(core);
      if (multiCore) {
        // The snoop stage is the fabric master of the core, and it is built
        // after the peripherals.
        soc.addSubModule(core);
        core.input('clk').srcConnection! <= soc.clockDomain('core')!.clk;
        core.input('reset').srcConnection! <=
            soc.resetCopies('core', 'core${hartIndex}_reset_branch').single;
      } else {
        soc.addMaster(
          core,
          busInterfaceName: 'dataBus',
          clockDomainName: 'core',
        );
      }
      debugCore ??= core;
      hartIndex++;
    }

    // Boot ROM. The hello-world demo bakes the application directly into the
    // ROM (skip cache-as-RAM: the core runs from ROM and uses SRAM directly).
    // Otherwise a maskrom path requests the copy/training bootstrap.
    if (bootProgram != null || bootImage != null) {
      final primaryConfig = coreConfigs.first;
      final bootBin = bootImage != null
          ? Uint8List.fromList(bootImage!)
          : await _buildBootProgram(primaryConfig);
      soc.addPeripheral(
        HarborMaskRom(
          fabricKind: fabricKind,
          baseAddress: primaryConfig.resetVector,
          initialData: _padToPowerOfTwo(
            _bytesToWords(bootBin, busConfig.dataWidth ~/ 8),
            busConfig.dataWidth ~/ 8,
          ),
          dataWidth: busConfig.dataWidth,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
        ),
      );
    } else if (maskromPath != null ||
        usbDfu ||
        flashFirmware != null ||
        flashFirmwarePath != null) {
      // A maskrom path (copy/training bootstrap), USB DFU mode (arm USB, wait
      // for a host download into SRAM, jump to it), or a bundled flash firmware
      // (copy from a flash offset into SRAM, jump to it) all bake a RiverMaskrom
      // into the boot ROM.
      final primaryConfig = coreConfigs.first;
      final maskromBin = await _buildMaskrom(primaryConfig, busConfig);
      soc.addPeripheral(
        HarborMaskRom(
          fabricKind: fabricKind,
          baseAddress: primaryConfig.resetVector,
          initialData: _padToPowerOfTwo(
            _bytesToWords(maskromBin, busConfig.dataWidth ~/ 8),
            busConfig.dataWidth ~/ 8,
          ),
          dataWidth: busConfig.dataWidth,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
        ),
      );
    }

    // A display scans its framebuffer from the sdram through a port of the
    // sdram, so the sdram must know of the display when it is built.
    final displayDevice = mmioDevices
        .where((d) => d.type == 'display' && d.params?.out == null)
        .firstOrNull;
    HarborSdram? scanoutSdram;
    // An adv7511 display scans the first dram. When that dram reads an SPD,
    // the SPD reader shares the i2c bus of the display, so the dram does not
    // make the i2c pads.
    final adv7511 = mmioDevices.any(
      (d) => d.type == 'display' && d.params?.out == 'adv7511',
    );
    final scanDram = memories.indexWhere((m) => m.type == 'dram');
    HarborDdr3? scanDdr;
    HarborDdr3? spdDdr;
    for (var i = 0; i < memories.length; i++) {
      final mem = memories[i];
      final board = mem.ddrBoard;
      if (board != null) {
        // Verilator: HarborDdr3 builds a behavioral DRAM (_HarborSimDram) on the
        // bus/sys clock, loaded at runtime via +dram_image=<hex>. It has no DDR3
        // clock tree (PLLE2/BUFG/EHXPLLL, none of which have a sim model) and no
        // PHY pads, so skip all of that FPGA plumbing and just add it as a bus
        // slave. The clock/period values are ignored by the behavioral body.
        if (target is HarborSimTarget) {
          final ddr = HarborDdr3(
            protocol: fabricKind,
            config: board.config,
            baseAddress: mem.address,
            clockHz: clockFrequency,
            busAddressWidth: busConfig.addressWidth,
            busDataWidth: busConfig.dataWidth,
            target: target,
            ckPeriodPs: 1250,
            simExternalMem: true,
            idWidth: memoryShape?.idWidth ?? 1,
            exclusive: memoryShape?.exclusive,
            name: '${mem.type}_$i',
          );
          soc.addPeripheral(ddr);
          if (i == scanDram) scanDdr = ddr;
          // The behavioral DRAM is a host-side C++ mmap model, so route its
          // wishbone memory bus to the top for the model to drive, the same
          // split-port exposure the SDIO card model uses.
          for (final p in const [
            'mem_stb',
            'mem_we',
            'mem_adr',
            'mem_dat_w',
            'mem_sel',
            'mem_ack',
            'mem_dat_r',
          ]) {
            soc.exposePin(ddr, p, externalName: '${ddr.name}_$p');
          }
          continue;
        }

        final isEcp5Target =
            target is HarborFpgaTarget &&
            target.vendor == HarborFpgaVendor.ecp5;

        // Tree source: with --ddr-osc-freq, a separate `ddr_osc` pin (the Arty
        // S7 100 MHz R2 osc), leaving the core/UART on the main `clk`.
        // Otherwise the main `clk` osc feeds both the core and the DDR tree.
        final Logic ddrTreeSource;
        final int ddrTreeSourceHz;
        if (ddrOscFrequency != null) {
          soc.createPort('ddr_osc', PortDirection.input);
          ddrTreeSource = soc.input('ddr_osc');
          ddrTreeSourceHz = ddrOscFrequency!;
        } else {
          ddrTreeSource = soc.input('clk');
          ddrTreeSourceHz = oscFrequency;
        }

        if (isEcp5Target) {
          // ECP5: Ddr3PhyEcp5 via one EHXPLLL (CLKOP = DDR CK, CLKOS = CK/4),
          // built inline the same way the Xilinx tree below is. Defaults to
          // 96 MHz, the litex-boards gsd_orangecrab proven point (48 MHz osc
          // x2). clockfreq= overrides it.
          final tree = buildEcp5Ddr3ClockTree(
            soc,
            source: ddrTreeSource,
            sourceHz: ddrTreeSourceHz,
            ddrCkHz: ddrClockFrequency ?? 96000000,
          );
          final ddr = HarborDdr3(
            protocol: fabricKind,
            board: _ddr3Board(
              board.config,
              ecp5: true,
              tCkPs: (1.0e6 / tree.ddrCkMhz).round(),
              runtimeTrain: mem.ddrParams?.runtimeTrain ?? false,
            ),
            baseAddress: mem.address,
            clockHz: (tree.controllerClkMhz * 1.0e6).round(),
            busAddressWidth: busConfig.addressWidth,
            busDataWidth: busConfig.dataWidth,
            target: target,
            idWidth: memoryShape?.idWidth ?? 1,
            exclusive: memoryShape?.exclusive,
            name: '${mem.type}_$i',
          );
          soc.addPeripheral(ddr);
          if (i == scanDram) scanDdr = ddr;
          if (mem.ddrParams?.runtimeTrain ?? false) {
            // The knob-ABI window is a second bus slave carved from the top
            // page of the DRAM aperture (usableSize excludes it).
            soc.addPeripheralSlave(
              ddr,
              'train',
              BusAddressRange(ddr.trainBase, HarborDdr3.trainWindowSize),
            );
          }
          ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
          final sysDomainForDdr = soc.clockDomain('sys');
          if (sysDomainForDdr == null) {
            throw StateError('DDR3 needs the sys clock domain for ddr_reset');
          }
          ddr.input('ddr_reset').srcConnection! <= sysDomainForDdr.reset;
          ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
          ddr.input('ddr_locked').srcConnection! <= tree.locked;
          // ECP5 DQS is true differential (SSTL135D_I on the _p site only),
          // so there is no sdram_dqs_n pad here. The Xilinx branch below adds
          // it back for its pseudo-differential pair.
          for (final pad in DdrBoard.padPorts) {
            soc.exposePin(ddr, pad, externalName: pad);
          }
          // Self-trained read-leveling gave up (Ddr3Controller.calFailed,
          // STATUS bit 1 in the knob window). Wired to the OrangeCrab RGB
          // LED red channel (the board catalog's ddr_cal_failed site). The
          // LED is active low, so lit means calibration failed.
          soc.createPort('ddr_cal_failed', PortDirection.output);
          soc.output('ddr_cal_failed') <= ~ddr.output('cal_failed');
          // OrangeCrab has no VTT regulator. Spare pins driven high and low
          // carry the SSTL135 termination current. litex-boards drives them in
          // gateware too (gsd_orangecrab target: vccio.eq(0b111111), gnd.eq(0)).
          if (board.vccioPins.isNotEmpty) {
            soc.createPort(
              'ddr_vccio',
              PortDirection.output,
              width: board.vccioPins.length,
            );
            soc.output('ddr_vccio') <= ~Const(0, width: board.vccioPins.length);
          }
          if (board.gndPins.isNotEmpty) {
            soc.createPort(
              'ddr_gnd',
              PortDirection.output,
              width: board.gndPins.length,
            );
            soc.output('ddr_gnd') <= Const(0, width: board.gndPins.length);
          }
          continue;
        }

        // Xilinx 7-series (e.g. the Arty S7).
        // Build the DDR3 clock tree from the board oscillator: an MMCM (ZHOLD +
        // BUFG feedback, the only openXC7-lockable form) fans one VCO into ck333
        // (DDR CK / ISERDESE2 CLK), ctrl83 (CK/4, controller + ISERDESE2 CLKDIV),
        // a ~200 MHz IDELAYCTRL reference, and ck333@90 (write launch), each on
        // its own BUFG. The controller runs on ctrl83 (asyncClock CDC to the slow
        // sys core/bus). This is the UberDDR3 / LiteDRAM open-tools read
        // arrangement (no BUFR/BUFIO/PHASER).
        // DDR3 CK target. With the 100 MHz osc the oracle PLLE2 solves CK 400 MHz
        // (DDR3-800), controller 100 MHz, IDELAYCTRL ref 200 MHz exact. Default to
        // 400 MHz on the 100 MHz path so the solver lands the exact oracle
        // dividers. Keep 333 for the legacy 12 MHz path.
        final ck333Hz =
            ddrClockFrequency ??
            (ddrOscFrequency == 100000000 ? 400000000 : 333333333);
        const idelayRefHz = 200000000;
        // DQS launch phase (CLKOUT4). Default 180 = the UberDDR3 Arty HR-bank
        // oracle: DQS on 180-deg CK while DQ/DM ride ck90 centers the DQS edge in
        // the DQ eye and edge-frames the write off CK (tDQSS).
        const dqsPhaseDeg = 180.0;
        // Reuse the DDR3 tree already built by the SoC for the single-oscillator
        // path. Its core and DDR PLLs share an oscillator buffer, with separate
        // output frequencies. Otherwise build the DDR tree here (the separate
        // `ddr_osc` pin case has no clock-pin contention).
        final ddrGear = mem.ddrParams?.ctrlGear ?? 1;
        final tree =
            soc.xilinxDdr3Clocks ??
            buildXilinxDdr3ClockTree(
              soc,
              source: ddrTreeSource,
              sourceHz: ddrTreeSourceHz,
              ddrCkHz: ck333Hz,
              idelayRefHz: idelayRefHz,
              dqsPhaseDeg: dqsPhaseDeg,
              ddrGearRatio: ddrGear,
              alignedDqClkDiv: _ddr3AlignedDiv(board.config),
              name: 'ddr3clk',
            );
        // Controller clock = ctrl83 (CK/4). All DRAM us/ns timing counters derive
        // from this rate. The sequencer is told CK = ctrl83 * 4 (ckCyclesPerTick=4)
        // so the CK-relative JEDEC latencies + MR CL/CWL compute against the true
        // DDR CK.
        if (ddrGear != 1) {
          throw ArgumentError(
            'ctrlgear=$ddrGear: the DDR3 controller has no gearbox',
          );
        }
        final ctrlHz = (tree.controllerMhz * 1e6).round();
        final ddr = HarborDdr3(
          protocol: fabricKind,
          board: _ddr3Board(
            board.config,
            ecp5: false,
            tCkPs: (1e6 / tree.ddrCkMhz).round(),
            runtimeTrain: mem.ddrParams?.runtimeTrain ?? false,
          ),
          baseAddress: mem.address,
          clockHz: ctrlHz,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          target: target,
          ddrCkMhz: tree.ddrCkMhz,
          outstanding: fabricKind == HarborFabricKind.wishbone
              ? null
              : mem.ddrParams?.outstanding,
          idWidth: memoryShape?.idWidth ?? 1,
          exclusive: memoryShape?.exclusive,
          name: '${mem.type}_$i',
        );
        soc.addPeripheral(ddr);
        if (i == scanDram) scanDdr = ddr;
        if (mem.ddrParams?.runtimeTrain ?? false) {
          // The knob-ABI window is a second bus slave carved from the top page
          // of the DRAM aperture (usableSize excludes it). Map it explicitly.
          soc.addPeripheralSlave(
            ddr,
            'train',
            BusAddressRange(ddr.trainBase, HarborDdr3.trainWindowSize),
          );
        }
        ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
        final sysDomainForDdr = soc.clockDomain('sys');
        if (sysDomainForDdr == null) {
          throw StateError('DDR3 needs the sys clock domain for ddr_reset');
        }
        ddr.input('ddr_reset').srcConnection! <= sysDomainForDdr.reset;
        ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
        ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
        ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
        final padPorts = [...DdrBoard.padPorts, 'sdram_dqs_n'];
        for (final pad in padPorts) {
          soc.exposePin(ddr, pad, externalName: pad);
        }
        if (board.config.spd != null && adv7511 && i == scanDram) {
          spdDdr = ddr;
        } else if (board.config.spd != null) {
          // The SPD lines are open drain. The board has the pull ups.
          for (final line in ['scl', 'sda']) {
            soc.createPort('i2c_$line', PortDirection.inOut);
            final pad = soc.inOut('i2c_$line');
            HarborOpenDrainPad(
              oe: ddr.output('i2c_${line}_oe'),
              pad: pad,
              name: 'i2c_${line}_pad',
            );
            ddr.input('i2c_${line}_in').srcConnection! <= pad;
          }
          if (board.config.spd!.muxResetPin != null) {
            soc.exposePin(ddr, 'mux_reset_n', externalName: 'i2c_mux_reset_n');
          }
        }
      } else if (mem.type == 'flash') {
        // Real SPI NOR flash with XIP: the CPU fetches firmware directly from the
        // part, no on-chip copy. 16MB maps to the W25Q128 (the OrangeCrab/
        // iCEBreaker part). Other sizes get a generic quad-read config sized to
        // the region.
        // Target-aware partition map (fpga-bitstream on FPGA + river-fsbl +
        // river-firmware): the FSBL reads its firmware offset from this and
        // Linux exposes each as /dev/mtdN.
        final flashParts = flashLayout(
          target,
          mem.size,
          readOnly: mem.ddrParams?.readOnly,
        ).partitions;
        // The quad enable method differs between vendors, so each board
        // names its part.
        final spiConfig = mem.board == 'ulx3s'
            ? HarborSpiFlashConfig.is25lp128(partitions: flashParts)
            : mem.board == 'arty-s7'
            ? HarborSpiFlashConfig.s25fl128s(partitions: flashParts)
            : (mem.board == 'orangecrab' || mem.board == 'orangecrab-r01')
            ? HarborSpiFlashConfig.gd25q128(partitions: flashParts)
            : mem.size == 16 * 1024 * 1024
            ? HarborSpiFlashConfig.w25q128(partitions: flashParts)
            : HarborSpiFlashConfig(
                size: mem.size,
                mode: HarborSpiFlashMode.quad,
                readCommand: 0x6B,
                addressBytes: mem.size > 16 * 1024 * 1024 ? 4 : 3,
                dummyCycles: 8,
                partitions: flashParts,
              );
        // The config-flash clock has no I/O pad on either family: route it
        // through the ECP5 USRMCLK macro or the Xilinx STARTUPE2 (USRCCLKO ->
        // CCLK) inside the controller, so there is no spi_clk port.
        final isEcp5 =
            target is HarborFpgaTarget &&
            target.vendor == HarborFpgaVendor.ecp5;
        final isXilinx =
            target is HarborFpgaTarget &&
            (target.vendor == HarborFpgaVendor.openXc7 ||
                target.vendor == HarborFpgaVendor.vivado);
        final flash = HarborSpiFlashController(
          fabricKind: fabricKind,
          config: spiConfig,
          baseAddress: mem.address,
          clockHz: clockFrequency,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          useUsrmclk: isEcp5,
          useStartupe2: isXilinx,
          // Standalone FPGA builds have no external pad ring, so the controller
          // owns the bidirectional IO pad (one inout spi_io + internal tristate).
          ownPads: isEcp5 || isXilinx,
          cpuPortBase: mem.ddrParams?.ctrl,
          name: '${mem.type}_$i',
        );
        soc.addPeripheral(flash);
        // Expose the SPI pads. The clock is absent on ECP5 (USRMCLK). Quad/dual
        // flash exposes split tristate IO (spi_io_out/oe/in). Standard mode is
        // spi_mosi/spi_miso.
        // FPGA targets own the pad (single inout spi_io); otherwise expose the
        // split tristate for an external pad ring / shared-bus mux.
        final flashOwnsPads = isEcp5 || isXilinx;
        final dataPins = spiConfig.mode == HarborSpiFlashMode.standard
            ? const ['spi_cs_n', 'spi_mosi', 'spi_miso']
            : flashOwnsPads
            ? const ['spi_cs_n', 'spi_io']
            : const ['spi_cs_n', 'spi_io_out', 'spi_io_oe', 'spi_io_in'];
        final spiPins = [if (!isEcp5 && !isXilinx) 'spi_clk', ...dataPins];
        // Prefix when more than one SPI device shares the pinout (multiple flash,
        // or flash alongside PSRAM) so spi_clk/spi_cs_n/spi_io do not collide.
        final spiCount = memories
            .where((m) => m.type == 'flash' || m.type == 'psram')
            .length;
        final prefix = spiCount > 1 ? '${mem.type}_' : '';
        for (final pin in spiPins) {
          soc.exposePin(flash, pin, externalName: '$prefix$pin');
        }
      } else if (mem.type == 'psram') {
        // External QSPI PSRAM (APS6404 / LY68L6400): a bus slave serving RAM over
        // SPI, sized to the region. Quad mode by default (the Tiny Tapeout QSPI
        // Pmod). Like flash it exposes split-tristate SPI pads. On the TT Pmod
        // flash and PSRAM share one physical bus (separate CS), wired in the
        // hand-maintained SoC top, not here. Genip exposes each device's pins
        // independently.
        final psram = HarborPsramController(
          fabricKind: fabricKind,
          config: HarborPsramConfig(size: mem.size, mode: HarborPsramMode.quad),
          baseAddress: mem.address,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          name: '${mem.type}_$i',
        );
        soc.addPeripheral(psram);
        // Prefix when more than one SPI device shares the pinout (see flash).
        final spiCount = memories
            .where((m) => m.type == 'flash' || m.type == 'psram')
            .length;
        final prefix = spiCount > 1 ? '${mem.type}_' : '';
        // Quad PSRAM exposes split tristate IO (spi_io_out/oe/in) so the pad ring
        // (or the hand-written shared-QSPI SoC top) resolves the bidirectional
        // lines. Standard mode is spi_mosi/spi_miso.
        final ioPins = psram.config.mode == HarborPsramMode.quad
            ? const ['spi_io_out', 'spi_io_oe', 'spi_io_in']
            : const ['spi_mosi', 'spi_miso'];
        for (final pin in ['spi_clk', 'spi_cs_n', ...ioPins]) {
          soc.exposePin(psram, pin, externalName: '$prefix$pin');
        }
      } else if (mem.type == 'sdram') {
        // Single data rate sdram, the ULX3S part. By default the controller
        // runs on the system clock, so sdram_clk has the same frequency as
        // the core. With clockfreq= it runs on the `mem` domain and the bus
        // port crosses to it.
        const sdramConfig = HarborSdramConfig.as4c16m16sb6();
        if (mem.size != sdramConfig.sizeBytes) {
          throw ArgumentError(
            'sdram size ${mem.size} does not match the ${sdramConfig.part} '
            'part (${sdramConfig.sizeBytes} bytes)',
          );
        }
        final sysDomain = soc.clockDomain('sys');
        if (sysDomain == null) {
          throw StateError('sdram needs the sys clock domain');
        }
        final sdramHz = mem.ddrParams?.clockFreq;
        if (sdramHz != null && sdramHz != sdramClockFrequency) {
          throw ArgumentError(
            'sdram devices must agree on clockfreq, they share one clock',
          );
        }
        final sdram = HarborSdram(
          protocol: fabricKind,
          config: sdramConfig,
          baseAddress: mem.address,
          clockHz: sdramHz ?? clockFrequency,
          busClockSync: sdramHz == null,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          scanoutPorts: displayDevice == null ? 0 : 1,
          scanoutLine: displayDevice == null
              ? null
              : HarborScanoutLine.forMode(
                  timing: _displayTiming,
                  formats: const [HarborPixelFormat.rgb565],
                  pixelClockHz: _displayPixelHz,
                  sdramClockHz: sdramHz ?? clockFrequency,
                ),
          target: target,
          idWidth: memoryShape?.idWidth ?? 1,
          exclusive: memoryShape?.exclusive,
          name: '${mem.type}_$i',
        );
        soc.addPeripheral(sdram);
        scanoutSdram ??= sdram;
        final memDomain = soc.clockDomain('mem');
        if (sdramHz != null && memDomain != null) {
          // The phy makes sdram_clk from mem_clk, and the controller
          // synchronises the release of mem_reset to mem_clk.
          sdram.input('mem_clk').srcConnection! <= memDomain.clk;
          sdram.input('mem_reset').srcConnection! <= memDomain.reset;
        }
        for (final pad in const [
          'sdram_clk',
          'sdram_cke',
          'sdram_cs_n',
          'sdram_ras_n',
          'sdram_cas_n',
          'sdram_we_n',
          'sdram_ba',
          'sdram_addr',
          'sdram_dqm',
          'sdram_dq',
        ]) {
          soc.exposePin(sdram, pad, externalName: pad);
        }
      } else {
        soc.addPeripheral(
          HarborSram(
            protocol: fabricKind,
            baseAddress: mem.address,
            size: mem.size,
            dataWidth: busConfig.dataWidth,
            busAddressWidth: busConfig.addressWidth,
            target: target,
            idWidth: memoryShape?.idWidth ?? 1,
            exclusive: memoryShape?.exclusive,
            name: '${mem.type}_$i',
          ),
        );
      }
    }

    final peripheralsByName = <String, BridgeModule>{};
    for (final dev in mmioDevices) {
      if (dev.type == 'reset') continue;
      if (dev.type == 'display' && dev.params?.out == 'adv7511') {
        if (scanDram < 0) {
          throw ArgumentError(
            'Device "${dev.name}": out=adv7511 needs a dram memory to scan',
          );
        }
        final dram = memories[scanDram];
        // The 8 bit ADV7511 status stays off the pins. Register 0x78 of the
        // display has it, and led[0] shows the ready bit.
        final display = soc.addFabricScanoutDisplay(
          // A DDR3 can keep the top of the dram for its own windows.
          memory: BusAddressRange(
            dram.address,
            scanDdr?.usableSize ?? dram.size,
          ),
          timing: const HarborDisplayTiming.xga1024x768(),
          formats: const [HarborPixelFormat.rgb565],
          baseAddress: dev.address,
          output: HarborDisplayInterface.adv7511,
          adv7511StatusPin: null,
          sharedI2c: spdDdr != null,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          name: dev.name,
        );
        if (spdDdr != null) {
          _shareKc705I2c(
            soc,
            spdDdr,
            display,
            busAddressWidth: busConfig.addressWidth,
            busDataWidth: busConfig.dataWidth,
          );
        }
        peripheralsByName[dev.name] = display;
        _driveBoardLeds(soc, display.adv7511Ready);
        continue;
      }
      if (dev.type == 'display') {
        final sdram = scanoutSdram;
        if (sdram == null) {
          throw ArgumentError(
            'Device "${dev.name}": a display needs an sdram memory to scan',
          );
        }
        // The firmware allocates the framebuffer and turns the display on,
        // so the device tree has no fixed framebuffer.
        peripheralsByName[dev.name] = soc.addScanoutDisplay(
          sdram: sdram,
          timing: _displayTiming,
          pixelClockHz: _displayPixelHz,
          framebuffer: HarborFramebufferPlacement.firmware,
          baseAddress: dev.address,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          name: dev.name,
        );
        continue;
      }
      final peripheral = _createPeripheral(
        dev,
        busConfig,
        target: target,
        plicContexts: interruptContexts.length,
      );
      if (peripheral != null) {
        soc.addPeripheral(
          peripheral,
          clockDomainName: clockDomainOf(dev.params),
        );
        peripheralsByName[dev.name] = peripheral;
      }
    }

    // Add the reset controller after the watchdog that it monitors.
    final resetDev = mmioDevices.where((d) => d.type == 'reset').firstOrNull;
    if (resetDev != null) {
      final wdtDev = mmioDevices.where((d) => d.type == 'watchdog').firstOrNull;
      final wdt = wdtDev == null
          ? null
          : peripheralsByName[wdtDev.name] as HarborWatchdog;
      peripheralsByName[resetDev.name] = soc.addResetController(
        HarborResetController(
          baseAddress: resetDev.address,
          fabricKind: fabricKind,
          name: resetDev.name,
        ),
        watchdog: wdt?.resetOut,
      );
    }

    // Wire the CLINT's per-hart timer_irq/sw_irq outputs into each core's
    // machine timer/software interrupt-pending lines (mip.MTIP / mip.MSIP), the
    // same output-drives-input idiom the debug subsystem uses below. Without
    // this the CLINT outputs dangle and a Linux/SBI timer never fires.
    if (hasClint && coreTimerNets.isNotEmpty) {
      final clintDev = mmioDevices.firstWhere((d) => d.type == 'clint');
      final clint = peripheralsByName[clintDev.name]!;
      final clintDomain =
          clintDev.params?.clock ??
          (clocks.containsKey('fabric') ? 'fabric' : 'sys');
      if (clintDomain == 'sys') {
        for (var h = 0; h < coreTimerNets.length; h++) {
          coreTimerNets[h] <= clint.output('timer_irq_$h');
          coreSwNets[h] <= clint.output('sw_irq_$h');
          coreTimeNets[h] <= clint.output('mtime_val');
        }
      } else {
        // The CLINT runs outside the core clock. Cross its levels and mtime.
        final time = _crossTime(
          soc,
          clint,
          soc.clockDomain(clintDomain)!,
          soc.clockDomain('core')!,
        );
        for (var h = 0; h < coreTimerNets.length; h++) {
          coreTimerNets[h] <=
              _syncToCore(soc, clint.output('timer_irq_$h'), 'timer_irq_$h');
          coreSwNets[h] <=
              _syncToCore(soc, clint.output('sw_irq_$h'), 'sw_irq_$h');
          coreTimeNets[h] <= time;
        }
      }
    }

    // A DMA-capable SPI controller is BOTH a slave (its registers, added above)
    // and a bus master (its `dma` interface streams SD bytes to memory). Attach
    // that master to the fabric arbiter alongside the core. Its leg is pipelined
    // because the SPI sits out at an I/O pad: a registered bus to the arbiter
    // keeps the placer from stretching a die-crossing combinational route
    // through the core's decode region (routing-congestion relief). The DMA is
    // throughput-bound, so the two extra latency cycles do not matter.
    //
    // With a core that has a snoop port, each DMA master goes through a snoop
    // stage first, and the stage is the master on the fabric. With more than
    // one core, the bus of each core also goes through the stage, to the data
    // caches of the other cores.
    final dmaDevices = mmioDevices.where(isDmaMaster).toList();
    final dmaPorts = {
      for (final dev in dmaDevices)
        dev.name: peripheralsByName[dev.name]!.interface('dma').interface,
    };
    final snoopWindow = [
      for (final m in memories)
        if (m.type == 'dram' || m.type == 'sdram')
          BusAddressRange(m.address, m.size),
    ].nonEmptyOrNull;
    RiverSnoopStage? snoopStage;
    if (multiCore) {
      if (snoopCores.length != coreConfigs.length) {
        throw StateError('each core of a multi-core SoC needs a snoop port');
      }
      final lineSizes = {
        for (final c in snoopCores) c.config.l1cache!.d!.lineSize,
      };
      if (lineSizes.length > 1) {
        throw ArgumentError(
          'The data caches of the cores have the line sizes $lineSizes, but '
          'the snoop takes one line size.',
        );
      }
      final everyCore = {for (var t = 0; t < snoopCores.length; t++) t};
      snoopStage = RiverSnoopStage(
        ports: {
          for (final (i, core) in snoopCores.indexed)
            'core$i': core.interface('dataBus').interface,
          ...dmaPorts,
        },
        targets: {
          for (var i = 0; i < snoopCores.length; i++)
            'core$i': everyCore.difference({i}),
          for (final dev in dmaDevices) dev.name: everyCore,
        },
        targetCount: snoopCores.length,
        lineSize: lineSizes.single,
        addressWidth: busConfig.addressWidth,
        writeWindow: snoopWindow,
      );
      for (final (i, core) in snoopCores.indexed) {
        // Each core uses ID 0 for its exclusive accesses.
        soc.addMaster(
          snoopStage,
          busInterfaceName: 'core${i}_down',
          clockDomainName: 'core',
          exclusiveIds: 1,
        );
        connectInterfaces(
          core.interface('dataBus'),
          snoopStage.interface('core${i}_up'),
        );
        final nets = invalNets[i]!;
        nets.valid <= snoopStage.output('inval_valid_$i');
        nets.addr <= snoopStage.output('inval_addr_$i');
        nets.hold <= snoopStage.output('inval_hold_$i');
        snoopStage.input('inval_busy_$i').srcConnection! <=
            core.output('inval_busy');
        snoopStage.input('fill_line_$i').srcConnection! <=
            core.output('fill_line');
      }
    } else if (snoopCores.isNotEmpty) {
      final snoopCore = snoopCores.single;
      snoopStage = RiverDmaSnoopStage(
        ports: dmaPorts,
        lineSize: snoopCore.config.l1cache!.d!.lineSize,
        addressWidth: busConfig.addressWidth,
        writeWindow: snoopWindow,
      );
      final nets = invalNets.single!;
      nets.valid <= snoopStage.output('inval_valid');
      nets.addr <= snoopStage.output('inval_addr');
      nets.hold <= snoopStage.output('inval_hold');
      snoopStage.input('inval_busy').srcConnection! <=
          snoopCore.output('inval_busy');
      snoopStage.input('fill_line').srcConnection! <=
          snoopCore.output('fill_line');
    }
    // The DMA masters must reach main memory. With the ranges the fabric
    // build fails when a master has no route to it.
    var mainMemory = [
      for (final m in memories)
        if (m.type == 'dram' || m.type == 'sdram')
          BusAddressRange(m.address, usableSize(m)),
    ];
    if (mainMemory.isEmpty) {
      mainMemory = [
        for (final m in memories)
          if (m.type == 'sram' || m.type == 'psram')
            BusAddressRange(m.address, m.size),
      ];
    }
    for (final dev in dmaDevices) {
      final sdio = dev.type == 'sdio';
      final eth = dev.type == 'ethernet';
      final master = peripheralsByName[dev.name]!;
      soc.addMaster(
        snoopStage ?? master,
        busInterfaceName: snoopStage == null ? 'dma' : '${dev.name}_down',
        targetRanges: mainMemory.isEmpty ? null : mainMemory,
        pipeline: true,
        // The SDIO ADMA is a memory master. Its outstanding depth comes from
        // the controller so the fabric sizes the leg to match.
        memory: sdio || eth ? true : null,
        outstanding: sdio
            ? (dev.params?.outstanding ?? dmaOutstanding)
            : eth
            ? dmaOutstanding
            : null,
        // Put the DMA master on its OWN fabric channel, physically off the
        // primary arbiter. Its wide 64-bit leg was the delta xc7s50 routing
        // hotspot (it smeared the crossbar's arbitration mux through the
        // core's decode region); on its own channel it meets the CPU fabric
        // only at a converge arbiter in front of DRAM. Also the Linux
        // topology: DMA traffic never stalls the CPU's primary fabric.
        // With dmashared, the separate channel plus its converge arbiter is
        // itself the routing hotspot on a small device, so share the primary
        // crossbar instead (the topology that provably closes on xc7s50).
        channel: (dev.params?.dmaShared ?? false) ? 'primary' : 'dma',
      );
      if (snoopStage != null) {
        connectInterfaces(
          master.interface('dma'),
          snoopStage.interface('${dev.name}_up'),
        );
      }
    }

    // Expose the SDIO controller's SD pads. CMD/DAT are bidirectional (ownPads
    // inout, driven through IOBUFs inside the controller); clk is an output and
    // card-detect an input. Board pins bind to these by external name.
    for (final dev in mmioDevices) {
      if (dev.type == 'sdio') {
        final sdio = peripheralsByName[dev.name]!;
        final pads = target is HarborSimTarget
            // Verilator (ownPads=false): the split out/oe/in ports, so the C++
            // SD-card sim model reads the host's cmd/dat drive and injects the
            // card's response/data on the `_in` lines.
            ? const [
                'sd_clk',
                'sd_cd',
                'sd_cmd_out',
                'sd_cmd_oe',
                'sd_cmd_in',
                'sd_dat_out',
                'sd_dat_oe',
                'sd_dat_in',
              ]
            // FPGA/ASIC (ownPads=true): one scalar inout pad per DAT lane
            // (sd_dat0..3) plus cmd/clk/cd.
            : const [
                'sd_clk',
                'sd_cmd',
                'sd_cd',
                'sd_dat0',
                'sd_dat1',
                'sd_dat2',
                'sd_dat3',
              ];
        for (final pad in pads) {
          soc.exposePin(sdio, pad, externalName: '${dev.name}_$pad');
        }
      }
    }

    // The MAC pins use the names of the board preset: `<name>_gmii_*`,
    // `<name>_mdc`, `<name>_mdio` and the PHY reset `<name>_rst_n`.
    for (final dev in mmioDevices) {
      if (dev.type != 'ethernet') continue;
      final mac = peripheralsByName[dev.name]!;
      mac.input('clk125').srcConnection! <= soc.clockDomain('eth_tx')!.clk;
      mac.input('clk200').srcConnection! <= soc.clockDomain('eth_ref')!.clk;
      for (final pin in _gmiiPins) {
        soc.exposePin(mac, pin, externalName: '${dev.name}_$pin');
      }
      soc.exposePin(mac, 'phy_rst_n', externalName: '${dev.name}_rst_n');
    }

    // Under Verilator the UART has no board pin, so its serial lines are not
    // exposed by --pin. Expose tx/rx as real top-level ports so the harness's
    // host-side UART sink (HarborUart.simModels, gated on topPort('tx')) can
    // decode the transmit line to stdout, the same way the JTAG pins are raised
    // for the remote_bitbang server. Mirrors the console a board gives us.
    if (target is HarborSimTarget) {
      for (final dev in mmioDevices) {
        if (dev.type != 'uart') continue;
        final uart = peripheralsByName[dev.name]!;
        for (final line in const ['tx', 'rx']) {
          soc.exposePin(uart, line, externalName: '${dev.name}_$line');
        }
      }
    }

    // GPIO pin bundles. They are real chip pads, so raise all three to the top
    // even without a --pin flag: an unexposed `gpio_in` is a floating module
    // input, which is an X in simulation and an unconstrained net in synthesis.
    for (final dev in mmioDevices) {
      if (dev.type != 'gpio') continue;
      final gpio = peripheralsByName[dev.name]!;
      for (final port in const ['gpio_in', 'gpio_out', 'gpio_dir']) {
        soc.exposePin(gpio, port, externalName: '${dev.name}_$port');
      }
    }

    // Expose peripheral pins referenced by --pin flags (and the board catalog).
    for (final pin in effectivePins) {
      if (!pin.isDevicePin) continue;
      final peri = peripheralsByName[pin.deviceName];
      if (peri == null) {
        throw ArgumentError(
          'Pin "${pin.externalName}": unknown device "${pin.deviceName}"',
        );
      }
      soc.exposePin(peri, pin.portName, externalName: pin.externalName);
    }

    // Build the fabric. When a DMA-capable device placed a master on the 'dma'
    // channel (see addMaster above), keep that channel separate: it reaches only
    // memory (dram) and converges with the primary channel at an arbiter in
    // front of DRAM. This lifts the DMA's wide master off the primary crossbar
    // (delta xc7s50 congestion relief) and is the Linux-throughput topology.
    // Without a DMA channel this is byte-identical to the historic single fabric.
    void finishFabric() {
      // Wire every peripheral interrupt output into the PLIC, and the PLIC's
      // per-hart output into the core. Done here, after the DFU and debug
      // subsystems have added their peripherals, so the numbering the device
      // tree and the ACPI tables report covers the final peripheral list.
      //
      // The numbers come from `HarborSoC.interruptAssignments`, the same
      // allocator the device tree, ACPI and SVD generators read. Hardware and
      // tables therefore cannot disagree.
      if (hasPlic) {
        final routing = HarborInterruptRouting.forSoC(soc);
        if (routing != null) {
          _connectInterruptSources(soc, routing);
          // Each context output goes to the core input for the cause it drives.
          // The list is the same one the device tree turns into
          // `interrupts-extended`, so a context an OS is told to claim from is
          // the context actually wired to that hart's interrupt line.
          final driven = <Logic>{};
          for (final (ctx, entry) in soc.interruptContexts.indexed) {
            if (ctx >= routing.numHarts) break;
            final line = entry.cause == 9
                ? coreSeiNets[entry.hartId]
                : (entry.hartId < coreExtNets.length
                      ? coreExtNets[entry.hartId]
                      : null);
            if (line == null) continue;
            final pending = routing.hartInterrupt(ctx);
            line <=
                (clocks.containsKey('fabric')
                    ? _syncToCore(soc, pending, 'plic_hart_irq_$ctx')
                    : pending);
            driven.add(line);
          }
          // Anything the plan did not reach is tied low rather than left
          // floating. A floating core interrupt input is an X in simulation and
          // an unconstrained net in synthesis.
          for (final net in [...coreExtNets, ...coreSeiNets.values]) {
            if (!driven.contains(net)) net <= Const(0);
          }
        }
      }

      if (!hasDmaChannel) {
        soc.buildFabric(pipeline: true, axi4Pipeline: fabricPipeline);
        return;
      }
      // The DMA channel reaches main memory only. DRAM is main memory on every
      // board that has it, so prefer it and keep those SoCs byte identical. A
      // DRAM-less SoC (an SRAM or PSRAM part) still needs the DMA to reach ITS
      // main memory, so fall back to those. An empty set makes Harbor throw
      // `channel "dma" reaches no slave` from deep inside the fabric builder,
      // far from the cause, so name the real problem here instead.
      var dmaSlaves = {
        for (final p in soc.peripherals)
          if (p.name.startsWith('dram') || p.name.startsWith('sdram')) p.name,
      };
      if (dmaSlaves.isEmpty) {
        dmaSlaves = {
          for (final p in soc.peripherals)
            if (p.name.startsWith('sram') || p.name.startsWith('psram')) p.name,
        };
      }
      if (dmaSlaves.isEmpty) {
        throw ArgumentError(
          'A DMA-capable device needs a memory region for the DMA channel to '
          'reach. Add a dram, sram or psram device, or set dmashared=true to '
          'put the DMA master on the primary channel.',
        );
      }
      soc.buildFabric(
        pipeline: true,
        axi4Pipeline: fabricPipeline,
        channelSlaves: {
          'primary': {for (final p in soc.peripherals) p.name},
          'dma': dmaSlaves,
        },
      );
    }

    if (usbDfu && usbDfuMode == UsbDfuMode.hardware) {
      _integrateUsbDfu(soc, busConfig, target);
    } else if (usbDfu && usbDfuMode == UsbDfuMode.software) {
      _integrateUsbDfuSoftware(soc, busConfig, target);
    }
    if (enableDebug) _integrateDebugJtag(soc, busConfig, debugCore!, target);
    if (rcpResetRequest != null) {
      _integrateRcp(soc, busConfig, target, rcpResetRequest);
    }
    if (probe) return soc;
    finishFabric();

    return soc;
  }

  /// Returns [level], a level in another clock domain, after a synchroniser
  /// of two flops on the fabric clock.
  Logic _syncToFabric(HarborSoC soc, Logic level, String name) {
    final (clk, reset) = soc.defaultClock;
    final sync = soc.addSubModule(HarborCdcSync(name: '${name}_sync'));
    sync.input('async_in').srcConnection! <= level;
    sync.input('dst_clk').srcConnection! <= clk;
    sync.input('dst_reset').srcConnection! <= reset;
    return sync.syncOut;
  }

  /// Puts the SPD reader of [ddr] and the ADV7511 initializer of [display]
  /// on the arbitrated kc705 i2c bus. The display does not ask for the bus
  /// before the SPD read is done.
  void _shareKc705I2c(
    HarborSoC soc,
    HarborDdr3 ddr,
    HarborScanoutDisplay display, {
    required int busAddressWidth,
    required int busDataWidth,
  }) {
    const end = kc705I2cBase + kc705I2cSize;
    for (final (name, address, size) in [
      for (final m in memories) (m.type, m.address, m.size),
      for (final d in mmioDevices) (d.name, d.address, d.effectiveSize),
    ]) {
      if (address < end && kc705I2cBase < address + size) {
        throw ArgumentError(
          'Device "$name" overlaps the shared i2c controller at '
          '0x${kc705I2cBase.toRadixString(16)}',
        );
      }
    }
    final i2c = soc.addSharedI2c(
      baseAddress: kc705I2cBase,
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

  /// Returns mtime of [clint] on the core clock.
  Logic _crossTime(
    HarborSoC soc,
    BridgeModule clint,
    HarborClockDomain source,
    HarborClockDomain destination,
  ) {
    final cross = soc.addSubModule(RiverTimeCrossing(name: 'mtime_cross'));
    cross.input('src_clk').srcConnection! <= source.clk;
    cross.input('src_reset').srcConnection! <= source.reset;
    cross.input('src_time').srcConnection! <= clint.output('mtime_val');
    cross.input('dst_clk').srcConnection! <= destination.clk;
    cross.input('dst_reset').srcConnection! <= destination.reset;
    return cross.output('dst_time');
  }

  Logic _syncToCore(HarborSoC soc, Logic level, String name) {
    final domain = soc.clockDomain('core')!;
    final sync = soc.addSubModule(HarborCdcSync(name: '${name}_core_sync'));
    sync.input('async_in').srcConnection! <= level;
    sync.input('dst_clk').srcConnection! <= domain.clk;
    sync.input('dst_reset').srcConnection! <= domain.reset;
    return sync.syncOut;
  }

  /// Drives the `led` vector of the board, if it has one. Bit 0 is [ready].
  void _driveBoardLeds(HarborSoC soc, Logic ready) {
    final ledPin = RegExp(r'^led\[\d+\]$');
    final width = board?.pins.keys.where(ledPin.hasMatch).length ?? 0;
    if (width == 0) return;
    soc.createPort('led', PortDirection.output, width: width);
    if (width == 1) {
      soc.output('led') <= ready;
      return;
    }
    // Bits 1 and up have no source yet.
    final upper = Const(0, width: width - 1);
    soc.output('led') <= [ready, upper].rconcat();
  }

  /// Connects each interrupt source to the interrupt controller. A source on
  /// a clock other than the fabric clock goes through a synchroniser.
  void _connectInterruptSources(HarborSoC soc, HarborInterruptRouting routing) {
    final crossed = {
      for (final dev in mmioDevices)
        if (clockDomainOf(dev.params) != null &&
            clockDomainOf(dev.params) != 'fabric')
          dev.name,
    };
    final plic = routing.plic;
    if (crossed.isEmpty || plic == null) {
      routing.connectSoCSources(soc);
      return;
    }
    final sources = <int, BridgeModule>{};
    soc.interruptAssignments().forEach((module, index) {
      if (index < 1 || index >= plic.sources) {
        throw StateError(
          'Interrupt source $index of ${module.name} is not in the range of '
          'the controller, 1 to ${plic.sources - 1}',
        );
      }
      sources[index] = module;
    });
    for (var i = 0; i < plic.sources; i++) {
      final source = sources[i];
      final Logic line;
      if (source == null) {
        line = Const(0);
      } else if (crossed.contains(source.name)) {
        line = _syncToFabric(
          soc,
          source.output('interrupt'),
          '${source.name}_irq',
        );
      } else {
        line = source.output('interrupt');
      }
      plic.input('src_irq_$i').srcConnection! <= line;
    }
  }

  /// Wire the JTAG debug subsystem as a second fabric master: connect its
  /// core-facing control ports to the [core]'s `withDebug` ports and expose the
  /// JTAG pins (tck/tms/tdi/tdo/trst_n) as top-level SoC pads.
  void _integrateDebugJtag(
    HarborSoC soc,
    WishboneConfig busConfig,
    RiverCore core,
    HarborDeviceTarget? target,
  ) {
    final xlen = busConfig.dataWidth;
    final dbg = RiverDebugSubsystem(
      busConfig,
      xlen: xlen,
      fabricKind: fabricKind,
      target: target,
    );
    soc.addMaster(dbg, busInterfaceName: 'bus');

    // Under Verilator the TAP is not tunnelled through a config-JTAG
    // primitive, so its pins are real top-level ports for the generated
    // remote_bitbang server to bit-bang. Names must match the harness that
    // HarborSimTarget.generateMain emits.
    if (target is HarborSimTarget) {
      for (final pin in const [
        'jtag_tck',
        'jtag_tms',
        'jtag_tdi',
        'jtag_trst',
        'jtag_tdo',
      ]) {
        soc.exposePin(dbg, pin, externalName: pin);
      }
    }

    // To the core.
    core.input('debug_halt_req').srcConnection! <= dbg.output('halt_req');
    core.input('debug_resume_req').srcConnection! <= dbg.output('resume_req');
    core.input('debug_reg_read').srcConnection! <= dbg.output('reg_read');
    core.input('debug_reg_write').srcConnection! <= dbg.output('reg_write');
    core.input('debug_reg_addr').srcConnection! <= dbg.output('reg_addr');
    core.input('debug_reg_wdata').srcConnection! <= dbg.output('reg_wdata');
    // From the core.
    dbg.input('hart_halted').srcConnection! <= core.output('debug_halted');
    dbg.input('reg_rdata').srcConnection! <= core.output('debug_reg_rdata');
    dbg.input('reg_ready').srcConnection! <= core.output('debug_reg_ready');

    // No top-level JTAG pads: the TAP comes off the FPGA config JTAG (ECP5
    // JTAGG or Xilinx BSCANE2 on USER1, selected by target) inside the
    // subsystem. OpenOCD reaches it over the config TAP with
    // `riscv use_bscan_tunnel`.
  }

  /// Throws for `rcp-addr` without `rcp=true` or not on a 4 KiB boundary, and
  /// for `rcp=true` on an FPGA target that has no BSCANE2. [buildPmaConfig]
  /// finds a window that overlaps another device or memory.
  void _validateRcp(HarborDeviceTarget? target) {
    final params = _firstDeviceOfType('debug-jtag')?.params;
    if (params?.rcpAddr != null && !enableRcp) {
      throw ArgumentError('debug-jtag:rcp-addr needs debug-jtag:rcp=true');
    }
    if (rcpAddress % RiverCtrlProto.windowBytes != 0) {
      throw ArgumentError(
        'debug-jtag:rcp-addr must be on a 4 KiB boundary, got '
        '0x${rcpAddress.toRadixString(16)}',
      );
    }
    if (enableRcp &&
        target is HarborFpgaTarget &&
        target.vendor != HarborFpgaVendor.openXc7 &&
        target.vendor != HarborFpgaVendor.vivado) {
      throw ArgumentError(
        'debug-jtag:rcp=true needs a Xilinx target, which has the BSCANE2 '
        'for JTAG user chain 3. Got ${target.name}.',
      );
    }
  }

  /// Adds the [RiverCtrlProto] device on the bus clock. Its `reset_req`
  /// drives [resetRequest], the reset request of the SoC.
  void _integrateRcp(
    HarborSoC soc,
    WishboneConfig busConfig,
    HarborDeviceTarget? target,
    Logic resetRequest,
  ) {
    final rcp = RiverCtrlProto(
      baseAddress: rcpAddress,
      socName: displayName,
      coreType: switch (cores.first) {
        'rc1-f' || 'rc1-f-p5x' => 1,
        'rc1-ma' => 2,
        _ => 0,
      },
      hartCount: cores.length,
      fabricKind: fabricKind,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
      target: target,
    );
    addRiverCtrlProto(soc, rcp, resetRequest);
  }

  /// Integrates the USB DFU subsystem into [soc]: instantiates the subsystem
  /// (engine + RAM sink + line tristate, dual clock domain) as a SECOND bus
  /// master, the [RiverDfuStatus] control/status slave as a peripheral, and the
  /// USB + button pads. The caller builds the fabric.
  void _integrateUsbDfu(
    HarborSoC soc,
    WishboneConfig busConfig,
    HarborDeviceTarget? target,
  ) {
    final ram = dfuRamRegion;
    if (ram == null) {
      throw ArgumentError(
        '--usb-dfu requires an SRAM region (-m sram:...) for the download '
        'target; none found.',
      );
    }

    // The control/status slave the maskrom polls.
    final status = RiverDfuStatus(
      fabricKind: fabricKind,
      baseAddress: dfuStatusBase,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
    );
    soc.addPeripheral(status); // bus (sys) domain, auto-clocked.

    // The DFU subsystem (engine + sink + pads). Its bus master runs on `sys`
    // (auto-wired via addMaster). The 48 MHz USB side is wired manually.
    final dfu = RiverDfuSubsystem(
      fabricKind: fabricKind,
      loadBase: ram.address,
      regionBytes: ram.size,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
    );
    soc.addMaster(dfu, busInterfaceName: 'bus'); // clk/reset <- sys domain.

    // Hand the raw 48 MHz osc (the `usb` primary clock domain) to the USB side.
    final usbDomain = soc.clockDomain('usb');
    if (usbDomain == null) {
      throw StateError('usb-dfu enabled but the "usb" clock domain is missing');
    }
    dfu.input('usb_clk').srcConnection! <= usbDomain.clk;
    dfu.input('usb_reset').srcConnection! <= usbDomain.reset;

    // Status wiring between the subsystem and the slave (all bus domain).
    status.input('image_ready').srcConnection! <= dfu.output('image_ready');
    status.input('entry_addr').srcConnection! <= dfu.output('entry_addr');
    status.input('bytes_written').srcConnection! <= dfu.output('bytes_written');
    dfu.input('usb_enable').srcConnection! <= status.output('usb_enable');

    // Expose the USB line pads + pull-up + button to the SoC top.
    soc.exposePin(dfu, 'usb_dp', externalName: 'usb_dp');
    soc.exposePin(dfu, 'usb_dm', externalName: 'usb_dm');
    soc.exposePin(dfu, 'usb_pullup', externalName: 'usb_pullup');
  }

  /// Integrates the LEAN, software-driven USB DFU subsystem
  /// ([RiverDfuSubsystemSw]) into [soc]. Unlike [_integrateUsbDfu], this adds a
  /// single MMIO SLAVE (no second master, no arbiter, no RAM-sink, no CDC
  /// FIFO), so the stock single-master [HarborSoC.buildFabric] handles routing.
  /// The maskrom reads received bytes over MMIO and stores them into CAR.
  void _integrateUsbDfuSoftware(
    HarborSoC soc,
    WishboneConfig busConfig,
    HarborDeviceTarget? target,
  ) {
    final dfu = RiverDfuSubsystemSw(
      fabricKind: fabricKind,
      baseAddress: dfuStatusBase,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
    );
    // Add as a peripheral (bus/sys-domain slave, auto-clocked).
    soc.addPeripheral(dfu);

    // Hand the raw 48 MHz osc (the `usb` primary clock domain) to the USB side.
    final usbDomain = soc.clockDomain('usb');
    if (usbDomain == null) {
      throw StateError('usb-dfu enabled but the "usb" clock domain is missing');
    }
    dfu.input('usb_clk').srcConnection! <= usbDomain.clk;
    dfu.input('usb_reset').srcConnection! <= usbDomain.reset;

    // Expose the USB line pads + pull-up to the SoC top.
    soc.exposePin(dfu, 'usb_dp', externalName: 'usb_dp');
    soc.exposePin(dfu, 'usb_dm', externalName: 'usb_dm');
    soc.exposePin(dfu, 'usb_pullup', externalName: 'usb_pullup');
  }

  /// The mode of a `display` device. The ULX3S sdram has the bandwidth for
  /// this mode at 16 bits a pixel next to the core.
  static const _displayTiming = HarborDisplayTiming.vga640x480();

  /// The pixel clock of the display. A PLL makes this rate exactly from the
  /// 25 MHz oscillator, and a monitor accepts it for the 25.175 MHz mode.
  static const _displayPixelHz = 25000000;

  BridgeModule? _createPeripheral(
    DeviceEntry dev,
    WishboneConfig busConfig, {
    HarborDeviceTarget? target,
    // Number of PLIC contexts, from the SoC's one context plan. See buildSoC.
    int plicContexts = 1,
  }) {
    final domain = clockDomainOf(dev.params);
    final offFabric = domain != null && domain != 'fabric';
    switch (dev.type) {
      case 'uart':
        return HarborUart(
          fabricKind: fabricKind,
          baseAddress: dev.address,
          clockFrequency: clockHzOf(dev.params),
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          // An AXI4 read has no byte strobes, so each register needs its own
          // word there.
          regShift: fabricKind == HarborFabricKind.axi4 ? 2 : 0,
          crossFabricClock: offFabric,
          name: dev.name,
        );
      case 'clint':
        return HarborClint(
          fabricKind: fabricKind,
          baseAddress: dev.address,
          hartCount: cores.length,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          crossFabricClock: offFabric,
        );
      case 'plic':
        // Size the PLIC to the SoC's actual interrupt sources, not the 32-source
        // default. One source per interrupt-generating peripheral (the CLINT goes
        // direct to the hart), so the device count +1 (reserved source 0) is a
        // safe upper bound. Priority/claim logic scales with source count, a real
        // LUT win on small SoCs. The rcp device is not in the device list, so
        // it adds one more source.
        return HarborPlic(
          fabricKind: fabricKind,
          baseAddress: dev.address,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          // The unit ID block and the reset controller have no interrupt.
          sources:
              mmioDevices
                  .where((d) => d.type != 'unit-id' && d.type != 'reset')
                  .length +
              (enableRcp ? 2 : 1),
          // One context per privilege level that claims: M and S per hart. An
          // S-mode OS needs its own enable/threshold/claim block, which is what
          // the Linux PLIC driver looks for.
          contexts: plicContexts,
        );
      case 'spi':
        // Generic SPI master. Pads (spi_clk/spi_mosi/spi_miso/spi_cs_n) are
        // exposed and bound to a board connector via `iface=` (see [_ifacePins]).
        return HarborSpiController(
          fabricKind: fabricKind,
          baseAddress: dev.address,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          sdCard: dev.params?.sdcard ?? false,
          // Optional integrated DMA master (fast SD block reads). Its master
          // interface is wired to the fabric via addMaster below; the address
          // width matches the fabric so it can reach all of memory.
          dma: dev.params?.dma ?? false,
          dmaAddressWidth: busConfig.addressWidth,
          name: dev.name,
        );
      case 'gpio':
        // General-purpose I/O with per-pin interrupts. The three pin bundles are
        // exposed as top-level ports below, so a board binds them with
        // `--pin name=<dev>@gpio_in:<pad>` style indexed pads.
        return HarborGpio(
          fabricKind: fabricKind,
          baseAddress: dev.address,
          // Small default: each pin costs an output, a direction, an enable, a
          // status and an edge bit, so a wide default is real area for nothing.
          pinCount: dev.params?.pins ?? 8,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          name: dev.name,
        );
      case 'sdio':
        // Native SD/SDIO host. `ownPads` gives one bidirectional pad per CMD/DAT
        // line (IOBUF), and `fabricDma` (from the `dma` param) exposes the ADMA
        // engine as a Wishbone master wired to the fabric via addMaster below.
        // 4-bit native SD: 4x the throughput of the 1-bit SPI path (the reason
        // to use SDIO). DAT0..3 + CMD + CLK + CD map to the full PmodSD pinout.
        return HarborSdioController(
          baseAddress: dev.address,
          target: target,
          config: HarborSdioConfig(
            maxBusWidth: HarborSdioBusWidth.four,
            // Reset default for the read-data sample edge. A real board with a
            // marginal read-capture window (a long card round-trip at speed)
            // sets samplefall=1 so the read DAT is sampled on the falling edge.
            sampleReadOnFall: dev.params?.sampleFall ?? false,
            cardDetectActiveLow: dev.params?.cdInverted ?? false,
          ),
          // FPGA/ASIC collapse CMD/DAT to bidirectional IOBUF pads; under
          // Verilator keep the split out/oe/in ports so the C++ SD-card sim
          // model can drive the response/data lines cleanly (inout pads are
          // fiddly to drive from a host model), matching the ROHD SD oracle.
          ownPads: target is! HarborSimTarget,
          fabricKind: fabricKind,
          crossFabricClock: offFabric,
          dmaOutstanding: dev.params?.outstanding ?? dmaOutstanding,
          dmaAddressWidth: busConfig.addressWidth,
          dmaDataWidth: busConfig.dataWidth,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
          // On a Wishbone DDR SoC the DRAM CDC bridge wedges on back-to-back
          // held-CYC transactions, so the ADMA drops CYC after every beat. The
          // AXI4 path to the DDR3 port takes bursts.
          dmaBurstBeats:
              (dev.params?.dma ?? false) &&
                  fabricKind != HarborFabricKind.axi4 &&
                  memories.any((m) => m.ddrBoard != null)
              ? 1
              : 16,
          name: dev.name,
        );
      case 'unit-id':
        // The unique identifier of the FPGA. Only some targets have a source,
        // and a build must not name a serial number that it cannot read.
        final unit = target == null
            ? null
            : HarborUnitId.fromTarget(
                baseAddress: dev.address,
                target: target,
                busClockHz: clockFrequency,
                fabricKind: fabricKind,
                busAddressWidth: busConfig.addressWidth,
                busDataWidth: busConfig.dataWidth,
                name: dev.name.replaceAll('-', '_'),
              );
        if (unit == null) {
          throw ArgumentError(
            'Device "${dev.name}": the target has no unit ID source. '
            'Only a Xilinx 7-series target has one (the device DNA).',
          );
        }
        return unit;
      case 'ethernet':
        // Gigabit MAC with descriptor DMA and an MDIO pad. The KC705 config
        // has the Marvell 88E1111 at PHY address 7. Linux sets up the PHY.
        if (target == null) {
          throw ArgumentError(
            'Device "${dev.name}": the ethernet MAC needs a target.',
          );
        }
        return HarborEthernetMac(
          baseAddress: dev.address,
          config: HarborEthernetConfig.kc705(),
          fabricKind: fabricKind,
          target: target,
          dmaAddressWidth: busConfig.addressWidth,
          dmaDataWidth: busConfig.dataWidth,
          mdioPad: true,
          clockFrequency: clockHzOf(dev.params),
          name: dev.name,
        );
      case 'watchdog':
        // Harbor sets the clock frequency from the clock domain.
        return HarborWatchdog(
          baseAddress: dev.address,
          fabricKind: fabricKind,
          name: dev.name,
        );
      default:
        // A device type the parser accepts but no case builds would otherwise
        // vanish silently: no RTL, no device-tree node, no bus window, and no
        // message. That is the same class of fault as an interrupt source that
        // is declared but never wired, so name it here instead.
        throw ArgumentError(
          'Device "${dev.name}": type "${dev.type}" has no peripheral '
          'implementation in genip. Supported MMIO types are '
          'uart, clint, plic, gpio, spi, sdio, unit-id, ethernet, reset '
          'and watchdog.',
        );
    }
  }

  Future<Uint8List> _buildMaskrom(
    RiverCoreConfig coreConfig,
    WishboneConfig busConfig,
  ) async {
    final firstMem = memories.isNotEmpty ? memories.first : null;
    // Hardware-mode USB DFU only: the maskrom arms USB, waits for the host
    // to download an image into SRAM, then jumps to the reported entry
    // address. RiverDfuConfig's addresses are RiverDfuStatus's registers,
    // which only the hardware subsystem instantiates. Software mode has no
    // maskrom boot path of its own: RiverDfuSubsystemSw is for firmware
    // that runs later and reads its register file directly.
    final dfuConfig = (usbDfu && usbDfuMode == UsbDfuMode.hardware)
        ? RiverDfuConfig(
            controlAddr: dfuControlAddr,
            statusAddr: dfuStatusAddr,
            entryAddr: dfuEntryAddr,
          )
        : null;
    // Bundled flash firmware: copy from flash[firmwareOffset] into SRAM and jump
    // there. flashSource is the firmware OFFSET (not flash base 0, the bitstream),
    // copyDest is SRAM, copySize is the firmware byte length. The `dramexec` boot
    // program consumes --flash-firmware-path itself (copies it into DRAM and jumps
    // there), so skip the flash->SRAM bundling for it and let the external binary
    // reach the dramexec case below.
    if ((flashFirmware != null || flashFirmwarePath != null) &&
        bootProgram != 'dramexec') {
      final flash = flashRegion ?? firstMem;
      final sram = sramRegion;
      if (flash == null || sram == null) {
        throw StateError(
          'flash-firmware bundle needs both a flash and an sram region',
        );
      }
      // An external binary (e.g. the Weir FSBL) takes precedence over a built-in
      // firmware program: the maskrom copies its raw bytes into SRAM and jumps.
      final firmware = flashFirmwarePath != null
          ? await File(flashFirmwarePath!).readAsBytes()
          : await buildFlashFirmware(coreConfig);
      final rom = RiverMaskrom(
        RiverMaskromConfig(
          isa: coreConfig.isa,
          resetVector: coreConfig.resetVector,
          flashSource: flash.address + flashFirmwareOffset,
          copyDest: sram.address,
          // Round up to a word so the maskrom's word copy covers the tail byte.
          copySize: (firmware.length + 3) & ~3,
          stackTop: sram.address + sram.size,
        ),
      );
      await rom.build();
      return Uint8List.fromList(rom.generateBinary());
    }
    // In DFU mode the stack lives in writable SRAM (the download target),
    // not the read-only flash that `memories.first` usually is.
    final stackMem = usbDfu ? (dfuRamRegion ?? firstMem) : firstMem;
    final rom = RiverMaskrom(
      RiverMaskromConfig(
        isa: coreConfig.isa,
        resetVector: coreConfig.resetVector,
        flashSource: firstMem?.address ?? 0,
        copyDest: firstMem?.address ?? 0,
        copySize: 4,
        stackTop: (stackMem?.address ?? 0) + (stackMem?.size ?? 0x1000),
        dfu: dfuConfig,
      ),
    );
    await rom.build();
    return Uint8List.fromList(rom.generateBinary());
  }

  /// Builds the bundled flash firmware ([flashFirmware]) against the first UART
  /// and the flash region. Returns the raw bytes to be flashed at
  /// [flashFirmwareOffset] (and which the maskrom copies into SRAM).
  Future<Uint8List> buildFlashFirmware(RiverCoreConfig coreConfig) async {
    final uart = mmioDevices.firstWhere(
      (d) => d.type == 'uart',
      orElse: () => throw StateError('flash firmware needs a uart device'),
    );
    final flash = flashRegion;
    if (flash == null) {
      throw StateError('flash firmware needs a flash region');
    }
    switch (flashFirmware) {
      case 'hexdump':
        final fw = RiverFlashHexdump(
          isa: coreConfig.isa,
          uartBase: uart.address,
          flashBase: flash.address,
          clockHz: uartClockFrequency,
        );
        await fw.build();
        return Uint8List.fromList(fw.generateBinary());
      default:
        throw UnsupportedError('Unknown flash firmware: $flashFirmware');
    }
  }

  /// Builds the selected built-in boot program for the boot ROM, against the
  /// first UART and the first RAM region.
  ///
  /// `hello` ([RiverHelloWorld]) streams a banner after round-tripping it
  /// through RAM. `monitor` ([RiverSerialMonitor]) additionally loads
  /// checksummed payloads into RAM over the UART and jumps to them.
  Future<Uint8List> _buildBootProgram(RiverCoreConfig coreConfig) async {
    final uart = mmioDevices.firstWhere(
      (d) => d.type == 'uart',
      orElse: () => throw StateError('boot program needs a uart device'),
    );
    if (memories.isEmpty) {
      throw StateError('boot program needs a RAM region');
    }
    // The boot program scratchpads through writable RAM, so ramBase must be a RAM
    // region, NOT flash. `memories.first` is the read-only flash region in the
    // usual (flash, sram, dram) ordering. Storing there drops the bytes and the
    // program streams garbage. Prefer SRAM, fall back to any non-flash region.
    final ram = memories.firstWhere(
      (m) => m.type == 'sram',
      orElse: () => memories.firstWhere(
        (m) => m.type != 'flash',
        orElse: () => throw StateError(
          'boot program needs a writable RAM region (sram or dram)',
        ),
      ),
    );
    final adl.Module program;
    switch (bootProgram) {
      case 'hello':
        program = RiverHelloWorld(
          isa: coreConfig.isa,
          uartBase: uart.address,
          ramBase: ram.address,
          clockHz: uartClockFrequency,
          // Stream the banner continuously so bring-up can dial in the UART
          // baud without racing a one-shot that fires the instant the FPGA
          // configures (before a terminal is attached).
          loop: true,
        );
      case 'trapwfi':
        // Silicon proof for the creek dynamic-microcode MRET + WFI fixes: runs
        // straight from the boot ROM (romBase = resetVector), no RAM copy, and
        // streams CREEK/M/R/W/OK markers. No "R" => MRET still loops. No "W"/"OK"
        // => WFI still wedges.
        program = RiverTrapWfiTest(
          isa: coreConfig.isa,
          uartBase: uart.address,
          romBase: coreConfig.resetVector,
          clockHz: uartClockFrequency,
        );
      case 'monitor':
        program = RiverSerialMonitor(
          isa: coreConfig.isa,
          uartBase: uart.address,
          ramBase: ram.address,
          clockHz: uartClockFrequency,
        );
      case 'ddrtest':
        // Isolates the DDR array from the FSBL/main: the maskrom runs the proven
        // RiverDdrTest (8-offset word sweep + byte ops) straight from ROM against
        // the dram region and prints "DDR OK" or "DDR ER". No FSBL, no flash copy.
        final dram = memories.firstWhere(
          (m) => m.type == 'dram',
          orElse: () =>
              throw StateError('ddrtest boot program needs a dram region'),
        );
        program = RiverDdrTest(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          clockHz: uartClockFrequency,
          // Loop the verdict: FPGA reconfig glitches the first UART bytes on
          // hardware, so a one-shot print is unreadable. Streaming repeats
          // gives a clean read once the line settles.
          loopForever: true,
          singleWord: ddrSingleWord,
        );
      case 'ddrprobe':
        // Diagnostic hex dump: printer self-test (0x12345678) then two passes
        // writing distinct patterns and dumping the readbacks. Tracks-pattern =
        // writes land but read suspect. Identical junk both passes = writes never
        // reach the array.
        final dram = memories.firstWhere(
          (m) => m.type == 'dram',
          orElse: () =>
              throw StateError('ddrprobe boot program needs a dram region'),
        );
        program = RiverDdrProbe(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          clockHz: uartClockFrequency,
        );
      case 'dramexec':
        // Proves the core can FETCH+EXECUTE from DRAM, not just load/store: prints
        // "DEXEC", copies a PIC banner stub into DRAM, then jalrs to it. Banner
        // streams = I-fetch from DRAM works. Dead after "DEXEC" = the core cannot
        // fetch from DRAM.
        final dram = memories.firstWhere(
          (m) => m.type == 'dram',
          orElse: () =>
              throw StateError('dramexec boot program needs a dram region'),
        );
        // The DRAM payload: an external binary via --flash-firmware-path (e.g. a
        // Weir linked at the dram base), or the built-in PIC "DRAM EXEC OK" banner
        // stub when none is given. RiverDramExec copies to dram.address and jalrs
        // there, so the payload must be linked at dram.address.
        final List<int> dxBytes;
        if (flashFirmwarePath != null) {
          dxBytes = await File(flashFirmwarePath!).readAsBytes();
        } else {
          final dxStub = RiverHelloWorld(
            isa: coreConfig.isa,
            uartBase: uart.address,
            ramBase: dram.address + 0x10000,
            clockHz: uartClockFrequency,
            message: 'DRAM EXEC OK\r\n',
            loop: true,
          );
          await dxStub.build();
          dxBytes = dxStub.generateBinary();
        }
        program = RiverDramExec(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          clockHz: uartClockFrequency,
          stubBytes: dxBytes,
        );
      case 'dramping':
        // Like dramexec, but the DRAM stub prints from immediates with pacing
        // (no DRAM data buffer, no UART saturation). Clean [PING] lines = fetch
        // from DRAM is sound. Garbled = fetch itself is marginal.
        final dram = memories.firstWhere(
          (m) => m.type == 'dram',
          orElse: () =>
              throw StateError('dramping boot program needs a dram region'),
        );
        final dpStub = RiverDramPing(
          isa: coreConfig.isa,
          uartBase: uart.address,
        );
        await dpStub.build();
        program = RiverDramExec(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          clockHz: uartClockFrequency,
          stubBytes: dpStub.generateBinary(),
        );
      case 'dramstress':
      case 'dramstress64':
      case 'dramstresshi':
        // Reproduces the Weir bss-memset hang in isolation: a stub that runs FROM
        // DRAM while streaming heavy stores TO DRAM (fetch-under-write contention
        // through the MMU arbiter + downsizer + CDC). Steady dots = sound. Dots
        // stop/garble = the core wandered mid-sweep. `dramstress64` uses 64-bit
        // `sd` (both downsizer lanes) vs `sw`.
        final dram = memories.firstWhere(
          (m) => m.type == 'dram',
          orElse: () =>
              throw StateError('dramstress boot program needs a dram region'),
        );
        final dsStub = RiverDramWriteStress(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          useSd: bootProgram != 'dramstress', // 64-bit for 64 + hi
          // dramstress: sw from a PAGE-MISALIGNED base (0x95d0, == Weir bss_start
          //   low bits) to reproduce the Weir +1MiB hang outside Weir.
          // dramstresshi: 96MB up. dramstress64: aligned sd.
          writeOffset: switch (bootProgram) {
            'dramstresshi' => 0x6000000,
            'dramstress' => 0x95d0,
            _ => 0x100000,
          },
        );
        await dsStub.build();
        program = RiverDramExec(
          isa: coreConfig.isa,
          uartBase: uart.address,
          dramBase: dram.address,
          clockHz: uartClockFrequency,
          stubBytes: dsStub.generateBinary(),
        );
      case 'hexdump':
        // Silent bring-up probe: hex-dump two flash windows straight from ROM, no
        // flash-write or maskrom-copy dependency. Region A is the bitstream
        // preamble (offset 0), region B the firmware slot at 0x100000. Both read
        // by lbu XIP from the flash region base.
        final flash = flashRegion;
        if (flash == null) {
          throw StateError('hexdump boot program needs a flash region');
        }
        program = RiverFlashHexdump(
          isa: coreConfig.isa,
          uartBase: uart.address,
          flashBase: flash.address,
          clockHz: uartClockFrequency,
          regions: [
            HexdumpRegion(
              base: flash.address,
              length: 512,
              header: 'FLASH @0:',
            ),
            HexdumpRegion(
              base: flash.address + 0x100000,
              length: 64,
              header: 'FLASH @100000:',
            ),
          ],
        );
      case 'bundleselftest':
        // SILENT-bundle diagnostic: mirror the maskrom flash->SRAM copy+jump
        // from ROM with checkpoints, so one boot localizes which boundary breaks
        // (flash read / copy / jump). Needs flash + sram and the firmware length.
        final flash = flashRegion;
        final sram = sramRegion;
        if (flash == null || sram == null) {
          throw StateError(
            'bundleselftest boot program needs both a flash and an sram region',
          );
        }
        // Build the SAME hexdump firmware the bundle flashes, just to learn its
        // length (the copy word count). Independent of the --flash-firmware
        // option, so the probe works as a plain --boot-program.
        final fw = RiverFlashHexdump(
          isa: coreConfig.isa,
          uartBase: uart.address,
          flashBase: flash.address,
          clockHz: uartClockFrequency,
        );
        await fw.build();
        final firmware = fw.generateBinary();
        program = RiverBundleSelfTest(
          isa: coreConfig.isa,
          uartBase: uart.address,
          flashSource: flash.address + flashFirmwareOffset,
          copyDest: sram.address,
          copyWords: (firmware.length + 3) >> 2,
          clockHz: uartClockFrequency,
        );
      case 'xipboot':
        // creek "maskrom -> FSBL in XIP -> Weir in DDR" boot with NO SRAM: run
        // from the BRAM boot ROM (reset vector), warm up the flash XIP controller
        // (the Xilinx STARTUPE2/CCLK path is not fetch-ready at the first
        // cold-reset cycle), then jump to the FSBL executing IN PLACE from flash.
        // The FSBL lives at the `river-fsbl` partition offset: on an FPGA that is
        // ABOVE the config bitstream (slot 0 holds the bitstream for master-SPI
        // self-boot), on an ASIC it is flash base. Main Weir sits above the FSBL
        // and the FSBL copies it into DRAM. Same layout the DT partitions carry.
        final flash = flashRegion;
        if (flash == null) {
          throw StateError('xipboot boot program needs a flash region');
        }
        // Use the HARBOR target (buildTarget()), not the genip `target` field:
        // flashLayout keys FPGA-vs-ASIC on `is HarborFpgaTarget`, and the field
        // is genip's own Target type, so it would wrongly fall to the ASIC
        // offset 0 and xipboot would jump into the bitstream slot instead of the
        // relocated FSBL. Matches the flash/DT site (buildSoC uses buildTarget()).
        final fsblOffset = flashLayout(buildTarget(), flash.size).fsblOffset;
        final stackMem = memories.firstWhere(
          (m) => m.type != 'flash',
          orElse: () => flash,
        );
        // Boot banner, e.g. "River maskrom (RC1.f, Delta V1), jumping to FSBL
        // in flash". The core id "rc1-f" reads as "RC1.f" (uppercase the RC1
        // stem, keep the variant suffix) and the SoC name "delta_v1" reads as
        // "Delta V1" (title-case each underscore-word).
        final coreParts = cores.first.split('-');
        final coreName = [
          coreParts.first.toUpperCase(),
          ...coreParts.skip(1),
        ].join('.');
        final socDisplay = name
            .split('_')
            .map(
              (w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}',
            )
            .join(' ');
        final banner =
            'River maskrom ($coreName, $socDisplay), jumping to FSBL in flash\r\n';
        program = RiverMaskrom(
          RiverMaskromConfig(
            isa: coreConfig.isa,
            resetVector: coreConfig.resetVector,
            flashSource: flash.address + fsblOffset,
            copyDest: flash.address + fsblOffset, // jump target = FSBL entry
            copySize: 256, // warmup read window
            stackTop: stackMem.address + stackMem.size,
            bootMode: RiverBootMode.xipLaunch,
            bootMessage: banner,
            uartBase: uart.address,
            // The UART counts 16 clocks for each bit.
            uartDivisor: (uartClockFrequency / (16 * 115200)).round().clamp(
              1,
              0xffff,
            ),
            uartRegShift: fabricKind == HarborFabricKind.axi4 ? 2 : 0,
          ),
        );
      default:
        throw UnsupportedError('Unknown boot program: $bootProgram');
    }
    await program.build();
    return Uint8List.fromList(program.generateBinary());
  }

  /// Pads [words] so the ROM window is a power of two. The fabric rejects a
  /// slave under 4 KB whose size is not a power of two aligned to itself, and a
  /// boot image is whatever size the assembler produced. The padding reads as
  /// zero and sits past the program.
  static List<int> _padToPowerOfTwo(List<int> words, int bytesPerWord) {
    if (words.isEmpty) return words;
    final bytes = words.length * bytesPerWord;
    var span = bytesPerWord;
    while (span < bytes) {
      span *= 2;
    }
    final target = span ~/ bytesPerWord;
    return [...words, for (var i = words.length; i < target; i++) 0];
  }

  static List<int> _bytesToWords(Uint8List bytes, int bytesPerWord) {
    final words = <int>[];
    for (var i = 0; i < bytes.length; i += bytesPerWord) {
      var word = 0;
      for (var b = 0; b < bytesPerWord && (i + b) < bytes.length; b++) {
        word |= bytes[i + b] << (b * 8);
      }
      words.add(word);
    }
    return words;
  }
}

int _parseSize(String s) {
  final upper = s.toUpperCase();
  if (upper.endsWith('G')) {
    return int.parse(upper.substring(0, upper.length - 1)) * 1024 * 1024 * 1024;
  }
  if (upper.endsWith('M')) {
    return int.parse(upper.substring(0, upper.length - 1)) * 1024 * 1024;
  }
  if (upper.endsWith('K')) {
    return int.parse(upper.substring(0, upper.length - 1)) * 1024;
  }
  return int.parse(s);
}

/// The Harbor DDR3 board for [config]. A part with a Harbor preset gets the
/// preset board, so its PHY settings come from Harbor.
HarborDdr3Board _ddr3Board(
  HarborDdrConfig config, {
  required bool ecp5,
  required int tCkPs,
  required bool runtimeTrain,
}) {
  if (config == const HarborDdrConfig.artyS7()) {
    return HarborDdr3Board.artyS7(tCkPs: tCkPs, runtimeTrain: runtimeTrain);
  }
  if (config == const HarborDdrConfig.orangeCrab()) {
    return HarborDdr3Board.orangeCrab(tCkPs: tCkPs, runtimeTrain: runtimeTrain);
  }
  if (config == const HarborDdrConfig.kc705()) {
    return HarborDdr3Board.kc705(tCkPs: tCkPs, runtimeTrain: runtimeTrain);
  }
  return HarborDdr3Board.generic(
    config,
    ecp5: ecp5,
    tCkPs: tCkPs,
    runtimeTrain: runtimeTrain,
  );
}

/// True when the Harbor board for [config] clocks DQ and DM with the aligned
/// CLKDIV, so the Xilinx DDR3 clock tree must build it.
bool _ddr3AlignedDiv(HarborDdrConfig config) =>
    _ddr3Board(
      config,
      ecp5: false,
      tCkPs: config.tCkPs,
      runtimeTrain: false,
    ).xilinx?.alignedDqClkDiv ??
    false;
