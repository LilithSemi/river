import 'dart:async';

import 'package:river/river.dart';
import 'package:river_adl/river_adl.dart' as adl;
import 'package:river_hdl/river_hdl.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _uartBase = 0x10000000;
const _aplicBase = 0x0C000000;
const _sDomain = _aplicBase + 0x4000;

/// The identity of the MSI in the supervisor file. It is not the source
/// number, so the test sees that the APLIC target gives it.
const _eiid = 5;

/// In machine mode: enables identity [_eiid] in the supervisor file, sends
/// [source] to it through the supervisor domain of the APLIC as an edge
/// source, and makes the UART raise its interrupt. It then waits for
/// mip.SEIP, claims through stopei and reads stopei again.
class _Program extends adl.Module {
  @override
  final RiscVIsaConfig isa;

  _Program({required this.isa, required int source}) {
    final siselect = CsrAddress.siselect.address;
    final sireg = CsrAddress.sireg.address;
    csrrw(siselect, li(0x70));
    csrrw(sireg, li(1));
    csrrw(siselect, li(0xC0));
    csrrw(sireg, li(1 << _eiid));

    sw(li(_aplicBase + 4 * source), li(0x400));
    sw(li(_sDomain), li(0x100));
    sw(li(_sDomain + 4 * source), li(4));
    sw(li(_sDomain + 0x3000 + 4 * source), li(_eiid));
    sw(li(_sDomain + 0x1EDC), li(source));

    // IER bit 1: the transmit holding register is empty, which is true out of
    // reset, so the line goes high at once. The registers are 4 bytes apart.
    sw(li(_uartBase), li(0x02), offset: 4);

    final wait = label('wait');
    placeLabel(wait);
    final seip = andi(csrrs(CsrAddress.mip.address, zero), 1 << 9);
    beq(seip, zero, wait);

    csrrw(CsrAddress.stopei.address, zero);
    csrrs(CsrAddress.stopei.address, zero);
    final spin = label('spin');
    placeLabel(spin);
    jal(spin);
  }
}

RiverGenIpConfig _config(List<int> bootImage) => RiverGenIpConfig(
  name: 'aia_sim_soc',
  cores: const ['rc1-f'],
  interconnect: 'axi',
  clockFrequency: 48000000,
  oscFrequencyOverride: 48000000,
  target: const SimTarget(),
  bootImage: bootImage,
  devices: parseRiverDevices([
    'sram:0x80000000:4K',
    'uart=uart:0x10000000',
    'clint=clint:0x02000000',
    'imsic=imsic:0x28000000:mbase=0x24000000,ports=internal,same-clock=true',
    'aplic=aplic:0x0c000000',
  ]),
);

/// [seip] is the level when the IMSIC took the request.
typedef _Response = ({int op, int rdata, bool illegal, bool seip});

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test(
    'a UART interrupt goes through the APLIC to the supervisor file',
    () async {
      final probe = await _config(const [0]).buildSoC();
      final isa = probe.subModules.whereType<RiverCore>().single.config.isa;
      final uartProbe = probe.peripherals.whereType<HarborUart>().single;
      final source = probe.interruptAssignments()[uartProbe]!;
      await Simulator.reset();

      final program = _Program(isa: isa, source: source);
      await program.build();
      final soc = await _config(program.generateBinary()).buildSoC();

      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'tb_reset');
      soc.port('clk').getsLogic(clk);
      soc.port('reset').getsLogic(reset);
      soc.port('uart_rx').getsLogic(Const(1));
      await soc.build();

      final hart = soc.imsicHarts.single;
      final core = soc.subModules.whereType<RiverCore>().single;
      final coreSeip = core.input('imsic_seip');
      bool high(Logic l) => l.value.isValid && l.value.toInt() == 1;

      reset.inject(1);
      Simulator.setMaxSimTime(4000000);
      unawaited(Simulator.run());
      for (var i = 0; i < 4; i++) {
        await clk.nextPosedge;
      }
      reset.inject(0);

      final responses = <_Response>[];
      int? seipRise;
      var op = 0;
      var seipAtRequest = false;
      var cycle = 0;
      for (; cycle < 4000; cycle++) {
        await clk.nextNegedge;
        if (high(hart.reqValid) && high(hart.reqReady)) {
          op = hart.reqOp.value.toInt();
          seipAtRequest = high(hart.seip);
        }
        if (high(hart.respValid) && high(hart.respReady)) {
          responses.add((
            op: op,
            rdata: hart.respRdata.value.toInt(),
            illegal: high(hart.respIllegal),
            seip: seipAtRequest,
          ));
        }
        if (seipRise == null && high(hart.seip)) seipRise = cycle;
        await clk.nextPosedge;
        if (responses.any((r) => r.op == RiverImsicCsrInterface.opTopeiRead)) {
          break;
        }
      }
      final seipAtEnd = high(hart.seip);
      final coreSeipAtEnd = high(coreSeip);
      await Simulator.endSimulation();

      // ignore: avoid_print
      print('source $source, seip at $seipRise, end $cycle: $responses');
      expect(seipRise, isNotNull, reason: 'the IMSIC never raised seip');
      expect(responses.where((r) => r.illegal), isEmpty);
      final claim = responses.singleWhere(
        (r) => r.op == RiverImsicCsrInterface.opTopeiClaim,
      );
      expect(claim.rdata, (_eiid << 16) | _eiid);
      expect(claim.seip, isTrue);
      final read = responses.singleWhere(
        (r) => r.op == RiverImsicCsrInterface.opTopeiRead,
      );
      expect(read.rdata, 0, reason: 'the claim cleared the identity');
      expect(seipAtEnd, isFalse);
      expect(coreSeipAtEnd, isFalse);
    },
    timeout: const Timeout(Duration(minutes: 90)),
  );
}
