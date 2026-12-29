import 'package:rohd/rohd.dart';

/// Forwarding, stall and flush control for the in-order pipeline.
///
/// The forward selects are 0 for the register file, 1 for EX, 2 for MEM and
/// 3 for WB. The youngest writer wins and x0 never forwards. Every EX, MEM
/// and WB flag input, memTrap included, must be 0 when that stage holds no
/// valid instruction.
class InOrderHazard extends Module {
  static const fwdRegFile = 0;
  static const fwdEx = 1;
  static const fwdMem = 2;
  static const fwdWb = 3;

  Logic get fwdRs1 => output('fwd_rs1');
  Logic get fwdRs2 => output('fwd_rs2');

  /// Hold the IF/ID register.
  Logic get stallId => output('stall_id');

  /// Hold the IF PC. A redirect or a MEM trap writes the PC even during a
  /// stall.
  Logic get pcHold => output('pc_hold');

  /// The MEM access is not accepted or done yet. Hold the ID/EX and EX/MEM
  /// registers.
  Logic get holdEx => output('hold_ex');

  /// Kill the instructions in IF and ID.
  Logic get flushIfId => output('flush_if_id');

  /// Put a bubble into EX. This is never set while EX holds.
  Logic get flushEx => output('flush_ex');

  /// Kill the instruction in EX as it goes into MEM, on a MEM trap.
  Logic get flushMem => output('flush_mem');

  /// Put a bubble into WB while the MEM access waits, so a load or a store
  /// retires once.
  Logic get bubbleWb => output('bubble_wb');

  /// The EX redirect acts this cycle. IF takes the trap target on memTrap,
  /// else the branch target on this, else it holds on [pcHold].
  Logic get redirectGo => output('redirect_go');

  /// A long op is in ID and waits for the older instructions to retire.
  Logic get drainForLongOp => output('drain_for_long_op');

  /// ID waits for a result that EX gives only in MEM.
  Logic get loadUse => output('load_use');

  /// The MEM access holds the pipeline.
  Logic get memWait => output('mem_wait');

  /// A load-use stall where the only use is the data of a store in ID.
  Logic get loadUseStoreData => output('load_use_store_data');

  InOrderHazard({
    required Logic idRs1,
    required Logic idRs2,
    required Logic idUsesRs1,
    required Logic idUsesRs2,
    required Logic exRd,
    required Logic exWrites,
    required Logic exIsLoad,
    required Logic memRd,
    required Logic memWrites,
    required Logic memAccessWait,
    required Logic memTrap,
    required Logic wbRd,
    required Logic wbWrites,
    required Logic longOpInId,
    required Logic olderInFlight,
    required Logic redirect,
    Logic? idIsStore,
    Logic? exBusy,
    super.name = 'inorder_hazard',
  }) : super(definitionName: 'InOrderHazard') {
    idRs1 = addInput('id_rs1', idRs1, width: 5);
    idRs2 = addInput('id_rs2', idRs2, width: 5);
    idUsesRs1 = addInput('id_uses_rs1', idUsesRs1);
    idUsesRs2 = addInput('id_uses_rs2', idUsesRs2);
    exRd = addInput('ex_rd', exRd, width: 5);
    exWrites = addInput('ex_writes', exWrites);
    exIsLoad = addInput('ex_is_load', exIsLoad);
    memRd = addInput('mem_rd', memRd, width: 5);
    memWrites = addInput('mem_writes', memWrites);
    memAccessWait = addInput('mem_access_wait', memAccessWait);
    memTrap = addInput('mem_trap', memTrap);
    wbRd = addInput('wb_rd', wbRd, width: 5);
    wbWrites = addInput('wb_writes', wbWrites);
    longOpInId = addInput('long_op_in_id', longOpInId);
    olderInFlight = addInput('older_in_flight', olderInFlight);
    redirect = addInput('redirect', redirect);

    addOutput('fwd_rs1', width: 2);
    addOutput('fwd_rs2', width: 2);
    addOutput('stall_id');
    addOutput('pc_hold');
    addOutput('hold_ex');
    addOutput('flush_if_id');
    addOutput('flush_ex');
    addOutput('flush_mem');
    addOutput('bubble_wb');
    addOutput('redirect_go');
    addOutput('drain_for_long_op');

    Logic select(Logic rs, Logic uses, String name) {
      final live = uses & rs.neq(0);
      final fromEx = live & exWrites & exRd.eq(rs);
      final fromMem = live & memWrites & memRd.eq(rs);
      final fromWb = live & wbWrites & wbRd.eq(rs);
      return mux<Logic>(
        fromEx,
        Const(fwdEx, width: 2),
        mux<Logic>(
          fromMem,
          Const(fwdMem, width: 2),
          mux<Logic>(
            fromWb,
            Const(fwdWb, width: 2),
            Const(fwdRegFile, width: 2),
          ),
        ),
      ).named(name);
    }

    final loadUse =
        (exWrites &
                exIsLoad &
                exRd.neq(0) &
                ((idUsesRs1 & idRs1.eq(exRd)) | (idUsesRs2 & idRs2.eq(exRd))))
            .named('load_use');
    final storeIn = idIsStore == null
        ? Const(0)
        : addInput('id_is_store', idIsStore);
    final useAddr = (idUsesRs1 & idRs1.eq(exRd)).named('use_addr');
    final useData = (idUsesRs2 & idRs2.eq(exRd)).named('use_data');
    final memWait = (memAccessWait & ~memTrap).named('mem_wait');
    final drain = (longOpInId & olderInFlight).named('drain');
    final busyIn = exBusy == null ? Const(0) : addInput('ex_busy', exBusy);
    final stall = (loadUse | drain | memWait | busyIn).named('stall');
    // A branch held in EX redirects in the cycle that it leaves EX. A MEM
    // trap kills it.
    redirectGo <= redirect & ~memWait & ~memTrap;

    fwdRs1 <= select(idRs1, idUsesRs1, 'sel_rs1');
    fwdRs2 <= select(idRs2, idUsesRs2, 'sel_rs2');
    stallId <= stall;
    pcHold <= stall & ~redirectGo & ~memTrap;
    holdEx <= memWait;
    flushIfId <= redirectGo | memTrap;
    flushEx <= memTrap | (~memWait & ~busyIn & (redirect | loadUse | drain));
    flushMem <= memTrap;
    bubbleWb <= memWait;
    drainForLongOp <= drain;
    addOutput('load_use') <= loadUse;
    addOutput('mem_wait') <= memWait;
    addOutput('load_use_store_data') <= loadUse & storeIn & useData & ~useAddr;
  }
}
