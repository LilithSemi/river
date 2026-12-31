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

  /// First bit of a slice of the port, from `<name>[<bit>]`. Null for the
  /// whole port.
  final int? bit;

  /// Suffix of the output enable port of a bidir pad.
  final String enable;

  const RiverPad({
    required this.name,
    required this.kind,
    required this.edge,
    required this.position,
    this.width = 1,
    this.enable = 'oe',
    this.bit,
  });

  /// Reads `<name>[[<bit>]]:<kind>:<edge>:<position>[:<width>[:<enable>]]`.
  /// Only a bidir pad takes an enable suffix, for a port such as `gpio_dir`.
  /// With `[<bit>]` the row places bits bit to bit + width - 1 of the port.
  factory RiverPad.parse(String spec) {
    final parts = spec.split(':');
    final named = RegExp(r'^(\w+)(?:\[(\d+)\])?$').firstMatch(parts[0]);
    if (parts.length < 4 || parts.length > 6 || named == null) {
      throw FormatException(
        'Pad must be name:kind:edge:position[:width[:enable]]',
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
    final width = parts.length >= 5 ? int.tryParse(parts[4]) : 1;
    final enable = parts.length == 6 ? parts[5] : 'oe';
    if (enable.isEmpty || (parts.length == 6 && kind != HarborPadKind.bidir)) {
      throw FormatException('Only a bidir pad takes an enable suffix', spec);
    }
    if (position == null || position < 0 || width == null || width < 1) {
      throw FormatException(
        'Pad position must be 0 or more and width 1 or more',
        spec,
      );
    }
    return RiverPad(
      name: named.group(1)!,
      kind: kind,
      edge: edge,
      position: position,
      width: width,
      enable: enable,
      bit: named.group(2) == null ? null : int.parse(named.group(2)!),
    );
  }

  /// Core port names this pad connects to.
  List<String> get corePorts => kind == HarborPadKind.bidir
      ? ['${name}_out', '${name}_$enable', '${name}_in']
      : [name];
}

/// The pad table of an ASIC device: it sets the pinout and the pad ring.
class RiverPadTable {
  final List<RiverPad> pads;

  /// Signal pads on a side for each more I/O supply pair.
  final int ioPairSignals;

  const RiverPadTable(this.pads, {this.ioPairSignals = 8});

  factory RiverPadTable.parse(List<String> specs, {int ioPairSignals = 8}) =>
      RiverPadTable(
        specs.map(RiverPad.parse).toList(),
        ioPairSignals: ioPairSignals,
      );

  HarborPowerPadRule get powerRule =>
      HarborPowerPadRule(signalPadsPerExtraIoPair: ioPairSignals);

  /// The rows of each port, in table order.
  Map<String, List<RiverPad>> get _byPort {
    final rows = <String, List<RiverPad>>{};
    for (final p in pads) {
      (rows[p.name] ??= []).add(p);
    }
    return rows;
  }

  /// Pinout rule issues. Empty means the table is clean.
  List<String> check() {
    final issues = <String>[];
    for (final MapEntry(key: name, value: rows) in _byPort.entries) {
      if (rows.length > 1 && rows.any((p) => p.bit == null)) {
        issues.add('$name is in the pad table twice');
        continue;
      }
      if (rows.first.bit == null) continue;
      if (rows.any(
        (p) => p.kind != rows.first.kind || p.enable != rows.first.enable,
      )) {
        issues.add('$name slices differ in kind or enable');
      }
      final bits = <int>{};
      for (final p in rows) {
        for (var b = p.bit!; b < p.bit! + p.width; b++) {
          if (!bits.add(b)) {
            issues.add('$name bit $b is in the pad table twice');
          }
        }
      }
      final top = bits.reduce((a, b) => a > b ? a : b);
      int? gap;
      for (var b = 0; b <= top + 1; b++) {
        if (b <= top && !bits.contains(b)) {
          gap ??= b;
        } else if (gap != null) {
          issues.add('$name bits $gap to ${b - 1} have no pad');
          gap = null;
        }
      }
    }
    final sites = <(HarborIoPadEdge, int), String>{};
    for (final p in pads) {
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
    for (final MapEntry(key: name, value: rows) in _byPort.entries)
      if (rows.first case final p)
        p.kind == HarborPadKind.bidir
            ? HarborPadPort(
                name: name,
                width: _width(rows),
                kind: p.kind,
                outputName: '${name}_out',
                outputEnable: '${name}_${p.enable}',
                inputName: '${name}_in',
              )
            : HarborPadPort(name: name, width: _width(rows), kind: p.kind),
  ];

  static int _width(List<RiverPad> rows) =>
      rows.map((p) => (p.bit ?? 0) + p.width).reduce((a, b) => a > b ? a : b);

  /// A whole port is pinned at its first site. A slice pins each of its bits.
  HarborIoRing ring() => HarborIoRing(
    pads: [
      for (final p in pads)
        if (p.bit case final first?)
          for (var b = 0; b < p.width; b++)
            HarborIoPad(
              signalName: '${p.name}[${first + b}]',
              edge: p.edge,
              position: p.position + b,
            )
        else
          HarborIoPad(signalName: p.name, edge: p.edge, position: p.position),
    ],
  );

  /// Issues between the table and the core top ports.
  List<String> checkTop(Iterable<String> topPortNames) {
    final top = topPortNames.toSet();
    final rows = [for (final r in _byPort.values) r.first];
    final covered = {for (final p in rows) ...p.corePorts};
    return [
      for (final n in top.difference(covered)) '$n has no pad',
      for (final p in rows)
        for (final n in p.corePorts)
          if (!top.contains(n))
            '${p.kind == HarborPadKind.bidir ? n : p.name} is not a top port',
    ];
  }
}
