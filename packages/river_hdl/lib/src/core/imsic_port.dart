import 'package:rohd/rohd.dart';

/// Port groups for [RiverImsicCsrInterface].
enum RiverImsicCsrGroup {
  /// Core to IMSIC: core_reset, req_valid, req_level, req_op, req_isel,
  /// req_wdata and resp_ready.
  request,

  /// IMSIC to core: req_ready, resp_valid, resp_rdata and resp_illegal.
  response,

  /// IMSIC to core: the seip and meip levels of this hart.
  pending,
}

/// The CSR port from one hart to its IMSIC interrupt files. It is the
/// `csr<h>_*` port of the Harbor IMSIC for the hart with hart ID `h`.
///
/// The port has two phases, one request at a time, both on the core clock:
///
/// 1. The core holds req_valid and the request until a clock edge with
///    req_ready high.
/// 2. The IMSIC then holds resp_valid, resp_rdata and resp_illegal until a
///    clock edge with resp_ready high.
///
/// The core retires the CSR op only on resp_valid and resp_ready while
/// core_reset is low. core_reset comes from the core reset. At power up the
/// IMSIC reset and every core_reset must assert together while both clocks
/// run. Harbor needs core_reset synchronous to the core clock. On an FPGA
/// target the core synchronizes its reset. On other targets the core uses its
/// reset input as it is, so the SoC must give it a synchronous reset.
///
/// req_level is 0 for the supervisor file and 1 for the machine file. req_isel
/// is the *iselect value, 0x70 to 0xFF. req_op is one of:
///
///   0 read, 1 write, 2 set (OR wdata), 3 clear (AND NOT wdata),
///   4 topei_read, 5 topei_claim.
///
/// resp_rdata is the register value before the op. For topei_claim it is the
/// *topei value that the claim cleared. resp_illegal makes the CSR instruction
/// raise an illegal instruction exception.
class RiverImsicCsrInterface extends Interface<RiverImsicCsrGroup> {
  static const int opRead = 0;
  static const int opWrite = 1;
  static const int opSet = 2;
  static const int opClear = 3;
  static const int opTopeiRead = 4;
  static const int opTopeiClaim = 5;
  static const int opWidth = 3;

  /// Width of req_wdata and resp_rdata.
  final int xlen;

  Logic get coreReset => port('core_reset');
  Logic get reqValid => port('req_valid');
  Logic get reqLevel => port('req_level');
  Logic get reqOp => port('req_op');
  Logic get reqIsel => port('req_isel');
  Logic get reqWdata => port('req_wdata');
  Logic get respReady => port('resp_ready');
  Logic get reqReady => port('req_ready');
  Logic get respValid => port('resp_valid');
  Logic get respRdata => port('resp_rdata');
  Logic get respIllegal => port('resp_illegal');
  Logic get seip => port('seip');
  Logic get meip => port('meip');

  RiverImsicCsrInterface(this.xlen) {
    setPorts(
      [
        Logic.port('core_reset'),
        Logic.port('req_valid'),
        Logic.port('req_level'),
        Logic.port('req_op', opWidth),
        Logic.port('req_isel', 8),
        Logic.port('req_wdata', xlen),
        Logic.port('resp_ready'),
      ],
      [RiverImsicCsrGroup.request],
    );
    setPorts(
      [
        Logic.port('req_ready'),
        Logic.port('resp_valid'),
        Logic.port('resp_rdata', xlen),
        Logic.port('resp_illegal'),
      ],
      [RiverImsicCsrGroup.response],
    );
    setPorts(
      [Logic.port('seip'), Logic.port('meip')],
      [RiverImsicCsrGroup.pending],
    );
  }

  /// A port for a SoC with no IMSIC. Every request is taken at once and its
  /// response has resp_illegal set, so *ireg and *topei accesses trap, and no
  /// interrupt is pending.
  factory RiverImsicCsrInterface.tiedOff(int xlen) =>
      RiverImsicCsrInterface(xlen)..tieOff();

  /// Drives the IMSIC side of this port as [RiverImsicCsrInterface.tiedOff].
  /// resp_valid is always high, which is a legal response because the core
  /// reads it only after the request phase.
  void tieOff() {
    reqReady <= Const(1);
    respValid <= Const(1);
    respRdata <= Const(0, width: xlen);
    respIllegal <= Const(1);
    seip <= Const(0);
    meip <= Const(0);
  }

  @override
  RiverImsicCsrInterface clone() => RiverImsicCsrInterface(xlen);
}
