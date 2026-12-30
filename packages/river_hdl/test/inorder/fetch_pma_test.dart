import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';
import 'five_harness.dart';

/// The MMU checks the physical address of each fetch against the PMA. A
/// fetch from a region that is not executable, or from no region, is an
/// instruction access fault with no bus access.

const _mret = 0x30200073;
const _mtvec = 0x305;
const _mepc = 0x341;
const _mcause = 0x342;
const _mtval = 0x343;
const _mstatus = 0x300;
const _satp = 0x180;
const _handler = 0x400;
const _device = 0x10000000;

HarborMmuConfig _mmu() => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
  pma: const HarborPmaConfig(
    regions: [
      HarborPmaRegion(start: 0, size: 0x10000),
      HarborPmaRegion.io(start: _device, size: 0x1000),
    ],
  ),
);

void main() {
  const slow = Timeout(Duration(hours: 1));

  bool high(Logic l) => l.value.isValid && l.value.toBool();
  bool inPage(Logic l, int page) =>
      l.value.isValid && l.value.toInt() >> 12 == page >> 12;

  // Runs [p] to [end]. Gives the cycles with a bus access to the device
  // page, the cycles with a fetch request to [vaPage], and the cycles where
  // a page walk starts.
  Future<(FiveRun, List<int>, List<int>, List<int>)> run(
    FiveProg p,
    int end,
    Map<Register, int> init, {
    int vaPage = _device,
  }) async {
    final hits = <int>[];
    final asks = <int>[];
    final walks = <int>[];
    Logic? walking;
    var walked = false;
    final r = await runFive(
      p,
      end,
      config: fiveConfig(mmu: _mmu()),
      init: init,
      onCycle: (core, cycle) {
        walking ??= core.subModules
            .whereType<RiverMmu>()
            .first
            .internalSignals
            .firstWhere((s) => s.name == 'walking');
        final now = high(walking!);
        if (now && !walked) walks.add(cycle);
        walked = now;
        if (high(core.output('dataBus_CYC')) &&
            inPage(core.output('dataBus_ADR'), _device)) {
          hits.add(cycle);
        }
        if (high(core.pipeline.output('memFetchRead_en')) &&
            inPage(core.pipeline.output('memFetchRead_addr'), vaPage)) {
          asks.add(cycle);
        }
      },
    );
    return (r, hits, asks, walks);
  }

  test('a jump to a device region traps with an access fault', () async {
    final p = FiveProg();
    p.emit(csr(_mtvec, 22, 1, 0)); // csrw mtvec, x22
    p.emit(lui(_device >> 12, 7)); // lui x7, device
    p.emit(iimm(0x12, 7, 0, 7)); // addi x7, x7, 0x12
    p.emit(jalr(0, 7, 0)); // jalr x0, 0(x7)
    p.emit(iimm(1, 0, 0, 29)); // addi x29, x0, 1, must not run
    p.at = _handler;
    p.emit(csr(_mcause, 0, 2, 26));
    p.emit(csr(_mepc, 0, 2, 27));
    p.emit(csr(_mtval, 0, 2, 28));
    final end = p.emit(nop);
    final (r, hits, _, _) = await run(p, end + 4, {Register.x22: _handler});
    expect(hits, isEmpty, reason: 'the fetch must not go to the bus');
    expect(regOf(r.core, 26), 1, reason: 'mcause');
    expect(regOf(r.core, 27), _device + 0x12, reason: 'mepc');
    expect(regOf(r.core, 28), _device + 0x12, reason: 'mtval');
    expect(regOf(r.core, 29), 0);
  }, timeout: slow);

  test(
    'a stale target on an executable page of a device is not fetched',
    () async {
      // VA 0 maps the code at PA 0. VA 0x5000 maps the device with X set.
      final p = FiveProg();
      p.dword(0x8000, 0x2401);
      p.dword(0x9000, 0x2801);
      p.dword(0xA000, 0xCF);
      p.dword(0xA000 + 5 * 8, ((_device >> 12) << 10) | 0xCF);
      p.emit(csr(_mtvec, 22, 1, 0));
      p.emit(csr(_satp, 20, 1, 0));
      p.emit(csr(_mepc, 23, 1, 0));
      p.emit(csr(_mstatus, 24, 2, 0)); // MPP = S
      p.emit(_mret);
      p.at = 0x100;
      p.emit(lui(5, 7)); // lui x7, 5 gives 0x5000
      p.emit(nop);
      final jump = p.emit(jalr(0, 7, 0)); // 0x108: jalr x0, 0(x7)
      p.at = 0x180;
      p.emit(nop);
      p.emit(nop);
      final end = p.emit(nop);
      // The first jump traps. The handler sets the target to 0x180 and runs
      // the jump again, which the BTB predicts to 0x5000.
      p.at = _handler;
      p.emit(csr(_mcause, 0, 2, 26));
      p.emit(iimm(0x180, 0, 0, 7)); // addi x7, x0, 0x180
      p.emit(csr(_mepc, 25, 1, 0)); // csrw mepc, x25
      p.emit(_mret);
      final (r, hits, asks, walks) = await run(p, end + 4, {
        Register.x20: (1 << 63) | 0x8,
        Register.x22: _handler,
        Register.x23: 0x100,
        Register.x24: 1 << 11,
        Register.x25: jump,
      }, vaPage: 0x5000);
      final again = r.retired[_handler + 4]!.first;
      expect(
        asks.where((c) => c > again),
        isNotEmpty,
        reason: 'the BTB predicts 0x5000 for the second jump',
      );
      expect(
        hits.where((c) => c > again),
        isEmpty,
        reason: 'the predicted fetch must not go to the bus',
      );
      expect(hits, isEmpty, reason: 'the first fetch must not go to the bus');
      expect(regOf(r.core, 26), 1, reason: 'mcause of the first jump');
      expect(
        r.retired[_handler + 4]!.length,
        1,
        reason: 'the predicted fetch must not trap',
      );
      expect(
        walks.where((c) => c > again),
        isEmpty,
        reason: 'a blocked fetch must keep the TLBs',
      );
    },
    timeout: slow,
  );

  test('a reset vector in no executable region throws', () {
    final config = RiverCoreConfigV1.fullPipelined(
      interrupts: [],
      mmu: _mmu(),
      clock: fiveClock,
      resetVector: _device,
    ).copyWith(branchTargetBuffer: true, returnAddressStack: true);
    expect(
      () => RiverCore(
        config,
        busConfig: WishboneConfig(addressWidth: 64, dataWidth: 64, selWidth: 8),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('reset vector 0x10000000'),
        ),
      ),
    );
  });
}
