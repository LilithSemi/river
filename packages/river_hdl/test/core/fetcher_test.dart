import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_hcl/rohd_hcl.dart' hide DataPortInterface, DataPortGroup;
import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

Future<void> fetcherTest(
  int instr, {
  bool isCompressed = false,
  bool hasCompressed = false,
  int latency = 0,
}) async {
  final clk = SimpleClockGenerator(20).clk;
  final reset = Logic();
  final enable = Logic();

  final memRead = DataPortInterface(32, 32);

  // ignore: unused_local_variable
  final mem = MemoryModel<Logic>(
    clk,
    reset,
    [],
    [wrapReadForRegisterFile(memRead, clk: clk, readLatency: latency)],
    readLatency: latency,
    storage: SparseMemoryStorage(
      addrWidth: 32,
      dataWidth: 32,
      alignAddress: (addr) => addr,
      onInvalidRead: (addr, dataWidth) =>
          LogicValue.ofInt(addr.toInt() == 0 ? instr : 0, dataWidth),
    ),
  );

  final fetcher = FetchUnit(
    clk,
    reset,
    enable,
    Const(0, width: 32),
    memRead,
    hasCompressed: hasCompressed,
  );

  await fetcher.build();

  Simulator.registerAction(15, () {
    reset.put(0);
    enable.put(1);
  });

  reset.inject(1);
  enable.inject(0);

  Simulator.setMaxSimTime(10000 + latency * 50);
  unawaited(Simulator.run());

  await clk.nextPosedge;

  while (reset.value.toBool()) {
    await clk.nextPosedge;
  }

  await clk.nextPosedge;

  while (true) {
    await clk.nextPosedge;
    final d = fetcher.done.value;
    if (d.isValid && d.toBool()) break;
  }

  final resultValue = fetcher.result.value;
  final doneValue = fetcher.done.value;
  final compressedValue = hasCompressed ? fetcher.compressed.value : null;

  await Simulator.endSimulation();
  await Simulator.simulationEnded;

  expect(doneValue.toBool(), isTrue);
  expect(resultValue.toInt(), instr);

  if (hasCompressed) {
    expect(compressedValue!.toBool(), isCompressed);
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('sequential fetch reuses a word until straddle or redirect', () async {
    final clk = SimpleClockGenerator(20).clk;
    final reset = Logic()..inject(1);
    final advance = Logic()..inject(0);
    final redirect = Logic()..inject(0);
    final memRead = DataPortInterface(64, 32);
    memRead.done.inject(0);
    memRead.valid.inject(0);
    memRead.data.inject(0);
    final fetcher = FetchUnit(
      clk,
      reset,
      Const(1),
      Const(0, width: 32),
      memRead,
      advance: advance,
      redirect: redirect,
      redirectPc: Const(0x20, width: 32),
      hasCompressed: true,
      reuseSequentialWord: true,
    );
    await fetcher.build();
    unawaited(Simulator.run());
    addTearDown(() async {
      await Simulator.endSimulation();
      await Simulator.simulationEnded;
    });

    Future<void> respond(int address, int data) async {
      expect(memRead.en.value.toBool(), isTrue);
      expect(memRead.addr.value.toInt(), address);
      memRead.data.inject(data);
      memRead.valid.inject(1);
      memRead.done.inject(1);
      await clk.nextNegedge;
      memRead.valid.inject(0);
      memRead.done.inject(0);
    }

    Future<void> take() async {
      advance.inject(1);
      await clk.nextNegedge;
      advance.inject(0);
    }

    void expectInstruction(int pc, int instruction) {
      expect(fetcher.done.value.toBool(), isTrue);
      expect(fetcher.valid.value.toBool(), isTrue);
      expect(fetcher.pcOut.value.toInt(), pc);
      expect(fetcher.result.value.toInt(), instruction);
    }

    await clk.nextNegedge;
    reset.inject(0);
    await clk.nextNegedge;
    await respond(0, 0x0293000100850001);
    await clk.nextNegedge;
    expectInstruction(0, 0x0001);
    for (final (pc, instruction) in [(2, 0x0085), (4, 0x0001)]) {
      await take();
      expect(memRead.en.value.toBool(), isFalse);
      await clk.nextNegedge;
      expect(memRead.en.value.toBool(), isFalse);
      await clk.nextNegedge;
      expectInstruction(pc, instruction);
    }

    await take();
    expect(memRead.en.value.toBool(), isFalse);
    await clk.nextNegedge;
    await respond(8, 0x00a0);
    await clk.nextNegedge;
    expectInstruction(6, 0x00a00293);

    await take();
    await respond(8, 0x000100a0);
    await clk.nextNegedge;
    expectInstruction(10, 0x0001);
    await take();
    expect(memRead.en.value.toBool(), isFalse);
    redirect.inject(1);
    await clk.nextNegedge;
    redirect.inject(0);
    expect(fetcher.done.value.toBool(), isFalse);
    await respond(0x20, 0x0085);
    await clk.nextNegedge;
    expectInstruction(0x20, 0x0085);
  });

  for (final outstanding in [false, true]) {
    test('redirect with outstanding read=$outstanding', () async {
      final clk = SimpleClockGenerator(20).clk;
      final reset = Logic()..inject(1);
      final redirect = Logic()..inject(0);
      final memRead = DataPortInterface(32, 32);
      memRead.done.inject(0);
      memRead.valid.inject(0);
      memRead.data.inject(0);

      final fetcher = FetchUnit(
        clk,
        reset,
        Const(1),
        Const(0, width: 32),
        memRead,
        redirect: redirect,
        redirectPc: Const(0x20, width: 32),
      );
      await fetcher.build();
      unawaited(Simulator.run());
      await clk.nextNegedge;
      reset.inject(0);
      if (outstanding) {
        await clk.nextNegedge;
        expect(memRead.en.value.toBool(), isTrue);
        expect(memRead.addr.value.toInt(), 0);
      }
      redirect.inject(1);
      await clk.nextNegedge;
      expect(memRead.en.value.toBool(), isTrue);
      expect(memRead.addr.value.toInt(), 0x20);
      redirect.inject(0);
      if (outstanding) {
        memRead.data.inject(0x00200113);
        memRead.done.inject(1);
        memRead.valid.inject(1);
        await clk.nextNegedge;
        expect(fetcher.done.value.toBool(), isFalse);
        expect(memRead.en.value.toBool(), isTrue);
        expect(memRead.addr.value.toInt(), 0x20);
        memRead.done.inject(0);
        memRead.valid.inject(0);
        await clk.nextNegedge;
      }
      memRead.data.inject(0x00100093);
      memRead.done.inject(1);
      memRead.valid.inject(1);
      await clk.nextNegedge;
      expect(memRead.en.value.toBool(), isFalse);
      memRead.done.inject(0);
      memRead.valid.inject(0);
      await clk.nextNegedge;
      expect(fetcher.done.value.toBool(), isTrue);
      expect(fetcher.result.value.toInt(), 0x00100093);
      await Simulator.endSimulation();
      await Simulator.simulationEnded;
    });
  }

  group('Fetch non-compressed', () {
    test('Simple', () => fetcherTest(0x00a08293));

    const latencies = <int>[12, 24, 36, 120, 240, 360, 1200];

    for (final latency in latencies) {
      test(
        'Latency $latency',
        () => fetcherTest(0x00a08293, latency: latency),
        timeout: Timeout(Duration(seconds: latency ~/ 10 + 30)),
      );
    }
  });

  group('Compressed', () {
    test(
      'Simple',
      () => fetcherTest(0x200, hasCompressed: true, isCompressed: true),
    );

    const latencies = <int>[12, 24, 36, 120, 240, 360, 1200];

    for (final latency in latencies) {
      test(
        'Latency $latency',
        () => fetcherTest(
          0x200,
          latency: latency,
          hasCompressed: true,
          isCompressed: true,
        ),
        timeout: Timeout(Duration(seconds: latency ~/ 10 + 30)),
      );
    }
  });
}
