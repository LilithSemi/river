import 'package:river/river.dart';
import 'package:river_emulator/river_emulator.dart';
import 'package:river_maskrom/river_maskrom.dart';
import 'package:test/test.dart';

const _romBase = 0x00010000;
const _flashBase = 0x20000000;
const _flashSize = 0x1000;
const _ramBase = 0x80000000;
const _sentinel = 0xdeadbeef;

RiverCoreConfig _nano() => RiverCoreConfigV1.nano(
  mmu: HarborMmuConfig(
    mxlen: RiscVMxlen.rv32,
    pagingModes: const [RiscVPagingMode.bare],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
  ),
  interrupts: [],
  clock: const HarborClockConfig(
    name: 'test',
    rate: HarborFixedClockRate(10000),
  ),
  resetVector: _romBase,
);

// Stores a0, a1 and the entry address in the RAM, then spins.
const _regImage = <int>[
  0x80000337, // lui  x6, 0x80000
  0x00a32223, // sw   x10, 4(x6)
  0x00b32423, // sw   x11, 8(x6)
  0x00532623, // sw   x5, 12(x6)
  0x0000006f, // jal  x0, 0
];

// Stores the sentinel at the start of the RAM, then spins.
const _image = <int>[
  0x80000337, // lui  x6, 0x80000
  0xdeadc2b7, // lui  x5, 0xdeadc
  0xeef28293, // addi x5, x5, -273
  0x00532023, // sw   x5, 0(x6)
  0x0000006f, // jal  x0, 0
];

Sram _sram(String name, int base, int size) => Sram(
  RiverDevice(
    name: name,
    compatible: 'river,sram',
    range: BusAddressRange(base, size),
    clockFrequency: 10000,
  ),
);

void _putWord(List<int> data, int offset, int word) {
  for (var i = 0; i < 4; i++) {
    data[offset + i] = (word >> (8 * i)) & 0xff;
  }
}

int _word(List<int> data, int offset) =>
    data[offset] |
    data[offset + 1] << 8 |
    data[offset + 2] << 16 |
    data[offset + 3] << 24;

/// The address of the park label in the ROM.
Future<int> _parkPc() async {
  final rom = RiverFlashBoot(
    isa: _nano().isa,
    flashBase: _flashBase,
    flashSize: _flashSize,
  );
  await rom.build();
  return _romBase + rom.emitToSection().symbols[RiverFlashBoot.parkLabel]!;
}

/// Runs the ROM until the PC stays the same. Gives that PC and the RAM.
Future<(int, Sram)> _boot(void Function(List<int> flash) fill) async {
  final config = _nano();
  final rom = RiverFlashBoot(
    isa: config.isa,
    flashBase: _flashBase,
    flashSize: _flashSize,
  );
  await rom.build();
  final romBytes = rom.generateBinary();
  final romMem = _sram('rom', _romBase, 0x400);
  final flash = _sram('flash', _flashBase, _flashSize);
  final ram = _sram('ram', _ramBase, 0x1000);
  romMem.data.setRange(0, romBytes.length, romBytes);
  fill(flash.data);
  final core = RiverCore(
    config,
    memDevices: Map.fromEntries([romMem.mem!, flash.mem!, ram.mem!]),
  );
  var pc = _romBase;
  for (var i = 0; i < 1000; i++) {
    final next = await core.cycle(pc, await core.fetch(pc));
    if (next == pc) return (pc, ram);
    pc = next;
  }
  fail('the program never reached a loop');
}

void _header(List<int> flash, int magic, int length) {
  _putWord(flash, 0, magic);
  _putWord(flash, 4, length);
}

void _validImage(List<int> flash, [List<int> image = _image]) {
  _header(flash, RiverFlashBoot.magic, image.length * 4);
  for (var i = 0; i < image.length; i++) {
    _putWord(flash, RiverFlashBoot.headerBytes + 4 * i, image[i]);
  }
}

void main() {
  test('the program fits the 1 KB boot ROM', () async {
    final rom = RiverFlashBoot(
      isa: _nano().isa,
      flashBase: _flashBase,
      flashSize: 16 << 20,
    );
    await rom.build();
    expect(rom.generateBinary().length, lessThanOrEqualTo(1024));
  });

  test('a valid header runs the image in place', () async {
    final (pc, ram) = await _boot(_validImage);
    expect(pc, _flashBase + RiverFlashBoot.headerBytes + 16);
    expect(_word(ram.data, 0), _sentinel);
  });

  test('a blank flash parks in the ROM', () async {
    final (pc, ram) = await _boot((f) => f.fillRange(0, f.length, 0xff));
    expect(pc, await _parkPc());
    expect(_word(ram.data, 0), 0);
  });

  test('a bad magic parks in the ROM', () async {
    final (pc, _) = await _boot((f) {
      _validImage(f);
      _putWord(f, 0, RiverFlashBoot.magic ^ 1);
    });
    expect(pc, await _parkPc());
  });

  test('a zero length parks in the ROM', () async {
    final (pc, _) = await _boot((f) {
      _validImage(f);
      _putWord(f, 4, 0);
    });
    expect(pc, await _parkPc());
  });

  test('a length past the flash parks in the ROM', () async {
    final (pc, _) = await _boot((f) {
      _validImage(f);
      _putWord(f, 4, _flashSize - RiverFlashBoot.headerBytes + 1);
    });
    expect(pc, await _parkPc());
  });

  test('a length that fills the flash runs the image', () async {
    final (pc, _) = await _boot((f) {
      _validImage(f);
      _putWord(f, 4, _flashSize - RiverFlashBoot.headerBytes);
    });
    expect(pc, _flashBase + RiverFlashBoot.headerBytes + 16);
  });

  test('a0 and a1 are 0 at the image entry', () async {
    final (pc, ram) = await _boot((f) => _validImage(f, _regImage));
    expect(pc, _flashBase + RiverFlashBoot.headerBytes + 16);
    expect(_word(ram.data, 4), 0);
    expect(_word(ram.data, 8), 0);
    expect(_word(ram.data, 12), _flashBase + RiverFlashBoot.headerBytes);
  });

  test('a length near 2^32 parks in the ROM', () async {
    final (pc, _) = await _boot((f) {
      _validImage(f);
      _putWord(f, 4, 0xfffffff8);
    });
    expect(pc, await _parkPc());
  });

  test('a flash no larger than the header is an error', () {
    expect(
      () => RiverFlashBoot(
        isa: _nano().isa,
        flashBase: _flashBase,
        flashSize: RiverFlashBoot.headerBytes,
      ),
      throwsArgumentError,
    );
  });
}
