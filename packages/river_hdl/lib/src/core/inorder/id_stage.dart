import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:rohd/rohd.dart';

import '../../data_port.dart';
import '../../microcode_rom.dart';
import '../decoder.dart';
import 'branch_predict.dart';
import 'stage_reg.dart';

/// The ways the in-order pipeline runs an operation.
enum InOrderOpKind { alu, lui, auipc, branch, jal, jalr, load, store, mul, div }

/// The classes of long op that the performance counters count apart.
abstract final class InOrderLongClass {
  static const other = 0, mulDiv = 1, csr = 2, amo = 3, fp = 4, trap = 5;
  static const width = 3;

  static const _mulDivOps = {
    'mul',
    'mulh',
    'mulhsu',
    'mulhu',
    'mulw',
    'div',
    'divu',
    'rem',
    'remu',
    'divw',
    'divuw',
    'remw',
    'remuw',
    'c.mul',
  };

  /// The class of the op [mnemonic] when it runs as a long op.
  static int of(String mnemonic) {
    if (_mulDivOps.contains(mnemonic)) return mulDiv;
    if (mnemonic.startsWith('csr')) return csr;
    if (mnemonic.startsWith('amo') ||
        mnemonic.startsWith('lr.') ||
        mnemonic.startsWith('sc.')) {
      return amo;
    }
    if ((mnemonic.startsWith('f') && !mnemonic.startsWith('fence')) ||
        mnemonic.startsWith('c.f')) {
      return fp;
    }
    return other;
  }
}

/// The decode stage of the in-order pipeline. It holds the IF/ID register,
/// decodes the instruction and reads the register file.
///
/// Only the operations in [pipelinedOps] run in the pipeline. Each other
/// decoded operation is a long op. A fetch fault or an illegal word has its
/// trap tag and no other flag. All flags are 0 while valid is 0.
class InOrderIdStage extends Module {
  /// The operations that the pipeline runs, by mnemonic.
  static const pipelinedOps = <String, InOrderOpKind>{
    'addi': InOrderOpKind.alu,
    'slti': InOrderOpKind.alu,
    'sltiu': InOrderOpKind.alu,
    'xori': InOrderOpKind.alu,
    'ori': InOrderOpKind.alu,
    'andi': InOrderOpKind.alu,
    'slli': InOrderOpKind.alu,
    'srli': InOrderOpKind.alu,
    'srai': InOrderOpKind.alu,
    'add': InOrderOpKind.alu,
    'sub': InOrderOpKind.alu,
    'sll': InOrderOpKind.alu,
    'slt': InOrderOpKind.alu,
    'sltu': InOrderOpKind.alu,
    'xor': InOrderOpKind.alu,
    'srl': InOrderOpKind.alu,
    'sra': InOrderOpKind.alu,
    'or': InOrderOpKind.alu,
    'and': InOrderOpKind.alu,
    'addiw': InOrderOpKind.alu,
    'slliw': InOrderOpKind.alu,
    'srliw': InOrderOpKind.alu,
    'sraiw': InOrderOpKind.alu,
    'addw': InOrderOpKind.alu,
    'subw': InOrderOpKind.alu,
    'sllw': InOrderOpKind.alu,
    'srlw': InOrderOpKind.alu,
    'sraw': InOrderOpKind.alu,
    'lui': InOrderOpKind.lui,
    'auipc': InOrderOpKind.auipc,
    'jal': InOrderOpKind.jal,
    'jalr': InOrderOpKind.jalr,
    'beq': InOrderOpKind.branch,
    'bne': InOrderOpKind.branch,
    'blt': InOrderOpKind.branch,
    'bge': InOrderOpKind.branch,
    'bltu': InOrderOpKind.branch,
    'bgeu': InOrderOpKind.branch,
    'lb': InOrderOpKind.load,
    'lh': InOrderOpKind.load,
    'lw': InOrderOpKind.load,
    'ld': InOrderOpKind.load,
    'lbu': InOrderOpKind.load,
    'lhu': InOrderOpKind.load,
    'lwu': InOrderOpKind.load,
    'sb': InOrderOpKind.store,
    'sh': InOrderOpKind.store,
    'sw': InOrderOpKind.store,
    'sd': InOrderOpKind.store,
    'mul': InOrderOpKind.mul,
    'mulh': InOrderOpKind.mul,
    'mulhsu': InOrderOpKind.mul,
    'mulhu': InOrderOpKind.mul,
    'mulw': InOrderOpKind.mul,
    'div': InOrderOpKind.div,
    'divu': InOrderOpKind.div,
    'rem': InOrderOpKind.div,
    'remu': InOrderOpKind.div,
    'divw': InOrderOpKind.div,
    'divuw': InOrderOpKind.div,
    'remw': InOrderOpKind.div,
    'remuw': InOrderOpKind.div,
    'c.addi4spn': InOrderOpKind.alu,
    'c.addi': InOrderOpKind.alu,
    'c.addiw': InOrderOpKind.alu,
    'c.li': InOrderOpKind.alu,
    'c.addi16sp': InOrderOpKind.alu,
    'c.srli': InOrderOpKind.alu,
    'c.srai': InOrderOpKind.alu,
    'c.andi': InOrderOpKind.alu,
    'c.sub': InOrderOpKind.alu,
    'c.xor': InOrderOpKind.alu,
    'c.or': InOrderOpKind.alu,
    'c.and': InOrderOpKind.alu,
    'c.subw': InOrderOpKind.alu,
    'c.addw': InOrderOpKind.alu,
    'c.slli': InOrderOpKind.alu,
    'c.mv': InOrderOpKind.alu,
    'c.add': InOrderOpKind.alu,
    'c.zext.b': InOrderOpKind.alu,
    'c.sext.b': InOrderOpKind.alu,
    'c.zext.h': InOrderOpKind.alu,
    'c.sext.h': InOrderOpKind.alu,
    'c.zext.w': InOrderOpKind.alu,
    'c.not': InOrderOpKind.alu,
    'c.lui': InOrderOpKind.lui,
    'c.j': InOrderOpKind.jal,
    'c.jal': InOrderOpKind.jal,
    'c.jr': InOrderOpKind.jalr,
    'c.jalr': InOrderOpKind.jalr,
    'c.beqz': InOrderOpKind.branch,
    'c.bnez': InOrderOpKind.branch,
    'c.lw': InOrderOpKind.load,
    'c.ld': InOrderOpKind.load,
    'c.lwsp': InOrderOpKind.load,
    'c.ldsp': InOrderOpKind.load,
    'c.lbu': InOrderOpKind.load,
    'c.lhu': InOrderOpKind.load,
    'c.lh': InOrderOpKind.load,
    'c.sw': InOrderOpKind.store,
    'c.sd': InOrderOpKind.store,
    'c.swsp': InOrderOpKind.store,
    'c.sdsp': InOrderOpKind.store,
    'c.sb': InOrderOpKind.store,
    'c.sh': InOrderOpKind.store,
  };

  late final StaticInstructionDecoder _decoder;

  /// The ALU functions of the pipelined operations in this ROM. EX builds
  /// only these.
  late final Set<RiscVAluFunct> aluFuncts;

  Logic get valid => output('valid');
  Logic get pc => output('pc');
  Logic get instr => output('instr');
  Logic get imm => output('imm');

  /// The destination register, or 0 when the operation does not write it.
  Logic get rd => output('rd');

  /// The source register, or 0 when the operation does not read it.
  Logic get rs1 => output('rs1');
  Logic get rs2 => output('rs2');
  Logic get usesRs1 => output('uses_rs1');
  Logic get usesRs2 => output('uses_rs2');
  Logic get writesRd => output('writes_rd');

  /// A [RiscVAluFunct] index. It is add for each kind that is not alu.
  Logic get aluFunct => output('alu_funct');

  /// Operand 2 is the immediate. Set for loads, stores, jumps, lui and auipc.
  Logic get useImm => output('use_imm');
  Logic get isBranch => output('is_branch');

  /// The branch funct3: 0 eq, 1 ne, 4 lt, 5 ge, 6 ltu, 7 geu.
  Logic get branchCond => output('branch_cond');
  Logic get isJal => output('is_jal');
  Logic get isJalr => output('is_jalr');
  Logic get isLui => output('is_lui');
  Logic get isAuipc => output('is_auipc');
  Logic get isLoad => output('is_load');
  Logic get isStore => output('is_store');
  Logic get isMul => output('is_mul');
  Logic get isDiv => output('is_div');

  /// The access size as log2 of the bytes.
  Logic get memSize => output('mem_size');
  Logic get memUnsigned => output('mem_unsigned');
  Logic get isLongOp => output('is_long_op');
  Logic get illegal => output('illegal');

  /// A fetch fault or an illegal word. The op must drain the pipeline like
  /// a long op before its trap, so OR this into the hazard longOpInId.
  Logic get trapTag => output('trap_tag');

  /// The [InOrderLongClass] of the decoded op, or other while valid is 0.
  Logic get longClass => output('long_class');

  /// The register file data, 0 when the operation does not read it.
  Logic get rs1Data => output('rs1_data');
  Logic get rs2Data => output('rs2_data');
  Logic get isCompressed => output('is_compressed');
  Logic get predTaken => output('pred_taken');
  Logic get predTarget => output('pred_target');
  Logic get fetchFault => output('fetch_fault');
  Logic get fetchAccessFault => output('fetch_access_fault');
  Logic get fetchFaultTval => output('fetch_fault_tval');
  Logic get rasPtr => output('ras_ptr');

  /// The decoder outputs for the long-op unit. They are not valid-qualified.
  Logic get index => output('dec_index');
  Map<String, Logic> get fields => {
    for (final k in _decoder.fields.keys)
      k: output('dec_${InstructionDecoder.computeName(k)}'),
  };
  Map<String, Logic> get instrTypeMap => {
    for (final k in _decoder.instrTypeMap.keys) k: output('dec_is_$k'),
  };

  InOrderIdStage(
    Logic clk,
    Logic reset, {
    required MicrocodeRom microcode,
    required RiscVMxlen mxlen,
    required Logic inValid,
    required Logic pc,
    required Logic instr,
    required Logic isCompressed,
    required Logic predTaken,
    required Logic predTarget,
    required Logic fetchFault,
    required Logic fetchAccessFault,
    required Logic fetchFaultTval,
    Logic? rasPtr,
    required Logic stall,
    required Logic flush,
    required DataPortInterface rs1Read,
    required DataPortInterface rs2Read,
    required int regfileReadLatency,
    super.name = 'inorder_id',
  }) : super(definitionName: 'InOrderIdStage') {
    final w = mxlen.size;
    if (regfileReadLatency != 0 && regfileReadLatency != 1) {
      throw ArgumentError.value(
        regfileReadLatency,
        'regfileReadLatency',
        'only a read latency of 0 or 1 is supported',
      );
    }
    for (final (port, name) in [(rs1Read, 'rs1Read'), (rs2Read, 'rs2Read')]) {
      if (port.dataWidth != w || port.addrWidth != 5) {
        throw ArgumentError.value(
          port,
          name,
          'must have $w data bits and 5 address bits',
        );
      }
    }

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    inValid = addInput('in_valid', inValid);
    pc = addInput('in_pc', pc, width: w);
    instr = addInput('in_instr', instr, width: 32);
    isCompressed = addInput('in_is_compressed', isCompressed);
    predTaken = addInput('in_pred_taken', predTaken);
    predTarget = addInput('in_pred_target', predTarget, width: w);
    fetchFault = addInput('in_fetch_fault', fetchFault);
    fetchAccessFault = addInput('in_fetch_access_fault', fetchAccessFault);
    fetchFaultTval = addInput('in_fetch_fault_tval', fetchFaultTval, width: w);
    final rasIn = rasPtr == null
        ? null
        : addInput('in_ras_ptr', rasPtr, width: InOrderPredictor.ptrBits);
    stall = addInput('stall', stall);
    flush = addInput('flush', flush);
    DataPortInterface port(DataPortInterface p, String n) =>
        p.clone()..connectIO(
          this,
          p,
          outputTags: {DataPortGroup.control},
          inputTags: {DataPortGroup.data, DataPortGroup.integrity},
          uniquify: (og) => '${n}_read_$og',
        );
    final r1 = port(rs1Read, 'rs1');
    final r2 = port(rs2Read, 'rs2');

    // The decoder registers are the IF/ID register for the instruction.
    final load = (~stall | flush).named('load');
    final dec = _decoder = StaticInstructionDecoder(
      clk,
      reset,
      load,
      instr,
      microcode: microcode,
      mxlen: mxlen,
      pcIn: pc,
      counterWidth: 1,
      flat: true,
      holdWhenDisabled: true,
      name: 'decoder',
    );
    Logic wire(String n, Logic src) =>
        Logic(name: n, width: src.width)..gets(src);
    final side = InOrderStageReg(
      clk,
      reset,
      inValid: inValid,
      stall: stall,
      flush: flush,
      payload: LogicStructure([
        wire('is_compressed', isCompressed),
        wire('pred_taken', predTaken),
        wire('pred_target', predTarget),
        wire('fetch_fault', fetchFault),
        wire('fetch_access_fault', fetchAccessFault),
        wire('fetch_fault_tval', fetchFaultTval),
        if (rasIn != null) wire('ras_ptr', rasIn),
      ], name: 'id_side'),
      name: 'side',
    );

    final pipe = Logic(name: 'pipe');
    final kUses1 = Logic(name: 'k_uses_rs1');
    final kUses2 = Logic(name: 'k_uses_rs2');
    final kWrites = Logic(name: 'k_writes_rd');
    final kFunct = Logic(name: 'k_alu_funct', width: 7);
    final kUseImm = Logic(name: 'k_use_imm');
    final kCond = Logic(name: 'k_branch_cond', width: 3);
    final kSize = Logic(name: 'k_mem_size', width: 2);
    final kUnsigned = Logic(name: 'k_mem_unsigned');
    final kKind = {
      for (final k in InOrderOpKind.values) k: Logic(name: 'k_${k.name}'),
    };
    List<Conditional> set(_Ctl? c) => [
      pipe < (c != null ? 1 : 0),
      kUses1 < (c?.uses1 ?? false ? 1 : 0),
      kUses2 < (c?.uses2 ?? false ? 1 : 0),
      kWrites < (c?.writes ?? false ? 1 : 0),
      kFunct < Const(c?.funct ?? 0, width: 7),
      kUseImm < (c?.useImm ?? false ? 1 : 0),
      kCond < Const(c?.cond ?? 0, width: 3),
      kSize < Const(c?.size ?? 0, width: 2),
      kUnsigned < (c?.unsigned ?? false ? 1 : 0),
      for (final e in kKind.entries) e.value < (c?.kind == e.key ? 1 : 0),
    ];
    final items = <CaseItem>[];
    final functs = <RiscVAluFunct>{};
    for (final opIndex in {
      for (final p in microcode.decodeLookup.values) p.opIndex,
    }) {
      final op = microcode.execLookup[opIndex]!;
      final kind = pipelinedOps[op.mnemonic];
      if (kind == null) continue;
      final ctl = _Ctl.of(op, kind);
      if (kind != InOrderOpKind.mul && kind != InOrderOpKind.div) {
        functs.add(RiscVAluFunct.values[ctl.funct]);
      }
      items.add(CaseItem(Const(opIndex, width: dec.index.width), set(ctl)));
    }
    aluFuncts = Set.unmodifiable(functs);
    // An operation that is not in the list is a long op.
    Combinational([Case(dec.index, items, defaultItem: set(null))]);

    final v = side.outValid;
    final fault = side.field('fetch_fault');
    final access = side.field('fetch_access_fault');
    final ok = (v & ~fault & ~access).named('ok');
    final good = (ok & dec.valid).named('good');
    final run = (good & pipe).named('run');
    final decRd = dec.fields['rd']!;
    final decRs1 = dec.fields['rs1']!;
    final decRs2 = dec.fields['rs2']!;
    final uses1 = run & kUses1;
    final uses2 = run & kUses2;
    final zero = Const(0, width: w);

    addOutput('valid') <= v;
    addOutput('pc', width: w) <= dec.pcOut;
    addOutput('instr', width: 32) <= dec.instructionOut;
    addOutput('imm', width: w) <= dec.fields['imm']!;
    final writes = run & kWrites & decRd.neq(0);
    addOutput('rd', width: 5) <= mux<Logic>(writes, decRd, Const(0, width: 5));
    addOutput('rs1', width: 5) <= mux<Logic>(uses1, decRs1, Const(0, width: 5));
    addOutput('rs2', width: 5) <= mux<Logic>(uses2, decRs2, Const(0, width: 5));
    addOutput('uses_rs1') <= uses1;
    addOutput('uses_rs2') <= uses2;
    addOutput('writes_rd') <= writes;
    addOutput('alu_funct', width: 7) <= kFunct;
    addOutput('use_imm') <= run & kUseImm;
    addOutput('is_branch') <= run & kKind[InOrderOpKind.branch]!;
    addOutput('branch_cond', width: 3) <= kCond;
    addOutput('is_jal') <= run & kKind[InOrderOpKind.jal]!;
    addOutput('is_jalr') <= run & kKind[InOrderOpKind.jalr]!;
    addOutput('is_lui') <= run & kKind[InOrderOpKind.lui]!;
    addOutput('is_auipc') <= run & kKind[InOrderOpKind.auipc]!;
    addOutput('is_load') <= run & kKind[InOrderOpKind.load]!;
    addOutput('is_store') <= run & kKind[InOrderOpKind.store]!;
    addOutput('is_mul') <= run & kKind[InOrderOpKind.mul]!;
    addOutput('is_div') <= run & kKind[InOrderOpKind.div]!;
    addOutput('mem_size', width: 2) <= kSize;
    addOutput('mem_unsigned') <= run & kUnsigned;
    addOutput('is_long_op') <= good & ~pipe;
    addOutput('illegal') <= ok & ~dec.valid;
    addOutput('trap_tag') <= v & (fault | access | ~dec.valid);

    final kClass = Logic(name: 'k_long_class', width: InOrderLongClass.width);
    final classItems = <CaseItem>[];
    for (final opIndex in {
      for (final p in microcode.decodeLookup.values) p.opIndex,
    }) {
      final c = InOrderLongClass.of(microcode.execLookup[opIndex]!.mnemonic);
      if (c == InOrderLongClass.other) continue;
      classItems.add(
        CaseItem(Const(opIndex, width: dec.index.width), [
          kClass < Const(c, width: InOrderLongClass.width),
        ]),
      );
    }
    Combinational([
      Case(
        dec.index,
        classItems,
        defaultItem: [kClass < Const(0, width: InOrderLongClass.width)],
      ),
    ]);
    addOutput('long_class', width: InOrderLongClass.width) <=
        mux<Logic>(v, kClass, Const(0, width: InOrderLongClass.width));

    r1.en <= uses1;
    r2.en <= uses2;
    if (regfileReadLatency == 0) {
      r1.addr <= decRs1;
      r2.addr <= decRs2;
    } else {
      // The data comes one cycle after the address. Read the word that ID
      // loads at this edge, and read a held word again, so that it gets each
      // write. A write in the cycle of the data comes from the WB forward.
      // A flush kills the word, so only stall selects the address.
      final readers = {
        for (final role in const ['rs1', 'rs2'])
          role: <(OperationDecodePattern, RiscVOperation)>[],
      };
      for (final p in microcode.decodeLookup.values) {
        final op = microcode.execLookup[p.opIndex]!;
        final kind = pipelinedOps[op.mnemonic];
        if (kind == null) continue;
        final ctl = _Ctl.of(op, kind);
        if (ctl.uses1) readers['rs1']!.add((p, op));
        if (ctl.uses2) readers['rs2']!.add((p, op));
      }
      r1.addr <=
          mux<Logic>(~stall, _source(instr, 'rs1', readers['rs1']!), decRs1);
      r2.addr <=
          mux<Logic>(~stall, _source(instr, 'rs2', readers['rs2']!), decRs2);
    }
    addOutput('rs1_data', width: w) <= mux<Logic>(uses1, r1.data, zero);
    addOutput('rs2_data', width: w) <= mux<Logic>(uses2, r2.data, zero);

    addOutput('is_compressed') <= side.field('is_compressed');
    addOutput('pred_taken') <= v & side.field('pred_taken');
    addOutput('pred_target', width: w) <= side.field('pred_target');
    addOutput('fetch_fault') <= v & fault;
    addOutput('fetch_access_fault') <= v & access;
    addOutput('fetch_fault_tval', width: w) <= side.field('fetch_fault_tval');
    if (rasIn != null) {
      addOutput('ras_ptr', width: InOrderPredictor.ptrBits) <=
          side.field('ras_ptr');
    }

    addOutput('dec_index', width: dec.index.width) <= dec.index;
    for (final e in dec.fields.entries) {
      addOutput(
            'dec_${InstructionDecoder.computeName(e.key)}',
            width: e.value.width,
          ) <=
          e.value;
    }
    for (final e in dec.instrTypeMap.entries) {
      addOutput('dec_is_${e.key}') <= e.value;
    }
  }

  /// The [role] register of [instr] for each op in [readers], with the field
  /// rule of the decoder. The quadrant and funct3 select the compressed form.
  /// For an op that does not read [role], the value can be any register.
  Logic _source(
    Logic instr,
    String role,
    List<(OperationDecodePattern, RiscVOperation)> readers,
  ) {
    const select = 0xE003;
    final forms = <int, (String, String)>{};
    final values = <String, Logic>{};
    HarborBitRange? word;
    for (final (p, op) in readers) {
      if (op.opcode & 3 == 3) {
        final r = op.format.fields[role];
        if (r == null ||
            r.end - r.start != 4 ||
            (word != null && word.start != r.start)) {
          throw StateError('${op.mnemonic} has a different $role field');
        }
        word = r;
        continue;
      }
      if (p.mask & select != select) {
        throw StateError('${op.mnemonic} has no fixed quadrant and funct3');
      }
      final key = _decoder.compRegKey(op, role);
      final had = forms[p.value & select];
      if (had != null && had.$1 != key) {
        throw StateError('${had.$2} and ${op.mnemonic} read $role differently');
      }
      forms[p.value & select] = (key, op.mnemonic);
      values.putIfAbsent(key, () => _decoder.compReg(op, instr, role));
    }
    var out = word == null
        ? Const(0, width: 5)
        : instr.getRange(word.start, word.end + 1);
    final low = instr & Const(select, width: 32);
    for (final e in values.entries) {
      final hit = [
        for (final f in forms.entries)
          if (f.value.$1 == e.key) low.eq(Const(f.key, width: 32)),
      ].reduce((a, b) => a | b);
      out = mux<Logic>(hit, e.value, out);
    }
    return out.named('next_$role');
  }
}

/// The pipeline controls of one operation, from its microcode.
class _Ctl {
  final InOrderOpKind kind;
  final bool uses1, uses2, writes, useImm, unsigned;
  final int funct, cond, size;

  const _Ctl(
    this.kind, {
    required this.uses1,
    required this.uses2,
    required this.writes,
    this.useImm = true,
    this.unsigned = false,
    this.funct = 0,
    this.cond = 0,
    this.size = 0,
  });

  static const _conds = {
    RiscVBranchCondition.eq: 0,
    RiscVBranchCondition.ne: 1,
    RiscVBranchCondition.lt: 4,
    RiscVBranchCondition.ge: 5,
    RiscVBranchCondition.ltu: 6,
    RiscVBranchCondition.geu: 7,
  };
  static const _sizes = {
    RiscVMemSize.byte1: 0,
    RiscVMemSize.half: 1,
    RiscVMemSize.word: 2,
    RiscVMemSize.dword: 3,
  };
  // The functions of the one-cycle AluUnit Case.
  static const _oneCycle = {
    RiscVAluFunct.add,
    RiscVAluFunct.sub,
    RiscVAluFunct.and_,
    RiscVAluFunct.or_,
    RiscVAluFunct.xor_,
    RiscVAluFunct.sll,
    RiscVAluFunct.srl,
    RiscVAluFunct.sra,
    RiscVAluFunct.slt,
    RiscVAluFunct.sltu,
    RiscVAluFunct.addw,
    RiscVAluFunct.subw,
    RiscVAluFunct.sllw,
    RiscVAluFunct.srlw,
    RiscVAluFunct.sraw,
    RiscVAluFunct.andn,
    RiscVAluFunct.orn,
    RiscVAluFunct.xnor,
    RiscVAluFunct.sextb,
    RiscVAluFunct.sexth,
    RiscVAluFunct.zexth,
    RiscVAluFunct.zextb,
    RiscVAluFunct.zextw,
    RiscVAluFunct.notOp,
    RiscVAluFunct.minOp,
    RiscVAluFunct.maxOp,
    RiscVAluFunct.minuOp,
    RiscVAluFunct.maxuOp,
    RiscVAluFunct.rol,
    RiscVAluFunct.ror,
    RiscVAluFunct.rolw,
    RiscVAluFunct.rorw,
    RiscVAluFunct.clz,
    RiscVAluFunct.ctz,
    RiscVAluFunct.cpop,
    RiscVAluFunct.clzw,
    RiscVAluFunct.ctzw,
    RiscVAluFunct.cpopw,
    RiscVAluFunct.orcb,
    RiscVAluFunct.rev8,
    RiscVAluFunct.sh1add,
    RiscVAluFunct.sh2add,
    RiscVAluFunct.sh3add,
    RiscVAluFunct.adduw,
    RiscVAluFunct.sh1adduw,
    RiscVAluFunct.sh2adduw,
    RiscVAluFunct.sh3adduw,
    RiscVAluFunct.bset,
    RiscVAluFunct.bclr,
    RiscVAluFunct.binv,
    RiscVAluFunct.bext,
    RiscVAluFunct.czeroEqz,
    RiscVAluFunct.czeroNez,
  };

  static const _mulFuncts = {
    RiscVAluFunct.mul,
    RiscVAluFunct.mulh,
    RiscVAluFunct.mulhsu,
    RiscVAluFunct.mulhu,
    RiscVAluFunct.mulw,
  };
  static const _divFuncts = {
    RiscVAluFunct.div,
    RiscVAluFunct.divu,
    RiscVAluFunct.rem,
    RiscVAluFunct.remu,
    RiscVAluFunct.divw,
    RiscVAluFunct.divuw,
    RiscVAluFunct.remw,
    RiscVAluFunct.remuw,
  };

  /// Reads the controls of [op] from its microcode. Throws a [StateError]
  /// when the microcode does not agree with [kind].
  factory _Ctl.of(RiscVOperation op, InOrderOpKind kind) {
    Never bad(String why) => throw StateError(
      '${op.mnemonic} is not a pipelined ${kind.name}: $why',
    );
    final mc = op.microcode;
    for (final u in mc) {
      final known =
          u is RiscVReadRegister && !u.fp ||
          u is RiscVWriteRegister && !u.fp ||
          u is RiscVAlu ||
          u is RiscVMemLoad ||
          u is RiscVMemStore ||
          u is RiscVBranch ||
          u is RiscVUpdatePc ||
          u is RiscVWriteLinkRegister;
      if (!known) bad('micro-op ${u.runtimeType}');
    }
    bool reads(RiscVMicroOpField f) =>
        mc.any((u) => u is RiscVReadRegister && u.source == f);
    final uses1 = reads(RiscVMicroOpField.rs1);
    final uses2 = reads(RiscVMicroOpField.rs2);
    final writes = mc.any(
      (u) =>
          u is RiscVWriteRegister && u.dest == RiscVMicroOpField.rd ||
          u is RiscVWriteLinkRegister,
    );
    final alus = mc.whereType<RiscVAlu>().toList();
    final loads = mc.whereType<RiscVMemLoad>().toList();
    final stores = mc.whereType<RiscVMemStore>().toList();
    final branches = mc.whereType<RiscVBranch>().toList();
    final pcs = mc.whereType<RiscVUpdatePc>().toList();
    final jump = pcs.any((p) => p.offsetField != null || p.absolute);
    final other = switch (kind) {
      InOrderOpKind.load => loads.length != 1 || stores.isNotEmpty,
      InOrderOpKind.store => stores.length != 1 || loads.isNotEmpty,
      InOrderOpKind.branch => branches.length != 1,
      _ => loads.isNotEmpty || stores.isNotEmpty || branches.isNotEmpty,
    };
    if (other) bad('memory or branch micro-ops');
    if (alus.length > 1) bad('more than one ALU step');
    final alu = alus.isEmpty ? null : alus.single;
    final allowed = switch (kind) {
      InOrderOpKind.mul => _mulFuncts,
      InOrderOpKind.div => _divFuncts,
      _ => _oneCycle,
    };
    if (alu != null && !allowed.contains(alu.funct)) {
      bad('${alu.funct.name} is not a ${kind.name} function');
    }
    if (jump != (kind == InOrderOpKind.jal || kind == InOrderOpKind.jalr)) {
      bad('pc update');
    }
    RiscVMicroOpSource? writeSource() =>
        mc.whereType<RiscVWriteRegister>().singleOrNull?.source;

    switch (kind) {
      case InOrderOpKind.alu:
        if (alu == null) {
          // c.li and c.mv: x0 + imm and x0 + rs2.
          final src = writeSource();
          if (src == RiscVMicroOpSource.imm) {
            return _Ctl(kind, uses1: false, uses2: false, writes: writes);
          }
          if (src == RiscVMicroOpSource.rs2) {
            return _Ctl(
              kind,
              uses1: false,
              uses2: uses2,
              writes: writes,
              useImm: false,
            );
          }
          bad('no ALU step');
        }
        if (alu.a != RiscVMicroOpField.rs1) bad('ALU operand a');
        return _Ctl(
          kind,
          uses1: uses1,
          uses2: uses2,
          writes: writes,
          funct: alu.funct.index,
          useImm: alu.b == RiscVMicroOpField.imm,
        );
      case InOrderOpKind.lui:
        if (alu != null || writeSource() != RiscVMicroOpSource.imm) bad('form');
        return _Ctl(kind, uses1: false, uses2: false, writes: writes);
      case InOrderOpKind.auipc:
        if (alu == null ||
            alu.funct != RiscVAluFunct.add ||
            alu.a != RiscVMicroOpField.pc ||
            alu.b != RiscVMicroOpField.imm) {
          bad('form');
        }
        return _Ctl(kind, uses1: false, uses2: false, writes: writes);
      case InOrderOpKind.branch:
        return _Ctl(
          kind,
          uses1: uses1,
          uses2: uses2,
          writes: false,
          useImm: false,
          cond: _conds[branches.single.condition]!,
        );
      case InOrderOpKind.jal:
        if (alu != null || uses1 || uses2) bad('form');
        return _Ctl(kind, uses1: false, uses2: false, writes: writes);
      case InOrderOpKind.jalr:
        if (alu == null ||
            alu.funct != RiscVAluFunct.add ||
            alu.a != RiscVMicroOpField.rs1 ||
            !pcs.any((p) => p.absolute)) {
          bad('form');
        }
        return _Ctl(kind, uses1: uses1, uses2: false, writes: writes);
      case InOrderOpKind.load:
        final l = loads.single;
        if (!writes || l.base != RiscVMicroOpField.rs1) bad('form');
        return _Ctl(
          kind,
          uses1: uses1,
          uses2: false,
          writes: writes,
          size: _sizes[l.size] ?? bad('size ${l.size.name}'),
          unsigned: l.unsigned,
        );
      case InOrderOpKind.store:
        final s = stores.single;
        if (writes || !uses2 || s.src != RiscVMicroOpField.rs2) bad('form');
        return _Ctl(
          kind,
          uses1: uses1,
          uses2: uses2,
          writes: false,
          size: _sizes[s.size] ?? bad('size ${s.size.name}'),
        );
      case InOrderOpKind.mul:
      case InOrderOpKind.div:
        if (alu == null ||
            alu.a != RiscVMicroOpField.rs1 ||
            alu.b != RiscVMicroOpField.rs2) {
          bad('form');
        }
        return _Ctl(
          kind,
          uses1: uses1,
          uses2: uses2,
          writes: writes,
          funct: alu.funct.index,
          useImm: false,
        );
    }
  }
}
