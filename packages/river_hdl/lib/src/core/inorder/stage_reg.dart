import 'package:rohd/rohd.dart';

/// The register between two in-order pipeline stages, with a payload of named
/// fields in one flat register. A flush clears the valid bit and has priority
/// over a stall. A stall holds the valid bit and the payload.
class InOrderStageReg extends Module {
  /// When true, the stage register is only wires, for two merged stages.
  /// A flush still clears [outValid] in the same cycle.
  final bool passThrough;

  Logic get outValid => output('out_valid');
  LogicStructure get outPayload => output('out_payload') as LogicStructure;

  /// The output payload field with the name [name].
  Logic field(String name) => outPayload.elements.firstWhere(
    (e) => e.name == name,
    orElse: () => throw ArgumentError.value(name, 'name', 'no payload field'),
  );

  InOrderStageReg(
    Logic clk,
    Logic reset, {
    required Logic inValid,
    required Logic stall,
    required Logic flush,
    required LogicStructure payload,
    this.passThrough = false,
    super.name = 'inorder_stage_reg',
  }) : super(definitionName: 'InOrderStageReg') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    inValid = addInput('in_valid', inValid);
    stall = addInput('stall', stall);
    flush = addInput('flush', flush);
    final inPayload = addTypedInput('in_payload', payload);

    addOutput('out_valid');
    final out = addTypedOutput('out_payload', inPayload.clone);

    if (passThrough) {
      outValid <= inValid & ~flush;
      out <= inPayload;
      return;
    }

    final valid = Logic(name: 'valid');
    final data = Logic(name: 'data', width: payload.width);

    Sequential(clk, reset: reset, [
      If.block([
        Iff(flush, [valid < 0]),
        ElseIf(~stall, [valid < inValid]),
      ]),
    ]);
    Sequential(clk, [
      If(~stall | flush, then: [data < inPayload]),
    ]);

    outValid <= valid;
    out <= data;
  }
}
