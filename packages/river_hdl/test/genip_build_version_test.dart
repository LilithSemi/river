import 'dart:convert';
import 'dart:typed_data';

import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

Uint8List _romBytes(HarborMaskRom rom) {
  final bytesPerWord = rom.dataWidth ~/ 8;
  final out = BytesBuilder();
  for (final w in rom.initialData) {
    for (var i = 0; i < bytesPerWord; i++) {
      out.addByte((w >> (8 * i)) & 0xff);
    }
  }
  return out.toBytes();
}

int _find(Uint8List haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var hit = true;
    for (var j = 0; j < needle.length && hit; j++) {
      hit = haystack[i + j] == needle[j];
    }
    if (hit) return i;
  }
  return -1;
}

void main() {
  group('withBuildVersion', () {
    test('puts the record on an 8 byte boundary after the image', () {
      final image = Uint8List.fromList([1, 2, 3]);
      final out = RiverGenIpConfig.withBuildVersion(image, '0.1.0-x');
      expect(out.sublist(0, 3), [1, 2, 3]);
      expect(out.sublist(3, 8), everyElement(0));
      expect(ascii.decode(out.sublist(8, 16)), 'RIVERVER');
      expect(out[16], 7);
      expect(ascii.decode(out.sublist(17, 24)), '0.1.0-x');
      expect(out[24], 0);
      expect(out[25], 0);
      expect(out[26], 0);
      expect(out.length % 8, 0);
    });

    test('refuses a version longer than 255 bytes', () {
      expect(
        () => RiverGenIpConfig.withBuildVersion(Uint8List(0), 'v' * 256),
        throwsArgumentError,
      );
    });

    test('refuses a version that is not ASCII', () {
      expect(
        () => RiverGenIpConfig.withBuildVersion(Uint8List(0), 'vé'),
        throwsArgumentError,
      );
    });
  });

  test('the boot ROM of a built SoC holds the build version', () async {
    const version = '0.1.0-unstable-20261231-abcdef0';
    const path = '/nix/store/0123456789abcdfghijklmnpqrsvwxyz-river-ip-ver';
    final soc = await RiverGenIpConfig(
      name: 'ver',
      cores: const ['rc1-n'],
      clockFrequency: 12000000,
      bootProgram: 'flashboot',
      buildVersion: version,
      buildPath: path,
      devices: parseRiverDevices(['flash=flash:0x20000000:16M']),
    ).buildSoC();
    final rom = _romBytes(soc.peripherals.whereType<HarborMaskRom>().single);
    final at = _find(rom, ascii.encode('RIVERVER'));
    expect(at, greaterThan(0));
    expect(at % 8, 0);
    expect(rom[at + 8], version.length);
    expect(ascii.decode(rom.sublist(at + 9, at + 9 + version.length)), version);
    final p = at + 9 + version.length + 1;
    expect(rom[p], path.length);
    expect(ascii.decode(rom.sublist(p + 1, p + 1 + path.length)), path);
    expect(rom[p + 1 + path.length], 0);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('the boot banner names the core, SoC, version and path', () {
    const cfg = RiverGenIpConfig(
      name: 'estuary_v1',
      cores: ['rc1-f'],
      buildVersion: '0.1.0-x',
      buildPath: '/nix/store/abc-river-ip-estuary_v1',
    );
    expect(
      cfg.bootBanner(['Jumping to FSBL in flash...']),
      'River maskrom (RC1.f, Estuary V1)\r\n'
      'Version: 0.1.0-x\r\n'
      'Path: /nix/store/abc-river-ip-estuary_v1\r\n'
      'Jumping to FSBL in flash...\r\n',
    );
  });

  test('the boot banner leaves out an empty path', () {
    const cfg = RiverGenIpConfig(name: 'delta_v1', cores: ['rc1-f']);
    expect(
      cfg.bootBanner(['Go']),
      'River maskrom (RC1.f, Delta V1)\r\nVersion: unknown\r\nGo\r\n',
    );
  });
}
