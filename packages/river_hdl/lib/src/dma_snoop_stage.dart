import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// The snoop of a SoC: [HarborDmaSnoop] taps on the bus of each write master,
/// between the master and the fabric, for the data caches of the cores.
///
/// For each name in `ports` the module has the interfaces `<name>_up` for
/// the master and `<name>_down` for the fabric. For each cache `t` the
/// outputs `inval_valid_t`, `inval_addr_t` and `inval_hold_t` go to the
/// cache, and the inputs `inval_busy_t` and `fill_line_t` come from it. The
/// module must run on the clock of the cores.
class RiverSnoopStage extends BridgeModule {
  /// Line size of the data caches in bytes.
  final int lineSize;

  /// Adds one tap for each cache in `targets[name]` on the bus of [ports]
  /// with that name. The taps of one bus are in series, so the write
  /// response waits for each of its caches. A cache with more than one tap
  /// needs a merge, and the merge has rules for the line size and the beat
  /// rate of its sources.
  ///
  /// [writeWindow] is the memory that the masters normally write. With it an
  /// AXI4 tap compares only the address bits that differ in that memory.
  RiverSnoopStage({
    required Map<String, PairInterface> ports,
    required Map<String, Set<int>> targets,
    required int targetCount,
    required int lineSize,
    required int addressWidth,
    List<BusAddressRange>? writeWindow,
    String name = 'snoop',
  }) : this._(
         ports: ports,
         targets: targets,
         targetCount: targetCount,
         lineSize: lineSize,
         addressWidth: addressWidth,
         writeWindow: writeWindow,
         suffix: true,
         definitionName: 'RiverSnoopStage',
         name: name,
       );

  RiverSnoopStage._({
    required Map<String, PairInterface> ports,
    required Map<String, Set<int>> targets,
    required int targetCount,
    required this.lineSize,
    required int addressWidth,
    required List<BusAddressRange>? writeWindow,
    required bool suffix,
    required String definitionName,
    required String name,
  }) : super(definitionName, name: name) {
    if (ports.isEmpty) throw ArgumentError('no bus master to snoop');
    if (targetCount < 1) throw ArgumentError('no cache to invalidate');
    for (final port in ports.keys) {
      final set = targets[port];
      if (set == null || set.isEmpty) {
        throw ArgumentError('the port $port has no cache to invalidate');
      }
      for (final t in set) {
        if (t < 0 || t >= targetCount) {
          throw ArgumentError(
            'the port $port has the cache $t, not in '
            '0 to ${targetCount - 1}',
          );
        }
      }
    }
    String of(String base, int t) => suffix ? '${base}_$t' : base;

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    for (var t = 0; t < targetCount; t++) {
      createPort(of('inval_busy', t), PortDirection.input);
      createPort(of('fill_line', t), PortDirection.input, width: addressWidth);
    }
    final clk = input('clk');
    final reset = input('reset');

    final taps = [for (var t = 0; t < targetCount; t++) <HarborDmaSnoop>[]];
    for (final MapEntry(key: port, value: bus) in ports.entries) {
      final order = targets[port]!.toList();
      String tapName(int t) => suffix ? '${port}_tap_$t' : '${port}_tap';
      // The taps of one bus are in series, each with its own clone between
      // them.
      void chain<T extends PairInterface>(
        T intf,
        HarborDmaSnoop Function(T master, T slave, String name) make,
      ) {
        T side(String end, PairRole role) => addInterface(
          intf.clone() as T,
          name: '$port$end',
          role: role,
        ).internalInterface!;
        var master = side('_up', PairRole.consumer);
        final down = side('_down', PairRole.provider);
        for (final (i, t) in order.indexed) {
          final slave = i == order.length - 1 ? down : intf.clone() as T;
          taps[t].add(make(master, slave, tapName(t)));
          master = slave;
        }
      }

      switch (bus) {
        case final Axi4Interface b:
          chain(
            b,
            (m, s, n) => HarborDmaSnoop.axi4(
              clk,
              reset,
              master: m,
              slave: s,
              lineSize: lineSize,
              writeWindow: writeWindow,
              name: n,
            ),
          );
        case final WishboneInterface b:
          chain(
            b,
            (m, s, n) => HarborDmaSnoop.wishbone(
              clk,
              reset,
              master: m,
              slave: s,
              lineSize: lineSize,
              name: n,
            ),
          );
        case final TileLinkInterface b:
          chain(
            b,
            (m, s, n) => HarborDmaSnoop.tileLink(
              clk,
              reset,
              master: m,
              slave: s,
              lineSize: lineSize,
              name: n,
            ),
          );
        default:
          throw ArgumentError('no snoop for the ${bus.runtimeType} port $port');
      }
    }
    Logic sized(Logic address) => address.width >= addressWidth
        ? address.getRange(0, addressWidth)
        : address.zeroExtend(addressWidth);
    for (var t = 0; t < targetCount; t++) {
      final fill = input(of('fill_line', t));
      for (final tap in taps[t]) {
        tap.fillLineIn <= fill.getRange(0, tap.fillLineIn.width);
      }
    }
    for (var t = 0; t < targetCount; t++) {
      final valid = addOutput(of('inval_valid', t));
      final addr = addOutput(of('inval_addr', t), width: addressWidth);
      final hold = addOutput(of('inval_hold', t));
      final busy = input(of('inval_busy', t));
      final group = taps[t];
      if (group.isEmpty) {
        valid <= Const(0);
        addr <= Const(0, width: addressWidth);
        hold <= Const(0);
      } else if (group.length == 1) {
        final tap = group.single;
        tap.invalReadyIn <= Const(1);
        tap.invalQuietIn <= ~busy;
        valid <= tap.invalValid;
        addr <= sized(tap.invalAddr);
        hold <= tap.invalHold;
      } else {
        final merge = HarborDmaSnoopMerge(
          clk,
          reset,
          group,
          addressWidth: addressWidth,
          name: suffix ? 'snoop_merge_$t' : 'dma_snoop_merge',
        );
        merge.cacheBusyIn <= busy;
        valid <= merge.invalValid;
        addr <= merge.invalAddr;
        hold <= merge.invalHold;
      }
    }
  }
}

/// The DMA snoop of a SoC with one core: a [RiverSnoopStage] with one cache,
/// and the ports `inval_valid`, `inval_addr`, `inval_hold`, `inval_busy` and
/// `fill_line` without the cache number.
class RiverDmaSnoopStage extends RiverSnoopStage {
  /// Adds one tap for each entry of [ports], which gives the bus interface
  /// of a DMA master by name.
  RiverDmaSnoopStage({
    required super.ports,
    required super.lineSize,
    required super.addressWidth,
    super.writeWindow,
    super.name = 'dma_snoop',
  }) : super._(
         targets: {
           for (final port in ports.keys) port: const {0},
         },
         targetCount: 1,
         suffix: false,
         definitionName: 'RiverDmaSnoopStage',
       );
}

extension RiverNonEmptyList<T> on List<T> {
  /// This list, or null when it has no element.
  List<T>? get nonEmptyOrNull => isEmpty ? null : this;
}
