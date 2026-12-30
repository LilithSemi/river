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

  RiverCoreConfig base({
    RiverPipelineStages stages = RiverPipelineStages.single,
    ExecutionMode mode = ExecutionMode.inOrder,
    MicrocodeMode microcode = MicrocodeMode.execOnly,
  }) => RiverCoreConfig(
    clock: clock,
    mxlen: RiscVMxlen.rv64,
    extensions: const [],
    interrupts: const [],
    mmu: mmu,
    type: RiverCoreType.general,
    executionMode: mode,
    microcodeMode: microcode,
    pipelineStages: stages,
  );

  test('rc1-f stays single', () {
    final full = RiverCoreConfigV1.full(
      mmu: mmu,
      interrupts: const [],
      clock: clock,
    );
    expect(full.pipelineStages, RiverPipelineStages.single);
  });

  test('experimental tier carries the stage count', () {
    final p = RiverCoreConfigV1.fullPipelined(
      mmu: mmu,
      interrupts: const [],
      clock: clock,
    );
    expect(p.pipelineStages, RiverPipelineStages.five);
    expect(p.branchTargetBuffer, isFalse);
    expect(p.returnAddressStack, isFalse);
    expect(p.impId, riverImpId(1, RiverCoreTier.full));
  });

  test('a pipelined in-order core with microcode is accepted', () {
    expect(() => base(stages: RiverPipelineStages.five), returnsNormally);
  });

  test('a pipelined out-of-order config is rejected', () {
    expect(
      () => base(
        stages: RiverPipelineStages.five,
        mode: ExecutionMode.outOfOrder,
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('pipelineStages'),
        ),
      ),
    );
  });

  test('a pipelined dual-issue config is rejected', () {
    expect(
      () => RiverCoreConfig(
        clock: clock,
        mxlen: RiscVMxlen.rv64,
        extensions: const [],
        interrupts: const [],
        mmu: mmu,
        type: RiverCoreType.general,
        executionMode: ExecutionMode.outOfOrder,
        speculativeFetch: true,
        issueWidth: IssueWidth.dual,
        microcodeMode: MicrocodeMode.execOnly,
        pipelineStages: RiverPipelineStages.five,
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('pipelineStages'),
        ),
      ),
    );
  });

  test('a pipelined core with no microcode is rejected', () {
    expect(
      () =>
          base(stages: RiverPipelineStages.five, microcode: MicrocodeMode.none),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('pipelineStages'),
        ),
      ),
    );
  });

  test('a branch target buffer with the H extension is rejected', () {
    expect(
      () => RiverCoreConfig(
        clock: clock,
        mxlen: RiscVMxlen.rv64,
        extensions: [rvH],
        interrupts: const [],
        mmu: mmu,
        type: RiverCoreType.general,
        executionMode: ExecutionMode.inOrder,
        microcodeMode: MicrocodeMode.execOnly,
        pipelineStages: RiverPipelineStages.five,
        branchTargetBuffer: true,
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('branchTargetBuffer'),
        ),
      ),
    );
  });
}
