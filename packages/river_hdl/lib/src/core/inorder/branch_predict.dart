import 'package:river/river.dart';
import 'package:rohd/rohd.dart';

import '../physical_l1.dart';

/// High when [a] is in a region that the I cache serves: memory that is
/// readable, idempotent and executable.
Logic inOrderFetchable(Logic a, List<HarborPmaRegion> regions) {
  Logic hit = Const(0);
  for (final r in regions) {
    if (r.memoryType != HarborPmaMemoryType.memory ||
        !r.readable ||
        !r.idempotent ||
        !r.executable ||
        !r.accessWidths.contains(a.width ~/ 8) ||
        r.size <= 0) {
      continue;
    }
    hit = hit | riverAddressInRange(a, r.start, r.size);
  }
  return hit;
}

/// The jump facts of one instruction, from its encoding. A call pushes the
/// link and a return pops it, as the RISC-V hint rules for x1 and x5 say.
({Logic isJalr, Logic isCall, Logic isRet}) inOrderJumpInfo(
  Logic instr,
  Logic comp,
  int xlen,
) {
  Logic link(Logic r) => r.eq(1) | r.eq(5);
  final rd = instr.getRange(7, 12);
  final rs1 = instr.getRange(15, 20);
  final jal32 = ~comp & instr.getRange(0, 7).eq(0x6f);
  final jalr32 =
      ~comp & instr.getRange(0, 7).eq(0x67) & instr.getRange(12, 15).eq(0);
  final q2 = comp & instr.getRange(0, 2).eq(2);
  final crs1 = instr.getRange(7, 12);
  final noRs2 = instr.getRange(2, 7).eq(0);
  final cjr = q2 & instr.getRange(12, 16).eq(8) & crs1.neq(0) & noRs2;
  final cjalr = q2 & instr.getRange(12, 16).eq(9) & crs1.neq(0) & noRs2;
  // c.jal is RV32 only. On RV64 the same encoding is c.addiw.
  final cjal = xlen == 32
      ? comp & instr.getRange(0, 2).eq(1) & instr.getRange(13, 16).eq(1)
      : Const(0);
  final isCall = (jal32 & link(rd)) | (jalr32 & link(rd)) | cjalr | cjal;
  final isRet =
      (jalr32 & link(rs1) & ~(link(rd) & rd.eq(rs1))) |
      (cjr & link(crs1)) |
      (cjalr & crs1.eq(5));
  return (isJalr: jalr32 | cjr | cjalr, isCall: isCall, isRet: isRet);
}

/// The kinds of a BTB entry.
abstract final class InOrderJumpKind {
  static const jump = 0, call = 1, ret = 2, branch = 3;
  static const width = 2;
}

/// The BTB and the return address stack at the fetch address.
///
/// [lookupPc] is the address of a word that the fetch buffer takes in. A
/// [hit] says that the word holds a taken jump that ends at halfword [end],
/// to [target]. [tag] is the stack pointer before the word. Each op of the
/// word carries it, so a repair can put the stack back. [trapFix] puts
/// back [trapPtr] after a long-op redirect.
///
/// A [hit] needs a target in [fetchRegions], or [translated] high so that
/// the page tables check the fetch. A wrong target then cannot send a fetch
/// to a device. [samePage] says that the
/// target is in the page of [lookupPc].
class InOrderPredictor extends Module {
  static const btbEntries = 32;
  static const tagBits = 8;
  static const ptrBits = 3;

  final int rasEntries;

  Logic get hit => output('hit');
  Logic get end => output('end_half');
  Logic get target => output('target');
  Logic get tag => output('tag');
  Logic get samePage => output('same_page');

  InOrderPredictor(
    Logic clk,
    Logic reset, {
    required int wordBytes,
    required Logic lookupPc,
    required Logic take,
    required Logic headFix,
    required Logic headPtr,
    required Logic headPush,
    required Logic headLink,
    required Logic trapFix,
    required Logic trapPtr,
    required Logic exFix,
    required Logic exPtr,
    required Logic exPush,
    required Logic exPop,
    required Logic exLink,
    required Logic updValid,
    required Logic updPc,
    required Logic updEnd,
    required Logic updTarget,
    required Logic updKind,
    required Logic invValid,
    required Logic invPc,
    required Logic badValid,
    required Logic badPc,
    required Logic clear,
    required Logic translated,
    required List<HarborPmaRegion> fetchRegions,
    this.rasEntries = 8,
    super.name = 'inorder_predictor',
  }) : super(definitionName: 'InOrderPredictor') {
    final w = lookupPc.width;
    final hb = (wordBytes ~/ 2).bitLength;
    final low = (wordBytes - 1).bitLength;
    const idxBits = 5;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    Logic inp(String n, Logic l, [int width = 1]) =>
        addInput(n, l, width: width);
    lookupPc = inp('lookup_pc', lookupPc, w);
    take = inp('take', take);
    headFix = inp('head_fix', headFix);
    headPtr = inp('head_ptr', headPtr, ptrBits);
    headPush = inp('head_push', headPush);
    headLink = inp('head_link', headLink, w);
    trapFix = inp('trap_fix', trapFix);
    trapPtr = inp('trap_ptr', trapPtr, ptrBits);
    exFix = inp('ex_fix', exFix);
    exPtr = inp('ex_ptr', exPtr, ptrBits);
    exPush = inp('ex_push', exPush);
    exPop = inp('ex_pop', exPop);
    exLink = inp('ex_link', exLink, w);
    updValid = inp('upd_valid', updValid);
    updPc = inp('upd_pc', updPc, w);
    updEnd = inp('upd_end', updEnd, hb);
    updTarget = inp('upd_target', updTarget, w);
    updKind = inp('upd_kind', updKind, InOrderJumpKind.width);
    invValid = inp('inv_valid', invValid);
    invPc = inp('inv_pc', invPc, w);
    badValid = inp('bad_valid', badValid);
    badPc = inp('bad_pc', badPc, w);
    clear = inp('clear', clear);
    translated = inp('translated', translated);

    Logic idxOf(Logic a) => a.getRange(low, low + idxBits);
    Logic tagOf(Logic a) => a.getRange(low + idxBits, low + idxBits + tagBits);
    Logic at(Logic i, int n) => i.eq(Const(n, width: i.width));
    Logic fetchable(Logic a) => inOrderFetchable(a, fetchRegions);
    final paged = w > 12;
    final updSame = paged
        ? updTarget.getRange(12).eq(updPc.getRange(12))
        : Const(1);
    Logic pick(List<Logic> xs, Logic idx, String n) {
      final o = Logic(name: n, width: xs.first.width);
      Combinational([
        Case(
          idx,
          [
            for (var i = 0; i < xs.length; i++)
              CaseItem(Const(i, width: idx.width), [o < xs[i]]),
          ],
          defaultItem: [o < 0],
        ),
      ]);
      return o;
    }

    List<Logic> regs(String n, int width) => [
      for (var i = 0; i < btbEntries; i++) Logic(name: '$n$i', width: width),
    ];
    final bValid = regs('btb_v', 1);
    final bTag = regs('btb_t', tagBits);
    final bEnd = regs('btb_e', hb);
    final bTarget = regs('btb_a', w);
    final bKind = regs('btb_k', InOrderJumpKind.width);
    // EX writes these two bits, so the fetch path only reads them.
    final bSame = regs('btb_p', 1);
    final bOk = regs('btb_x', 1);

    final idx = idxOf(lookupPc);
    final kind = pick(bKind, idx, 'hit_kind');
    final hitNow =
        (pick(bValid, idx, 'hit_valid') &
                pick(bTag, idx, 'hit_tag').eq(tagOf(lookupPc)))
            .named('btb_hit');
    final hitEnd = pick(bEnd, idx, 'hit_end');
    final btbTarget = pick(bTarget, idx, 'hit_target');
    final btbSame = pick(bSame, idx, 'hit_same');
    // A target in the page of its jump gets the page of the lookup, so an
    // aliased entry cannot give a target that the fetch address does not
    // hold.
    final inPage = paged
        ? [lookupPc.getRange(12), btbTarget.getRange(0, 12)].concat()
        : btbTarget;
    final btbOut = mux<Logic>(btbSame, inPage, btbTarget).named('btb_target');
    final btbOk = mux<Logic>(
      btbSame,
      fetchable(inPage),
      pick(bOk, idx, 'hit_ok'),
    ).named('btb_ok');
    addOutput('end_half', width: hb) <= hitEnd;

    void entries(
      List<Conditional> list,
      Logic pc,
      List<Conditional> Function(int) body,
    ) {
      for (var i = 0; i < btbEntries; i++) {
        list.add(If(at(idxOf(pc), i), then: body(i)));
      }
    }

    final btbWrites = <Conditional>[];
    final upd = <Conditional>[];
    entries(
      upd,
      updPc,
      (i) => [
        bValid[i] < 1,
        bTag[i] < tagOf(updPc),
        bEnd[i] < updEnd,
        bTarget[i] < updTarget,
        bKind[i] < updKind,
        bSame[i] < updSame,
        bOk[i] < fetchable(updTarget),
      ],
    );
    btbWrites.add(If(updValid, then: upd));
    for (final (valid, pc) in [(invValid, invPc), (badValid, badPc)]) {
      final drop = <Conditional>[];
      for (var i = 0; i < btbEntries; i++) {
        drop.add(
          If(at(idxOf(pc), i) & bTag[i].eq(tagOf(pc)), then: [bValid[i] < 0]),
        );
      }
      btbWrites.add(If(valid, then: drop));
    }

    if (rasEntries == 0) {
      addOutput('hit') <= hitNow & (translated | btbOk);
      addOutput('same_page') <= btbSame;
      addOutput('target', width: w) <= btbOut;
      addOutput('tag', width: ptrBits) <= Const(0, width: ptrBits);
      Sequential(clk, [
        If(
          reset | clear,
          then: [for (final v in bValid) v < 0],
          orElse: btbWrites,
        ),
      ]);
      return;
    }

    final ras = [
      for (var i = 0; i < rasEntries; i++) Logic(name: 'ras_$i', width: w),
    ];
    final ptr = Logic(name: 'ptr', width: ptrBits);
    final top = (ptr - 1).named('ras_top');
    final isRet = kind.eq(Const(InOrderJumpKind.ret, width: 2));
    final isCall = kind.eq(Const(InOrderJumpKind.call, width: 2));
    // The stack and the lookup pc are registers, so these compares are not
    // on the path from the BTB read.
    final rasValue = pick(ras, top, 'ras_value');
    final rasSame = paged
        ? rasValue.getRange(12).eq(lookupPc.getRange(12))
        : Const(1);
    final ok = mux<Logic>(isRet, fetchable(rasValue), btbOk);
    addOutput('hit') <= hitNow & (translated | ok);
    addOutput('same_page') <= mux<Logic>(isRet, rasSame, btbSame);
    addOutput('target', width: w) <= mux<Logic>(isRet, rasValue, btbOut);
    addOutput('tag', width: ptrBits) <= ptr;
    // The link of a call that ends at halfword [hitEnd] of the word.
    final link = (lookupPc + (hitEnd.zeroExtend(w) << 1)).named('fetch_link');

    List<Conditional> write(Logic index, Logic value) => [
      for (var i = 0; i < rasEntries; i++)
        If(at(index, i), then: [ras[i] < value]),
    ];
    final exAt = (exPtr - exPop.zeroExtend(ptrBits)).named('ex_ras_at');
    Sequential(clk, [
      If(
        reset,
        // A return with an empty stack reads an entry that no call wrote.
        // The reset gives it a value.
        then: [
          ptr < 0,
          for (final v in bValid) v < 0,
          for (final r in ras) r < 0,
        ],
        orElse: [
          If.block([
            Iff(trapFix, [ptr < trapPtr]),
            ElseIf(exFix, [
              ptr < exAt + exPush.zeroExtend(ptrBits),
              If(exPush, then: write(exAt, exLink)),
            ]),
            ElseIf(headFix, [
              ptr < headPtr + headPush.zeroExtend(ptrBits),
              If(headPush, then: write(headPtr, headLink)),
            ]),
            ElseIf(take & isCall, [ptr < ptr + 1, ...write(ptr, link)]),
            ElseIf(take & isRet, [ptr < top]),
          ]),
          If(clear, then: [for (final v in bValid) v < 0], orElse: btbWrites),
        ],
      ),
    ]);
  }
}
