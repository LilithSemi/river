import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

String _primitive(HarborDeviceTarget target) => switch (target) {
  HarborFpgaTarget(vendor: HarborFpgaVendor.openXc7) ||
  HarborFpgaTarget(vendor: HarborFpgaVendor.vivado) => 'BUFGCE',
  HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => 'DCCA',
  _ => 'generic',
};

/// A separate clock gate that stays present when its enable is constant.
class RiverClockGate extends BridgeModule implements HarborClockRateProvider {
  final int? frequencyHz;
  final String primitive;
  Logic get gatedClock => output('gated_clk');

  RiverClockGate({
    required HarborDeviceTarget target,
    super.name = 'clock_gate',
    this.frequencyHz,
  }) : primitive = _primitive(target),
       super('RiverClockGate_${_primitive(target)}') {
    createPort('clk', PortDirection.input);
    createPort('enable', PortDirection.input);
    addOutput('gated_clk');
    final enableHeld = Logic(name: 'enable_held');
    void captureEnable() {
      final clock = input('clk').value;
      if (clock.isValid && !clock.toBool()) {
        enableHeld.put(input('enable').value);
      }
    }

    input('clk').changed.listen((_) => captureEnable());
    input('enable').changed.listen((_) => captureEnable());
    Simulator.registerAction(0, captureEnable);
    gatedClock <= input('clk') & enableHeld;
  }

  @override
  Map<String, double> clockRates(String instance) => {
    if (frequencyHz != null) '$instance.gated_clk': frequencyHz! / 1e6,
  };

  @override
  DefinitionGenerationType get generatedDefinitionType =>
      DefinitionGenerationType.custom;

  @override
  String? definitionVerilog(String definitionType) {
    final cell = switch (primitive) {
      'BUFGCE' =>
        '(* keep = 1 *) BUFGCE gate (.I(clk), .CE(enable), .O(gated_clk));',
      'DCCA' =>
        '(* keep = 1 *) DCCA gate (.CLKI(clk), .CE(enable), .CLKO(gated_clk));',
      _ =>
        '''logic enable_held;
always_latch if (!clk) enable_held <= enable;
assign gated_clk = clk & enable_held;''',
    };
    return '''module $definitionType (
  input logic clk,
  input logic enable,
  output logic gated_clk
);
$cell
endmodule
''';
  }
}
