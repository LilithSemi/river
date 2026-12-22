import 'genip.dart';

/// One clock domain, from `--clock` or the `clocks` attribute of devices.nix.
///
/// A clock with [freq] is independent: it gets its own PLL output and an
/// asynchronous crossing. A clock with [from] is related to that clock by
/// [mul] / [div].
class RiverClockSpec {
  final String name;
  final int? freq;
  final String? from;
  final int mul;
  final int div;
  final bool gate;
  final List<int> scale;
  final bool alwaysOn;

  const RiverClockSpec({
    required this.name,
    this.freq,
    this.from,
    this.mul = 1,
    this.div = 1,
    this.gate = false,
    this.scale = const [],
    this.alwaysOn = false,
  });

  /// Parses `name:freq=HZ` or `name:from=CLOCK[,mul=N][,div=N]`. Both forms
  /// take `gate`, `always-on` and `scale=1/2/4`.
  static RiverClockSpec parse(String spec) {
    final colon = spec.indexOf(':');
    final eq = spec.indexOf('=');
    if (colon < 0 || (eq >= 0 && eq < colon)) {
      throw FormatException(
        'Clock format: name:freq=HZ or name:from=CLOCK,div=N, got: $spec',
      );
    }
    final name = spec.substring(0, colon);
    int? freq;
    String? from;
    int? mul;
    int? div;
    var gate = false;
    var alwaysOn = false;
    var scale = const <int>[];
    for (final item in spec.substring(colon + 1).split(',')) {
      final at = item.indexOf('=');
      final key = at < 0 ? item : item.substring(0, at);
      final val = at < 0 ? null : item.substring(at + 1);
      int number() {
        final v = val == null ? null : int.tryParse(val);
        if (v == null || v < 1) {
          throw FormatException(
            'Clock "$name": $key needs a number, got: $val',
          );
        }
        return v;
      }

      switch (key) {
        case 'freq':
          freq = number();
        case 'from':
          if (val == null || val.isEmpty) {
            throw FormatException('Clock "$name": from needs a clock name');
          }
          from = val;
        case 'mul':
          mul = number();
        case 'div':
          div = number();
        case 'gate' when val == null:
          gate = true;
        case 'always-on' when val == null:
          alwaysOn = true;
        case 'scale':
          scale = [
            for (final s in (val ?? '').split('/'))
              int.tryParse(s) ??
                  (throw FormatException(
                    'Clock "$name": scale=1/2/4, got: $val',
                  )),
          ];
        default:
          throw FormatException(
            'Clock "$name": unknown key "$key". '
            'Keys: freq, from, mul, div, gate, always-on, scale',
          );
      }
    }
    if ((freq == null) == (from == null)) {
      throw FormatException('Clock "$name": give freq or from, not both');
    }
    if (freq != null && (mul != null || div != null)) {
      throw FormatException('Clock "$name": mul and div need from');
    }
    return RiverClockSpec(
      name: name,
      freq: freq,
      from: from,
      mul: mul ?? 1,
      div: div ?? 1,
      gate: gate,
      scale: scale,
      alwaysOn: alwaysOn,
    );
  }
}

/// The clock domains of a SoC, checked, with the rate and the root of each.
///
/// Two clocks with the same root are related. Two related clocks at the same
/// rate can share one clock source.
class RiverClockPlan {
  final Map<String, RiverClockSpec> specs;
  final Map<String, int> _hz = {};
  final Map<String, String> _root = {};

  /// Names genip uses for its own domains.
  static const reserved = {'sys', 'fabric', 'usb'};

  RiverClockPlan(Iterable<RiverClockSpec> list)
    : specs = {for (final s in list) s.name: s} {
    if (specs.length != list.length) {
      throw ArgumentError('A clock is defined twice');
    }
    if (!specs.containsKey('bus')) {
      throw ArgumentError('The clocks need a "bus" clock');
    }
    final alwaysOn = <String>[];
    for (final s in specs.values) {
      if (!RiverGenIpConfig.clockNameRe.hasMatch(s.name) ||
          reserved.contains(s.name)) {
        throw ArgumentError(
          'Clock name "${s.name}" is not legal '
          '(reserved: ${reserved.join(', ')})',
        );
      }
      if (s.from != null && !specs.containsKey(s.from)) {
        throw ArgumentError(
          'Clock "${s.name}": from "${s.from}" is not a clock. '
          'Clocks: ${specs.keys.join(', ')}',
        );
      }
      if (s.scale.isNotEmpty) {
        throw ArgumentError(
          'Clock "${s.name}": scale needs frequency scaling, which is not '
          'built yet',
        );
      }
      if (s.alwaysOn) {
        if (s.gate) {
          throw ArgumentError('Clock "${s.name}": always-on cannot be gated');
        }
        alwaysOn.add(s.name);
      }
    }
    if (alwaysOn.length > 1) {
      throw ArgumentError(
        'Only one clock can be always-on, got: ${alwaysOn.join(', ')}',
      );
    }
    for (final name in specs.keys) {
      _resolve(name, {});
    }
  }

  void _resolve(String name, Set<String> seen) {
    if (_hz.containsKey(name)) return;
    if (!seen.add(name)) {
      throw ArgumentError('Clock "$name" is derived from itself');
    }
    final s = specs[name]!;
    if (s.from == null) {
      _hz[name] = s.freq!;
      _root[name] = name;
      return;
    }
    _resolve(s.from!, seen);
    final scaled = _hz[s.from!]! * s.mul;
    if (scaled % s.div != 0) {
      throw ArgumentError(
        'Clock "$name": ${_hz[s.from!]} Hz * ${s.mul} / ${s.div} is not a '
        'whole number of Hz',
      );
    }
    _hz[name] = scaled ~/ s.div;
    _root[name] = _root[s.from!]!;
  }

  /// The rate of clock [name] in Hz.
  int hz(String name) => _hz[name]!;

  /// True when [a] and [b] come from one root.
  bool related(String a, String b) => _root[a] == _root[b];

  /// True when [a] and [b] can be one clock source.
  bool sameSource(String a, String b) => related(a, b) && hz(a) == hz(b);

  /// The always-on clock, or null.
  String? get alwaysOn {
    for (final s in specs.values) {
      if (s.alwaysOn) return s.name;
    }
    return null;
  }

  /// The clock of a device of [type] that names no clock.
  String defaultClockOf(String type) {
    if (type == 'clint' && alwaysOn != null) return alwaysOn!;
    return specs.containsKey('periph') ? 'periph' : 'bus';
  }

  /// Maps the plan onto the clocks genip builds: `sys` for the core,
  /// `fabric` when the bus runs from another source, and one domain for each
  /// other clock a device uses. [coreClock] is the clock of the cores.
  RiverLoweredClocks lower({
    required String coreClock,
    required List<Device> devices,
  }) {
    if (!specs.containsKey(coreClock)) {
      throw ArgumentError(
        'The cores use clock "$coreClock", which is not defined. '
        'Clocks: ${specs.keys.join(', ')}',
      );
    }
    final notes = <String>[];
    final noted = <String>{};
    final clocks = <String, int>{};
    final gated = <String>{};
    final split = !sameSource(coreClock, 'bus');
    if (split) {
      clocks['fabric'] = hz('bus');
      if (related(coreClock, 'bus')) {
        notes.add(
          'clock "$coreClock" is related to "bus" at '
          '${hz(coreClock)}:${hz('bus')}, but it gets its own PLL and an '
          'asynchronous crossing until one VCO can drive related clocks',
        );
      }
    }
    final out = <Device>[];
    for (final d in devices) {
      final named = d.params?.clock;
      if (d.isMemoryBacked) {
        if (named == null) {
          out.add(d);
          continue;
        }
        if (d.params?.clockFreq != null) {
          throw ArgumentError(
            'Device "${d.name}": give clock= or clockfreq=, not both',
          );
        }
        if (!specs.containsKey(named)) {
          throw ArgumentError(
            'Device "${d.name}": clock "$named" is not defined',
          );
        }
        out.add(_withParams(d, d.params!.withClock(clockFreq: hz(named))));
        continue;
      }
      if (!RiverGenIpConfig.clockedTypes.contains(d.type)) {
        if (named != null) {
          throw ArgumentError(
            'Device "${d.name}": type "${d.type}" does not take clock=. '
            'Types that take it: ${RiverGenIpConfig.clockedTypes.join(', ')}.',
          );
        }
        out.add(d);
        continue;
      }
      final clock = named ?? defaultClockOf(d.type);
      if (!specs.containsKey(clock)) {
        throw ArgumentError(
          'Device "${d.name}": clock "$clock" is not defined',
        );
      }
      String? domain;
      if (sameSource(clock, 'bus')) {
        domain = split ? 'fabric' : null;
      } else if (split && sameSource(clock, coreClock)) {
        throw ArgumentError(
          'Device "${d.name}": a device cannot run on the core clock when the '
          'core and the bus have different clocks',
        );
      } else {
        if (clock == 'core' || clock == 'mem') {
          throw ArgumentError(
            'Device "${d.name}": clock "$clock" cannot drive a device',
          );
        }
        domain = clock;
        clocks[clock] = hz(clock);
        if (specs[clock]!.gate) gated.add(clock);
        if (related(clock, 'bus') && noted.add(clock)) {
          notes.add(
            'clock "$clock" is related to "bus" at ${hz(clock)}:${hz('bus')}, '
            'but it gets its own PLL and an asynchronous crossing until one '
            'VCO can drive related clocks',
          );
        }
      }
      final params = (d.params ?? const DeviceParams()).withClock(
        clock: domain,
        clockFreq: d.params?.clockFreq,
      );
      out.add(_withParams(d, params));
    }
    return RiverLoweredClocks(
      coreHz: hz(coreClock),
      clocks: clocks,
      gated: gated,
      devices: out,
      notes: notes,
    );
  }

  static Device _withParams(Device d, DeviceParams params) => Device(
    name: d.name,
    type: d.type,
    address: d.address,
    size: d.size,
    board: d.board,
    compatible: d.compatible,
    params: params,
  );
}

/// The result of [RiverClockPlan.lower].
class RiverLoweredClocks {
  final int coreHz;
  final Map<String, int> clocks;
  final Set<String> gated;
  final List<Device> devices;
  final List<String> notes;

  const RiverLoweredClocks({
    required this.coreHz,
    required this.clocks,
    required this.gated,
    required this.devices,
    required this.notes,
  });
}
