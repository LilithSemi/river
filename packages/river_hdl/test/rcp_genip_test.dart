import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _kc705(
  String debug, {
  Target? target,
  String? board = 'kc705',
}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  boardName: board,
  target: target,
  devices: parseRiverDevices([
    'sram:0x08000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    debug,
  ]),
);

String _node(String dts, String name) {
  final at = dts.indexOf(name);
  expect(at, greaterThanOrEqualTo(0), reason: name);
  final node = dts.substring(at);
  return node.substring(0, node.indexOf('};'));
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the kc705 SoC gets the rcp device, its irq and both chains', () async {
    final soc = await _kc705('debug-jtag:triggers=4,rcp=true').buildSoC();
    final dts = soc.generateDts();
    final node = _node(dts, '@10010000');
    expect(node, contains('"river,ctrl-proto"'));
    expect(node, contains('interrupts = <'));

    final asl = soc.generateAcpi();
    expect(asl, contains('PRP0001'));
    expect(asl, contains('river,ctrl-proto'));

    await soc.build();
    final sv = soc.dumpSystemVerilog();
    expect(sv, matches(RegExp(r'BSCANE2\s*#\(\s*\.JTAG_CHAIN\(3\)')));
    expect(sv, matches(RegExp(r'BSCANE2\s*#\(\s*\.JTAG_CHAIN\(4\)')));
    expect(sv, contains('module RiverCtrlProtoReset'));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('a SoC reset request does not reach the debug master', () async {
    final soc = await _kc705('debug-jtag:rcp=true').buildSoC();
    final dbg = soc.subModules.whereType<RiverDebugSubsystem>().single;
    final rcp = soc.peripherals.whereType<RiverCtrlProto>().single;
    expect(_cone(rcp.input('reset')), contains(rcp.socResetReq));
    expect(_cone(dbg.input('reset')), isNot(contains(rcp.socResetReq)));
    expect(
      soc.subModules.map((m) => m.name),
      contains('debug_jtag_reset_guard'),
    );
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('a SoC with one reset gives the debug master no guard', () async {
    final soc = await _kc705('debug-jtag:triggers=4').buildSoC();
    expect(
      soc.subModules.map((m) => m.name),
      isNot(contains('debug_jtag_reset_guard')),
    );
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('a sim target builds with the scan ports exposed', () async {
    final soc = await _kc705(
      'debug-jtag:rcp=true',
      target: const SimTarget(),
      // The board UART pins clash with the pins of a sim build.
      board: null,
    ).buildSoC();
    await soc.build();
    for (final p in ['tck', 'tdi', 'sel', 'shift', 'capture', 'update']) {
      expect(soc.tryInput('rcp_bscan_$p'), isNotNull, reason: p);
    }
    expect(soc.tryOutput('rcp_bscan_tdo'), isNotNull);
    expect(soc.dumpSystemVerilog(), isNot(contains('JTAG_CHAIN(3)')));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('rcp-addr moves the node', () async {
    final soc = await _kc705(
      'debug-jtag:rcp=true,rcp-addr=0x10020000',
    ).buildSoC();
    final dts = soc.generateDts();
    expect(_node(dts, '@10020000'), contains('"river,ctrl-proto"'));
    expect(dts, isNot(contains('@10010000')));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('without rcp there is no rcp device', () async {
    final soc = await _kc705('debug-jtag:triggers=4').buildSoC();
    expect(soc.generateDts(), isNot(contains('river,ctrl-proto')));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('rcp=maybe throws and names rcp=true', () {
    expect(
      () => parseRiverDevices(['debug-jtag:rcp=maybe']),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('rcp'),
        ),
      ),
    );
  });

  test('rcp-addr without rcp=true throws', () async {
    await expectLater(
      _kc705('debug-jtag:rcp-addr=0x10020000').buildSoC(),
      throwsA(
        isA<Error>().having(
          (e) => e.toString(),
          'message',
          contains('rcp=true'),
        ),
      ),
    );
  });

  test('an ecp5 SoC puts the rcp on the JTAGG ER2', () async {
    final soc = await _kc705(
      'debug-jtag:rcp=true',
      target: Target.parse('ecp5:lfe5u-85f:CABGA381:speed=8'),
      board: null,
    ).buildSoC();
    final node = _node(soc.generateDts(), 'ctrl-proto@10010000');
    expect(node, contains('"river,ctrl-proto"'));
    expect(
      node,
      contains('river,jtag-ir = <${RiverDebugSubsystem.ecp5RcpIr}>'),
    );
    await soc.build();
    final sv = soc.dumpSystemVerilog();
    expect(sv, contains('RiverEcp5UserChain'));
    expect(sv, isNot(contains('BSCANE2')));
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('rcp=true on an ice40 target throws a clear error', () async {
    await expectLater(
      _kc705(
        'debug-jtag:rcp=true',
        target: Target.parse('ice40:up5k:sg48'),
        board: null,
      ).buildSoC(),
      throwsA(
        isA<Error>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('rcp'), contains('user chain')),
        ),
      ),
    );
  });

  test('rcp-addr without a 0x prefix is a decimal number', () {
    expect(
      parseRiverDevices([
        'debug-jtag:rcp=true,rcp-addr=10020000',
      ]).single.get<int>('rcp-addr'),
      10020000,
    );
  });

  test('rcp-addr off a 4 KiB boundary throws', () async {
    await expectLater(
      _kc705('debug-jtag:rcp=true,rcp-addr=0x10020800').buildSoC(),
      throwsA(
        isA<Error>().having((e) => e.toString(), 'message', contains('4 KiB')),
      ),
    );
  });

  test('an rcp window on the uart throws', () async {
    await expectLater(
      _kc705('debug-jtag:rcp=true,rcp-addr=0x10000000').buildSoC(),
      throwsA(
        isA<Error>().having(
          (e) => e.toString(),
          'message',
          contains('Overlapping'),
        ),
      ),
    );
  });
}

// The signals that can change [from], through every module on the way.
Set<Logic> _cone(Logic from) {
  final seen = <Logic>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final l = todo.removeLast();
    if (!seen.add(l)) continue;
    final src = l.srcConnection;
    if (src != null) {
      todo.add(src);
    } else if (l.isOutput && l.parentModule != null) {
      todo.addAll(l.parentModule!.inputs.values);
    }
  }
  return seen;
}
