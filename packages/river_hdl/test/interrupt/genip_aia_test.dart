import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _imsic =
    'imsic=imsic:0x28000000:mbase=0x24000000,ports=internal,same-clock=true';

RiverGenIpConfig _config({
  String core = 'rc1-f',
  String imsic = _imsic,
  List<String> controllers = const ['aplic=aplic:0x0c000000'],
}) => RiverGenIpConfig(
  name: 'aia_soc',
  cores: [core],
  interconnect: 'axi',
  clockFrequency: 48000000,
  oscFrequencyOverride: 48000000,
  devices: parseRiverDevices([
    'sram:0x80000000:4K',
    'uart=uart:0x10000000',
    'clint=clint:0x02000000',
    imsic,
    ...controllers,
  ]),
);

/// The nets from [l] back along its drivers.
List<Logic> _drivers(Logic l) {
  final chain = <Logic>[l];
  for (var s = l.srcConnection; s != null; s = s.srcConnection) {
    chain.add(s);
  }
  return chain;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('an AIA SoC', () {
    late HarborSoC soc;
    late String dts;

    setUpAll(() async {
      soc = await _config().buildSoC();
      dts = soc.generateDts();
    });

    String node(String header) {
      final at = dts.indexOf(header);
      expect(at, isNonNegative, reason: header);
      final n = dts.substring(at);
      return n.substring(0, n.indexOf('};'));
    }

    test('has an APLIC and an IMSIC and no PLIC', () {
      expect(soc.peripherals.whereType<HarborPlic>(), isEmpty);
      expect(soc.peripherals.whereType<HarborAplic>(), hasLength(1));
      expect(soc.peripherals.whereType<HarborImsic>(), hasLength(1));
      final core = soc.subModules.whereType<RiverCore>().single;
      expect(core.config.hasSsaia, isTrue);
      expect(core.tryInput('extPending'), isNull);
      expect(core.tryInput('seiPending'), isNull);
    });

    test('connects the IMSIC CSR port of the core to its hart', () {
      final core = soc.subModules.whereType<RiverCore>().single;
      final imsic = soc.peripherals.whereType<HarborImsic>().single;
      final hart = soc.imsicHarts.single;
      for (final p in [
        'req_ready',
        'resp_valid',
        'resp_rdata',
        'resp_illegal',
      ]) {
        expect(
          _drivers(core.input('imsic_$p')),
          contains(imsic.output('csr0_$p')),
          reason: p,
        );
      }
      for (final p in [
        'req_valid',
        'req_level',
        'req_op',
        'req_isel',
        'req_wdata',
        'resp_ready',
      ]) {
        expect(
          _drivers(imsic.input('csr0_$p')),
          contains(core.output('imsic_$p')),
          reason: p,
        );
      }
      expect(
        _drivers(hart.coreReset),
        contains(core.output('imsic_core_reset')),
      );
      expect(_drivers(core.input('imsic_seip')), contains(hart.seip));
      expect(_drivers(core.input('imsic_meip')), contains(hart.meip));
    });

    test('sends every device interrupt to the APLIC', () {
      final aplic = soc.peripherals.whereType<HarborAplic>().single;
      final uart = soc.peripherals.whereType<HarborUart>().single;
      final n = soc.interruptAssignments()[uart]!;
      expect(
        _drivers(aplic.input('src_irq_$n')),
        contains(uart.output('interrupt')),
      );
    });

    test('the device tree has the IMSIC files', () {
      for (final (header, cause) in [
        ('imsic_s: interrupt-controller@28000000', '0x9'),
        ('imsic_m: interrupt-controller@24000000', '0xb'),
      ]) {
        final n = node(header);
        expect(n, contains('"riscv,imsics"'));
        expect(n, contains('msi-controller;'));
        expect(n, contains('interrupts-extended = <&cpu0_intc $cause>;'));
      }
    });

    test('the device tree has the APLIC with its MSI parents', () {
      final s = node('aplic_s: interrupt-controller@c004000');
      expect(s, contains('"riscv,aplic"'));
      expect(s, contains('msi-parent = <&imsic_s>;'));
      final m = node('aplic_m: interrupt-controller@c000000');
      expect(m, contains('"riscv,aplic"'));
      expect(m, contains('msi-parent = <&imsic_m>;'));
      expect(m, contains('riscv,children = <&aplic_s>;'));
    });

    test('the devices take the APLIC as interrupt parent', () {
      expect(
        RegExp(
          'interrupt-parent = <&(\\w+)>;',
        ).allMatches(dts).map((m) => m[1]).toSet(),
        {'aplic_s'},
      );
      expect(node('ns16550a@10000000'), contains('interrupts = <0x1 '));
      expect(dts, isNot(contains('riscv,plic0')));
    });

    test('the hart names the AIA extensions', () {
      expect(dts, contains('"ssaia"'));
      expect(dts, contains('"smaia"'));
    });
  });

  test('an IMSIC with a core that has no Ssaia fails', () {
    expect(
      () => _config(core: 'rc1-s').buildSoC(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('Ssaia'),
        ),
      ),
    );
  });

  test('an IMSIC with top ports fails', () {
    expect(
      () =>
          _config(imsic: 'imsic=imsic:0x28000000:mbase=0x24000000').buildSoC(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('ports=internal'),
        ),
      ),
    );
  });

  test('a PLIC SoC keeps the tied-off port', () async {
    final soc = await RiverGenIpConfig(
      name: 'plic_soc',
      cores: const ['rc1-f'],
      clockFrequency: 48000000,
      oscFrequencyOverride: 48000000,
      devices: parseRiverDevices([
        'sram:0x80000000:4K',
        'uart=uart:0x10000000',
        'clint=clint:0x02000000',
        'plic=plic:0x0c000000',
      ]),
    ).buildSoC();
    final core = soc.subModules.whereType<RiverCore>().single;
    expect(core.config.hasSsaia, isFalse);
    expect(core.tryInput('imsic_seip'), isNull);
  });
}
