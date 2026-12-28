import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'two_core_harness.dart';

void main() {
  tearDown(Simulator.reset);

  // Each hart adds 1 to the doubleword at 0x6000 32 times.
  test('amoadd from both harts gives the exact count', () async {
    final program = [
      0x00006537, // lui x10, 6
      0x00100293, // addi x5, x0, 1
      0x02000613, // addi x12, x0, 32
      0x0055302f, // amoadd.d x0, x5, (x10)
      0xfff60613, // addi x12, x12, -1
      0xfe061ce3, // bne x12, x0, -8
      0x0000006f, // jal x0, 0
    ];
    final run = await runTwoCores(
      program,
      program,
      endPc0: 0x18,
      endPc1: 0x1018,
    );
    // ignore: avoid_print
    print(
      'RESULT amoadd: ${run.cycles} cycles, reached ${run.reached}, '
      'count ${run.word(0x6000)}, writes ${run.writes}',
    );
    expect(run.reached, [true, true], reason: 'a hart did not finish');
    expect(run.word(0x6000), 64);
  }, timeout: Timeout(Duration(minutes: 120)));

  // Each hart takes the LR/SC lock at 0x6100 16 times and adds 1 to the
  // counter at 0x6108 with a plain load and store.
  test('an LR/SC lock passes between the harts', () async {
    final program = [
      0x00006537, // lui x10, 6
      0x10050513, // addi x10, x10, 0x100
      0x01000613, // addi x12, x0, 16
      0x00100693, // addi x13, x0, 1
      0x100532af, // lr.d x5, (x10)
      0xfe029ee3, // bne x5, x0, -4
      0x18d532af, // sc.d x5, x13, (x10)
      0xfe029ae3, // bne x5, x0, -12
      0x00853303, // ld x6, 8(x10)
      0x00130313, // addi x6, x6, 1
      0x00653423, // sd x6, 8(x10)
      0x0310000f, // fence rw, w
      0x00053023, // sd x0, 0(x10)
      0xfff60613, // addi x12, x12, -1
      0xfc061ce3, // bne x12, x0, -40
      0x0000006f, // jal x0, 0
    ];
    final run = await runTwoCores(
      program,
      program,
      endPc0: 0x3c,
      endPc1: 0x103c,
    );
    // ignore: avoid_print
    print(
      'RESULT lock: ${run.cycles} cycles, reached ${run.reached}, '
      'lock ${run.word(0x6100)}, count ${run.word(0x6108)}',
    );
    expect(run.reached, [true, true], reason: 'a hart did not get the lock');
    expect(run.word(0x6108), 32);
  }, timeout: Timeout(Duration(minutes: 120)));

  // Hart 1 has the line at 0x6200 in its cache when hart 0 writes it. The
  // delay loops put the load of hart 1 before the store of hart 0, and the
  // store of the flag before the first flag load of hart 1.
  test('a cached line sees the other hart\'s store after the flag', () async {
    final hart0 = [
      0x00006537, // lui x10, 6
      0x01000613, // addi x12, x0, 16
      0xfff60613, // addi x12, x12, -1
      0xfe061ee3, // bne x12, x0, -4
      0x05500293, // addi x5, x0, 0x55
      0x20553023, // sd x5, 0x200(x10)
      0x0110000f, // fence w, w
      0x00100313, // addi x6, x0, 1
      0x28653023, // sd x6, 0x280(x10)
      0x0000006f, // jal x0, 0
    ];
    final hart1 = [
      0x00006537, // lui x10, 6
      0x20053383, // ld x7, 0x200(x10)
      0x04000613, // addi x12, x0, 64
      0xfff60613, // addi x12, x12, -1
      0xfe061ee3, // bne x12, x0, -4
      0x28053303, // ld x6, 0x280(x10)
      0xfe030ee3, // beq x6, x0, -4
      0x20053383, // ld x7, 0x200(x10)
      0x30753023, // sd x7, 0x300(x10)
      0x0000006f, // jal x0, 0
    ];
    final run = await runTwoCores(hart0, hart1, endPc0: 0x24, endPc1: 0x1024);
    // ignore: avoid_print
    print(
      'RESULT stale: ${run.cycles} cycles, reached ${run.reached}, '
      'seen 0x${run.word(0x6300).toRadixString(16)}',
    );
    expect(run.reached, [true, true], reason: 'a hart did not finish');
    expect(run.word(0x6300), 0x55);
  }, timeout: Timeout(Duration(minutes: 120)));

  // Both harts run one program. First each hart adds 1 to its own counter
  // 8 times with LR/SC (0x6400 and 0x6480, two granules). Then both add 1 to
  // the counter at 0x6500 8 times. Each hart counts its failed SCs per part
  // and stores them at 0x6600 + 0x80 * hart.
  test('each hart has its own reservation slot', () async {
    final program = [
      0x00006537, // lui x10, 6
      0x40050513, // addi x10, x10, 0x400
      0xf14025f3, // csrr x11, mhartid
      0x00759593, // slli x11, x11, 7
      0x00b50733, // add x14, x10, x11
      0x00800613, // addi x12, x0, 8
      0x00000793, // addi x15, x0, 0
      0x100732af, // lr.d x5, (x14)
      0x00128293, // addi x5, x5, 1
      0x1857332f, // sc.d x6, x5, (x14)
      0x006033b3, // sltu x7, x0, x6
      0x007787b3, // add x15, x15, x7
      0xfe0316e3, // bne x6, x0, -20
      0xfff60613, // addi x12, x12, -1
      0xfe0612e3, // bne x12, x0, -28
      0x10050693, // addi x13, x10, 0x100
      0x00800613, // addi x12, x0, 8
      0x00000813, // addi x16, x0, 0
      0x1006b2af, // lr.d x5, (x13)
      0x00128293, // addi x5, x5, 1
      0x1856b32f, // sc.d x6, x5, (x13)
      0x006033b3, // sltu x7, x0, x6
      0x00780833, // add x16, x16, x7
      0xfe0316e3, // bne x6, x0, -20
      0xfff60613, // addi x12, x12, -1
      0xfe0612e3, // bne x12, x0, -28
      0x20050893, // addi x17, x10, 0x200
      0x00b888b3, // add x17, x17, x11
      0x00f8b023, // sd x15, 0(x17)
      0x0108b423, // sd x16, 8(x17)
      0x0000006f, // jal x0, 0
    ];
    final run = await runTwoCores(
      program,
      program,
      endPc0: 0x78,
      endPc1: 0x1078,
    );
    final fails = [
      for (final h in [0, 1])
        [run.word(0x6600 + 0x80 * h), run.word(0x6608 + 0x80 * h)],
    ];
    // ignore: avoid_print
    print(
      'RESULT slots: ${run.cycles} cycles, reached ${run.reached}, '
      'monitor ${run.exclusive.runs}, own ${run.word(0x6400)} '
      '${run.word(0x6480)}, shared ${run.word(0x6500)}, failed SCs $fails',
    );
    // One slot for ID 0 of each core leg.
    expect(run.exclusive.slots, 2);
    expect(run.reached, [true, true], reason: 'a hart did not finish');
    expect(run.word(0x6400), 8);
    expect(run.word(0x6480), 8);
    expect(run.word(0x6500), 16);
    // With one slot per hart, an LR of one hart does not take the
    // reservation of the other, so an SC to an own line never fails.
    expect([fails[0][0], fails[1][0]], [0, 0]);
  }, timeout: Timeout(Duration(minutes: 120)));
}
