import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

void main() {
  RiverGenIpConfig config(List<String> devices) => RiverGenIpConfig(
    name: 'address_test',
    cores: ['rc1-f'],
    devices: parseRiverDevices(devices),
  );

  test('the board map uses 32 address bits and 64 data bits', () {
    final c = config([
      'sram:0x08000000:64K',
      'sdram:0x80000000:32M',
      'sdio:0x10001000',
    ]);
    expect(c.buildBusConfig().addressWidth, 32);
    expect(c.buildBusConfig().dataWidth, 64);
    expect(c.buildBusConfig(fullAddress: true).addressWidth, 64);
    expect(c.buildBusConfig().useErr, isTrue);
  });

  test('a device above 4 GiB keeps its physical address', () {
    expect(config(['high=sram:0x100000000:4K']).busAddressWidth, 33);
  });

  test('the last byte determines the port width', () {
    expect(config(['last=sram:0xfffff000:4K']).busAddressWidth, 32);
    expect(config(['cross=sram:0xfffff000:8K']).busAddressWidth, 33);
  });
}
