import 'package:river/river.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'paged_bus_harness.dart';

/// rc1-f on a bus with a 32 bit address. A physical address with a bit set
/// above the bus must give an access fault and must not reach the memory
/// that has the same low 32 bits.
void main() {
  tearDown(Simulator.reset);

  const root = 0x80000;
  const mid = 0x81000;
  const last = 0x82000;
  const high = 0x100000000;
  // The low 32 bits of each high address of the cases. No case may read it.
  const alias = 0x30000;
  const topFrame = 0xFFFFF000;
  const pool = 0x400;
  const results = 0x34000;

  const loadFault = 5;
  const storeFault = 7;
  const fetchFault = 1;

  // Virtual pages: 1 has a leaf above the bus, 2 is at the top of the bus.
  // Gigabyte 2 has a table pointer above the bus.
  const vaHighLeaf = 0x40001000;
  const vaTop = 0x40002000;
  const vaHighPointer = 0x80001000;
  const satp = (8 << 60) | (root >> 12);

  void tables(PagedRun run) {
    run.store64(root, pagedLeaf(0, global: true));
    run.store64(root + 8, pagedPointer(mid));
    run.store64(root + 16, pagedPointer(high + alias));
    run.store64(mid, pagedPointer(last));
    run.store64(last + 8, pagedLeaf(high + alias));
    run.store64(last + 16, pagedLeaf(topFrame));
    run.store64(topFrame + 0xFF8, 0x1122334455667788);
    run.store64(alias, 0x0BAD0BAD0BAD0BAD);
    run.store64(alias + 8, 0x0BAD0BAD0BAD0BAD);
  }

  /// Loads x10 with [address] and x21 with satp, then runs [body].
  Future<(PagedRun, List<int>)> runCase(
    int address,
    List<int> body, {
    required bool paging,
  }) async {
    final program = [
      rvLd(10, 0, pool),
      rvLd(21, 0, pool + 8),
      rvLd(20, 0, pool + 16),
      if (paging) rvCsrw(rvCsrSatp, 21),
      ...body,
    ];
    final endPc = 4 * program.length;
    program.addAll([rvNop, rvNop, rvNop]);
    final aliasAccess = <int>[];
    final run = await runPaged(
      program,
      endPc,
      addressWidth: 32,
      privilege: paging ? PrivilegeMode.supervisor : PrivilegeMode.machine,
      maxCycles: 6000,
      setup: (run) {
        run.store64(pool, address);
        run.store64(pool + 8, satp);
        run.store64(pool + 16, results);
        tables(run);
        run.onRead = (a) {
          if (a >= alias && a < alias + 0x1000) aliasAccess.add(a);
        };
        run.onWrite = (a) {
          if (a >= alias && a < alias + 0x1000) aliasAccess.add(a);
        };
      },
    );
    return (run, aliasAccess);
  }

  final load = [rvLd(5, 10, 0)];
  final store = [rvSd(21, 10, 0)];
  final jump = [rvJalr(1, 10, 0)];

  for (final (name, address, body, paging, cause) in [
    ('bare load', high + alias, load, false, loadFault),
    ('bare store', high + alias, store, false, storeFault),
    ('bare fetch', high + alias, jump, false, fetchFault),
    ('Sv39 load through a leaf', vaHighLeaf, load, true, loadFault),
    ('Sv39 store through a leaf', vaHighLeaf, store, true, storeFault),
    ('Sv39 fetch through a leaf', vaHighLeaf, jump, true, fetchFault),
    ('Sv39 load through a table pointer', vaHighPointer, load, true, loadFault),
    (
      'Sv39 fetch through a table pointer',
      vaHighPointer,
      jump,
      true,
      fetchFault,
    ),
  ]) {
    test('$name above the bus is an access fault', () async {
      final (run, aliasAccess) = await runCase(address, body, paging: paging);
      expect(run.trapCause, cause);
      expect(aliasAccess, isEmpty, reason: 'the access reached an alias');
      expect(run.word(alias), 0x0BAD0BAD0BAD0BAD);
    }, timeout: Timeout(Duration(minutes: 20)));
  }

  for (final paging in [false, true]) {
    test(
      '${paging ? 'Sv39' : 'bare'} load and store at the top of the bus work',
      () async {
        final (run, _) = await runCase(
          paging ? vaTop + 0xFF8 : topFrame + 0xFF8,
          [
            rvLd(5, 10, 0),
            rvSd(5, 20, 0),
            rvSd(20, 10, -8),
            rvLd(6, 10, -8),
            rvSd(6, 20, 8),
          ],
          paging: paging,
        );
        expect(run.trapCause, isNull);
        expect(run.reached, isTrue);
        expect(run.word(results), 0x1122334455667788);
        expect(run.word(topFrame + 0xFF0), results);
        expect(run.word(results + 8), results);
      },
      timeout: Timeout(Duration(minutes: 20)),
    );
  }
}
