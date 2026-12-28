import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The text of the cpu@0 node of the device tree of a SoC with [core].
Future<String> _cpuNode(String core, {String? board}) async {
  final soc = await RiverGenIpConfig(
    name: 'cache_dt',
    cores: [core],
    interconnect: board == null ? 'wishbone' : 'axi',
    clockFrequency: board == null ? 48000000 : 75000000,
    oscFrequencyOverride: board == null ? 48000000 : null,
    boardName: board,
    devices: parseRiverDevices([
      'sram:0x08000000:4K',
      'clint=clint:0x02000000',
      'plic=plic:0x04000000',
      'uart=uart:0x10000000',
    ], board: board),
  ).buildSoC();
  final dts = soc.generateDts();
  final from = dts.substring(dts.indexOf('cpu@0'));
  return from.substring(0, from.indexOf('};'));
}

void main() {
  tearDown(() async => Simulator.reset());

  test('rc1-f on the kc705 reports both 32 KiB caches', () async {
    final node = await _cpuNode('rc1-f', board: 'kc705');
    for (final c in ['i', 'd']) {
      expect(node, contains('$c-cache-size = <32768>;'));
      expect(node, contains('$c-cache-line-size = <32>;'));
      expect(node, contains('$c-cache-sets = <1024>;'));
    }
  });

  test('rc1-s reports its small caches', () async {
    final node = await _cpuNode('rc1-s');
    expect(node, contains('i-cache-size = <64>;'));
    expect(node, contains('i-cache-line-size = <8>;'));
    expect(node, contains('i-cache-sets = <8>;'));
    expect(node, contains('d-cache-size = <256>;'));
    expect(node, contains('d-cache-line-size = <8>;'));
    expect(node, contains('d-cache-sets = <32>;'));
  });

  test('a core with no L1 reports no cache', () async {
    final node = await _cpuNode('rc1-n');
    expect(node, isNot(contains('cache-size')));
  });
}
