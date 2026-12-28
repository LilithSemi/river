import 'package:river/river.dart';
import 'package:test/test.dart';

void main() {
  final clock = HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  );
  final mmu = HarborMmuConfig(
    mxlen: RiscVMxlen.rv64,
    pagingModes: const [RiscVPagingMode.bare],
    tlbLevels: const [],
    pmp: HarborPmpConfig.none,
  );

  test('rc1-f has Zihpm after Zicntr', () {
    final full = RiverCoreConfigV1.full(
      mmu: mmu,
      interrupts: const [],
      clock: clock,
    );
    expect(full.hpmCounters, greaterThan(0));
    final i = full.extensions.indexOf(rvZicntr);
    expect(full.extensions[i + 1], rvZihpm);
    final dt = full.isa.dtIsaExtensions;
    expect(dt, contains('zihpm'));
    expect(dt.indexOf('zihpm'), greaterThan(dt.indexOf('zicntr')));
    expect(full.isa.dtIsaString, contains('_zicntr_zicsr_zifencei_zihpm'));
  });

  test('a tier with no counters has no Zihpm', () {
    final small = RiverCoreConfigV1.small(
      mmu: mmu,
      interrupts: const [],
      clock: clock,
    );
    expect(small.hpmCounters, 0);
    expect(small.extensions, isNot(contains(rvZihpm)));
    expect(small.isa.dtIsaExtensions, isNot(contains('zihpm')));
  });

  test('the counter count sets Zihpm on any config', () {
    RiverCoreConfig config(int hpmCounters) => RiverCoreConfig(
      clock: clock,
      mxlen: RiscVMxlen.rv64,
      extensions: [rvZicsr, rvZicntr],
      interrupts: const [],
      mmu: mmu,
      type: RiverCoreType.general,
      hpmCounters: hpmCounters,
    );
    expect(config(4).extensions, [rvZicsr, rvZicntr, rvZihpm]);
    expect(config(0).extensions, [rvZicsr, rvZicntr]);
  });
}
