import 'package:rohd/rohd.dart';
import 'package:harbor/harbor.dart' hide PrivilegeMode;
import 'package:river/river.dart';

import '../data_port.dart';
import '../microcode_rom.dart';

/// Decode key of an instruction, the hardware form of
/// [MicrocodeRom.decodeKeyOf]: bit 8 marks a compressed instruction, and the
/// low bits are its quadrant and funct3, or the opcode and funct3 of a full
/// instruction.
Logic decodeKeyOf(Logic instr) => mux(
  instr.slice(1, 0).neq(Const(3, width: 2)),
  [
    Const(1, width: 1),
    Const(0, width: 3),
    instr.slice(1, 0),
    instr.slice(15, 13),
  ].swizzle(),
  [Const(0, width: 1), instr.slice(6, 2), instr.slice(14, 12)].swizzle(),
);

abstract class InstructionDecoder extends Module {
  final RiscVMxlen mxlen;
  final MicrocodeRom microcode;

  /// Address width of the packed, grouped pattern ROM, or 0 with no ROM.
  late final int decodeRomAddrWidth;
  final List<String> staticInstructions;

  /// When true, the outputs keep their values while enable is low. When
  /// false, they go to 0.
  final bool holdWhenDisabled;

  Logic get done => output('done');
  Logic get valid => output('valid');
  Logic get index => output('index');

  /// The index a cycle before [done] where the decoder knows it, else [index].
  Logic get indexEarly => index;

  /// The value that [index] takes at the next clock edge, where the decoder
  /// can give it.
  Logic? get indexNext => null;
  Logic get counter => output('counter');

  /// The PC of the instruction whose decode is on the outputs. Passed in
  /// alongside the raw instruction and registered with the decode, so the PC,
  /// instruction, and decoded fields all describe the same instruction (fixes
  /// the PC/decode skew that mis-routes branches).
  Logic get pcOut => output('pc_out');

  /// The raw instruction corresponding to [pcOut] and the decoded fields.
  Logic get instructionOut => output('instr_out');

  Map<String, Logic> get fields => Map.fromEntries(
    fieldWidths.entries.map(
      (entry) => MapEntry(entry.key, output(computeName(entry.key))),
    ),
  );

  Map<String, Logic> get instrTypeMap =>
      Map.fromEntries(instrTypes.map((t) => MapEntry(t, output('is_$t'))));

  InstructionDecoder(
    Logic clk,
    Logic reset,
    Logic enable,
    Logic input, {
    int counterWidth = 32,
    DataPortInterface? microcodeRead,
    DataPortInterface? keyRead,
    Logic? pcIn,
    required this.microcode,
    required this.mxlen,
    this.staticInstructions = const [],
    this.holdWhenDisabled = false,
    super.name = 'river_instruction_decoder',
  }) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
    input = addInput('instr', input, width: 32);
    pcIn = addInput(
      'pc_in',
      pcIn ?? Const(0, width: mxlen.size),
      width: mxlen.size,
    );

    if (microcodeRead != null) {
      microcodeRead = microcodeRead.clone()
        ..connectIO(
          this,
          microcodeRead,
          outputTags: {DataPortGroup.control},
          inputTags: {DataPortGroup.data, DataPortGroup.integrity},
          uniquify: (og) => 'microcodeRead_$og',
        );
    }

    if (keyRead != null) {
      keyRead = keyRead.clone()
        ..connectIO(
          this,
          keyRead,
          outputTags: {DataPortGroup.control},
          inputTags: {DataPortGroup.data, DataPortGroup.integrity},
          uniquify: (og) => 'keyRead_$og',
        );
      // Combinational, so the key ROM returns the bucket base one cycle after
      // the instruction arrives. A registered address costs a second cycle and
      // the scan then reads the previous instruction's base.
      keyRead.en <= Const(1);
      keyRead.addr <= decodeKeyOf(input);
    }

    decodeRomAddrWidth = microcodeRead?.addr.width ?? 0;

    addOutput('done');
    addOutput('valid');
    addOutput('index', width: microcode.opIndexWidth);
    addOutput('imm', width: mxlen.size);
    addOutput('counter', width: counterWidth);
    addOutput('pc_out', width: mxlen.size);
    addOutput('instr_out', width: 32);

    for (final entry in fieldWidths.entries) {
      if (entry.key == 'imm') continue;

      addOutput(computeName(entry.key), width: entry.value);
    }

    for (final t in instrTypes) {
      addOutput('is_$t');
    }

    initState();

    Sequential(clk, [
      If(
        reset,
        then: [
          valid < 0,
          index < 0,
          done < 0,
          counter < 0,
          // All ones is not a valid instruction address, so the first
          // instruction after reset also counts as new and reads the key ROM.
          pcOut < Const(1, width: mxlen.size, fill: true),
          instructionOut < 0,
          if (microcodeRead != null) ...[
            microcodeRead.en < 0,
            microcodeRead.addr < 0,
          ],
          ...instrTypeMap.entries.map((entry) => entry.value < 0),
          ...fields.entries.map((entry) => entry.value < 0),
          ...this.reset(),
        ],
        orElse: [
          If(
            enable,
            then: [
              counter < (counter + 1),
              pcOut < pcIn,
              instructionOut < input,
              ...decode(input),
              if (microcodeRead != null)
                ...decodeMicrocode(input, microcodeRead, keyRead),
            ],
            orElse: holdWhenDisabled
                ? []
                : [
                    valid < 0,
                    index < 0,
                    done < 0,
                    if (microcodeRead != null) ...[
                      microcodeRead.en < 0,
                      microcodeRead.addr < 0,
                    ],
                    ...instrTypeMap.entries.map((entry) => entry.value < 0),
                    ...fields.entries.map((entry) => entry.value < 0),
                    ...this.reset(),
                  ],
          ),
        ],
      ),
    ]);
  }

  Logic decodeImm(String type, Logic input) => switch (type) {
    'IType' => input.slice(31, 20).signExtend(mxlen.size),
    'SType' => [
      input.slice(31, 25),
      input.slice(11, 7),
    ].swizzle().signExtend(mxlen.size),
    'BType' => [
      input.slice(31, 31),
      input.slice(7, 7),
      input.slice(30, 25),
      input.slice(11, 8),
      Const(0, width: 1),
    ].swizzle().signExtend(mxlen.size),
    'UType' => [
      input.slice(31, 12),
      Const(0, width: 12),
    ].swizzle().signExtend(mxlen.size),
    'JType' => [
      input.slice(31, 31),
      input.slice(19, 12),
      input.slice(20, 20),
      input.slice(30, 21),
      Const(0, width: 1),
    ].swizzle().signExtend(mxlen.size),
    'SystemIType' => input.slice(31, 20).signExtend(mxlen.size),
    // CJ/CB now go through immFor()/rvcImmLogic via op.immKind; these legacy
    // cases remain for the dynamic (microcoded) decoder's type-string path.
    // CJ-type (c.j, c.jal): offset[11|4|9:8|10|6|7|3:1|5], sign-extended.
    'CJType' => [
      input.slice(12, 12), // off[11]
      input.slice(8, 8), // off[10]
      input.slice(10, 10), // off[9]
      input.slice(9, 9), // off[8]
      input.slice(6, 6), // off[7]
      input.slice(7, 7), // off[6]
      input.slice(2, 2), // off[5]
      input.slice(11, 11), // off[4]
      input.slice(5, 5), // off[3]
      input.slice(4, 4), // off[2]
      input.slice(3, 3), // off[1]
      Const(0, width: 1), // off[0]
    ].swizzle().signExtend(mxlen.size),
    // CB-type (c.beqz, c.bnez): offset[8|4:3|7:6|2:1|5], sign-extended.
    'CBType' => [
      input.slice(12, 12), // off[8]
      input.slice(6, 6), // off[7]
      input.slice(5, 5), // off[6]
      input.slice(2, 2), // off[5]
      input.slice(11, 11), // off[4]
      input.slice(10, 10), // off[3]
      input.slice(4, 4), // off[2]
      input.slice(3, 3), // off[1]
      Const(0, width: 1), // off[0]
    ].swizzle().signExtend(mxlen.size),
    _ => Const(0, width: mxlen.size),
  };

  /// Immediate for [op]: compressed instructions use their per-instruction RVC
  /// descramble ([RiscVOperation.immKind]); everything else uses the format's
  /// type-based layout via [decodeImm].
  Logic immFor(RiscVOperation op, Logic input) => op.immKind != null
      ? rvcImmLogic(op.immKind!, input, mxlen.size)
      : decodeImm(MicrocodeRom.instrType(op), input);

  /// Computes the canonical 5-bit register index for [role] ('rd'/'rs1'/'rs2')
  /// of a compressed operation [op] from [instr]. Handles implicit (fixed)
  /// registers, the rd_rs1 alias, and the 3-bit prime fields that map to
  /// x8-x15. Mirrors [DecodedInstruction.fromCompressed] in the emulator.
  /// Shared by the static and dynamic (microcode) decoders.
  Logic compReg(RiscVOperation op, Logic instr, String role) {
    final fixed = switch (role) {
      'rd' => op.fixedRd,
      'rs1' => op.fixedRs1,
      'rs2' => op.fixedRs2,
      _ => null,
    };
    if (fixed != null) return Const(fixed, width: 5);

    final f = op.format.fields;
    String? key;
    var prime = false;
    switch (role) {
      case 'rd':
        if (f.containsKey('rd_rs1_prime')) {
          key = 'rd_rs1_prime';
          prime = true;
        } else if (f.containsKey('rd_prime')) {
          key = 'rd_prime';
          prime = true;
        } else if (f.containsKey('rd_rs1')) {
          key = 'rd_rs1';
        } else if (f.containsKey('rd')) {
          key = 'rd';
        }
      case 'rs1':
        if (f.containsKey('rd_rs1_prime')) {
          key = 'rd_rs1_prime';
          prime = true;
        } else if (f.containsKey('rs1_prime')) {
          key = 'rs1_prime';
          prime = true;
        } else if (f.containsKey('rd_rs1')) {
          key = 'rd_rs1';
        } else if (f.containsKey('rs1')) {
          key = 'rs1';
        }
      case 'rs2':
        if (f.containsKey('rs2_prime')) {
          key = 'rs2_prime';
          prime = true;
        } else if (f.containsKey('rs2')) {
          key = 'rs2';
        }
    }
    if (key == null) return Const(0, width: 5);

    final range = f[key]!;
    final raw = instr.slice(range.end, range.start);
    // Prime fields are 3 bits and map to x8-x15: {2'b01, raw} == raw + 8.
    return prime ? [Const(1, width: 2), raw].swizzle() : raw.zeroExtend(5);
  }

  void initState() {}

  List<Conditional> decode(Logic instr) => [];

  List<Conditional> decodeMicrocode(
    Logic instr,
    DataPortInterface microcodeRead,
    DataPortInterface? keyRead,
  ) => [];

  List<Conditional> reset() => [];

  List<String> get instrTypes {
    List<String> result = [];
    for (final i in microcode.map.values) {
      final t = MicrocodeRom.instrType(i);
      if (result.contains(t)) continue;
      result.add(t);
    }
    return result;
  }

  Map<String, int> get fieldWidths {
    final widths = <String, int>{};
    for (final entry in microcode.fields.entries) {
      final fieldName = entry.key;
      final patternMap = entry.value;

      int maxWidth = 0;
      for (final range in patternMap.values) {
        if (range.width > maxWidth) maxWidth = range.width;
      }

      widths[fieldName] = maxWidth;
    }
    return widths;
  }

  static String computeName(String input) {
    return input.replaceAll('[', '_').replaceAll(']', '').replaceAll(':', '_');
  }
}

class DynamicInstructionDecoder extends InstructionDecoder {
  late final Logic _counter;

  /// Latched once the pattern search matches, holding the decode result stable
  /// while the multi-cycle exec unit consumes it. The base decoder clears it
  /// (via [reset]) when `enable` drops at the commit boundary, so the next
  /// instruction re-searches fresh.
  late final Logic _held;

  /// Decode is pipelined into two registered stages to cut the critical path
  /// (which was instr -> match cone -> wide field-select Cases -> output regs,
  /// 91% routing on the xc7s50). Stage 1 (the ROM search) latches ONLY the
  /// match result into these registers; stage 2 drives the wide `type`/`opIndex`
  /// field Cases from the REGISTERED opIndex/type, so the second cone is short
  /// and local and `instr` is no longer its select. Costs one extra decode
  /// cycle, negligible at ~67 CPI, and absorbed by the exec unit's existing
  /// tolerance for variable decode latency (the ROM search is already variable).
  late final Logic _matchedStage;

  @override
  Logic get indexEarly => output('indexEarly');
  late final Logic _matchOpIndex;
  late final Logic _matchType;
  late final Logic _matchInstr;

  /// Armed the first time the ROM search reaches the zero-filled tail (mask==0)
  /// with no match, to force ONE restart from index 0 before declaring illegal.
  /// The scan counter is meant to start at 0 for each instruction (reset on
  /// match, and at the enable-drop commit boundary), but at a jump/redirect the
  /// next instruction can be fetched back-to-back and start its search from the
  /// STALE counter, skip its own (earlier) pattern, and hit the tail. Restarting
  /// once from 0 lets a valid instruction match on the clean pass; only a
  /// genuine illegal reaches the tail again after a full 0-based scan. This is
  /// the robust guard that the counter-reset alone did not cover (seen on HW as
  /// an illegal trap on the `auipc` jalr-return targets in Linux's _start_kernel
  /// call sequences). Cleared on a match and at the decode boundary (reset()).
  late final Logic _rescanned;

  /// High for the cycle after a new instruction, while the key ROM returns the
  /// first pattern word of that instruction's bucket. The pattern ROM is not
  /// read until the base arrives.
  late final Logic _keyWait;

  DynamicInstructionDecoder(
    super.clk,
    super.reset,
    super.enable,
    super.input,
    DataPortInterface microcodeRead,
    DataPortInterface keyRead, {
    required super.microcode,
    required super.mxlen,
    super.counterWidth,
    super.staticInstructions,
    super.pcIn,
    super.name = 'river_dynamic_instruction_decoder',
  }) : super(microcodeRead: microcodeRead, keyRead: keyRead);

  @override
  void initState() {
    // The scan index addresses the packed, grouped pattern ROM, so it is sized
    // from that ROM's own address port.
    _counter = Logic(name: 'counter', width: decodeRomAddrWidth);
    _held = Logic(name: 'held');
    _matchedStage = Logic(name: 'matchedStage');
    _rescanned = Logic(name: 'rescanned');
    _keyWait = Logic(name: 'keyWait');
    _matchOpIndex = Logic(name: 'matchOpIndex', width: microcode.opIndexWidth);
    addOutput('indexEarly', width: microcode.opIndexWidth) <=
        mux(_matchedStage, _matchOpIndex, index);
    _matchType = Logic(
      name: 'matchType',
      width: microcode.typeStructs.length.bitLength,
    );
    _matchInstr = Logic(name: 'matchInstr', width: 32);
  }

  @override
  List<Conditional> reset() => [
    _counter < 0,
    _held < 0,
    _matchedStage < 0,
    _rescanned < 0,
    _keyWait < 0,
    _matchOpIndex < 0,
    _matchType < 0,
    _matchInstr < 0,
  ];

  /// Decode key for the key ROM: the quadrant and funct3 of a compressed form,
  /// or the opcode and funct3 of a 32-bit form. Must match
  /// [MicrocodeRom.decodeKeyOf], which lays out the ROM.
  @override
  List<Conditional> decodeMicrocode(
    Logic instr,
    DataPortInterface microcodeRead,
    DataPortInterface? keyRead,
  ) {
    final patternStruct = OperationDecodePattern.struct(
      microcode.opIndexWidth,
      microcode.typeStructs.length.bitLength,
    );

    // Parallel decode lanes: microcodeRead.data holds `lanes` pattern rows
    // (lane 0 in the low bits). Match the instruction against every lane this
    // cycle and priority-select the lowest-index matching row, so the scan
    // advances `lanes` patterns per cycle instead of one. lanes==1 degenerates
    // to reading the single row straight through.
    final rowW = microcode.patternWidth;
    final lanes = microcodeRead.data.width ~/ rowW;
    Logic laneRow(int lane) =>
        microcodeRead.data.getRange(lane * rowW, (lane + 1) * rowW);
    Logic rowField(Logic row, String name) {
      final r = patternStruct.mapping[name]!;
      return row.getRange(r.start, r.end + 1);
    }

    Logic laneMatch(Logic row) {
      final pm = (instr & rowField(row, 'mask')).eq(rowField(row, 'value'));
      final nzf = mux(
        rowField(row, 'nzfMask').neq(0),
        (instr & rowField(row, 'nzfMask')).neq(0),
        Const(1),
      );
      final zf = mux(
        rowField(row, 'zfMask').neq(0),
        (instr & rowField(row, 'zfMask')).eq(0),
        Const(1),
      );
      return pm & nzf & zf;
    }

    final laneMatches = [for (var l = 0; l < lanes; l++) laneMatch(laneRow(l))];
    var selectedMatch =
        laneMatches.last & rowField(laneRow(lanes - 1), 'mask').neq(0);
    var selData = laneRow(lanes - 1);
    for (var l = lanes - 2; l >= 0; l--) {
      selectedMatch = mux(
        laneMatches[l],
        rowField(laneRow(l), 'mask').neq(0),
        selectedMatch,
      );
      selData = mux(
        laneMatches[l],
        laneRow(l),
        selData,
      ).named('decodeSelData_$l');
    }

    final pattern = Map.fromEntries(
      patternStruct.mapping.entries.map((entry) {
        final patternName = entry.key;
        final range = entry.value;
        final value = selData.getRange(range.start, range.end + 1);
        return MapEntry(patternName, value);
      }),
    );

    // opIndex -> operation, using the same running offset the ROM assigns
    // (i += microcode.length + 1). Lets the per-op override below key on the
    // runtime opIndex; the generic type-based extraction is blind to
    // op.fixedRs1/fixedRd/fixedRs2 and op.immKind (so c.sdsp/c.ldsp would else
    // decode rs1=0/imm=0 -> store/load @ 0).
    final opByIndex = <int, RiscVOperation>{};
    {
      var i = 0;
      for (final e in microcode.map.entries) {
        opByIndex[i] = e.value;
        i += e.value.microcode.length + 1;
      }
    }
    // Ops needing an override: anything compressed, or carrying a fixed implicit
    // register or a per-instruction RVC immediate kind.
    bool needsOverride(RiscVOperation op) =>
        (op.opcode & 0x3) != 0x3 ||
        op.immKind != null ||
        op.fixedRd != null ||
        op.fixedRs1 != null ||
        op.fixedRs2 != null;
    final overrideOps = opByIndex.entries
        .where((e) => needsOverride(e.value))
        .toList();
    final opIdxWidth = pattern['opIndex']!.width;

    // Carry the winning lane's match alongside its row instead of matching
    // the priority-muxed row again. Preserve zero-mask tail rejection and the
    // same lowest-lane priority for both the metadata and match decision.

    // STAGE 2 field extraction, sourced from the REGISTERED match result. This
    // is the identical field logic as before, just driven by _matchInstr /
    // _matchType / _matchOpIndex so this cone launches from compact local
    // registers instead of the 32-bit `instr` + the match cone. A function so
    // each use gets fresh Conditionals (ROHD nodes cannot be shared).
    List<Conditional> computeFields() => [
      _held < 1,
      _matchedStage < 0,
      index < _matchOpIndex.zeroExtend(index.width),
      ...fields.entries.map((entry) => entry.value < 0),
      ...instrTypeMap.entries.map((entry) => entry.value < 0),
      Case(_matchType, [
        for (final e in instrTypeMap.entries.indexed)
          CaseItem(Const(e.$1, width: instrTypeMap.length.bitLength), [
            e.$2.value < 1,
            done < 1,
            valid < 1,
            ...microcode.typeStructs[e.$2.key]!.fields.entries
                .where((entry) => entry.key != 'imm')
                .map((entry) {
                  final fieldName = entry.key;
                  final fieldOutput = fields[fieldName]!;
                  final range = entry.value;
                  final extracted = _matchInstr.slice(range.end, range.start);
                  final value = extracted.width <= fieldOutput.width
                      ? extracted.zeroExtend(fieldOutput.width)
                      : extracted.slice(fieldOutput.width - 1, 0);
                  return fieldOutput < value.named(fieldName);
                }),
            fields['imm']! < decodeImm(e.$2.key, _matchInstr),
          ]),
      ]),
      // Per-op override: implicit fixed registers + RVC immediate descramble,
      // keyed on the matched opIndex (later so it wins). Also re-sourced.
      if (overrideOps.isNotEmpty)
        Case(_matchOpIndex, [
          for (final e in overrideOps)
            CaseItem(Const(e.key, width: opIdxWidth), [
              fields['rd']! < compReg(e.value, _matchInstr, 'rd'),
              fields['rs1']! < compReg(e.value, _matchInstr, 'rs1'),
              fields['rs2']! < compReg(e.value, _matchInstr, 'rs2'),
              fields['imm']! < immFor(e.value, _matchInstr),
            ]),
        ]),
    ];

    // Only completion status depends on the ROM match. Clear search-stage
    // data independently so the match cone does not drive every field bit.
    List<Conditional> clearOutputs() => [done < 0, valid < 0];

    // First cycle of a NEW instruction: the fetch holds `pc_in` stable across the
    // multi-cycle scan, so `pc_in != pc_out` (pc_out is last cycle's pc_in) is
    // high for exactly the first scan cycle. On that cycle we restart the ROM
    // scan at row 0 COMBINATIONALLY, so a jump/redirect (e.g. a jalr return
    // target fetched back-to-back with enable still high) can never inherit the
    // previous instruction's stale scan index. This is the timing-independent
    // form of the counter-reset: the register reset alone fixes only next cycle's
    // address, which loses the race on HW under real fetch latency.
    final newInstr = input('pc_in').neq(pcOut).named('decodeNewInstr');

    return [
      If(
        _held,
        // Decode already found: hold the latched result and re-assert done/valid
        // so the multi-cycle exec sees a stable decode. Base clears _held via
        // reset() at the commit boundary.
        then: [microcodeRead.en < 0, done < 1, valid < 1],
        orElse: [
          If(
            _matchedStage,
            // STAGE 2: the ROM search matched last cycle. Drive the wide field
            // Cases off the registered opIndex/type/instr (a short, local cone)
            // and hand off. No ROM access this cycle.
            then: [microcodeRead.en < 0, ...computeFields()],
            orElse: [
              // STAGE 1: search the microcode ROM, one packed row per cycle.
              index < 0,
              ...instrTypeMap.entries.map((entry) => entry.value < 0),
              ...fields.entries.map((entry) => entry.value < 0),
              // The key ROM gives the first pattern word of the bucket that
              // can match this instruction. The pattern ROM stays off until
              // that base arrives, so the scan starts at the base and never
              // compares a word read for a stale address.
              microcodeRead.en < ~newInstr,
              microcodeRead.addr < mux(_keyWait, keyRead!.data, _counter),
              If(
                newInstr,
                // Fresh instruction: hold off the pattern ROM for one cycle
                // while the key ROM returns the bucket base.
                then: [_keyWait < 1, _rescanned < 0, ...clearOutputs()],
                orElse: [
                  // The base has arrived: the address above already points at
                  // it, so set the counter to prefetch the next word.
                  If(
                    _keyWait,
                    then: [
                      _keyWait < 0,
                      _counter <
                          (keyRead.data + Const(1, width: _counter.width)),
                    ],
                  ),
                  If(
                    microcodeRead.done,
                    then: [
                      If(
                        microcodeRead.valid,
                        then: [
                          If(
                            selectedMatch,
                            // Match: latch ONLY the result; the field Cases run next
                            // cycle in stage 2. done/valid stay low until then. Exec
                            // already tolerates variable decode latency (the ROM
                            // search length itself varies). mask!=0 excludes the
                            // all-zero tail entries (see the end-of-ROM check below).
                            then: [
                              _matchedStage < 1,
                              // Reset the ROM scan counter to 0 on every match so the
                              // NEXT instruction searches from index 0. The search
                              // otherwise stops AT the match index, and the
                              // decode-boundary reset (on `enable` dropping) does not
                              // always fire when the next instruction is fetched
                              // back-to-back at a jump/redirect (e.g. a jalr return
                              // target). Without this, that next instruction searches
                              // from the stale match index, skips its own (earlier)
                              // pattern, runs into the zero tail, and asserts a
                              // SPURIOUS illegal-instruction trap on a perfectly valid
                              // instruction. Seen on HW as an illegal trap on the
                              // `auipc` return targets in Linux's _start_kernel
                              // call sequences after the MMU is enabled.
                              _counter < 0,
                              _rescanned < 0,
                              _matchOpIndex < pattern['opIndex']!,
                              _matchType < pattern['type']!,
                              _matchInstr < instr,
                              done < 0,
                              valid < 0,
                            ],
                            orElse: [
                              If(
                                pattern['mask']!.eq(0),
                                // Reached the zero-filled tail past the last real
                                // pattern with no match this whole (0-based) pass: the
                                // ROM read stays "valid" beyond the encoded patterns
                                // and returns all-zero words (the ROM zero-pads to its
                                // power-of-two depth). A zero pattern has mask 0 and
                                // would spuriously match EVERY instruction as op 0; no
                                // real op has mask 0 (each constrains its opcode).
                                // On the FIRST tail hit, restart the search from index
                                // 0 (arm _rescanned) instead of declaring illegal: the
                                // counter may have started stale at a jump/redirect
                                // (e.g. a jalr return target) and skipped this
                                // instruction's real pattern. A valid instruction
                                // matches on the clean 0-based pass. Only the SECOND
                                // tail hit (after a full 0-based scan found nothing,
                                // _rescanned set) is a genuine end-of-ROM -> assert
                                // illegal (done=1, valid=0).
                                then: [
                                  If(
                                    _rescanned,
                                    then: [done < 1, valid < 0],
                                    orElse: [
                                      _counter < 0,
                                      _rescanned < 1,
                                      ...clearOutputs(),
                                    ],
                                  ),
                                ],
                                orElse: [
                                  _counter < (_counter + 1),
                                  ...clearOutputs(),
                                ],
                              ),
                            ],
                          ),
                        ],
                        orElse: [done < 1, valid < 0],
                      ),
                    ],
                    orElse: clearOutputs(),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ];
  }
}

class StaticInstructionDecoder extends InstructionDecoder {
  StaticInstructionDecoder(
    super.clk,
    super.reset,
    super.enable,
    super.input, {
    required super.microcode,
    required super.mxlen,
    super.staticInstructions,
    super.counterWidth = 32,
    super.pcIn,
    this.flat = false,
    super.holdWhenDisabled,
    super.name = 'river_static_instruction_decoder',
  });

  /// Makes each output from an OR of the operations that give it a value,
  /// in place of one priority chain for all outputs. A pattern takes the
  /// inverse of each pattern before it that it can overlap, so the result
  /// is the same.
  final bool flat;

  @override
  Logic? get indexNext => output('indexNext');

  @override
  List<Conditional> decode(Logic instr) {
    final decodeMap = lookupDecode(instr);

    // The same priority as the block below, as a wire.
    Logic next = Const(0, width: index.width);
    for (final mapEntry in decodeMap.entries.toList().reversed) {
      next = mux(
        mapEntry.value,
        Const(mapEntry.key.opIndex, width: index.width),
        next,
      );
    }
    addOutput('indexNext', width: index.width) <=
        mux(
          input('reset') | ~input('enable'),
          Const(0, width: index.width),
          next,
        );
    if (flat) return _decodeFlat(instr, decodeMap);

    return [
      If.block([
        ...decodeMap.entries.map((mapEntry) {
          final op = microcode.execLookup[mapEntry.key.opIndex]!;
          final isComp = (op.opcode & 0x3) != 0x3;
          return Iff(mapEntry.value, [
            valid < 1,
            index < Const(mapEntry.key.opIndex, width: index.width),
            ...fields.entries.map((e) => e.value < 0),
            ...instrTypeMap.entries.map((e) => e.value < 0),
            instrTypeMap[MicrocodeRom.instrType(op)]! < 1,
            ...op.format.fields.entries.where((e) => e.key != 'imm').map((e) {
              final fieldOutput = fields[e.key]!;
              final range = e.value;
              final extracted = instr.getRange(range.start, range.end + 1);
              final value = extracted.width <= fieldOutput.width
                  ? extracted.zeroExtend(fieldOutput.width)
                  : extracted.slice(fieldOutput.width - 1, 0);
              return fieldOutput < value.named(e.key);
            }),
            // Compressed register mapping: translate prime (x8-x15), rd_rs1
            // aliasing, and implicit (fixed) registers into rd/rs1/rs2 that the
            // pipeline reads. Mirrors the emulator's DecodedInstruction logic.
            if (isComp) ...[
              fields['rd']! < compReg(op, instr, 'rd'),
              fields['rs1']! < compReg(op, instr, 'rs1'),
              fields['rs2']! < compReg(op, instr, 'rs2'),
            ],
            fields['imm']! < immFor(op, instr),
            done < 1,
          ]);
        }),
        Else([
          valid < 0,
          index < 0,
          done < 1,
          ...instrTypeMap.entries.map((entry) => entry.value < 0),
          ...fields.entries.map((entry) => entry.value < 0),
        ]),
      ]),
    ];
  }

  List<Conditional> _decodeFlat(
    Logic instr,
    Map<OperationDecodePattern, Logic> decodeMap,
  ) {
    final patterns = decodeMap.keys.toList();
    final ops = [for (final p in patterns) microcode.execLookup[p.opIndex]!];
    final hit = <Logic>[];
    for (var i = 0; i < patterns.length; i++) {
      var h = decodeMap[patterns[i]]!;
      for (var j = 0; j < i; j++) {
        final a = patterns[i];
        final b = patterns[j];
        if (((a.value ^ b.value) & a.mask & b.mask) == 0) {
          h &= ~decodeMap[b]!;
        }
      }
      hit.add(h);
    }
    Logic any(Iterable<int> of) {
      final list = [for (final i in of) hit[i]];
      if (list.isEmpty) return Const(0);
      return list.length == 1 ? list.first : list.swizzle().or();
    }

    // The value of an output is the OR of the values of its groups. Each
    // group has the operations that give the output the same value.
    Logic merge(int width, Map<String, (Logic, List<int>)> groups) {
      Logic? out;
      for (final g in groups.values) {
        final term = mux(any(g.$2), g.$1, Const(0, width: width));
        out = out == null ? term : out | term;
      }
      return out ?? Const(0, width: width);
    }

    final all = [for (var i = 0; i < patterns.length; i++) i];
    final indexBits = [
      for (var b = index.width - 1; b >= 0; b--)
        any(all.where((i) => (patterns[i].opIndex >> b) & 1 == 1)),
    ];
    final fieldGroups = {
      for (final name in fields.keys) name: <String, (Logic, List<int>)>{},
    };
    void put(String field, String key, Logic Function() value, int i) {
      fieldGroups[field]!.putIfAbsent(key, () => (value(), <int>[])).$2.add(i);
    }

    for (final i in all) {
      final op = ops[i];
      final isComp = (op.opcode & 0x3) != 0x3;
      for (final e in op.format.fields.entries) {
        if (e.key == 'imm') continue;
        if (isComp && const ['rd', 'rs1', 'rs2'].contains(e.key)) continue;
        final width = fields[e.key]!.width;
        put(e.key, '${e.value.start}_${e.value.end}', () {
          final extracted = instr.getRange(e.value.start, e.value.end + 1);
          return extracted.width <= width
              ? extracted.zeroExtend(width)
              : extracted.slice(width - 1, 0);
        }, i);
      }
      if (isComp) {
        for (final role in const ['rd', 'rs1', 'rs2']) {
          put(role, compRegKey(op, role), () => compReg(op, instr, role), i);
        }
      }
      put(
        'imm',
        op.immKind != null ? 'k${op.immKind}' : MicrocodeRom.instrType(op),
        () => immFor(op, instr),
        i,
      );
    }
    return [
      valid < any(all),
      done < 1,
      index < indexBits.swizzle(),
      for (final t in instrTypeMap.entries)
        t.value <
            any(all.where((i) => MicrocodeRom.instrType(ops[i]) == t.key)),
      for (final f in fields.entries)
        f.value < merge(f.value.width, fieldGroups[f.key]!),
    ];
  }

  /// A name for the value that [compReg] gives. Two operations with the same
  /// name have the same value.
  String compRegKey(RiscVOperation op, String role) {
    final fixed = switch (role) {
      'rd' => op.fixedRd,
      'rs1' => op.fixedRs1,
      'rs2' => op.fixedRs2,
      _ => null,
    };
    if (fixed != null) return 'x$fixed';
    final f = op.format.fields;
    final order = switch (role) {
      'rd' => const ['rd_rs1_prime', 'rd_prime', 'rd_rs1', 'rd'],
      'rs1' => const ['rd_rs1_prime', 'rs1_prime', 'rd_rs1', 'rs1'],
      _ => const ['rs2_prime', 'rs2'],
    };
    for (final key in order) {
      if (f.containsKey(key)) {
        return '${key.endsWith('prime')}_${f[key]!.start}_${f[key]!.end}';
      }
    }
    return 'x0';
  }

  Map<OperationDecodePattern, Logic> lookupDecode(Logic input) =>
      Map.fromEntries(
        microcode.decodeLookup.entries
            .where(
              (entry) => staticInstructions.isNotEmpty
                  ? staticInstructions.contains(
                      microcode.execLookup[entry.key]!.mnemonic,
                    )
                  : true,
            )
            .map((entry) {
              final nzfMatch = entry.value.nzfMask == 0
                  ? Const(1)
                  : (input & Const(entry.value.nzfMask, width: 32)).neq(0);
              final zfMatch = entry.value.zfMask == 0
                  ? Const(1)
                  : (input & Const(entry.value.zfMask, width: 32)).eq(0);

              final mask = Const(entry.value.mask, width: 32);
              final value = Const(entry.value.value, width: 32);

              return MapEntry(
                entry.value,
                (input & mask).eq(value) & nzfMatch & zfMatch,
              );
            }),
      );
}
