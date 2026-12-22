import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// The DMA snoop of a SoC: one [HarborDmaSnoop] stage on the bus of each DMA
/// master, between the master and the fabric.
///
/// For each name in `ports` the module has the interfaces `<name>_up` for
/// the master and `<name>_down` for the fabric. The outputs `inval_valid`,
/// `inval_addr` and `inval_hold` go to the data cache of the core, and the
/// inputs `inval_busy` and `fill_line` come from it. The module must run on
/// the clock of the core.
class RiverDmaSnoopStage extends BridgeModule {
  /// Line size of the data cache in bytes.
  final int lineSize;

  /// Adds one stage for each entry of [ports], which gives the bus interface
  /// of a DMA master by name. More than one stage needs a merge, and the
  /// merge has rules for the line size and the beat rate of its sources.
  ///
  /// [writeWindow] is the memory that the masters normally write. With it an
  /// AXI4 stage compares only the address bits that differ in that memory.
  RiverDmaSnoopStage({
    required Map<String, PairInterface> ports,
    required this.lineSize,
    required int addressWidth,
    List<BusAddressRange>? writeWindow,
    super.name = 'dma_snoop',
  }) : super('RiverDmaSnoopStage') {
    if (ports.isEmpty) throw ArgumentError('no DMA master to snoop');
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('inval_busy', PortDirection.input);
    createPort('fill_line', PortDirection.input, width: addressWidth);
    final clk = input('clk');
    final reset = input('reset');

    final taps = <HarborDmaSnoop>[];
    for (final MapEntry(key: port, value: bus) in ports.entries) {
      T side<T extends PairInterface>(T intf, String suffix, PairRole role) =>
          addInterface(
            intf,
            name: '$port$suffix',
            role: role,
          ).internalInterface!;
      final tapName = '${port}_tap';
      taps.add(switch (bus) {
        final Axi4Interface b => HarborDmaSnoop.axi4(
          clk,
          reset,
          master: side(b.clone(), '_up', PairRole.consumer),
          slave: side(b.clone(), '_down', PairRole.provider),
          lineSize: lineSize,
          writeWindow: writeWindow,
          name: tapName,
        ),
        final WishboneInterface b => HarborDmaSnoop.wishbone(
          clk,
          reset,
          master: side(b.clone(), '_up', PairRole.consumer),
          slave: side(b.clone(), '_down', PairRole.provider),
          lineSize: lineSize,
          name: tapName,
        ),
        final TileLinkInterface b => HarborDmaSnoop.tileLink(
          clk,
          reset,
          master: side(b.clone(), '_up', PairRole.consumer),
          slave: side(b.clone(), '_down', PairRole.provider),
          lineSize: lineSize,
          name: tapName,
        ),
        _ => throw ArgumentError(
          'no DMA snoop for the ${bus.runtimeType} port $port',
        ),
      });
    }
    for (final tap in taps) {
      tap.fillLineIn <= input('fill_line').getRange(0, tap.fillLineIn.width);
    }
    Logic sized(Logic address) => address.width >= addressWidth
        ? address.getRange(0, addressWidth)
        : address.zeroExtend(addressWidth);
    addOutput('inval_valid');
    addOutput('inval_addr', width: addressWidth);
    addOutput('inval_hold');
    if (taps.length == 1) {
      final tap = taps.single;
      tap.invalReadyIn <= Const(1);
      tap.invalQuietIn <= ~input('inval_busy');
      output('inval_valid') <= tap.invalValid;
      output('inval_addr') <= sized(tap.invalAddr);
      output('inval_hold') <= tap.invalHold;
    } else {
      final merge = HarborDmaSnoopMerge(
        clk,
        reset,
        taps,
        addressWidth: addressWidth,
      );
      merge.cacheBusyIn <= input('inval_busy');
      output('inval_valid') <= merge.invalValid;
      output('inval_addr') <= merge.invalAddr;
      output('inval_hold') <= merge.invalHold;
    }
  }
}

extension RiverNonEmptyList<T> on List<T> {
  /// This list, or null when it has no element.
  List<T>? get nonEmptyOrNull => isEmpty ? null : this;
}
