import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

void main() {
  RiverGenIpConfig config(List<Device> devices) => RiverGenIpConfig(
    name: 'address_test',
    cores: ['rc1-f'],
    devices: devices,
  );

  test('the board map uses 32 address bits and 64 data bits', () {
    final c = config([
      Device.parse('sram:0x08000000:64K'),
      Device.parse('sdram:0x80000000:32M'),
      Device.parse('sdio:0x10001000'),
    ]);
    expect(c.buildBusConfig().addressWidth, 32);
    expect(c.buildBusConfig().dataWidth, 64);
    expect(c.buildBusConfig(fullAddress: true).addressWidth, 64);
    expect(c.buildBusConfig().useErr, isTrue);
  });

  test('a device above 4 GiB keeps its physical address', () {
    expect(
      config([
        const Device(
          name: 'high',
          type: 'sram',
          address: 0x100000000,
          size: 4096,
        ),
      ]).busAddressWidth,
      33,
    );
  });

  test('the last byte determines the port width', () {
    expect(
      config([
        const Device(
          name: 'last',
          type: 'sram',
          address: 0xfffff000,
          size: 4096,
        ),
      ]).busAddressWidth,
      32,
    );
    expect(
      config([
        const Device(
          name: 'cross',
          type: 'sram',
          address: 0xfffff000,
          size: 8192,
        ),
      ]).busAddressWidth,
      33,
    );
  });
}
