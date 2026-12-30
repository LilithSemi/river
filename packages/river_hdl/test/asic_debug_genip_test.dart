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
  final pdk = Platform.environment['GF180_PDK_ROOT'];
  final skip = pdk == null ? 'GF180_PDK_ROOT is not set' : null;
  tearDown(() async => Simulator.reset());

  test('--revision needs an rc1-n core', () async {
    await expectLater(
      _asic(pdk!, 'debug-jtag', revision: 1, cores: ['rc1-f']).buildSoC(),
      throwsArgumentError,
    );
  }, skip: skip);
}
