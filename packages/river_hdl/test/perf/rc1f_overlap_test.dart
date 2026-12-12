import 'package:river/river.dart';
import 'package:test/test.dart';

/// Why rc1-f cannot overlap its front end.
///
/// 20.71 of the 43.6 cycles rc1-f spends per instruction on silicon do not
/// scale with microcode steps. That fixed part is the front end running in
/// series: a fetch cannot start until the previous instruction retires,
/// because the tier leaves fetchOutstanding at 1 with no prefetch and no
/// speculation.
///
/// It cannot be fixed by configuration, and these cases pin why, so the next
/// person to reach for the knobs reads the constraint instead of discovering
/// it. Lifting any of them is new RTL: an overlapped in-order front end, and
/// prefetch that understands compressed instructions.
HarborMmuConfig _mmu() => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
);

RiverCoreConfig _variant({
  bool prefetch = false,
  int outstanding = 1,
  bool speculative = false,
  List<RiscVExtension> extensions = const [],
}) => RiverCoreConfig(
  mmu: _mmu(),
  interrupts: const [],
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
  mxlen: RiscVMxlen.rv64,
  extensions: extensions.isEmpty
      ? [rv64i, rv32i, rvC, rvZicsr, rvZifencei, rvM, rvPriv]
      : extensions,
  type: RiverCoreType.general,
  executionMode: ExecutionMode.inOrder,
  issueWidth: IssueWidth.single,
  microcodeMode: MicrocodeMode.full,
  prefetchFetch: prefetch,
  fetchOutstanding: outstanding,
  speculativeFetch: speculative,
);

void main() {
  test('more than one outstanding fetch requires prefetch', () {
    expect(
      () => _variant(outstanding: 4),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('fetchOutstanding > 1 requires prefetchFetch'),
        ),
      ),
    );
  });

  test('prefetch requires the speculative front end', () {
    expect(
      () => _variant(prefetch: true, outstanding: 4),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('prefetchFetch=true requires speculativeFetch=true'),
        ),
      ),
    );
  });

  test('the speculative front end requires out-of-order execution', () {
    expect(
      () => _variant(speculative: true),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('speculativeFetch requires executionMode=outOfOrder'),
        ),
      ),
    );
  });

  test('prefetch does not support the compressed extension', () {
    // Even with the chain satisfied, C blocks it, and rc1-f carries C.
    expect(
      () => _variant(prefetch: true, outstanding: 4, speculative: true),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('does not yet support the compressed'),
        ),
      ),
    );
  });

  test('rc1-f ships with the front end serialized', () {
    final cfg = RiverCoreConfigV1.full(
      interrupts: [],
      mmu: _mmu(),
      clock: const HarborClockConfig(
        name: 'sysclk',
        rate: HarborFixedClockRate(48000000),
      ),
    );
    expect(cfg.fetchOutstanding, 1);
    expect(cfg.prefetchFetch, isFalse);
    expect(cfg.speculativeFetch, isFalse);
    expect(cfg.branchPredictor, BranchPredictor.none);
    expect(cfg.loadStoreQueue, LoadStoreQueue.none);
  });
}
