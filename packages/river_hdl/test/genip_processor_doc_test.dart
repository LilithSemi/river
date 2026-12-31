import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _config({String board = 'kc705'}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 100000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: board,
  devices: parseRiverDevices([
    'flash=flash:0x20000000:16M',
    'sram=sram:0x08000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
  ], board: 'kc705'),
);

Map<String, String> _rows(HarborSoC soc) {
  final s = soc.docFacts().sections.singleWhere((s) => s.title == 'Processor');
  return Map.fromEntries(s.rows.map((r) => MapEntry(r.$1, r.$2)));
}

void main() {
  tearDown(Simulator.reset);

  test('the processor chapter gives the core, caches and target', () async {
    final soc = await _config().buildSoC();
    final rows = _rows(soc);
    expect(soc.docFacts().title, 'Estuary V1');
    expect(rows['Core'], 'River RC1.f');
    expect(rows['Harts'], '1');
    expect(rows['ISA'], startsWith('rv64imafdc'));
    expect(rows['Core clock'], '100.0 MHz');
    expect(rows['Target'], 'xc7k325t ffg900 speed grade 2');
    expect(rows['Board'], 'kc705');
    expect(rows['Toolchain'], 'openXC7 (yosys and nextpnr)');
    expect(rows['L1 data cache'], endsWith('write-through, no write allocate'));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('a vivado board names vivado', () async {
    final soc = await _config(board: 'kc705:2:toolchain=vivado').buildSoC();
    expect(_rows(soc)['Toolchain'], 'Vivado');
  }, timeout: const Timeout(Duration(minutes: 30)));
}
