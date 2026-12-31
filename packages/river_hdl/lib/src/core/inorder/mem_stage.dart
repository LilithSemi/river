import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

import '../../data_port.dart';
import 'muldiv.dart';
import 'stage_reg.dart';
import 'store_buffer.dart';

/// The MEM stage. It owns the EX/MEM register and the store buffer.
///
/// A load reads [readPort] or takes its bytes from the store buffer. A store
/// goes into the store buffer when its address check is ready and clean.
/// A fault sets [memFault] and the op goes to WB as a trap with no access.
/// The outputs valid, writesRd, isLoad, isStore, memFault, memAccessFault,
/// memAccessWait and storeCheck are 0 while MEM holds no live op. The other
/// outputs are raw.
class InOrderMemStage extends Module {
  /// The read port returns the bytes from the exact address at bit 0. When
  /// false, it returns the aligned word and MEM selects the lane.
  final bool exactMemoryReads;

  Logic get valid => output('valid');
  Logic get pc => output('pc');
  Logic get instr => output('instr');
  Logic get rd => output('rd');
  Logic get writesRd => output('writes_rd');
  Logic get isLoad => output('is_load');
  Logic get isStore => output('is_store');

  /// The memory address of the op in MEM.
  Logic get addr => output('addr');

  /// The pc of the next op in program order.
  Logic get nextPc => output('next_pc');

  /// The load value, at bit 0 and sign or zero extended.
  Logic get loadData => output('load_data');

  /// The rd value: [loadData] for a load, else the EX result. This is the
  /// forward value for a MEM select.
  Logic get result => output('result');

  /// Low only for a load that does not have its data yet.
  Logic get memDataReady => output('mem_data_ready');

  /// The access in MEM is not complete in this cycle.
  Logic get memAccessWait => output('mem_access_wait');

  /// The op in MEM traps. This is the hazard memTrap.
  Logic get memFault => output('mem_fault');

  /// The fault is a physical access fault (cause 5 or 7).
  Logic get memAccessFault => output('mem_access_fault');
  Logic get trapCause => output('trap_cause');
  Logic get trapTval => output('trap_tval');

  /// A store is in MEM and needs the store check inputs for [addr].
  Logic get storeCheck => output('store_check');

  /// The load size as log2 bytes, for an exact read.
  Logic get readSize => output('read_size');

  Logic get sbEmpty => output('sb_empty');
  Logic get sbFull => output('sb_full');

  /// A store waits in MEM because the store buffer is full.
  Logic get sbFullWait => output('sb_full_wait');
  Logic get drainBusError => output('drain_bus_error');
  Logic get drainBusErrorAddr => output('drain_bus_error_addr');

  /// [stall] is the hazard holdEx and [flush] the hazard flushMem. The EX
  /// payload inputs have the names of the [InOrderExStage] outputs.
  ///
  /// [readAccessFault] marks a read that got done with valid low as an
  /// access fault, else it is a page fault. The store check inputs are for
  /// [addr] in the same cycle. [storeReady] low makes the store wait.
  /// [olderTrap] is the WB trapReq. It kills the op in MEM.
  InOrderMemStage(
    Logic clk,
    Logic reset,
    DataPortInterface readPort,
    DataPortInterface writePort, {
    required RiscVMxlen mxlen,
    required this.exactMemoryReads,
    required Logic stall,
    required Logic flush,
    required Logic inValid,
    required Logic pc,
    required Logic instr,
    required Logic rd,
    required Logic writesRd,
    required Logic isLoad,
    required Logic isStore,
    required Logic memSize,
    required Logic memUnsigned,
    required Logic result,
    required Logic memAddr,
    required Logic storeData,
    required Logic misalignFault,
    required Logic readAccessFault,
    required Logic storeReady,
    required Logic storePageFault,
    required Logic storeAccessFault,
    required Logic storeMmio,
    required Logic olderTrap,
    Logic? nextPc,
    ({
      Logic isMul,
      Logic kind,
      Logic word,
      Logic ll,
      Logic lh,
      Logic hl,
      Logic hh,
      Logic corr,
    })?
    mul,
    required Logic drainReq,
    required Logic busErrorAck,
    int storeBufferEntries = 2,
    super.name = 'inorder_mem',
  }) : super(definitionName: 'InOrderMemStage') {
    final w = mxlen.size;
    final lanes = w ~/ 8;
    final laneBits = lanes == 8 ? 3 : 2;
    Logic wire(String n, Logic src, [int width = 1]) {
      final port = addInput('in_$n', src, width: width);
      return Logic(name: n, width: width)..gets(port);
    }

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    stall = addInput('stall', stall);
    flush = addInput('flush', flush);
    inValid = addInput('in_valid', inValid);
    readAccessFault = addInput('read_access_fault', readAccessFault);
    storeReady = addInput('store_ready', storeReady);
    storePageFault = addInput('store_page_fault', storePageFault);
    storeAccessFault = addInput('store_access_fault', storeAccessFault);
    storeMmio = addInput('store_mmio', storeMmio);
    olderTrap = addInput('older_trap', olderTrap);
    drainReq = addInput('drain_req', drainReq);
    busErrorAck = addInput('bus_error_ack', busErrorAck);

    final rp = readPort.clone()
      ..connectIO(
        this,
        readPort,
        outputTags: {DataPortGroup.control},
        inputTags: {DataPortGroup.data, DataPortGroup.integrity},
        uniquify: (n) => 'read_$n',
      );
    final wp = writePort.clone()
      ..connectIO(
        this,
        writePort,
        outputTags: {DataPortGroup.control, DataPortGroup.data},
        inputTags: {DataPortGroup.integrity},
        uniquify: (n) => 'write_$n',
      );

    final exMem = InOrderStageReg(
      clk,
      reset,
      inValid: inValid,
      stall: stall,
      flush: flush,
      payload: LogicStructure([
        wire('pc', pc, w),
        wire('instr', instr, 32),
        wire('rd', rd, 5),
        wire('writes_rd', writesRd),
        wire('is_load', isLoad),
        wire('is_store', isStore),
        wire('mem_size', memSize, 2),
        wire('mem_unsigned', memUnsigned),
        wire('result', result, w),
        wire('mem_addr', memAddr, w),
        wire('store_data', storeData, w),
        wire('misalign_fault', misalignFault),
        wire('next_pc', nextPc ?? Const(0, width: w), w),
        if (mul != null) ...[
          wire('is_mul', mul.isMul),
          wire('mul_kind', mul.kind, 2),
          wire('mul_word', mul.word),
          wire('mul_ll', mul.ll, w),
          wire('mul_lh', mul.lh, w),
          wire('mul_hl', mul.hl, w),
          wire('mul_hh', mul.hh, w),
          wire('mul_corr', mul.corr, w),
        ],
      ], name: 'ex_mem'),
      name: 'ex_mem',
    );
    Logic f(String n) => exMem.field(n);
    final live = (exMem.outValid & ~olderTrap).named('live');
    final a = f('mem_addr');
    final size = f('mem_size');
    final loadIn = live & f('is_load');
    final storeIn = live & f('is_store');

    // The store buffer and the lane select work in one word, so an access
    // that crosses a word traps as misaligned.
    final sizeBytes = mux<Logic>(
      size[1],
      mux<Logic>(size[0], Const(8, width: 5), Const(4, width: 5)),
      mux<Logic>(size[0], Const(2, width: 5), Const(1, width: 5)),
    );
    final crosses = (a.slice(laneBits - 1, 0).zeroExtend(5) + sizeBytes)
        .gt(lanes)
        .named('crosses');
    final misalign = ((loadIn | storeIn) & (f('misalign_fault') | crosses))
        .named('misalign');
    final loadOp = (loadIn & ~misalign).named('load_op');
    final storeOp = (storeIn & ~misalign).named('store_op');

    final sbFull = Logic(name: 'sb_full_in');
    final storeFault =
        (storeOp & storeReady & (storePageFault | storeAccessFault)).named(
          'store_fault',
        );
    final push =
        (storeOp & storeReady & ~storePageFault & ~storeAccessFault & ~sbFull)
            .named('push');
    final sb = InOrderStoreBuffer(
      clk,
      reset,
      wp,
      pushValid: push,
      pushAddr: a,
      pushData: f('store_data'),
      pushSize: size,
      pushMmio: storeMmio,
      loadValid: loadOp,
      loadAddr: a,
      loadSize: size,
      drainReq: drainReq,
      busErrorAck: busErrorAck,
      entries: storeBufferEntries,
    );
    sbFull <= sb.full;

    final readEn = (loadOp & ~sb.fwdHit & ~sb.fwdPartial).named('read_en');
    final readFault = (readEn & rp.done & ~rp.valid).named('read_fault');
    final loadDone = (sb.fwdHit | (readEn & rp.done & rp.valid)).named(
      'load_done',
    );
    final loadWait = (loadOp & ~loadDone & ~readFault).named('load_wait');
    final storeWait = (storeOp & ~storeFault & (~storeReady | sb.full)).named(
      'store_wait',
    );

    final portData = exactMemoryReads
        ? rp.data
        : (rp.data >> (a.slice(laneBits - 1, 0).zeroExtend(w) << 3)).named(
            'lane_data',
          );
    final raw = mux<Logic>(sb.fwdHit, sb.fwdData, portData).named('raw');
    Logic extend(int bits) => mux<Logic>(
      f('mem_unsigned'),
      raw.slice(bits - 1, 0).zeroExtend(w),
      raw.slice(bits - 1, 0).signExtend(w),
    );
    final loaded = mux<Logic>(
      size[1],
      w == 64 ? mux<Logic>(size[0], raw, extend(32)) : raw,
      mux<Logic>(size[0], extend(16), extend(8)),
    ).named('loaded');

    final fault = (misalign | readFault | storeFault).named('fault');
    final access =
        ((readFault & readAccessFault) | (storeFault & storeAccessFault)).named(
          'access',
        );
    Logic cause(int c) => Const(c, width: 6);
    final trapCause = mux<Logic>(
      misalign,
      mux<Logic>(f('is_store'), cause(6), cause(4)),
      mux<Logic>(
        storeFault,
        mux<Logic>(storeAccessFault, cause(7), cause(15)),
        mux<Logic>(readAccessFault, cause(5), cause(13)),
      ),
    );

    rp.en <= readEn;
    rp.addr <= (exactMemoryReads ? a : a & ~Const(lanes - 1, width: w));

    addOutput('valid') <= live;
    addOutput('pc', width: w) <= f('pc');
    addOutput('instr', width: 32) <= f('instr');
    addOutput('rd', width: 5) <= f('rd');
    addOutput('writes_rd') <= live & f('writes_rd');
    addOutput('is_load') <= loadIn;
    addOutput('is_store') <= storeIn;
    addOutput('addr', width: w) <= a;
    addOutput('next_pc', width: w) <= f('next_pc');
    addOutput('load_data', width: w) <= loaded;
    final value = mul == null
        ? f('result')
        : mux<Logic>(
            f('is_mul'),
            inOrderMulResult(
              ll: f('mul_ll'),
              lh: f('mul_lh'),
              hl: f('mul_hl'),
              hh: f('mul_hh'),
              corr: f('mul_corr'),
              kind: f('mul_kind'),
              word: f('mul_word'),
            ),
            f('result'),
          );
    addOutput('result', width: w) <= mux<Logic>(f('is_load'), loaded, value);
    addOutput('mem_data_ready') <= ~loadOp | loadDone;
    addOutput('mem_access_wait') <= loadWait | storeWait | sb.fwdPartial;
    addOutput('mem_fault') <= fault;
    addOutput('mem_access_fault') <= access;
    addOutput('trap_cause', width: 6) <= trapCause;
    addOutput('trap_tval', width: w) <= a;
    addOutput('load_op') <= loadOp;
    addOutput('store_check') <= storeOp;
    addOutput('read_size', width: 3) <= size.zeroExtend(3);
    addOutput('sb_empty') <= sb.empty;
    addOutput('sb_full') <= sb.full;
    addOutput('sb_full_wait') <= storeOp & ~storeFault & sb.full;
    addOutput('drain_bus_error') <= sb.drainBusError;
    addOutput('drain_bus_error_addr', width: w) <= sb.drainBusErrorAddr;
  }
}
