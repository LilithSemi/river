import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rohd/rohd.dart' show Logic, Const;
import 'package:river/river.dart';
import 'package:river_adl/river_adl.dart' as adl;
import 'package:river_maskrom/river_maskrom.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import 'boards.dart';
import 'clock_gate.dart';
import 'core.dart';
import 'core/imsic_port.dart';
import 'core/debug_subsystem.dart';
import 'ctrl_proto.dart';
import 'devices.dart';
import 'dma_snoop_stage.dart';
import 'pad_table.dart';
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
        if (parts.length < 3 || (!isSpartan7 && !isEcp5 && parts.length > 3)) {
          throw FormatException(
            'FPGA target format: vendor:device:package'
            '${isSpartan7
                ? '[:lut6cost=N][:speed=N][:nofsm]'
                : isEcp5
                ? '[:speed=N][:nofsm]'
                : ''}, got: $spec',
          );
        }
        int? lut6Cost;
        String? speedGrade;
        var noFsm = false;
        final seen = <String>{};
        for (final option in parts.skip(3)) {
          final key = option.split('=').first;
          if (!seen.add(key)) {
            throw FormatException('Repeated FPGA target option: $option');
          }
          if (option.startsWith('speed=') && (isEcp5 || isSpartan7)) {
            speedGrade = option.substring('speed='.length);
            final grades = isEcp5
                ? const ['6', '7', '8']
                : const ['1', '2', '3'];
            if (!grades.contains(speedGrade)) {
              throw FormatException(
                '${isEcp5 ? 'ECP5' : 'Spartan-7'} speed must be '
                '${grades.join(', ')}: $option',
              );
            }
          } else if (isSpartan7 && option.startsWith('lut6cost=')) {
            lut6Cost = int.tryParse(option.substring('lut6cost='.length));
            if (lut6Cost == null || lut6Cost <= 0) {
              throw FormatException(
                'lut6cost must be a positive integer: $option',
              );
            }
          } else if ((isSpartan7 || isEcp5) && option == 'nofsm') {
            noFsm = true;
          } else {
            throw FormatException('Unknown FPGA target option: $option');
          }
        }
        return FpgaTarget(
          vendor: parts[0],
          device: parts[1],
          package: parts[2],
          xilinxLut6Cost: lut6Cost,
          noFsm: noFsm,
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
    RiverPadTable? pads,
    String? fabSlot,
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

  /// Skip FSM extraction in the synthesis flow.
  final bool noFsm;

  /// Build a Xilinx part with the Vivado flow in place of openXC7.
  final bool vivado;

  const FpgaTarget({
    required this.vendor,
    required this.device,
    required this.package,
    this.xilinxLut6Cost,
    this.noFsm = false,
    this.speedGrade,
    this.clockNPortName,
    this.vivado = false,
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
    RiverPadTable? pads,
    String? fabSlot,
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
          noFsm: noFsm,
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
            useOpenXc7: !vivado,
            useHimbaechel: !vivado,
            xilinxLut6Cost: xilinxLut6Cost,
            noFsm: noFsm,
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
            useOpenXc7: !vivado,
            useHimbaechel: !vivado,
            noFsm: noFsm,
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
            useOpenXc7: !vivado,
            useHimbaechel: !vivado,
            noFsm: noFsm,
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
    RiverPadTable? pads,
    String? fabSlot,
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
    RiverPadTable? pads,
    String? fabSlot,
  }) {
    if (pdkRoot == null) {
      throw ArgumentError('ASIC target requires --pdk-root');
    }
    final provider = _createProvider(pdkRoot);
    if (fabSlot != null && pads == null) {
      throw ArgumentError('A fab slot needs a pad table, add a --pad option');
    }
    HarborPadPlan? padPlan;
    if (pads != null) {
      final issues = pads.check();
      if (issues.isNotEmpty) {
        throw ArgumentError('Pad table: ${issues.join('. ')}');
      }
      final slot = fabSlot == null ? null : HarborFabSlot.waferSpace[fabSlot];
      if (fabSlot != null && slot == null) {
        throw ArgumentError(
          'Unknown fab slot $fabSlot, use one of '
          '${HarborFabSlot.waferSpace.keys.join(', ')}',
        );
      }
      final library = provider.padLibrary;
      if (library == null) {
        throw ArgumentError('The ${provider.name} PDK has no pad library');
      }
      try {
        padPlan = HarborPadPlan.build(
          ports: pads.ports(),
          library: library,
          overrides: pads.ring(),
          rule: pads.powerRule,
          slot: slot,
        );
      } on ArgumentError catch (e) {
        throw ArgumentError('Pad table: ${e.message}');
      }
    }
    return HarborAsicTarget(
      provider: provider,
      topCell: topCell,
      frequency: frequency,
      padPlan: padPlan,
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

/// Whether [m] has a device tree node with an IMSIC compatible.
bool riverIsImsic(BridgeModule m) => switch (m) {
  final HarborDeviceTreeNodeProvider p => [
    p.dtNode,
    ...p.extraDtNodes,
  ].any((n) => n.compatible.any((c) => c.contains('imsics'))),
  _ => false,
};

ArgumentError _imsicTiedOff(String name) => ArgumentError(
  'Device "$name": an IMSIC needs a core with its IMSIC CSR '
  'port connected, and genip ties that port off.',
);

/// Connects the IMSIC CSR [port] of a core to its [hart] of the IMSIC.
void _connectImsicHart(HarborImsicHart hart, RiverImsicCsrInterface port) {
  hart.reqValid <= port.reqValid;
  hart.reqLevel <= port.reqLevel;
  hart.reqOp <= port.reqOp;
  hart.reqIsel <= port.reqIsel;
  hart.reqWdata <= port.reqWdata;
  hart.respReady <= port.respReady;
  hart.coreReset <= port.coreReset;
  port.reqReady <= hart.reqReady;
  port.respValid <= hart.respValid;
  port.respRdata <= hart.respRdata;
  port.respIllegal <= hart.respIllegal;
  port.seip <= hart.seip;
  port.meip <= (hart.meip ?? Const(0));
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

  /// The `--device` list, from [parseRiverDevices]: every addressed thing in
  /// the SoC (memory-backed regions, MMIO peripherals, and the
  /// usb-dfu/debug-jtag/flash-firmware devices that genip integrates itself).
  /// [memories] and [mmioDevices] are typed views over this.
  final List<HarborDeviceSpec> devices;
  final Target? target;

  /// Optional board name (`--board arty-s7-50`): pulls the FPGA target identity
  /// (when [target] is unset) and the board's standard pin catalog (clk/uart/...)
  /// from the Harbor [HarborBoard.byName] registry, so a build need not hand-enter
  /// the target and boilerplate `--pin`s. Explicit `--pin` still overrides.
  final String? boardName;

  final List<PinAssignment> pins;
  final String? maskromPath;
  final String? pdkRoot;

  /// ASIC pad table rows, `name[[bit]]:kind:edge:position[:width[:enable]]`.
  final List<String> pads;

  /// Signal pads on a side for each more I/O supply pair of the pad ring.
  final int padIoPairSignals;

  /// Fab slot of the pad ring, for example `1x1`.
  final String? fabSlot;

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

  /// Bytes of the boot ROM address window.
  static const int bootRomSize = 0x10000;

  /// Diagnostic: the baked `ddrtest` writes/reads ONLY the first DRAM word
  /// (isolates a broken read path from BL8-line DM-mask clobber).
  final bool ddrSingleWord;

  /// Bits of a bus address. Null takes [busAddressWidth] from the devices.
  final int? addressWidthOverride;

  /// Register stages of an AXI4 fabric. Null takes the target default.
  final HarborFabricPipeline? fabricPipeline;

  /// The chip revision, in bits 7:0 of the rc1-n impId and of the RCP chip
  /// ID word. Null gives revision 0 and no chip ID word.
  final int? revision;

  /// The build version that the boot ROM records after its program, see
  /// [withBuildVersion]. The nix builds give the flakever version.
  final String buildVersion;

  /// The store path of the generated IP, recorded after [buildVersion]. Empty
  /// outside nix.
  final String buildPath;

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
    this.pads = const [],
    this.padIoPairSignals = 8,
    this.fabSlot,
    this.bootProgram,
    this.enableMmu = true,
    this.ddrSingleWord = false,
    this.addressWidthOverride,
    this.fabricPipeline,
    this.revision,
    this.buildVersion = 'unknown',
    this.buildPath = '',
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

  /// Device types that use the default device clock of the clock plan when
  /// they name no clock.
  static const clockedTypes = {'uart', 'sdio', 'clint'};

  /// The clock domain of [device], or null for the fabric clock.
  String? clockDomainOf(HarborDeviceSpec? device) => device?.clock;

  /// The frequency in Hz of the fabric clock.
  int get fabricHz => clocks['fabric'] ?? clockFrequency;

  /// The frequency in Hz of the clock of [device].
  int clockHzOf(HarborDeviceSpec? device) {
    final name = clockDomainOf(device);
    return name == null ? fabricHz : clocks[name]!;
  }

  /// The clock of the first UART. A boot program makes its divisor from it.
  int get uartClockFrequency => clockHzOf(_firstDeviceOfType('uart'));

  /// The rate of mtime. The CLINT adds one for each cycle of its clock.
  int get timebaseFrequency => clockHzOf(_firstDeviceOfType('clint'));

  /// The clocks other than `sys` that a device uses, in the order of [clocks].
  List<String> get usedClocks => [
    for (final name in clocks.keys)
      if (name == 'fabric' || devices.any((d) => d.clock == name)) name,
  ];

  void _validateClocks() {
    for (final name in clocks.keys) {
      if (name == 'sys' ||
          _reservedClocks.contains(name) ||
          !clockNameRe.hasMatch(name)) {
        throw ArgumentError('Clock name "$name" is not legal');
      }
    }
    // genip synchronises the interrupt of a clocked device, so only these
    // types can leave the fabric clock.
    for (final d in devices) {
      final name = d.clock;
      if (name == null) continue;
      if (!clockedTypes.contains(d.type)) {
        throw ArgumentError(
          'Device "${d.name}": type "${d.type}" does not take clock=. '
          'Types that take it: ${clockedTypes.join(', ')}.',
        );
      }
      if (!clocks.containsKey(name)) {
        throw ArgumentError(
          'Device "${d.name}": clock "$name" is not defined. '
          'Defined clocks: ${['sys', ...clocks.keys].join(', ')}. '
          'Add --clock $name=<Hz>.',
        );
      }
    }
  }

  // --- Typed views over the unified [devices] list ---

  /// Types that hold memory.
  static const _memoryTypes = {'sram', 'flash', 'psram', 'dram', 'sdram'};

  /// Types that are not addPeripheral MMIO slaves: genip integrates each of
  /// them itself.
  static const _pseudoTypes = {'usb-dfu', 'debug-jtag', 'flash-firmware'};

  /// The memory-backed regions (`sram`/`flash`/`dram`/...), in `--device`
  /// order.
  List<HarborDeviceSpec> get memories => [
    for (final d in devices)
      if (_memoryTypes.contains(d.type)) d,
  ];

  /// The fixed-function MMIO peripherals (`uart`/`clint`/`plic`/`gpio`/...): every
  /// device that is neither memory-backed nor a pseudo-device.
  List<HarborDeviceSpec> get mmioDevices => [
    for (final d in devices)
      if (!_memoryTypes.contains(d.type) && !_pseudoTypes.contains(d.type)) d,
  ];

  static bool _dmaOf(HarborDeviceSpec d) => d.values['dma'] == true;

  /// True for a device whose DMA master writes main memory.
  static bool _isDmaMaster(HarborDeviceSpec d) =>
      d.type == 'ethernet' ||
      ((d.type == 'sdio' || d.type == 'spi') && _dmaOf(d));

  /// True when the SoC has an `ethernet` device.
  bool get hasEthernet => _firstDeviceOfType('ethernet') != null;

  /// The GMII TX clock of the ethernet MAC.
  static const ethTxClockHz = 125000000;

  /// The IDELAYCTRL reference of the ethernet MAC when the SoC has no DDR3
  /// clock tree to give one.
  static const ethRefClockHz = 200000000;

  bool get _needsEthRef => hasEthernet && !hasDdrDevice;

  HarborDeviceSpec? _firstDeviceOfType(String type) {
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
      _firstDeviceOfType('usb-dfu')?.get<String>('mode') == 'software'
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
      _firstDeviceOfType('debug-jtag')?.get<int>('triggers') ?? 0;

  /// Sticky user-mode excursion probe requested on the debug-jtag device
  /// (`debug-jtag:userprobe=true`). False when absent.
  bool get userModeProbe =>
      _firstDeviceOfType('debug-jtag')?.get<bool>('userprobe') ?? false;

  /// The boot flow chapter of the manual for the xipboot program, else null.
  HarborDocSection? _bootFlowSection() {
    final flash = flashRegion;
    if (bootProgram != 'xipboot' || flash == null) return null;
    final layout = harborFlashLayout(buildTarget(), flash.size!, null);
    int at(String label) =>
        flash.address! + layout.singleWhere((p) => p.label == label).offset;
    String hex(int v) => '0x${v.toRadixString(16).padLeft(8, '0')}';
    final stage = enableRcp;
    return HarborDocSection(
      title: 'Boot flow',
      text:
          'After the reset of the core, hart 0 starts in the boot ROM. The boot '
          'ROM reads 256 bytes of the first stage loader, so that the flash '
          'read path is ready. It sends a banner on the UART and jumps to the '
          'first stage loader, which runs in place from the flash. a0 holds 0 '
          '(the hart ID) and a1 holds 0 (no device tree). The first stage '
          'loader of Weir brings up the DRAM, copies the main firmware from '
          'the flash into the DRAM and measures it. Then it releases the other '
          'harts with a software interrupt and jumps to the main firmware. '
          '${stage ? 'It writes RCP STAGE 2 when it starts and MEMSIZE when '
                    'the DRAM is up. ' : ''}'
          'The main firmware brings up the boot storage and starts the boot '
          'manager. '
          '${stage ? 'It writes RCP STAGE 3. When RCP MODE.HOLD is 1, it runs '
                    'the RCP command loop in place of the boot manager. A host '
                    'stops a board before the OS starts as follows: it sets '
                    'MODE.HOLD with scan bit 9, then it requests a core reset '
                    'with bit 11 or a SoC reset with bit 12. MODE.HOLD stays '
                    'set through both resets, and STAGE shows each step. ' : ''}'
          'A halt in the first stage loader prints the cause on the UART.',
      rows: [
        ('Reset vector', hex(bootRomBase)),
        (
          'First stage loader',
          '${hex(at('river-fsbl'))} (river-fsbl, in place)',
        ),
        ('Main firmware', '${hex(at('river-firmware'))} (river-firmware)'),
        (
          'Boot UART',
          '${hex(_firstDeviceOfType('uart')!.address!)}, 115200 baud',
        ),
      ],
    );
  }

  /// True for `debug-jtag:rcp=true`: add a [RiverCtrlProto] device.
  bool get enableRcp =>
      _firstDeviceOfType('debug-jtag')?.get<bool>('rcp') ?? false;

  /// Base address of the [RiverCtrlProto] device.
  int get rcpAddress =>
      _firstDeviceOfType('debug-jtag')?.get<int?>('rcp-addr') ??
      riverRcpDefaultAddress;

  /// FIFO depth of the [RiverCtrlProto] device (`debug-jtag:rcp-depth=N`).
  /// Null selects the device default for the target.
  int? get rcpDepth => _firstDeviceOfType('debug-jtag')?.get<int?>('rcp-depth');

  /// True for `debug-jtag:resethalt=true`: the debug module takes
  /// resethaltreq and its ndmreset resets hart 0.
  bool get enableResetHalt =>
      _firstDeviceOfType('debug-jtag')?.get<bool>('resethalt') ?? false;

  // --- flash-firmware (derived from a `flash-firmware` device) ---

  /// Built-in firmware program baked into flash (the device `program` param).
  String? get flashFirmware =>
      _firstDeviceOfType('flash-firmware')?.get<String?>('program');

  /// External firmware binary bundled into flash (the device `path` param). Takes
  /// precedence over [flashFirmware].
  String? get flashFirmwarePath =>
      _firstDeviceOfType('flash-firmware')?.get<String?>('path');

  /// Byte offset into the SPI flash where the bundled firmware lives (the
  /// `flash-firmware` device address). Default 1 MiB, clear of the bitstream.
  int get flashFirmwareOffset =>
      _firstDeviceOfType('flash-firmware')?.address ?? 0x100000;

  // --- DDR clock/datapath (derived from the `dram` device) ---

  /// True when a `dram` device is present. A SoC takes one.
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

  /// DDR CK frequency of the `dram` device, from `clockfreq`.
  int? get ddrClockFrequency =>
      _firstDeviceOfType('dram')?.get<int?>('clockfreq');

  /// Frequency of the `mem` clock domain of the SDR SDRAM: the first `sdram`
  /// device that sets `clockfreq`. Null keeps the SDRAM on the system clock.
  int? get sdramClockFrequency {
    for (final d in devices) {
      final hz = d.type == 'sdram' ? d.get<int?>('clockfreq') : null;
      if (hz != null) return hz;
    }
    return null;
  }

  /// The oscillator of the DDR3 clock tree when it is not [oscFrequency]. The
  /// dram device then adds the `ddr_osc` pin. An `oscfreq` equal to
  /// [oscFrequency] is the shared clock.
  int? get ddrOscFrequency {
    final d = _firstDeviceOfType('dram');
    if (d == null || d.derived.contains('oscfreq')) return null;
    final hz = d.get<int>('oscfreq');
    return hz == oscFrequency ? null : hz;
  }

  /// The first `flash` memory region (the SPI NOR XIP window), or null.
  HarborDeviceSpec? get flashRegion => _firstDeviceOfType('flash');

  /// The first `sram` region (the bundled-firmware copy target), or null.
  HarborDeviceSpec? get sramRegion => dfuRamRegion;

  /// The SRAM region the DFU image is downloaded into (= the RAM-sink loadBase
  /// and the maskrom jump target). Picks the first `sram` region.
  HarborDeviceSpec? get dfuRamRegion => _firstDeviceOfType('sram');

  static RiverCoreConfig _fullFive({
    required int hartId,
    required HarborMmuConfig mmu,
    required List<InterruptController> interrupts,
    required HarborClockConfig clock,
    required int resetVector,
    bool aia = false,
  }) => RiverCoreConfigV1.fullPipelined(
    hartId: hartId,
    mmu: mmu,
    interrupts: interrupts,
    clock: clock,
    resetVector: resetVector,
    stages: RiverPipelineStages.five,
    aia: aia,
  );

  static const _coreModels = {
    'rc1-n': RiverCoreConfigV1.nano,
    'rc1-mi': RiverCoreConfigV1.micro,
    'rc1-s': RiverCoreConfigV1.small,
    'rc1-ma': RiverCoreConfigV1.macro,
    // River Core V1 Full: the full ISA with the F/D FPU on the five stage
    // pipeline. This is the core the Delta SoC family carries, so a stock
    // rv64gc/lp64d NixOS runs.
    'rc1-f': _fullFive,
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
  /// register page. Other memories, and a simulation target, have no such
  /// page.
  int usableSize(HarborDeviceSpec m) {
    final size = m.size!;
    if (m.type != 'dram' || effectiveTarget is SimTarget) return size;
    final hasPage =
        m.get<String>('train') == 'runtime' ||
        riverDdr3Board(m.get<String>('part')).config.spd != null;
    return hasPage ? size - HarborDdr3.trainReserve : size;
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
  ///
  /// [bootRomRegion] adds the boot ROM window. The ROM gives one beat for
  /// each request, so its region is io, and it is executable.
  HarborPmaConfig buildPmaConfig({bool bootRomRegion = false}) {
    final regions = <HarborPmaRegion>[
      if (bootRomRegion)
        const HarborPmaRegion(
          start: bootRomBase,
          size: bootRomSize,
          memoryType: HarborPmaMemoryType.io,
          writable: false,
        ),
      for (final m in memories)
        if (m.type == 'flash')
          // The flash controller has a register port, which takes one beat
          // for each request and refuses a burst. A cache line refill is a
          // burst, so the XIP window must not be cacheable.
          HarborPmaRegion(
            start: m.address!,
            size: m.size!,
            memoryType: HarborPmaMemoryType.io,
            writable: false,
          )
        else
          HarborPmaRegion.memory(start: m.address!, size: usableSize(m)),
      for (final m in memories)
        if (usableSize(m) != m.size)
          HarborPmaRegion.io(
            start: m.address! + usableSize(m),
            size: m.size! - usableSize(m),
            accessWidths: mxlen == RiscVMxlen.rv64
                ? const [1, 2, 4, 8]
                : const [1, 2, 4],
          ),
      for (final m in memories)
        if (m.type == 'flash' && m.get<int?>('ctrl') != null)
          // The flash write port, a 4 KiB register window.
          HarborPmaRegion.io(
            start: m.get<int>('ctrl'),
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
          start: d.address!,
          size: d.size ?? 0x1000,
          // An XLEN-matched bus can present any width at a peripheral.
          accessWidths: mxlen == RiscVMxlen.rv64
              ? const [1, 2, 4, 8]
              : const [1, 2, 4],
        ),
      if (_imsicMachineFiles case final m?)
        HarborPmaRegion.io(
          start: m.start,
          size: m.size,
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

  /// True when genip attaches a boot ROM at [bootRomBase] and the core
  /// resets into it.
  bool get hasBootRom =>
      maskromPath != null ||
      bootProgram != null ||
      bootImage != null ||
      usbDfu ||
      flashFirmware != null ||
      flashFirmwarePath != null;

  /// The imsic device. With one, genip connects the IMSIC CSR port of each
  /// core, so each core must have Ssaia.
  HarborDeviceSpec? get imsicDevice => _firstDeviceOfType('imsic');

  /// The machine files of the imsic device, which are outside its range.
  BusAddressRange? get _imsicMachineFiles {
    final d = imsicDevice;
    if (d == null || d.values['machine'] != true) return null;
    final bits = HarborImsic.defaultHartIndexBits(cores.length);
    return BusAddressRange(
      d.get<int>('mbase'),
      1 << (bits + HarborImsic.mStrideBits),
    );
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
    HarborMmuConfig mmuWith(HarborPmaConfig pma) => HarborMmuConfig(
      mxlen: mxlen,
      pagingModes: pagingOn
          ? const [RiscVPagingMode.bare, RiscVPagingMode.sv39]
          : const [RiscVPagingMode.bare],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
      pma: pma,
      hasSupervisorUserMemory: pagingOn,
      hasMakeExecutableReadable: pagingOn,
    );

    final factory = _coreModels[coreModel];
    if (factory == null) {
      throw UnsupportedError('Unknown core model: $coreModel');
    }

    final resetVector = hasBootRom
        ? bootRomBase
        : (memories.isNotEmpty ? memories.first.address! : 0);
    if (revision != null && coreModel != 'rc1-n') {
      throw ArgumentError('--revision needs an rc1-n core, got $coreModel');
    }
    RiverCoreConfig build(HarborMmuConfig mmu) {
      // Use the ECP5 RAM output register for the full core. The five stage
      // decode reads with a latency of 0 or 1 only, so ECP5 keeps one stage.
      if (coreModel == 'rc1-f' &&
          effectiveTarget is FpgaTarget &&
          (effectiveTarget as FpgaTarget).vendor == 'ecp5') {
        return RiverCoreConfigV1.fullPipelined(
          hartId: hartId,
          mmu: mmu,
          interrupts: [],
          clock: clock,
          resetVector: resetVector,
          regfileReadLatency: 2,
          stages: RiverPipelineStages.single,
          aia: imsicDevice != null,
        );
      }
      if (coreModel == 'rc1-f' && imsicDevice != null) {
        return _fullFive(
          hartId: hartId,
          mmu: mmu,
          interrupts: [],
          clock: clock,
          resetVector: resetVector,
          aia: true,
        );
      }
      if (revision != null) {
        return RiverCoreConfigV1.nano(
          hartId: hartId,
          mmu: mmu,
          interrupts: [],
          clock: clock,
          resetVector: resetVector,
          revision: revision!,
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

    final config = build(mmuWith(buildPmaConfig()));
    // An MCU core has no L1 and no trap CSRs, so PMA regions only add the
    // misaligned load unit.
    if (config.type == RiverCoreType.mcu) {
      return build(mmuWith(const HarborPmaConfig()));
    }
    // A BTB core checks the execute attribute of each fetch, so the boot ROM
    // needs an executable region. Only BTB cores built outside the presets
    // reach this.
    if (!config.branchTargetBuffer || !hasBootRom) return config;
    return build(mmuWith(buildPmaConfig(bootRomRegion: true)));
  }

  /// The smallest bus address width that holds each device, and 32 or more.
  /// A core gives an access fault for a physical address above it.
  int get busAddressWidth {
    var top = BigInt.from(bootRomBase + bootRomSize);
    for (final d in devices) {
      // The address of a flash-firmware device is an offset in the flash.
      if (d.address == null || d.type == 'flash-firmware') continue;
      final end = BigInt.from(d.address!) + BigInt.from(d.size ?? 0x1000);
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
          noFsm: explicit.noFsm,
          speedGrade: explicit.speedGrade ?? b.speedGrade,
          clockNPortName: b.clockNPortName,
          vivado: b.vendor == HarborFpgaVendor.vivado,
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
      vivado: b.vendor == HarborFpgaVendor.vivado,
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
  /// connector's `cs`/`mosi`/`miso`/`sck` sites. The spi device gives the
  /// `<device>_<role>` pads, and the device set checks the interface.
  List<PinAssignment> get _ifacePins {
    final out = <PinAssignment>[];
    for (final dev in devices) {
      final ifaceName = dev.values['iface'] as String?;
      final conn = ifaceName == null ? null : board?.interfaces[ifaceName];
      if (conn == null) continue;
      _spiIfaceRoleToPort.forEach((role, port) {
        out.add(
          PinAssignment(
            externalName: '${dev.name}_$role',
            deviceName: dev.name,
            portName: port,
            fpgaPin: conn[role]!,
          ),
        );
      });
    }
    return out;
  }

  /// The DDR pad table of the `dram` device, or null.
  DdrBoard? get _ddrPads {
    final d = _firstDeviceOfType('dram');
    return d == null ? null : DdrBoard.byName[d.get<String>('part')];
  }

  /// The flash pad table of the board, when a `flash` device is present.
  FlashBoard? get _flashPads =>
      flashRegion == null ? null : FlashBoard.byName[board?.preset];

  Map<String, String> get fpgaPinMap => {
    for (final p in effectivePins) p.externalName: p.fpgaPin,
    // The dram part and the board flash bring their whole pad constraint
    // table. HarborDdr3's controller/PHY stack always programs the DRAM DLL
    // on (Ddr3ModeRegisters hardcodes DLL_EN, no CK-dependent branch), so DQS
    // is always the true-differential SSTL135D_I pad ([DdrBoard.pinsFor]'s
    // `dllOn: true` shape. nextpnr derives the _n complement itself).
    ...?_ddrPads?.pinsFor(dllOn: true),
    ...?_ddrPads?.vccioPins,
    ...?_ddrPads?.gndPins,
    ...?_flashPads?.pins,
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
    pads: effectiveTarget is AsicTarget && pads.isNotEmpty
        ? RiverPadTable.parse(pads, ioPairSignals: padIoPairSignals)
        : null,
    fabSlot: effectiveTarget is AsicTarget ? fabSlot : null,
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
    final soc = await _buildSoCForCores();
    checkPadTable([
      ...soc.inputs.keys,
      ...soc.outputs.keys,
      ...soc.inOuts.keys,
    ]);
    return soc;
  }

  /// Throws when the pad table of an ASIC target does not match the top ports.
  void checkPadTable(Iterable<String> topPorts) {
    if (effectiveTarget is! AsicTarget || pads.isEmpty) return;
    final issues = RiverPadTable.parse(pads).checkTop(topPorts);
    if (issues.isNotEmpty) {
      throw StateError('Pad table: ${issues.join('. ')}');
    }
  }

  Future<HarborSoC> _buildSoCForCores() async {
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

  /// Local reset flops exist on simulation, ECP5, openXC7 and Vivado targets.
  static bool _hasLocalResetFlops(HarborDeviceTarget? t) =>
      t == null ||
      t is HarborSimTarget ||
      (t is HarborFpgaTarget &&
          (t.vendor == HarborFpgaVendor.ecp5 ||
              t.vendor == HarborFpgaVendor.openXc7 ||
              t.vendor == HarborFpgaVendor.vivado));

  Future<HarborSoC> _buildSoC({
    ({int idWidth, HarborAxi4Exclusive? exclusive})? memoryShape,
    bool probe = false,
  }) async {
    _validateClocks();
    // Single-oscillator Xilinx DDR3 (e.g. the Arty S7, one 100 MHz R2 osc): a
    // second PLL on the raw clock pin cannot share the pin's one dedicated
    // clock-capable route on openXC7. Harbor buffers the oscillator once and
    // feeds separate core and DDR PLLs from that shared buffer. A separate
    // `ddr_osc` pin has no contention and keeps its own core clock generation.
    // ECP5 has no such restriction
    // (nextpnr-ecp5 lets two EHXPLLL instances share one input pad), so the
    // ECP5 DDR tree never shares the core clock this way.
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
    final dram = _firstDeviceOfType('dram');
    final xilinxDdr3Tree = useDdr3TreeCoreClk
        ? XilinxDdr3TreeSpec(
            sourceHz: oscFrequency,
            ddrCkHz: ddrClockFrequency ?? 333333333,
            coreClkHz: clockFrequency,
            dqsPhaseDeg: 180.0,
            ddrGearRatio: dram!.get<int>('ctrlgear'),
            alignedDqClkDiv:
                riverDdr3Board(
                  dram.get<String>('part'),
                ).xilinx?.alignedDqClkDiv ??
                false,
          )
        : null;
    // The River dram wrapper resets the DDR3 on the controller clock of the
    // tree. This is its real rate, as buildXilinxDdr3ClockTree makes it.
    final ddrControllerHz = switch (xilinxDdr3Tree) {
      final t? when riverSpdShareDram(devices) != null =>
        switch (solveDdr3ClockTree(
          t.sourceHz,
          t.ddrCkHz,
          t.idelayRefHz,
          ddrGearRatio: t.ddrGearRatio,
        )) {
          final s? => (s.vco / (s.ctrlDivide * t.ddrGearRatio)).round(),
          null => null,
        },
      _ => null,
    };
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
    if (enableRcp && target is HarborAsicTarget && revision == null) {
      throw ArgumentError(
        'debug-jtag:rcp=true on an ASIC target needs --revision, else the '
        'GDS has no CHIPID word',
      );
    }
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

    final hasDmaChannel = riverHasDmaChannel(mmioDevices);
    final multiCore = coreConfigs.length > 1;

    final soc = HarborSoC(
      name: name,
      displayName: displayName,
      model: displayName,
      manufacturer: 'Lilith Semiconductor',
      compatible: 'lilith,${name.replaceAll('_', '-')}',
      fabricKind: fabricKind,
      // Exclusive access needs one fabric, also with a DMA channel.
      fabricTopology: multiCore && hasDmaChannel
          ? HarborFabricTopology.crossbar
          : null,
      fabricClockDomain: 'bus',
      localResetDomains: _hasLocalResetFlops(target) ? const {'bus'} : const {},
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
              flags: cores[e.$1] == 'rc1-f'
                  ? const ['lilith,store-bus-error-irq']
                  : const [],
              hartId: e.$2.hartId,
              resetVector: e.$2.resetVector,
              isa: e.$2.isa.dtIsaString,
              isaBase: e.$2.isa.dtIsaBase,
              isaExtensions: e.$2.isa.dtIsaExtensions,
              clockFrequency: clockFrequency,
              // The CLINT adds one to mtime for each cycle of its own clock.
              timebaseFrequency: timebaseFrequency,
              mmu: e.$2.mmu.hasPaging ? 'riscv,sv39' : null,
              icache: _cpuCache(e.$2.l1cache?.i),
              dcache: _cpuCache(e.$2.l1cache?.d),
              // The bus master of the hart in the manual. With more than one
              // core, each core has its own port on the snoop stage.
              master: multiCore ? 'snoop.core${e.$1}_down' : 'river_core',
            ),
          )
          .toList(),
      target: target,
      xilinxDdr3Tree: xilinxDdr3Tree,
      clocks: [
        // System/bus domain: PLL from the osc down to the core clock. This is
        // [defaultClock], so every master/peripheral lands here by default.
        // The dram device builds its own DDR tree, so `sys` is always its own
        // standalone domain here. The single-osc Xilinx case shares the DDR
        // MMCM's spare CLKOUT (providedByDdr3Tree) instead of a second
        // contending MMCM on the same pin.
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(clockFrequency),
          sourceFrequency: oscFrequency,
          source: useDdr3TreeCoreClk
              ? HarborClockSource.ddr3Core
              : HarborClockSource.pll,
        ),
        // The ddr_clk of the DDR3 tree, for a DDR3 reset synchronized to it.
        if (ddrControllerHz != null)
          HarborClockConfig(
            name: 'ddr',
            rate: HarborFixedClockRate(ddrControllerHz),
            sourceFrequency: oscFrequency,
            source: HarborClockSource.ddr3Controller,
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
        if (_hasMemClock(target))
          HarborClockConfig(
            name: 'mem',
            rate: HarborFixedClockRate(sdramClockFrequency!),
            sourceFrequency: oscFrequency,
          ),
        // The ethernet TX clock gets its own PLL.
        if (hasEthernet)
          HarborClockConfig(
            name: 'eth_tx',
            rate: const HarborFixedClockRate(ethTxClockHz),
            sourceFrequency: oscFrequency,
          ),
        if (_needsEthRef)
          HarborClockConfig(
            name: 'eth_ref',
            rate: const HarborFixedClockRate(ethRefClockHz),
            sourceFrequency: oscFrequency,
          ),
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
      final frequency = domainName == 'bus' ? fabricHz : clockFrequency;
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

    // With an imsic device, each core connects its IMSIC CSR port to its
    // hart of the IMSIC. Without one, genip ties the port off.
    final imsicSpec = imsicDevice;
    if (imsicSpec != null) {
      final name = imsicSpec.name;
      if (imsicSpec.get<String>('ports') != 'internal' ||
          !imsicSpec.get<bool>('same-clock')) {
        throw ArgumentError(
          'Device "$name": genip connects each core to the IMSIC in the SoC, '
          'so the device needs ports=internal and same-clock=true.',
        );
      }
      if (clocks.containsKey('fabric')) {
        throw ArgumentError(
          'Device "$name": the IMSIC CSR port has no crossing between the core '
          'clock and the fabric clock. Give the core and the bus one source.',
        );
      }
      for (final (i, c) in coreConfigs.indexed) {
        if (!c.hasSsaia) {
          throw ArgumentError(
            'Device "$name": core ${cores[i]} has no Ssaia, so it cannot '
            'connect to the IMSIC. Use an rc1-f core.',
          );
        }
      }
    }
    final aplicSpec = _firstDeviceOfType('aplic');
    if (aplicSpec != null && aplicSpec.get<String>('mode') != 'msi') {
      throw ArgumentError(
        'Device "${aplicSpec.name}": genip connects an APLIC in MSI mode '
        'only. Use mode=msi and an imsic device.',
      );
    }
    final imsicPorts = <int, RiverImsicCsrInterface>{};

    // The CLINT (if present) drives each hart's machine timer/software interrupt
    // lines. The core is built before the peripherals, so make a net per hart
    // now, feed it to the core, and connect the CLINT output to it after the
    // devices are added below.
    final hasClint = mmioDevices.any((d) => d.type == 'clint');
    final coreTimerNets = <Logic>[];
    final coreSwNets = <Logic>[];
    final coreTimeNets = <Logic>[];

    // The PLIC (if present) drives each hart's machine EXTERNAL interrupt line
    // (mip.MEIP). Same shape as the CLINT nets above: make a net per hart now,
    // feed it to the core, and connect the PLIC `ext_irq_<hart>` output to it
    // after the devices are added below. Without this the core has no external
    // interrupt input at all, so a device interrupt can never reach software.
    final hasPlic = mmioDevices.any((d) => d.type == 'plic');
    final coreExtNets = <Logic>[];
    // The supervisor-external counterpart (mip.SEIP), one per hart that has the
    // S extension. An S-mode OS claims from its OWN PLIC context, so this is a
    // second line and not a copy of the machine one.
    final coreSeiNets = <int, Logic>{};

    // A DMA master writes main memory behind the core, so the data cache of
    // the core needs a snoop. The core is built first, so these nets carry
    // the line invalidates to it from the stage built with the devices.
    final hasDmaMaster = mmioDevices.any(_isDmaMaster);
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
        debugReset: coreDebug && enableResetHalt,
        srcIrqs: extNet == null ? const {} : {'extPending': extNet},
        supervisorExternalPending: seiNet,
        timerPending: timerNet,
        swPending: swNet,
        timeIn: timeNet,
        // Without an IMSIC the *ireg and *topei accesses trap.
        imsic: !coreConfig.hasSsaia
            ? null
            : imsicSpec == null
            ? RiverImsicCsrInterface.tiedOff(coreConfig.mxlen.size)
            : imsicPorts[coreConfig.hartId] = RiverImsicCsrInterface(
                coreConfig.mxlen.size,
              ),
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
        // with the devices.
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
      final romBin = withBuildVersion(bootBin, buildVersion, path: buildPath);
      soc.addPeripheral(
        HarborMaskRom(
          fabricKind: fabricKind,
          baseAddress: primaryConfig.resetVector,
          initialData: _padToPowerOfTwo(
            _bytesToWords(romBin, busConfig.dataWidth ~/ 8),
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
      final romBin = withBuildVersion(
        maskromBin,
        buildVersion,
        path: buildPath,
      );
      soc.addPeripheral(
        HarborMaskRom(
          fabricKind: fabricKind,
          baseAddress: primaryConfig.resetVector,
          initialData: _padToPowerOfTwo(
            _bytesToWords(romBin, busConfig.dataWidth ~/ 8),
            busConfig.dataWidth ~/ 8,
          ),
          dataWidth: busConfig.dataWidth,
          busAddressWidth: busConfig.addressWidth,
          busDataWidth: busConfig.dataWidth,
        ),
      );
    }

    // With a core that has a snoop port, each DMA master goes through a snoop
    // stage first, and the stage is the master on the fabric. With more than
    // one core, the bus of each core also goes through the stage, to the data
    // caches of the other cores. The stage is built in [stageMasters], and it
    // is wired after the devices are in the SoC.
    final snoopWindow = [
      for (final m in memories)
        if (m.type == 'dram' || m.type == 'sdram')
          BusAddressRange(m.address!, m.size!),
    ].nonEmptyOrNull;
    RiverSnoopStage? snoopStage;
    var dmaMasters = <(HarborDeviceSpec, HarborDeviceMaster)>[];
    List<HarborDeviceMaster> stageMasters(
      List<(HarborDeviceSpec, HarborDeviceMaster)> masters,
    ) {
      dmaMasters = masters;
      final dmaPorts = {
        for (final (spec, m) in masters)
          spec.name: m.module.interface(m.busInterfaceName).interface,
      };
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
        final stage = RiverSnoopStage(
          ports: {
            for (final (i, core) in snoopCores.indexed)
              'core$i': core.interface('dataBus').interface,
            ...dmaPorts,
          },
          targets: {
            for (var i = 0; i < snoopCores.length; i++)
              'core$i': everyCore.difference({i}),
            for (final (spec, _) in masters) spec.name: everyCore,
          },
          targetCount: snoopCores.length,
          lineSize: lineSizes.single,
          addressWidth: busConfig.addressWidth,
          writeWindow: snoopWindow,
        );
        snoopStage = stage;
        // The core masters join before the DMA masters.
        for (var i = 0; i < snoopCores.length; i++) {
          // Each core uses ID 0 for its exclusive accesses.
          soc.addMaster(
            stage,
            busInterfaceName: 'core${i}_down',
            clockDomainName: 'core',
            exclusiveIds: 1,
          );
        }
      } else if (snoopCores.isNotEmpty && masters.isNotEmpty) {
        snoopStage = RiverDmaSnoopStage(
          ports: dmaPorts,
          lineSize: snoopCores.single.config.l1cache!.d!.lineSize,
          addressWidth: busConfig.addressWidth,
          writeWindow: snoopWindow,
        );
      }
      final stage = snoopStage;
      return [
        for (final (spec, m) in masters)
          stage == null
              ? m
              : m.withModule(stage, busInterfaceName: '${spec.name}_down'),
      ];
    }

    riverDeviceSet().apply(
      soc,
      devices,
      _deviceContext(
        target: target,
        busConfig: busConfig,
        interruptContexts: interruptContexts.length,
        memoryShape: memoryShape,
      ),
      masterStage: stageMasters,
    );
    for (final p in soc.peripherals) {
      if (riverIsImsic(p) && !(p is HarborImsic && imsicSpec != null)) {
        throw _imsicTiedOff(p.name);
      }
    }
    for (final hart in soc.imsicHarts) {
      final port = imsicPorts[hart.hart];
      if (port == null) {
        hart.tieOff();
      } else {
        _connectImsicHart(hart, port);
      }
    }
    final peripheralsByName = {for (final p in soc.peripherals) p.name: p};

    // ROHD connects the stage only when both ends are in the SoC, so this
    // runs after the devices are added.
    final stage = snoopStage;
    if (stage is RiverDmaSnoopStage) {
      final snoopCore = snoopCores.single;
      final nets = invalNets.single!;
      nets.valid <= stage.output('inval_valid');
      nets.addr <= stage.output('inval_addr');
      nets.hold <= stage.output('inval_hold');
      stage.input('inval_busy').srcConnection! <=
          snoopCore.output('inval_busy');
      stage.input('fill_line').srcConnection! <= snoopCore.output('fill_line');
    } else if (stage != null) {
      for (final (i, core) in snoopCores.indexed) {
        connectInterfaces(
          core.interface('dataBus'),
          stage.interface('core${i}_up'),
        );
        final nets = invalNets[i]!;
        nets.valid <= stage.output('inval_valid_$i');
        nets.addr <= stage.output('inval_addr_$i');
        nets.hold <= stage.output('inval_hold_$i');
        stage.input('inval_busy_$i').srcConnection! <=
            core.output('inval_busy');
        stage.input('fill_line_$i').srcConnection! <= core.output('fill_line');
      }
    }
    if (stage != null) {
      for (final (spec, m) in dmaMasters) {
        connectInterfaces(
          m.module.interface(m.busInterfaceName),
          stage.interface('${spec.name}_up'),
        );
      }
    }

    // Wire the CLINT's per-hart timer_irq/sw_irq outputs into each core's
    // machine timer/software interrupt-pending lines (mip.MTIP / mip.MSIP), the
    // same output-drives-input idiom the debug subsystem uses below. Without
    // this the CLINT outputs dangle and a Linux/SBI timer never fires.
    if (hasClint && coreTimerNets.isNotEmpty) {
      final clintDev = mmioDevices.firstWhere((d) => d.type == 'clint');
      final clint = peripheralsByName[clintDev.name]!;
      final clintDomain =
          clintDev.clock ?? (clocks.containsKey('fabric') ? 'fabric' : 'sys');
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

    // Expose peripheral pins referenced by --pin flags (and the board catalog).
    // A device that already gives the pad, as the uart gives `<name>_tx`,
    // needs no second port.
    for (final pin in effectivePins) {
      if (!pin.isDevicePin) continue;
      final n = pin.externalName;
      if (soc.inputs.containsKey(n) ||
          soc.outputs.containsKey(n) ||
          soc.inOuts.containsKey(n)) {
        continue;
      }
      final peri = peripheralsByName[pin.deviceName];
      if (peri == null) {
        throw ArgumentError(
          'Pin "${pin.externalName}": unknown device "${pin.deviceName}"',
        );
      }
      soc.exposePin(peri, pin.portName, externalName: pin.externalName);
    }

    // Build the fabric. When a DMA-capable device placed a master on the 'dma'
    // channel, keep that channel separate: it reaches only memory (dram) and
    // converges with the primary channel at an arbiter in front of DRAM. This
    // lifts the DMA's wide master off the primary crossbar (delta xc7s50
    // congestion relief) and is the Linux-throughput topology. Without a DMA
    // channel this is byte-identical to the historic single fabric.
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

      // With an APLIC the IMSIC drives the core lines through its CSR port.
      if (aplicSpec != null) {
        _connectInterruptSources(soc, HarborInterruptRouting.forSoC(soc)!);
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
        for (final m in memories)
          if (m.type == 'dram' || m.type == 'sdram') m.name,
      };
      if (dmaSlaves.isEmpty) {
        dmaSlaves = {
          for (final m in memories)
            if (m.type == 'sram' || m.type == 'psram') m.name,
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
          // A slave that is not a peripheral, such as the geyser pulse
          // engine, is a submodule.
          'primary': {
            for (final p in soc.peripherals) p.name,
            for (final m in soc.subModules) m.name,
          },
          'dma': dmaSlaves,
        },
      );
    }

    if (usbDfu && usbDfuMode == UsbDfuMode.hardware) {
      _integrateUsbDfu(soc, busConfig, target);
    } else if (usbDfu && usbDfuMode == UsbDfuMode.software) {
      _integrateUsbDfuSoftware(soc, busConfig, target);
    }
    final dbg = enableDebug
        ? _integrateDebugJtag(soc, busConfig, debugCore!, target)
        : null;
    if (rcpResetRequest != null) {
      _integrateRcp(
        soc,
        busConfig,
        target,
        rcpResetRequest,
        jtag: _rcpOnDebugTap(target) ? dbg : null,
        chipId: revision == null ? null : coreConfigs.first.impId,
      );
    }
    soc.addDocSection(_processorSection(coreConfigs));
    if (_bootFlowSection() case final flow?) soc.addDocSection(flow);
    if (probe) return soc;
    finishFabric();

    return soc;
  }

  /// The processor chapter of the manual: the core, its caches and the
  /// target that the build is for.
  HarborDocSection _processorSection(List<RiverCoreConfig> configs) {
    final c = configs.first;
    String cache(HarborCacheConfig? k, String policy) => k == null
        ? 'none'
        : '${k.size ~/ 1024} KiB, direct mapped, ${k.lineSize}-byte lines'
              '$policy';
    final t = effectiveTarget;
    final toolchain = switch (t) {
      FpgaTarget(vivado: true) => 'Vivado',
      FpgaTarget(vendor: 'spartan7') => 'openXC7 (yosys and nextpnr)',
      FpgaTarget() => 'yosys and nextpnr',
      AsicTarget() => 'OpenROAD',
      _ => 'simulation',
    };
    final part = switch (t) {
      FpgaTarget(:final device, :final package, :final speedGrade) =>
        '$device $package${speedGrade == null ? '' : ' speed grade $speedGrade'}',
      AsicTarget(:final pdk, :final variant) => '$pdk $variant',
      _ => 'none',
    };
    final modes = [
      'machine',
      if (c.hasSupervisor) 'supervisor',
      if (c.hasUser) 'user',
    ];
    return HarborDocSection(
      title: 'Processor',
      text:
          'The ${coreDisplayName(cores.first)} core runs at '
          '${clockFrequency / 1e6} MHz. The table gives the configuration that '
          'this manual describes.',
      rows: [
        ('Core', coreDisplayName(cores.first)),
        ('Harts', '${configs.length}'),
        ('ISA', c.isa.dtIsaString),
        ('mimpid', '0x${c.impId.toRadixString(16)}'),
        ('Pipeline', '${c.pipelineStages.name} stage, in order'),
        ('Privilege modes', modes.join(', ')),
        ('Paging', c.mmu.hasPaging ? 'Sv39' : 'none'),
        ('Performance counters', '${c.hpmCounters}'),
        ('L1 instruction cache', cache(c.l1cache?.i, '')),
        (
          'L1 data cache',
          cache(c.l1cache?.d, ', write-through, no write allocate'),
        ),
        ('Core clock', '${clockFrequency / 1e6} MHz'),
        ('Target', part),
        if (boardName != null) ('Board', boardName!),
        ('Toolchain', toolchain),
      ],
    );
  }

  /// The device tree geometry of an L1 cache, or null with no cache.
  static HarborCpuCache? _cpuCache(HarborCacheConfig? c) => c == null
      ? null
      : HarborCpuCache(size: c.size, lineSize: c.lineSize, sets: c.sets);

  /// True when the SDR SDRAM runs on its own `mem` clock domain.
  bool _hasMemClock(HarborDeviceTarget? target) =>
      sdramClockFrequency != null && target is HarborFpgaTarget;

  /// The SoC facts that the devices read. Each clock domain of the SoC is
  /// in the clocks. The DMA masters must reach main memory.
  HarborDeviceContext _deviceContext({
    required HarborDeviceTarget? target,
    required WishboneConfig busConfig,
    required int interruptContexts,
    ({int idWidth, HarborAxi4Exclusive? exclusive})? memoryShape,
  }) {
    var mainMemory = [
      for (final m in memories)
        if (m.type == 'dram' || m.type == 'sdram')
          BusAddressRange(m.address!, usableSize(m)),
    ];
    if (mainMemory.isEmpty) {
      mainMemory = [
        for (final m in memories)
          if (m.type == 'sram' || m.type == 'psram')
            BusAddressRange(m.address!, m.size!),
      ];
    }
    return HarborDeviceContext.fromValues(
      board: board,
      target: target,
      fabricHz: fabricHz,
      clocks: {
        'core': clockFrequency,
        'bus': fabricHz,
        ...clocks,
        if (usbDfu) 'usb': oscFrequency,
        if (_hasMemClock(target)) 'mem': sdramClockFrequency!,
        if (hasEthernet) 'eth_tx': ethTxClockHz,
        if (_needsEthRef) 'eth_ref': ethRefClockHz,
      },
      oscillatorHz: oscFrequency,
      fabric: fabricKind,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
      hartCount: cores.length,
      interruptContexts: interruptContexts,
      memoryIdWidth: memoryShape?.idWidth ?? 1,
      memoryExclusive: memoryShape?.exclusive,
      // On a Wishbone DDR SoC the DRAM CDC bridge wedges on back-to-back
      // held-CYC transactions, so the ADMA drops CYC after every beat. The
      // AXI4 path to the DDR3 port takes bursts.
      dmaBurstBeats: fabricKind != HarborFabricKind.axi4 && hasDdrDevice
          ? 1
          : 16,
      dmaTargetRanges: mainMemory.isEmpty ? null : mainMemory,
    );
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

  /// Connects each interrupt source to the interrupt controller. A source on
  /// a clock other than the fabric clock goes through a synchroniser.
  void _connectInterruptSources(HarborSoC soc, HarborInterruptRouting routing) {
    final crossed = {
      for (final dev in mmioDevices)
        if (clockDomainOf(dev) != null) dev.name,
    };
    final BridgeModule? controller = routing.plic ?? routing.aplic;
    final count = routing.plic?.sources ?? routing.aplic?.sources ?? 0;
    if (crossed.isEmpty || controller == null) {
      routing.connectSoCSources(soc);
      return;
    }
    final sources = <int, BridgeModule>{};
    soc.interruptAssignments().forEach((module, index) {
      if (index < 1 || index >= count) {
        throw StateError(
          'Interrupt source $index of ${module.name} is not in the range of '
          'the controller, 1 to ${count - 1}',
        );
      }
      sources[index] = module;
    });
    for (var i = 0; i < count; i++) {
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
      controller.input('src_irq_$i').srcConnection! <= line;
    }
  }

  /// Wire the JTAG debug subsystem as a second fabric master: connect its
  /// core-facing control ports to the [core]'s `withDebug` ports and expose the
  /// JTAG pins as top-level SoC pads on a simulation or ASIC target. An FPGA
  /// target uses its config JTAG and has no JTAG pads.
  RiverDebugSubsystem _integrateDebugJtag(
    HarborSoC soc,
    WishboneConfig busConfig,
    RiverCore core,
    HarborDeviceTarget? target,
  ) {
    if (enableResetHalt && clocks.containsKey('fabric')) {
      throw ArgumentError(
        'debug-jtag:resethalt=true needs the core and the bus on one clock',
      );
    }
    final xlen = busConfig.dataWidth;
    final dbg = RiverDebugSubsystem(
      busConfig,
      xlen: xlen,
      fabricKind: fabricKind,
      target: target,
      regError: core.tryOutput('debug_reg_error') != null,
      rcpChain: enableRcp && _rcpOnDebugTap(target),
      resetHaltReq: enableResetHalt,
    );
    // A SoC reset request or a soft reset does not reset the TAP, the DM or
    // the SBA port. An SBA access that it cuts ends with sberror 7.
    soc.addMaster(
      dbg,
      busInterfaceName: 'bus',
      resetSource: HarborMasterResetSource.hard,
    );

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

    // An ASIC has four JTAG pads and no TRST.
    if (target is HarborAsicTarget) {
      for (final pin in const [
        'jtag_tck',
        'jtag_tms',
        'jtag_tdi',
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
    if (core.tryOutput('debug_reg_error') case final e?) {
      dbg.input('reg_error').srcConnection! <= e;
    }
    if (enableResetHalt) {
      core.input('debug_reset').srcConnection! <= dbg.output('ndmreset');
      dbg.input('hart_in_reset').srcConnection! <=
          core.output('debug_in_reset');
    }

    // An FPGA target has no JTAG pads: the TAP comes off the config JTAG
    // (ECP5 JTAGG or Xilinx BSCANE2) and OpenOCD uses `riscv use_bscan_tunnel`.
    return dbg;
  }

  /// True when the RCP chain rides the debug TAP: the ASIC TAP or the ECP5
  /// JTAGG ER2. A Xilinx target gives the RCP its own BSCANE2.
  static bool _rcpOnDebugTap(HarborDeviceTarget? target) =>
      target is HarborAsicTarget ||
      (target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5);

  /// Adds the [RiverCtrlProto] device on the bus clock. Its `reset_req`
  /// drives [resetRequest], the reset request of the SoC.
  void _integrateRcp(
    HarborSoC soc,
    WishboneConfig busConfig,
    HarborDeviceTarget? target,
    Logic resetRequest, {
    RiverDebugSubsystem? jtag,
    int? chipId,
  }) {
    final rcp = RiverCtrlProto(
      baseAddress: rcpAddress,
      socName: displayName,
      coreType: switch (cores.first) {
        'rc1-f' => 1,
        'rc1-ma' => 2,
        _ => 0,
      },
      hartCount: cores.length,
      fabricKind: fabricKind,
      busAddressWidth: busConfig.addressWidth,
      busDataWidth: busConfig.dataWidth,
      chipId: chipId,
      fifoDepth: rcpDepth,
      jtagIr: jtag?.rcpChainIr,
      target: target,
    );
    addRiverCtrlProto(soc, rcp, resetRequest, jtag: jtag);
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
      loadBase: ram.address!,
      regionBytes: ram.size!,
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
          flashSource: flash.address! + flashFirmwareOffset,
          copyDest: sram.address!,
          // Round up to a word so the maskrom's word copy covers the tail byte.
          copySize: (firmware.length + 3) & ~3,
          stackTop: sram.address! + sram.size!,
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
        flashSource: firstMem?.address! ?? 0,
        copyDest: firstMem?.address! ?? 0,
        copySize: 4,
        stackTop: (stackMem?.address! ?? 0) + (stackMem?.size! ?? 0x1000),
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
          uartBase: uart.address!,
          flashBase: flash.address!,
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
    // The flash boot program needs no uart and no RAM.
    if (bootProgram == 'flashboot') {
      final flash = flashRegion;
      if (flash == null) {
        throw StateError('flashboot boot program needs a flash region');
      }
      final program = RiverFlashBoot(
        isa: coreConfig.isa,
        flashBase: flash.address!,
        flashSize: flash.size!,
      );
      await program.build();
      return Uint8List.fromList(program.generateBinary());
    }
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
          uartBase: uart.address!,
          ramBase: ram.address!,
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
          uartBase: uart.address!,
          romBase: coreConfig.resetVector,
          clockHz: uartClockFrequency,
        );
      case 'monitor':
        program = RiverSerialMonitor(
          isa: coreConfig.isa,
          uartBase: uart.address!,
          ramBase: ram.address!,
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
          uartBase: uart.address!,
          dramBase: dram.address!,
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
          uartBase: uart.address!,
          dramBase: dram.address!,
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
        // stub when none is given. RiverDramExec copies to dram.address! and jalrs
        // there, so the payload must be linked at dram.address!.
        final List<int> dxBytes;
        if (flashFirmwarePath != null) {
          dxBytes = await File(flashFirmwarePath!).readAsBytes();
        } else {
          final dxStub = RiverHelloWorld(
            isa: coreConfig.isa,
            uartBase: uart.address!,
            ramBase: dram.address! + 0x10000,
            clockHz: uartClockFrequency,
            message: 'DRAM EXEC OK\r\n',
            loop: true,
          );
          await dxStub.build();
          dxBytes = dxStub.generateBinary();
        }
        program = RiverDramExec(
          isa: coreConfig.isa,
          uartBase: uart.address!,
          dramBase: dram.address!,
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
          uartBase: uart.address!,
        );
        await dpStub.build();
        program = RiverDramExec(
          isa: coreConfig.isa,
          uartBase: uart.address!,
          dramBase: dram.address!,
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
          uartBase: uart.address!,
          dramBase: dram.address!,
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
          uartBase: uart.address!,
          dramBase: dram.address!,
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
          uartBase: uart.address!,
          flashBase: flash.address!,
          clockHz: uartClockFrequency,
          regions: [
            HexdumpRegion(
              base: flash.address!,
              length: 512,
              header: 'FLASH @0:',
            ),
            HexdumpRegion(
              base: flash.address! + 0x100000,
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
          uartBase: uart.address!,
          flashBase: flash.address!,
          clockHz: uartClockFrequency,
        );
        await fw.build();
        final firmware = fw.generateBinary();
        program = RiverBundleSelfTest(
          isa: coreConfig.isa,
          uartBase: uart.address!,
          flashSource: flash.address! + flashFirmwareOffset,
          copyDest: sram.address!,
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
        // Harbor writes the DT partitions from the same layout and target.
        final fsblOffset = harborFlashLayout(
          buildTarget(),
          flash.size!,
          null,
        ).singleWhere((p) => p.label == 'river-fsbl').offset;
        final stackMem = memories.firstWhere(
          (m) => m.type != 'flash',
          orElse: () => flash,
        );
        final banner = bootBanner(['Jumping to FSBL in flash...']);
        program = RiverMaskrom(
          RiverMaskromConfig(
            isa: coreConfig.isa,
            resetVector: coreConfig.resetVector,
            flashSource: flash.address! + fsblOffset,
            copyDest: flash.address! + fsblOffset, // jump target = FSBL entry
            copySize: 256, // warmup read window
            stackTop: stackMem.address! + stackMem.size!,
            bootMode: RiverBootMode.xipLaunch,
            bootMessage: banner,
            uartBase: uart.address!,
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

  /// The boot ROM banner: "River maskrom (RC1.f, Delta V1)", the build
  /// version, the store path when there is one, then [steps], one line each.
  /// The core id "rc1-f" reads as "RC1.f" and the SoC name "delta_v1" as
  /// "Delta V1".
  String bootBanner(List<String> steps) {
    final coreParts = cores.first.split('-');
    final coreName = [
      coreParts.first.toUpperCase(),
      ...coreParts.skip(1),
    ].join('.');
    final socDisplay = name
        .split('_')
        .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
    return [
      'River maskrom ($coreName, $socDisplay)',
      'Version: $buildVersion',
      if (buildPath.isNotEmpty) 'Path: $buildPath',
      ...steps,
    ].map((l) => '$l\r\n').join();
  }

  /// The magic in front of the build version record.
  static const buildVersionMagic = 'RIVERVER';

  /// Gives [image] with the build version record after it, on an 8 byte
  /// boundary: [buildVersionMagic], then [version] and [path], each as a
  /// length byte, the ASCII text and a zero byte, padded to 8 bytes. An empty
  /// [path] has length 0. A reader finds the record by its magic.
  static Uint8List withBuildVersion(
    Uint8List image,
    String version, {
    String path = '',
  }) {
    final out = BytesBuilder()
      ..add(image)
      ..add(List.filled(-image.length % 8, 0))
      ..add(ascii.encode(buildVersionMagic));
    for (final (name, value) in [('version', version), ('path', path)]) {
      final text = ascii.encode(value);
      if (text.length > 255) {
        throw ArgumentError.value(value, name, 'is longer than 255 bytes');
      }
      out
        ..addByte(text.length)
        ..add(text)
        ..addByte(0);
    }
    out.add(List.filled(-out.length % 8, 0));
    return out.toBytes();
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
