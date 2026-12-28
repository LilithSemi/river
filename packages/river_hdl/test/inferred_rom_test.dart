import 'package:river_hdl/src/inferred_rom.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  // Yosys stops a loop in an initial block after 4000 iterations, so a deep
  // ROM must set each entry with no loop.
  test('a 4096 entry rom sets every entry with no loop', () {
    final rom = InferredInitRom(
      Logic(name: 'clk'),
      contents: [BigInt.from(0x402), BigInt.from(5)],
      width: 12,
      rdAddr: Logic(name: 'rd_addr', width: 12),
      definitionName: 'Rom',
    );
    final sv = rom.definitionVerilog('Rom')!;
    expect(sv, isNot(contains('for (')));
    expect(sv, contains("mem[0] = 12'h402;"));
    expect(sv, contains("mem[1] = 12'h5;"));
    expect(sv, contains("mem[2] = 12'h0;"));
    expect(sv, contains("mem[4095] = 12'h0;"));
  });
}
