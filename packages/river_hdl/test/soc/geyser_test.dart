import 'dart:io';

import 'package:geyser/geyser.dart';
import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The estuary-v1-kc705 build of devices.nix with a small sram in place of
// the SPD DDR.
RiverGenIpConfig _kc705(List<String> extra) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  oscFrequencyOverride: 200000000,
  target: Target.parse('spartan7:xc7k325t:ffg900:speed=2'),
  boardName: 'kc705',
  bootProgram: 'xipboot',
  devices: parseRiverDevices([
    'flash_0=flash:0x20000000:16M:ctrl=0x10009000',
    'sram_1=sram:0x08000000:64K',
    'sram_2=sram:0x80000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    'display=display:0x10006000:out=adv7511,memory=sram_2',
    // The sdio DMA puts a second channel on the fabric.
    'sdio=sdio:0x10001000:dma=true,samplefall=false',
    ...extra,
  ], board: 'kc705'),
  pins: [
    for (final spec in const [
      'clk=AD12 DIFF_SSTL15',
      'clk_n=AD11 DIFF_SSTL15',
      'uart_tx=uart@tx:K24 LVCMOS25',
      'uart_rx=uart@rx:M19 LVCMOS25',
      'sdio_sd_clk=AB23 LVCMOS25',
      'sdio_sd_cmd=AB22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat0=AC20 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat1=AA23 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat2=AA22 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_dat3=AC21 LVCMOS25 PULLTYPE=PULLUP',
      'sdio_sd_cd=AA21 LVCMOS25 PULLTYPE=PULLUP',
    ])
      PinAssignment.parse(spec),
  ],
);

// The delta-v1-arty build of devices.nix with a small sram in place of the
// DDR3.
RiverGenIpConfig _arty(List<String> extra) => RiverGenIpConfig(
  name: 'delta_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 25000000,
  oscFrequencyOverride: 100000000,
  target: Target.parse('spartan7:xc7s50:csga324'),
  boardName: 'arty-s7-50',
  bootProgram: 'xipboot',
  devices: parseRiverDevices([
    'flash_0=flash:0x20000000:16M',
    'sram_1=sram:0x08000000:64K',
    'sram_2=sram:0x80000000:64K',
    'clint=clint:0x02000000',
    'plic=plic:0x04000000',
    'uart=uart:0x10000000',
    'sdio=sdio:0x10001000:dma=true,samplefall=true,cd=low',
    ...extra,
  ], board: 'arty-s7-50'),
  pins: [
    for (final spec in const [
      'clk=R2 SSTL135',
      'uart_tx=uart@tx:R12',
      'uart_rx=uart@rx:V12',
      'sdio_sd_clk=N14',
      'sdio_sd_cmd=L18',
      'sdio_sd_dat0=M14',
      'sdio_sd_dat1=M16',
      'sdio_sd_dat2=M17',
      'sdio_sd_dat3=L17',
      'sdio_sd_cd=M18',
    ])
      PinAssignment.parse(spec),
  ],
);

// The issues that the device checks find in [texts] on [board].
String _issues(List<String> texts, {String board = 'kc705'}) => riverDeviceSet()
    .check(
      parseRiverDevices(texts, board: board),
      HarborDeviceContext.fromValues(
        board: HarborBoard.get(board),
        fabricHz: 1,
      ),
    )
    .join('\n');

void main() {
  tearDownAll(Simulator.reset);

  group('the geyser device spec', () {
    test('parses with an 8 KiB window and the leds list', () {
      final d = parseRiverDevices([
        'geyser:0x1000a000:leds=led[1-7]',
      ], board: 'kc705').single;
      expect(d.type, 'geyser');
      expect(d.address, 0x1000a000);
      expect(d.size, geyserDeviceSize);
      expect(d.get<String?>('leds'), 'led[1-7]');
    });

    test('takes the board LED channels with no leds', () {
      final d = parseRiverDevices([
        'geyser:0x1000a000',
      ], board: 'arty-s7-50').single;
      expect(d.get<String?>('leds'), isNull);
    });

    test('rejects an address off an 8 KiB boundary', () {
      expect(
        _issues(['geyser:0x1000b000:leds=led[1]']),
        contains('8 KiB boundary'),
      );
    });

    test('rejects a window on the flash port', () {
      expect(
        _issues([
          'flash_0=flash:0x20000000:16M:ctrl=0x10009000',
          'geyser:0x10008000:leds=led[1]',
        ]),
        contains('flash_0: ctrl: the write port overlaps geyser'),
      );
    });

    test('rejects a window on the control protocol device', () {
      expect(
        _issues(['debug-jtag:rcp=true', 'geyser:0x10010000:leds=led[1]']),
        contains('overlaps the control protocol window of debug_jtag0'),
      );
    });

    test('rejects a window over another device', () {
      expect(
        _issues(['uart=uart:0x10000000', 'geyser:0x10000000:leds=led[1]']),
        contains('overlaps'),
      );
    });

    test('rejects a pin that the board does not have', () {
      expect(_issues(['geyser:0x1000a000:leds=led[8]']), contains('led[8]'));
    });

    test('rejects a pin that is not an LED pin of the board', () {
      expect(
        _issues(['geyser:0x1000a000:leds=btn_c']),
        contains('btn_c is not an LED pin'),
      );
    });

    test('rejects a pin that another geyser drives', () {
      expect(
        _issues([
          'geyser:0x1000a000:leds=led[1-3]',
          'geyser_b=geyser:0x1000c000:leds=led[3]',
        ]),
        contains('led[3] is on another geyser'),
      );
    });

    test('rejects a reversed range', () {
      expect(
        _issues(['geyser:0x1000a000:leds=led[7-1]']),
        contains('led[7-1] is a reversed range'),
      );
    });

    test('rejects more than 16 pins', () {
      expect(
        _issues(['geyser:0x1000a000:leds=led[0-9]/led[0-9]']),
        contains('at most 16 pins'),
      );
    });

    test('rejects a size other than the 8 KiB window', () {
      expect(
        _issues(['geyser:0x1000a000:4K:leds=led[1]']),
        contains('the size is 0x2000'),
      );
    });

    test('rejects a SoC with no main memory', () {
      expect(
        _issues(['geyser:0x1000a000:leds=led[1]']),
        contains('needs a main memory'),
      );
    });

    test('rejects a board with no LED channels and no leds', () {
      expect(
        _issues(['geyser:0x1000a000'], board: 'orangecrab-25f'),
        contains('has no LED channels, give leds='),
      );
    });
  });

  group('a kc705 build with geyser', () {
    late Directory dir;
    late String top;
    late String dts;
    late String asl;
    late String xdc;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_kc705_geyser_');
      final soc = await _kc705([
        'geyser=geyser:0x1000a000:leds=led[1-7]',
      ]).buildSoC();
      await soc.generateAll(dir);
      top = File('${dir.path}/rtl/estuary_v1.sv').readAsStringSync();
      dts = File('${dir.path}/estuary_v1.dts').readAsStringSync();
      asl = File('${dir.path}/estuary_v1.asl').readAsStringSync();
      xdc = File('${dir.path}/estuary_v1.xdc').readAsStringSync();
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    test('led[0] shows the adv7511 ready bit', () {
      expect(top, contains('output logic [7:0] led,'));
      expect(top, contains('.adv7511_ready(led[0])'));
      expect(xdc, contains('[get_ports led[0]]'));
    });

    test('led[1] to led[7] come from the geyser pins in order', () {
      for (var i = 0; i < 7; i++) {
        expect(top, contains('.led_ch0_$i(led[${i + 1}])'), reason: '$i');
        expect(xdc, contains('[get_ports led[${i + 1}]]'), reason: '$i');
      }
      expect(top, isNot(contains("assign led[7:1] = 7'h0;")));
    });

    test('the dts and the acpi tables carry lilithsemi,geyser', () {
      expect(dts, contains('compatible = "lilithsemi,geyser";'));
      expect(dts, contains('reg = <0x1000a000 0x2000>;'));
      expect(asl, contains('lilithsemi,geyser'));
    });
  });

  test('a geyser off an 8 KiB boundary stops the build', () async {
    await expectLater(
      _kc705(['geyser=geyser:0x1000b000:leds=led[1-7]']).buildSoC(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message.toString(),
          'message',
          allOf(contains('geyser'), contains('8 KiB boundary')),
        ),
      ),
    );
  });

  group('an arty build with geyser', () {
    late Directory dir;
    late String top;
    late String xdc;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('river_arty_geyser_');
      final soc = await _arty(['geyser=geyser:0x1000a000']).buildSoC();
      await soc.generateAll(dir);
      top = File('${dir.path}/rtl/delta_v1.sv').readAsStringSync();
      xdc = File('${dir.path}/delta_v1.xdc').readAsStringSync();
    });

    tearDownAll(() => dir.deleteSync(recursive: true));

    test('the geyser dma is on the dma channel', () {
      String instance(String name) => RegExp(
        '^\\w+\\s+$name\\(.*\\);\$',
        multiLine: true,
      ).firstMatch(top)!.group(0)!;
      expect(instance('fabric_dma'), contains('.geyser_core_dma_ARADDR('));
      expect(
        instance('fabric_primary'),
        isNot(contains('.geyser_core_dma_ARADDR(')),
      );
    });

    test('the board LED channel drives the ten LED pins', () {
      expect(top, contains('output logic [3:0] led,'));
      final pins = [
        'led[0]',
        'led[1]',
        'led[2]',
        'led[3]',
        'led0_r',
        'led0_g',
        'led0_b',
        'led1_r',
        'led1_g',
        'led1_b',
      ];
      for (final (i, pin) in pins.indexed) {
        expect(top, contains('.led_ch0_$i($pin)'), reason: pin);
        final site = HarborBoard.get('arty-s7-50').pins[pin]!.split(' ').first;
        expect(
          xdc,
          contains('{PACKAGE_PIN $site IOSTANDARD LVCMOS33} [get_ports $pin]'),
          reason: pin,
        );
      }
    });
  });
}
