import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _clock = HarborClockConfig(
  name: 'sysclk',
  rate: HarborFixedClockRate(12000000),
);

RiverGenIpConfig _soc(String core) => RiverGenIpConfig(
  name: 'fit',
  cores: [core],
  interconnect: 'wishbone',
  clockFrequency: 12000000,
  devices: parseRiverDevices([
    'sram=sram:0x80000000:128K',
    'clint=clint:0x02000000',
    'uart=uart:0x10000000',
  ]),
);

void main() {
  tearDown(() async => Simulator.reset());

  test('an mcu core gets no pma regions', () {
    expect(
      _soc('rc1-n').buildCoreConfig(_clock, 'rc1-n').mmu.pma.regions,
      isEmpty,
    );
    expect(
      _soc('rc1-mi').buildCoreConfig(_clock, 'rc1-mi').mmu.pma.regions,
      isNotEmpty,
    );
  });

  test('the ice40 microcode roms are block ram', () async {
    final core = RiverCore(
      RiverCoreConfigV1.nano(
        interrupts: [],
        mmu: HarborMmuConfig(
          mxlen: RiscVMxlen.rv32,
          pagingModes: const [RiscVPagingMode.bare],
          tlbLevels: const [],
          pmp: HarborPmpConfig.none,
        ),
        clock: _clock,
      ),
      busConfig: WishboneConfig(addressWidth: 32, dataWidth: 32, selWidth: 4),
      target: const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
    );
    await core.build();
    final sv = core.dumpSystemVerilog();
    for (final rom in ['RiverMicrocodeKeys', 'RiverMicrocodeLookup']) {
      final at = sv.indexOf('module $rom');
      expect(at, greaterThanOrEqualTo(0), reason: rom);
      final body = sv.substring(at, sv.indexOf('endmodule', at));
      expect(body, contains('ram_style = "block"'), reason: rom);
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
