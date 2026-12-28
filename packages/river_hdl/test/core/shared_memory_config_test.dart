import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborMmuConfig _mmu(List<RiscVPagingMode> modes) => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: modes,
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
  pma: const HarborPmaConfig(
    regions: [HarborPmaRegion(start: 0, size: 0x10000)],
  ),
);

const _clock = HarborClockConfig(
  name: 'sysclk',
  rate: HarborFixedClockRate(48000000),
);

RiverCore _core(RiverCoreConfig config, HarborFabricKind kind) => RiverCore(
  config,
  busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
  fabricKind: kind,
  sharedMemory: true,
);

final _sv39 = [RiscVPagingMode.bare, RiscVPagingMode.sv39];

// A core that shares memory with another hart needs exclusive accesses on
// the bus. A shape that cannot give them must stop the build.
void main() {
  tearDown(Simulator.reset);

  test('shared memory on Wishbone throws', () {
    final config = RiverCoreConfigV1.full(
      interrupts: [],
      mmu: _mmu(_sv39),
      clock: _clock,
    );
    expect(
      () => _core(config, HarborFabricKind.wishbone),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('sharedMemory'), contains('fabricKind')),
        ),
      ),
    );
  });

  test('shared memory with no physical caches throws', () {
    final config = RiverCoreConfigV1.full(
      interrupts: [],
      mmu: _mmu(const [RiscVPagingMode.bare]),
      clock: _clock,
    );
    expect(
      () => _core(config, HarborFabricKind.axi4),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('sharedMemory'), contains('physical caches')),
        ),
      ),
    );
  });

  test('shared memory on the out-of-order core throws', () {
    final config = RiverCoreConfigV1.macro(
      interrupts: [],
      mmu: _mmu(_sv39),
      clock: _clock,
    );
    expect(
      () => _core(config, HarborFabricKind.axi4),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('sharedMemory'), contains('executionMode')),
        ),
      ),
    );
  });
}
