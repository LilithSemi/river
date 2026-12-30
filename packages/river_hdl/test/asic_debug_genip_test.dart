import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _asic(
  String pdk,
  String debug, {
  int? revision,
  List<String> cores = const ['rc1-n'],
}) => RiverGenIpConfig(
  name: 'asic_dbg',
  cores: cores,
  interconnect: 'wishbone',
  clockFrequency: 12000000,
  target: Target.parse('gf180mcu:3v3'),
  pdkRoot: pdk,
  revision: revision,
  devices: parseRiverDevices([
    'sram_1=sram:0x80000000:4K',
    'uart=uart:0x10000000',
    debug,
  ]),
);

void main() {
  group('flashboot', flashBootTests);

  final pdk = Platform.environment['GF180_PDK_ROOT'];
  final skip = pdk == null ? 'GF180_PDK_ROOT is not set' : null;
  tearDown(() async => Simulator.reset());

  test('--revision needs an rc1-n core', () async {
    await expectLater(
      _asic(pdk!, 'debug-jtag', revision: 1, cores: ['rc1-f']).buildSoC(),
      throwsArgumentError,
    );
  }, skip: skip);

  test('rcp=true on an asic target without --revision throws', () async {
    await expectLater(
      _asic(pdk!, 'debug-jtag:rcp=true').buildSoC(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          contains('--revision'),
        ),
      ),
    );
  }, skip: skip);

  test('--revision needs an rc1-n core on an ecp5 target', () async {
    final cfg = RiverGenIpConfig(
      name: 'rev_ecp5',
      cores: ['rc1-f'],
      interconnect: 'wishbone',
      clockFrequency: 12000000,
      target: Target.parse('ecp5:lfe5u-45f:CABGA381'),
      revision: 1,
      devices: parseRiverDevices([
        'sram_1=sram:0x80000000:4K',
        'uart=uart:0x10000000',
      ]),
    );
    await expectLater(cfg.buildSoC(), throwsArgumentError);
  });

  test(
    'an asic SoC has four JTAG pins and the RCP on the TAP',
    () async {
      final soc = await _asic(
        pdk!,
        'debug-jtag:rcp=true,rcp-depth=16,resethalt=true',
        revision: 1,
      ).buildSoC();
      await soc.build();
      for (final p in ['jtag_tck', 'jtag_tms', 'jtag_tdi']) {
        expect(soc.tryInput(p), isNotNull, reason: p);
      }
      expect(soc.tryOutput('jtag_tdo'), isNotNull);
      expect(soc.tryInput('jtag_trst'), isNull);
      expect(soc.inputs.keys.where((n) => n.startsWith('rcp_bscan')), isEmpty);
      final dts = soc.generateDts();
      expect(dts, contains('river,jtag-ir = <24>'));
      expect(dts, contains('river,fifo-depth = <16>'));
      expect(dts, isNot(contains('river,jtag-chain')));
      final sv = soc.dumpSystemVerilog();
      expect(sv, isNot(contains('BSCANE2')));
      expect(sv, isNot(contains('JTAGG')));
      expect(sv, contains('hart_reset'));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'the asic TAP takes the pin reset and the RCP the SoC reset',
    () async {
      final soc = await _asic(
        pdk!,
        'debug-jtag:rcp=true',
        revision: 1,
      ).buildSoC();
      final dbg = soc.subModules.whereType<RiverDebugSubsystem>().single;
      final rcp = soc.peripherals.whereType<RiverCtrlProto>().single;
      final domain = soc.clockDomain('bus')!;
      expect(_sources(dbg.input('reset')), contains(soc.pinResetOf('bus')));
      expect(_sources(rcp.input('reset')), contains(domain.reset));
      expect(_sources(dbg.input('reset')), isNot(contains(domain.reset)));
      expect(
        soc.subModules.map((m) => m.name),
        contains('debug_jtag_reset_guard'),
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    '--revision sets the CHIPID word of the RCP',
    () async {
      final cfg = _asic(pdk!, 'debug-jtag:rcp=true', revision: 3);
      final soc = await cfg.buildSoC();
      final rcp = soc.peripherals.whereType<RiverCtrlProto>().single;
      final core = cfg.buildCoreConfig(
        HarborClockConfig(
          name: 'sysclk',
          rate: HarborFixedClockRate(cfg.clockFrequency),
        ),
        'rc1-n',
        hartId: 0,
      );
      expect(rcp.chipId, core.impId);
      expect(rcp.chipId! & 0xff, 3);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

void flashBootTests() {
  final pdk = Platform.environment['GF180_PDK_ROOT'];
  final skip = pdk == null ? 'GF180_PDK_ROOT is not set' : null;

  RiverGenIpConfig flashBoot(List<String> devices) => RiverGenIpConfig(
    name: 'asic_boot',
    cores: const ['rc1-n'],
    interconnect: 'wishbone',
    clockFrequency: 12000000,
    target: Target.parse('gf180mcu:3v3'),
    pdkRoot: pdk,
    bootProgram: 'flashboot',
    devices: parseRiverDevices(devices),
  );

  test(
    'flashboot puts a 1 KiB ROM at 0x10000 with no uart or RAM',
    () async {
      final soc = await flashBoot(['flash_0=flash:0x20000000:16M']).buildSoC();
      final rom = soc.peripherals.whereType<HarborMaskRom>().single;
      expect(rom.baseAddress, 0x00010000);
      expect(rom.size, lessThanOrEqualTo(1024));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test('flashboot needs a flash region', () async {
    await expectLater(
      flashBoot(['sram_1=sram:0x80000000:4K']).buildSoC(),
      throwsStateError,
    );
  }, skip: skip);
}

// The nets that drive [l] through plain connections, nearest first.
List<Logic> _sources(Logic l) => [
  for (Logic? s = l.srcConnection; s != null; s = s.srcConnection) s,
];
