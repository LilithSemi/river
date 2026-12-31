import 'package:harbor/harbor.dart';

const _kinds = {
  'input': HarborPadKind.input,
  'clock': HarborPadKind.clockInput,
  'output': HarborPadKind.output,
  'bidir': HarborPadKind.bidir,
  'analog': HarborPadKind.analog,
};

/// One row of the pad table: a core port on a pad ring site.
class RiverPad {
  final String name;
  final HarborPadKind kind;
  final HarborIoPadEdge edge;
  final int position;
  final int width;

  const RiverPad({
    required this.name,
    required this.kind,
    required this.edge,
    required this.position,
    this.width = 1,
  });

  /// Reads `<name>:<kind>:<edge>:<position>[:<width>]`.
  factory RiverPad.parse(String spec) {
    final parts = spec.split(':');
    if (parts.length < 4 || parts.length > 5 || parts[0].isEmpty) {
      throw FormatException(
        'Pad must be name:kind:edge:position[:width]',
        spec,
      );
    }
    final kind = _kinds[parts[1]];
    if (kind == null) {
      throw FormatException(
        'Pad kind must be one of ${_kinds.keys.join(', ')}',
        spec,
      );
    }
    final edge = HarborIoPadEdge.values
        .where((e) => e.name == parts[2])
        .firstOrNull;
    if (edge == null) {
      throw FormatException(
        'Pad edge must be north, east, south or west',
        spec,
      );
    }
    final position = int.tryParse(parts[3]);
    final width = parts.length == 5 ? int.tryParse(parts[4]) : 1;
    if (position == null || position < 0 || width == null || width < 1) {
      throw FormatException(
        'Pad position must be 0 or more and width 1 or more',
        spec,
      );
    }
    return RiverPad(
      name: parts[0],
      kind: kind,
      edge: edge,
      position: position,
      width: width,
    );
  }

  /// Core port names this pad connects to.
  List<String> get corePorts => kind == HarborPadKind.bidir
      ? ['${name}_out', '${name}_oe', '${name}_in']
      : [name];
}

/// The pad table of an ASIC device: it sets the pinout and the pad ring.
class RiverPadTable {
  final List<RiverPad> pads;

  const RiverPadTable(this.pads);

  factory RiverPadTable.parse(List<String> specs) =>
      RiverPadTable(specs.map(RiverPad.parse).toList());

  /// Pinout rule issues. Empty means the table is clean.
  List<String> check() {
    final issues = <String>[];
    final names = <String>{};
    final sites = <(HarborIoPadEdge, int), String>{};
    for (final p in pads) {
      if (!names.add(p.name)) issues.add('${p.name} is in the pad table twice');
      for (var bit = 0; bit < p.width; bit++) {
        final site = (p.edge, p.position + bit);
        final other = sites[site];
        if (other != null) {
          issues.add(
            '${p.name} and $other both use ${p.edge.name} position ${p.position + bit}',
          );
        }
        sites[site] = p.name;
      }
    }
    // Strong drivers next to the clock input put noise on the clock.
    for (final clk in pads.where((p) => p.kind == HarborPadKind.clockInput)) {
      for (final p in pads.where(
        (p) =>
            p.edge == clk.edge &&
            (p.kind == HarborPadKind.output || p.kind == HarborPadKind.bidir),
      )) {
        final distance = [
          for (var bit = 0; bit < p.width; bit++)
            (p.position + bit - clk.position).abs(),
        ].reduce((a, b) => a < b ? a : b);
        if (distance <= 2) {
          issues.add(
            '${p.name} is $distance positions from the clock pad ${clk.name}',
          );
        }
      }
    }
    return issues;
  }

  List<HarborPadPort> ports() => [
    for (final p in pads)
      p.kind == HarborPadKind.bidir
          ? HarborPadPort(
              name: p.name,
              width: p.width,
              kind: p.kind,
              outputName: '${p.name}_out',
              outputEnable: '${p.name}_oe',
              inputName: '${p.name}_in',
            )
          : HarborPadPort(name: p.name, width: p.width, kind: p.kind),
  ];

  HarborIoRing ring() => HarborIoRing(
    pads: [
      for (final p in pads)
        HarborIoPad(signalName: p.name, edge: p.edge, position: p.position),
    ],
  );

  /// Issues between the table and the core top ports.
  List<String> checkTop(Iterable<String> topPortNames) {
    final top = topPortNames.toSet();
    final covered = {for (final p in pads) ...p.corePorts};
    return [
      for (final n in top.difference(covered)) '$n has no pad',
      for (final p in pads)
        for (final n in p.corePorts)
          if (!top.contains(n))
            '${p.kind == HarborPadKind.bidir ? n : p.name} is not a top port',
    ];
  }
}
