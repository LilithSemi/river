import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'paged_bus_harness.dart';

/// Svade: a leaf with A clear, or a store through a leaf with D clear, gives
/// the page fault of the access type. The walker must not write the entry.
void main() {
  tearDown(Simulator.reset);

  const root = 0x80000;
  const mid = 0x81000;
  const last = 0x82000;
  const frame = 0x23000;
  const pool = 0x400;
  const va = 0x40001000;
  const satp = (8 << 60) | (root >> 12);

  const fetchFault = 12;
  const loadFault = 13;
  const storeFault = 15;

  int leaf(int flags) => ((frame >> 12) << 10) | flags;

  Future<PagedRun> runCase(int pte, List<int> body) async {
    final program = [
      rvLd(10, 0, pool),
      rvLd(21, 0, pool + 8),
      rvCsrw(rvCsrSatp, 21),
      ...body,
    ];
    final endPc = 4 * program.length;
    program.addAll([rvNop, rvNop, rvNop]);
    return runPaged(
      program,
      endPc,
      cacheable: 0x100000,
      maxCycles: 20000,
      setup: (run) {
        run.store64(pool, va);
        run.store64(pool + 8, satp);
        run.store64(root, pagedLeaf(0, global: true));
        run.store64(root + 8, pagedPointer(mid));
        run.store64(mid, pagedPointer(last));
        run.store64(last + 8, pte);
        run.store64(frame, 0x1234);
      },
    );
  }

  final cases = [
    (
      'a load through a leaf with A clear',
      leaf(0x0F),
      [rvLd(5, 10, 0)],
      loadFault,
    ),
    (
      'a store through a leaf with D clear',
      leaf(0x4F),
      [rvSd(0, 10, 0)],
      storeFault,
    ),
    (
      'a fetch through a leaf with A clear',
      leaf(0x0B),
      [rvJalr(0, 10, 0)],
      fetchFault,
    ),
    // The load puts the leaf with D clear in the data TLB.
    (
      'a store after a load fills the TLB with D clear',
      leaf(0x47),
      [rvLd(5, 10, 0), rvSd(5, 10, 0)],
      storeFault,
    ),
  ];
  for (final (name, pte, body, cause) in cases) {
    test(name, () async {
      final run = await runCase(pte, body);
      expect(run.trapCause, cause);
      expect(run.word(last + 8), pte, reason: 'the walker wrote the entry');
    }, timeout: Timeout(Duration(minutes: 10)));
  }
}
