import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../adversarial_memory.dart';
import '../core_harness.dart';
import '../matrix_encoders.dart';

/// The store buffer of the five stage pipeline holds virtual addresses. Each
/// test puts a store in it, then changes the translation. The store must go
/// to memory with the translation it had when it retired.
///
/// Page tables: satp A maps VA 0x3000 to PA 0x4000, satp B maps it to PA
/// 0x6000. Both map VA 0 to 0xFFF to the same PA for the code.

const _mret = 0x30200073;
const _ecall = 0x00000073;
const _mtvec = 0x305;
const _mepc = 0x341;
const _mcause = 0x342;
const _mtval = 0x343;
const _mstatus = 0x300;
const _satp = 0x180;
const _sMode = 0x100;
const _handler = 0x400;
const _value = 0x5A5A1234;
const _device = 0x10000000;

final _satpA = (1 << 63) | 0x8;
final _satpB = (1 << 63) | 0xB;

HarborMmuConfig _mmu() => HarborMmuConfig(
  mxlen: RiscVMxlen.rv64,
  pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
  tlbLevels: const [],
  pmp: HarborPmpConfig.none,
  hasSupervisorUserMemory: true,
  hasMakeExecutableReadable: true,
  pma: const HarborPmaConfig(
    regions: [HarborPmaRegion(start: 0, size: 0x10000)],
  ),
);

RiverCoreConfig _five() => RiverCoreConfigV1.fullPipelined(
  interrupts: [],
  mmu: _mmu(),
  clock: const HarborClockConfig(
    name: 'sysclk',
    rate: HarborFixedClockRate(48000000),
  ),
);

class _Prog {
  final words = <int, int>{};
  int at = 0;

  int emit(int w) {
    final pc = at;
    words[at] = w;
    at += 4;
    return pc;
  }

  void dword(int addr, int v) {
    words[addr] = v & 0xFFFFFFFF;
    words[addr + 4] = (v >> 32) & 0xFFFFFFFF;
  }

  void tables() {
    dword(0x8000, 0x2401);
    dword(0x9000, 0x2801);
    dword(0xA000, 0xCF);
    dword(0xA000 + 3 * 8, 0x10C7);
    dword(0xB000, 0x3001);
    dword(0xC000, 0x3401);
    dword(0xD000, 0xCF);
    dword(0xD000 + 3 * 8, 0x18C7);
  }

  /// Sets mtvec, satp A, mepc and mstatus.MPP = S, in machine mode.
  void boot() {
    emit(csr(_mtvec, 22, 1, 0));
    emit(csr(_satp, 20, 1, 0));
    emit(csr(_mepc, 23, 1, 0));
    emit(csr(_mstatus, 24, 2, 0));
  }

  String memString() {
    final maxAddr = words.keys.reduce((a, b) => a > b ? a : b);
    final sb = StringBuffer('@0\n');
    for (var addr = 0; addr <= maxAddr + 4; addr += 4) {
      final w = words[addr] ?? (addr < 0x1000 ? nop : 0);
      for (var b = 0; b < 4; b++) {
        sb.write(((w >> (b * 8)) & 0xFF).toRadixString(16).padLeft(2, '0'));
        sb.write(' ');
      }
    }
    return sb.toString();
  }
}

final _init = {
  Register.x5: _value,
  Register.x6: 0x3000,
  Register.x20: _satpA,
  Register.x21: _satpB,
  Register.x22: _handler,
  Register.x23: _sMode,
  Register.x24: 1 << 11,
  Register.x25: 1 << 17,
  Register.x9: _device,
  Register.x10: 0x2000,
};

Future<void> _run(
  _Prog p,
  int endPc, {
  Map<Register, int> regs = const {},
  Map<int, int> mem = const {},
  void Function(RiverCore core, int cycle)? onCycle,
  AdversarialMemory? memory,
}) async {
  await Simulator.reset();
  p.tables();
  await coreTest(
    p.memString(),
    regs,
    _five(),
    initRegisters: _init,
    nextPc: endPc,
    maxCycles: 20000,
    memStates: mem,
    onCycle: onCycle,
    memory: memory,
  );
}

void main() {
  const slow = Timeout(Duration(hours: 2));

  test('a satp write waits for a queued store', () async {
    final p = _Prog()..boot();
    p.emit(_mret);
    p.at = _sMode;
    p.emit(store(0, 5, 6, 3)); // sd x5, 0(x6)
    p.emit(csr(_satp, 21, 1, 0)); // csrw satp, x21
    p.emit(_ecall);
    p.at = _handler;
    final end = p.emit(nop);
    await _run(p, end + 4, mem: {0x4000: _value, 0x6000: 0});
  }, timeout: slow);

  test('a trap entry waits for a queued store', () async {
    final p = _Prog()..boot();
    p.emit(_mret);
    p.at = _sMode;
    p.emit(store(8, 5, 6, 3)); // sd x5, 8(x6)
    p.emit(_ecall);
    p.at = _handler;
    final end = p.emit(nop);
    await _run(p, end + 4, mem: {0x4008: _value, 0x3008: 0});
  }, timeout: slow);

  test('an MPRV set waits for a queued store', () async {
    final p = _Prog()..boot();
    p.emit(store(16, 5, 6, 3)); // sd x5, 16(x6), physical
    p.emit(csr(_mstatus, 25, 2, 0)); // csrs mstatus, x25
    final end = p.emit(nop);
    await _run(p, end + 4, mem: {0x3010: _value, 0x4010: 0});
  }, timeout: slow);

  test('an MPRV clear waits for a queued store', () async {
    final p = _Prog()..boot();
    p.emit(csr(_mstatus, 25, 2, 0)); // csrs mstatus, x25
    p.emit(store(24, 5, 6, 3)); // sd x5, 24(x6), with the S translation
    p.emit(csr(_mstatus, 25, 3, 0)); // csrc mstatus, x25
    final end = p.emit(nop);
    await _run(p, end + 4, mem: {0x4018: _value, 0x3018: 0});
  }, timeout: slow);

  test('an mret waits for queued stores', () async {
    // Each store is in a different line, and slow bus writes fill the posted
    // slots below the store buffer. So the last stores are still in the
    // buffer, with their virtual addresses, when the mret gets to ID.
    final p = _Prog()..boot();
    for (var i = 0; i < 8; i++) {
      p.emit(store(32 + i * 64, 5, 6, 3)); // sd x5, 32+64i(x6), physical
    }
    p.emit(_mret);
    p.at = _sMode;
    final end = p.emit(nop);
    await _run(
      p,
      end + 4,
      memory: const AdversarialMemory(writeLatency: 20),
      mem: {
        for (var i = 0; i < 8; i++) ...{
          0x3020 + i * 64: _value,
          0x4020 + i * 64: 0,
        },
      },
    );
  }, timeout: slow);

  test(
    'a slow device store ends before an AMO, an mret and an ecall',
    () async {
      // A store to a device is not posted, so its write is still on the bus
      // when the AMO gets to ID. The AMO must wait for its done, else the
      // answer of the write goes to the AMO and the store buffer never pops.
      final p = _Prog()..boot();
      p.emit(store(0, 5, 9, 3)); // sd x5, 0(x9), device
      p.emit(0x005535af); // amoadd.d x11, x5, (x10)
      p.emit(load(0, 10, 3, 12)); // ld x12, 0(x10)
      p.emit(_mret);
      p.at = _sMode;
      p.emit(_ecall);
      p.at = _handler;
      final end = p.emit(nop);
      var sbEmpty = false;
      var owner = -1;
      await _run(
        p,
        end + 4,
        memory: const AdversarialMemory(writeLatency: 40),
        regs: {Register.x11: 0, Register.x12: _value},
        mem: {_device: _value, 0x2000: _value},
        onCycle: (core, cycle) {
          final pipe = core.pipeline as InOrderPipeline;
          final e = pipe.mem.sbEmpty.value;
          final o = pipe.portOwner.value;
          sbEmpty = e.isValid && e.toBool();
          owner = o.isValid ? o.toInt() : -1;
        },
      );
      expect(sbEmpty, isTrue, reason: 'the store buffer is empty at the end');
      expect(owner, 0, reason: 'nothing holds the data port at the end');
    },
    timeout: slow,
  );

  test('a store to an unmapped page traps with no write', () async {
    final p = _Prog()..boot();
    p.emit(_mret);
    p.at = _sMode;
    p.emit(lui(5, 7)); // lui x7, 5 gives 0x5000
    final st = p.emit(store(0, 5, 7, 3)); // sd x5, 0(x7)
    p.emit(iimm(1, 0, 0, 29)); // addi x29, x0, 1, must not run
    p.emit(_ecall);
    p.at = _handler;
    p.emit(csr(_mcause, 0, 2, 26));
    p.emit(csr(_mepc, 0, 2, 27));
    p.emit(csr(_mtval, 0, 2, 28));
    final end = p.emit(nop);
    var sbBusy = 0;
    await _run(
      p,
      end + 4,
      regs: {
        Register.x26: 15,
        Register.x27: st,
        Register.x28: 0x5000,
        Register.x29: 0,
      },
      mem: {0x5000: 0},
      onCycle: (core, cycle) {
        final e = (core.pipeline as InOrderPipeline).mem.sbEmpty.value;
        if (e.isValid && !e.toBool()) sbBusy++;
      },
    );
    expect(sbBusy, 0, reason: 'the faulting store never enters the buffer');
  }, timeout: slow);

  test(
    'a load fault while a divide is busy kills it, then it runs again',
    () async {
      final p = _Prog()..boot();
      p.emit(_mret);
      p.at = _sMode;
      p.emit(iimm(100, 0, 0, 13)); // addi x13, x0, 100
      p.emit(iimm(7, 0, 0, 14)); // addi x14, x0, 7
      p.emit(lui(5, 7)); // lui x7, 5 gives 0x5000
      p.emit(load(0, 7, 3, 11)); // ld x11, 0(x7), page fault after a walk
      p.emit(rtype(1, 14, 13, 4, 12)); // div x12, x13, x14
      p.emit(rtype(0, 0, 12, 0, 15)); // add x15, x12, x0
      p.emit(_ecall);
      p.at = _handler;
      p.emit(csr(_mcause, 0, 2, 26));
      p.emit(iimm(9, 0, 0, 27)); // addi x27, x0, 9
      final skip = p.emit(0);
      p.emit(rtype(0, 0, 12, 0, 29)); // add x29, x12, x0, x12 at the trap
      p.emit(iimm(5, 0, 0, 14)); // addi x14, x0, 5
      p.emit(csr(_mepc, 0, 2, 28));
      p.emit(iimm(4, 28, 0, 28)); // addi x28, x28, 4
      p.emit(csr(_mepc, 28, 1, 0));
      p.emit(_mret);
      final end = p.emit(nop);
      p.words[skip] = branch(end - skip, 27, 26, 0); // beq x26, x27, end
      var busyAtTrap = 0;
      await _run(
        p,
        end + 4,
        regs: {
          Register.x11: 0,
          Register.x12: 20,
          Register.x15: 20,
          Register.x26: 9,
          Register.x29: 0,
        },
        onCycle: (core, cycle) {
          final pipe = core.pipeline as InOrderPipeline;
          final b = pipe.ex.busy.value;
          final t = pipe.mem.memFault.value;
          if (b.isValid && t.isValid && b.toBool() && t.toBool()) busyAtTrap++;
        },
      );
      expect(busyAtTrap, greaterThan(0), reason: 'the divide runs at the trap');
    },
    timeout: slow,
  );
}
