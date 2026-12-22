import 'package:harbor/harbor.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

RiverGenIpConfig _kc705({List<Device> extra = const []}) => RiverGenIpConfig(
  name: 'estuary_v1',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 75000000,
  boardName: 'kc705',
  devices: [
    Device.parse('sram:0x08000000:64K'),
    Device.parse('clint:0x02000000'),
    Device.parse('plic:0x04000000'),
    Device.parse('uart:0x10000000:ns16550a'),
    ...extra,
  ],
);

void main() {
  tearDown(() async => Simulator.reset());

  test('the kc705 target has the differential clock and speed grade 2', () {
    final t = _kc705().effectiveTarget! as FpgaTarget;
    expect(t.clockNPortName, 'clk_n');
    expect(t.speedGrade, '2');
    final h =
        t.toHarborTarget(topCell: 'estuary_v1', frequency: 75000000)
            as HarborFpgaTarget;
    expect(h.clockNPortName, 'clk_n');
    expect(h.speedGrade, '2');
  });
}
