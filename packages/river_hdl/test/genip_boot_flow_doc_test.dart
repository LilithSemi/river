import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _config({String? bootProgram, bool rcp = true}) =>
    RiverGenIpConfig(
      name: 'estuary_v1',
      cores: const ['rc1-f'],
      interconnect: 'axi',
      clockFrequency: 100000000,
      oscFrequencyOverride: 200000000,
      target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
      boardName: 'kc705',
      bootProgram: bootProgram,
      devices: parseRiverDevices([
        'flash=flash:0x20000000:16M',
        'sram=sram:0x08000000:64K',
        'clint=clint:0x02000000',
        'plic=plic:0x04000000',
        'uart=uart:0x10000000',
        if (rcp) 'debug-jtag:triggers=4,rcp=true',
      ], board: 'kc705'),
    );

void main() {
  tearDown(Simulator.reset);

  test('xipboot adds a boot flow chapter with the boot facts', () async {
    final soc = await _config(bootProgram: 'xipboot').buildSoC();
    final flow = soc.docFacts().sections.singleWhere(
      (s) => s.title == 'Boot flow',
    );
    final rows = Map.fromEntries(flow.rows.map((r) => MapEntry(r.$1, r.$2)));
    expect(rows['Reset vector'], '0x00010000');
    // The xc7k325t bitstream slot ends at 0xb00000.
    expect(rows['First stage loader'], '0x20b00000 (river-fsbl, in place)');
    expect(rows['Main firmware'], '0x20c00000 (river-firmware)');
    expect(flow.text, contains('STAGE'));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('without the rcp the chapter does not name STAGE', () async {
    final soc = await _config(bootProgram: 'xipboot', rcp: false).buildSoC();
    final flow = soc.docFacts().sections.singleWhere(
      (s) => s.title == 'Boot flow',
    );
    expect(flow.text, isNot(contains('STAGE')));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('the hart table shows the core reset vector', () async {
    final soc = await _config(bootProgram: 'xipboot').buildSoC();
    expect(soc.docFacts().harts.single.resetVector, 0x00010000);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('no boot program adds no boot flow chapter', () async {
    final soc = await _config().buildSoC();
    expect(
      soc.docFacts().sections.where((s) => s.title == 'Boot flow'),
      isEmpty,
    );
  }, timeout: const Timeout(Duration(minutes: 30)));
}
