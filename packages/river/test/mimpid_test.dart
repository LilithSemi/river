import 'package:river/river.dart';
import 'package:test/test.dart';

void main() {
  final clock = HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  );
  HarborMmuConfig mmu(RiscVMxlen mxlen) => HarborMmuConfig(
    mxlen: mxlen,
    pagingModes: const [RiscVPagingMode.bare],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
  );
  final rv32 = mmu(RiscVMxlen.rv32);
  final rv64 = mmu(RiscVMxlen.rv64);

  test('riverImpId packs the version, tier and revision', () {
    expect(riverImpId(1, RiverCoreTier.nano), 0x00010100);
    expect(riverImpId(1, RiverCoreTier.full), 0x00010400);
    expect(riverImpId(2, RiverCoreTier.macro, revision: 3), 0x00020503);
  });

  test('riverImpId refuses values that do not fit their field', () {
    expect(() => riverImpId(0, RiverCoreTier.full), throwsArgumentError);
    expect(() => riverImpId(256, RiverCoreTier.full), throwsArgumentError);
    expect(
      () => riverImpId(1, RiverCoreTier.full, revision: 256),
      throwsArgumentError,
    );
  });

  test('each RC1 profile reports its tier in mimpid', () {
    final cores = {
      RiverCoreConfigV1.nano(mmu: rv32, interrupts: [], clock: clock): 0x10100,
      RiverCoreConfigV1.micro(mmu: rv32, interrupts: [], clock: clock): 0x10200,
      RiverCoreConfigV1.small(mmu: rv64, interrupts: [], clock: clock): 0x10300,
      RiverCoreConfigV1.full(mmu: rv64, interrupts: [], clock: clock): 0x10400,
      RiverCoreConfigV1.macro(mmu: rv64, interrupts: [], clock: clock): 0x10500,
    };
    for (final MapEntry(key: core, value: impId) in cores.entries) {
      expect(core.impId, impId);
    }
  });

  test('the nano revision goes in bits 7:0 of impId', () {
    final core = RiverCoreConfigV1.nano(
      mmu: rv32,
      interrupts: [],
      clock: clock,
      revision: 3,
    );
    expect(core.impId, 0x00010103);
  });
}
