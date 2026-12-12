import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class Cpu extends BridgeModule {
  Cpu() : super('PhaseCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = addInterface(
      WishboneInterface(WishboneConfig(addressWidth: 32, dataWidth: 32)),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final signal in port.getPorts([PairDirection.fromProvider]).values) {
      signal <= Const(0, width: signal.width);
    }
  }
}

HarborClockConfig clock(String name, [int hz = 60000000]) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: 60000000,
    );

HarborSoC soc() => HarborSoC(
  name: 'phase_test',
  compatible: 'test,phase',
  target: const HarborSimTarget(frequency: 60000000),
  clocks: [clock('source')],
  fabricClockDomain: 'bus',
);

void main() {
  tearDown(Simulator.reset);
  test('two copies of one clock can share a synchronous fabric', () {
    final s = soc();
    final source = s.clockDomain('source')!;
    final bus = s.addClockDomainFromNet(
      clock('bus'),
      source.clk.named('bus_copy'),
      phaseAlignedWith: 'source',
    );
    final core = s.addClockDomainFromNet(
      clock('core'),
      source.clk.named('core_copy'),
      phaseAlignedWith: 'source',
    );
    expect(identical(core.clk, bus.clk), isFalse);
    s.addPeripheral(
      HarborUart(
        baseAddress: 0x10000000,
        busAddressWidth: 32,
        busDataWidth: 32,
      ),
      clockDomainName: 'core',
    );
    s.addMaster(Cpu(), clockDomainName: 'core');
    expect(s.buildFabric, returnsNormally);
  });
  test(
    'equal frequency without a phase relationship still needs a crossing',
    () {
      final s = soc();
      final source = s.clockDomain('source')!;
      s.addClockDomainFromNet(clock('bus'), source.clk.named('bus_copy'));
      s.addClockDomainFromNet(clock('other'), Logic(name: 'other_clock'));
      s.addPeripheral(
        HarborUart(
          baseAddress: 0x10000000,
          busAddressWidth: 32,
          busDataWidth: 32,
        ),
        clockDomainName: 'other',
      );
      s.addMaster(Cpu());
      expect(s.buildFabric, throwsStateError);
    },
  );
  test('a missing source or different rate cannot declare aligned phases', () {
    final s = soc();
    final clk = s.clockDomain('source')!.clk;
    expect(
      () => s.addClockDomainFromNet(
        clock('bad'),
        clk,
        phaseAlignedWith: 'missing',
      ),
      throwsArgumentError,
    );
    expect(
      () => s.addClockDomainFromNet(
        clock('slow', 30000000),
        clk,
        phaseAlignedWith: 'source',
      ),
      throwsArgumentError,
    );
  });
}
