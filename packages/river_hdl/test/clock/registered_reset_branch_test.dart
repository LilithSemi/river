import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  for (final vendor in HarborFpgaVendor.values) {
    test('target preserves inferred reset registers for ${vendor.name}', () {
      final target = HarborFpgaTarget(
        name: 'check',
        vendor: vendor,
        device: 'check',
        package: 'check',
      );
      final script = target.generateYosysTcl(
        'Top',
        preserveRegisterModules: ['HarborRegisteredResetBranch'],
      );
      expect(script, contains('proc HarborRegisteredResetBranch'));
      expect(
        script,
        contains(r'setattr -set keep 1 HarborRegisteredResetBranch/t:$*ff*'),
      );
      expect(
        target.generateYosysTcl('Top'),
        isNot(contains('setattr -set keep')),
      );
    });
  }

  test(
    'exports the simulated ROHD register without vendor primitives',
    () async {
      final branch = HarborRegisteredResetBranch(name: 'reset_branch');
      branch.port('clk').getsLogic(Logic()..put(0));
      branch.port('reset_assert').getsLogic(Logic()..put(1));
      branch.port('release_in').getsLogic(Logic()..put(0));
      await branch.build();
      final rtl = SynthBuilder(branch, SystemVerilogSynthesizer())
          .synthesisResults
          .expand((r) => r.toSynthFileContents())
          .map((r) => r.contents)
          .join('\n');
      expect(rtl, contains('posedge'));
      expect(rtl, contains('release_in'));
      expect(rtl, isNot(contains('TRELLIS_FF')));
      expect(rtl, isNot(contains('FDRE')));
    },
  );

  test(
    'matches domain reset through release, pulses and stopped clocks',
    () async {
      final clk = Logic()..put(0);
      final hold = Logic()..put(1);
      final pipe = Logic(width: 2);
      Sequential(clk, reset: hold, [
        pipe < [pipe[0], Const(1)].concat(),
      ]);
      final reference = hold | ~pipe[1];
      final branches = List.generate(3, (index) {
        final branch = HarborRegisteredResetBranch(name: 'reset_branch_$index');
        branch.port('clk').getsLogic(clk);
        branch.port('reset_assert').getsLogic(hold);
        branch.port('release_in').getsLogic(pipe[0]);
        return branch;
      });
      for (final branch in branches) {
        await branch.build();
      }
      var samples = 0;
      void at(int time, void Function() action) =>
          Simulator.registerAction(time, action);
      void sample(int time, int expected) => at(time, () {
        expect(reference.value.toInt(), expected, reason: 'domain at $time');
        for (final branch in branches) {
          expect(
            branch.output('reset_out').value,
            reference.value,
            reason: '${branch.name} at $time',
          );
        }
        samples++;
      });
      void edge(int time) {
        at(time, () => clk.put(1));
        at(time + 2, () => clk.put(0));
      }

      sample(1, 1); // Assertion does not need an active clock.
      edge(5); // Establish the reset state in all registers.
      at(8, () => hold.put(0));
      edge(10);
      sample(11, 1); // First release edge.
      edge(15);
      sample(16, 0); // Second release edge, same as the domain.
      at(20, () => hold.put(1));
      sample(21, 1); // Clock stopped: immediate assertion.
      sample(40, 1);
      edge(45);
      at(48, () => hold.put(0));
      edge(50);
      sample(51, 1);
      at(53, () => hold.put(1)); // Reassert during release.
      edge(55);
      sample(56, 1);
      at(58, () => hold.put(0));
      edge(60);
      sample(61, 1);
      edge(65);
      sample(66, 0);
      at(70, () => hold.put(1)); // Pulse spanning a single rising edge.
      edge(75);
      at(78, () => hold.put(0));
      edge(80);
      sample(81, 1);
      edge(85);
      sample(86, 0);
      await Simulator.run();
      expect(samples, 11);
    },
  );
}
