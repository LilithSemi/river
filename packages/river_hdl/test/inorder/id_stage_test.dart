import 'dart:async';
import 'dart:math';

import 'package:river/river.dart';
import 'package:river_hdl/river_hdl.dart';
import 'package:river_hdl/src/core/inorder/id_stage.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../matrix_encoders.dart';

// The pipelined set, written here again so that the test does not read the
// list from the module.
const _pipelined = {
  'lui', 'auipc', 'jal', 'jalr', //
  'beq', 'bne', 'blt', 'bge', 'bltu', 'bgeu',
  'lb', 'lh', 'lw', 'ld', 'lbu', 'lhu', 'lwu',
  'sb', 'sh', 'sw', 'sd',
  'addi', 'slti', 'sltiu', 'xori', 'ori', 'andi', 'slli', 'srli', 'srai',
  'add', 'sub', 'sll', 'slt', 'sltu', 'xor', 'srl', 'sra', 'or', 'and',
  'addiw', 'slliw', 'srliw', 'sraiw', 'addw', 'subw', 'sllw', 'srlw', 'sraw',
  'c.addi4spn', 'c.lw', 'c.ld', 'c.sw', 'c.sd', 'c.addi', 'c.li',
  'c.addi16sp', 'c.lui', 'c.j', 'c.jal', 'c.addiw', 'c.beqz', 'c.bnez',
  'c.srli', 'c.srai', 'c.andi', 'c.sub', 'c.xor', 'c.or', 'c.and', 'c.subw',
  'c.addw', 'c.slli', 'c.lwsp', 'c.ldsp', 'c.swsp', 'c.sdsp', 'c.mv', 'c.add',
  'c.jr', 'c.jalr',
  'c.lbu', 'c.lhu', 'c.lh', 'c.sb', 'c.sh', 'c.zext.b', 'c.sext.b',
  'c.zext.h', 'c.sext.h', 'c.zext.w', 'c.not',
  'mul', 'mulh', 'mulhsu', 'mulhu', 'mulw',
  'div', 'divu', 'rem', 'remu', 'divw', 'divuw', 'remw', 'remuw',
};

enum _K { alu, lui, auipc, branch, jal, jalr, load, store, mul, div }

class _Case {
  final String name;
  final int word;
  final _K kind;
  final int rd, rs1, rs2, imm;
  final bool writes;
  final RiscVAluFunct funct;
  final bool useImm;
  final int size;
  final bool unsigned;
  final int cond;

  const _Case(
    this.name,
    this.word,
    this.kind, {
    this.rd = 0,
    this.rs1 = 0,
    this.rs2 = 0,
    this.imm = 0,
    this.writes = false,
    this.funct = RiscVAluFunct.add,
    this.useImm = false,
    this.size = 0,
    this.unsigned = false,
    this.cond = 0,
  });
}

_Case _alu(
  String n,
  int w,
  RiscVAluFunct f, {
  required int rd,
  int rs1 = 0,
  int rs2 = 0,
  int imm = 0,
  bool useImm = false,
}) => _Case(
  n,
  w,
  _K.alu,
  rd: rd,
  rs1: rs1,
  rs2: rs2,
  imm: imm,
  writes: rd != 0,
  funct: f,
  useImm: useImm,
);

_Case _ld(String n, int w, int size, bool u, int rd, int rs1, int imm) => _Case(
  n,
  w,
  _K.load,
  rd: rd,
  rs1: rs1,
  imm: imm,
  writes: rd != 0,
  useImm: true,
  size: size,
  unsigned: u,
);

_Case _st(String n, int w, int size, int rs1, int rs2, int imm) => _Case(
  n,
  w,
  _K.store,
  rs1: rs1,
  rs2: rs2,
  imm: imm,
  useImm: true,
  size: size,
);

_Case _br(String n, int w, int cond, int rs1, int rs2, int imm) =>
    _Case(n, w, _K.branch, rs1: rs1, rs2: rs2, imm: imm, cond: cond);

// RVC encoders, from the field layouts in the C and Zcb chapters.
int _b(int v, int hi, int lo) => (v >> lo) & ((1 << (hi - lo + 1)) - 1);
int _p(int r) => r - 8;

int _ci(int f3, int op, int rd, int imm) =>
    (f3 << 13) | (_b(imm, 5, 5) << 12) | (rd << 7) | (_b(imm, 4, 0) << 2) | op;

int _caddi4spn(int rdp, int imm) =>
    (_b(imm, 5, 4) << 11) |
    (_b(imm, 9, 6) << 7) |
    (_b(imm, 2, 2) << 6) |
    (_b(imm, 3, 3) << 5) |
    (_p(rdp) << 2);

int _clsw(int f3, int r1, int r2, int imm) =>
    (f3 << 13) |
    (_b(imm, 5, 3) << 10) |
    (_p(r1) << 7) |
    (_b(imm, 2, 2) << 6) |
    (_b(imm, 6, 6) << 5) |
    (_p(r2) << 2);

int _clsd(int f3, int r1, int r2, int imm) =>
    (f3 << 13) |
    (_b(imm, 5, 3) << 10) |
    (_p(r1) << 7) |
    (_b(imm, 7, 6) << 5) |
    (_p(r2) << 2);

int _caddi16sp(int imm) =>
    (3 << 13) |
    (_b(imm, 9, 9) << 12) |
    (2 << 7) |
    (_b(imm, 4, 4) << 6) |
    (_b(imm, 6, 6) << 5) |
    (_b(imm, 8, 7) << 3) |
    (_b(imm, 5, 5) << 2) |
    1;

int _clui(int rd, int imm) =>
    (3 << 13) |
    (_b(imm, 17, 17) << 12) |
    (rd << 7) |
    (_b(imm, 16, 12) << 2) |
    1;

int _cbAlu(int f2, int rdp, int imm) =>
    (4 << 13) |
    (_b(imm, 5, 5) << 12) |
    (f2 << 10) |
    (_p(rdp) << 7) |
    (_b(imm, 4, 0) << 2) |
    1;

int _ca(int f6, int f2, int rdp, int rs2p) =>
    (f6 << 10) | (_p(rdp) << 7) | (f2 << 5) | (_p(rs2p) << 2) | 1;

int _cj(int imm) =>
    (5 << 13) |
    (_b(imm, 11, 11) << 12) |
    (_b(imm, 4, 4) << 11) |
    (_b(imm, 9, 8) << 9) |
    (_b(imm, 10, 10) << 8) |
    (_b(imm, 6, 6) << 7) |
    (_b(imm, 7, 7) << 6) |
    (_b(imm, 3, 1) << 3) |
    (_b(imm, 5, 5) << 2) |
    1;

int _cb(int f3, int rs1p, int imm) =>
    (f3 << 13) |
    (_b(imm, 8, 8) << 12) |
    (_b(imm, 4, 3) << 10) |
    (_p(rs1p) << 7) |
    (_b(imm, 7, 6) << 5) |
    (_b(imm, 2, 1) << 3) |
    (_b(imm, 5, 5) << 2) |
    1;

int _clwsp(int rd, int imm) =>
    (2 << 13) |
    (_b(imm, 5, 5) << 12) |
    (rd << 7) |
    (_b(imm, 4, 2) << 4) |
    (_b(imm, 7, 6) << 2) |
    2;

int _cldsp(int rd, int imm) =>
    (3 << 13) |
    (_b(imm, 5, 5) << 12) |
    (rd << 7) |
    (_b(imm, 4, 3) << 5) |
    (_b(imm, 8, 6) << 2) |
    2;

int _cswsp(int rs2, int imm) =>
    (6 << 13) | (_b(imm, 5, 2) << 9) | (_b(imm, 7, 6) << 7) | (rs2 << 2) | 2;

int _csdsp(int rs2, int imm) =>
    (7 << 13) | (_b(imm, 5, 3) << 10) | (_b(imm, 8, 6) << 7) | (rs2 << 2) | 2;

int _cr(int f4, int r1, int r2) => (f4 << 12) | (r1 << 7) | (r2 << 2) | 2;

// Zcb: c.lbu, c.lhu, c.lh, c.sb and c.sh.
int _zcbMem(int f6, int r1, int b6, int b5, int r2) =>
    (f6 << 10) | (_p(r1) << 7) | (b6 << 6) | (b5 << 5) | (_p(r2) << 2);

int _zcbUnary(int rdp, int f) =>
    (0x27 << 10) | (_p(rdp) << 7) | (3 << 5) | (f << 2) | 1;

final _a = RiscVAluFunct.values;

List<_Case> _cases() => [
  // ALU register-immediate and register-register.
  _alu(
    'addi',
    iimm(-5, 7, 0, 9),
    _a.byName('add'),
    rd: 9,
    rs1: 7,
    imm: -5,
    useImm: true,
  ),
  _alu(
    'slti',
    iimm(12, 3, 2, 4),
    RiscVAluFunct.slt,
    rd: 4,
    rs1: 3,
    imm: 12,
    useImm: true,
  ),
  _alu(
    'sltiu',
    iimm(-1, 3, 3, 4),
    RiscVAluFunct.sltu,
    rd: 4,
    rs1: 3,
    imm: -1,
    useImm: true,
  ),
  _alu(
    'xori',
    iimm(0x7ff, 31, 4, 30),
    RiscVAluFunct.xor_,
    rd: 30,
    rs1: 31,
    imm: 0x7ff,
    useImm: true,
  ),
  _alu(
    'ori',
    iimm(-2048, 1, 6, 2),
    RiscVAluFunct.or_,
    rd: 2,
    rs1: 1,
    imm: -2048,
    useImm: true,
  ),
  _alu(
    'andi',
    iimm(0xff, 5, 7, 6),
    RiscVAluFunct.and_,
    rd: 6,
    rs1: 5,
    imm: 0xff,
    useImm: true,
  ),
  _alu(
    'slli',
    iimm(63, 10, 1, 11),
    RiscVAluFunct.sll,
    rd: 11,
    rs1: 10,
    imm: 63,
    useImm: true,
  ),
  _alu(
    'srli',
    iimm(33, 10, 5, 11),
    RiscVAluFunct.srl,
    rd: 11,
    rs1: 10,
    imm: 33,
    useImm: true,
  ),
  _alu(
    'srai',
    iimm(0x400 | 7, 10, 5, 11),
    RiscVAluFunct.sra,
    rd: 11,
    rs1: 10,
    imm: 0x407,
    useImm: true,
  ),
  _alu('add', rtype(0, 3, 2, 0, 1), _a.byName('add'), rd: 1, rs1: 2, rs2: 3),
  _alu(
    'sub',
    rtype(0x20, 3, 2, 0, 1),
    RiscVAluFunct.sub,
    rd: 1,
    rs1: 2,
    rs2: 3,
  ),
  _alu(
    'sll',
    rtype(0, 13, 12, 1, 14),
    RiscVAluFunct.sll,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'slt',
    rtype(0, 13, 12, 2, 14),
    RiscVAluFunct.slt,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'sltu',
    rtype(0, 13, 12, 3, 14),
    RiscVAluFunct.sltu,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'xor',
    rtype(0, 13, 12, 4, 14),
    RiscVAluFunct.xor_,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'srl',
    rtype(0, 13, 12, 5, 14),
    RiscVAluFunct.srl,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'sra',
    rtype(0x20, 13, 12, 5, 14),
    RiscVAluFunct.sra,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'or',
    rtype(0, 13, 12, 6, 14),
    RiscVAluFunct.or_,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'and',
    rtype(0, 13, 12, 7, 14),
    RiscVAluFunct.and_,
    rd: 14,
    rs1: 12,
    rs2: 13,
  ),
  _alu(
    'addiw',
    iimmW(-3, 8, 0, 9),
    RiscVAluFunct.addw,
    rd: 9,
    rs1: 8,
    imm: -3,
    useImm: true,
  ),
  _alu(
    'slliw',
    iimmW(31, 8, 1, 9),
    RiscVAluFunct.sllw,
    rd: 9,
    rs1: 8,
    imm: 31,
    useImm: true,
  ),
  _alu(
    'srliw',
    iimmW(5, 8, 5, 9),
    RiscVAluFunct.srlw,
    rd: 9,
    rs1: 8,
    imm: 5,
    useImm: true,
  ),
  _alu(
    'sraiw',
    iimmW(0x400 | 5, 8, 5, 9),
    RiscVAluFunct.sraw,
    rd: 9,
    rs1: 8,
    imm: 0x405,
    useImm: true,
  ),
  _alu(
    'addw',
    rtypeW(0, 20, 21, 0, 22),
    RiscVAluFunct.addw,
    rd: 22,
    rs1: 21,
    rs2: 20,
  ),
  _alu(
    'subw',
    rtypeW(0x20, 20, 21, 0, 22),
    RiscVAluFunct.subw,
    rd: 22,
    rs1: 21,
    rs2: 20,
  ),
  _alu(
    'sllw',
    rtypeW(0, 20, 21, 1, 22),
    RiscVAluFunct.sllw,
    rd: 22,
    rs1: 21,
    rs2: 20,
  ),
  _alu(
    'srlw',
    rtypeW(0, 20, 21, 5, 22),
    RiscVAluFunct.srlw,
    rd: 22,
    rs1: 21,
    rs2: 20,
  ),
  _alu(
    'sraw',
    rtypeW(0x20, 20, 21, 5, 22),
    RiscVAluFunct.sraw,
    rd: 22,
    rs1: 21,
    rs2: 20,
  ),
  // lui and auipc. lui is x0 + imm.
  _Case(
    'lui',
    lui(0x80001, 5),
    _K.lui,
    rd: 5,
    imm: -0x7ffff000,
    writes: true,
    useImm: true,
  ),
  _Case(
    'auipc',
    auipc(0x12345, 6),
    _K.auipc,
    rd: 6,
    imm: 0x12345000,
    writes: true,
    useImm: true,
  ),
  // Control transfer.
  _Case(
    'jal',
    jal(-2048, 1),
    _K.jal,
    rd: 1,
    imm: -2048,
    writes: true,
    useImm: true,
  ),
  _Case(
    'jalr',
    jalr(-4, 5, 1),
    _K.jalr,
    rd: 1,
    rs1: 5,
    imm: -4,
    writes: true,
    useImm: true,
  ),
  _br('beq', branch(-8, 2, 1, 0), 0, 1, 2, -8),
  _br('bne', branch(4094, 2, 1, 1), 1, 1, 2, 4094),
  _br('blt', branch(16, 4, 3, 4), 4, 3, 4, 16),
  _br('bge', branch(-4096, 4, 3, 5), 5, 3, 4, -4096),
  _br('bltu', branch(6, 4, 3, 6), 6, 3, 4, 6),
  _br('bgeu', branch(2, 4, 3, 7), 7, 3, 4, 2),
  // Loads and stores.
  _ld('lb', load(-1, 2, 0, 3), 0, false, 3, 2, -1),
  _ld('lh', load(2, 2, 1, 3), 1, false, 3, 2, 2),
  _ld('lw', load(4, 2, 2, 3), 2, false, 3, 2, 4),
  _ld('ld', load(8, 2, 3, 3), 3, false, 3, 2, 8),
  _ld('lbu', load(1, 2, 4, 3), 0, true, 3, 2, 1),
  _ld('lhu', load(2, 2, 5, 3), 1, true, 3, 2, 2),
  _ld('lwu', load(-4, 2, 6, 3), 2, true, 3, 2, -4),
  _st('sb', store(-1, 9, 8, 0), 0, 8, 9, -1),
  _st('sh', store(2, 9, 8, 1), 1, 8, 9, 2),
  _st('sw', store(2047, 9, 8, 2), 2, 8, 9, 2047),
  _st('sd', store(-2048, 9, 8, 3), 3, 8, 9, -2048),
  // RVC quadrant 0.
  _alu(
    'c.addi4spn',
    _caddi4spn(9, 0x3fc),
    _a.byName('add'),
    rd: 9,
    rs1: 2,
    imm: 0x3fc,
    useImm: true,
  ),
  _ld('c.lw', _clsw(2, 10, 11, 0x7c), 2, false, 11, 10, 0x7c),
  _ld('c.ld', _clsd(3, 12, 13, 0xf8), 3, false, 13, 12, 0xf8),
  _st('c.sw', _clsw(6, 14, 15, 0x44), 2, 14, 15, 0x44),
  _st('c.sd', _clsd(7, 8, 9, 0x88), 3, 8, 9, 0x88),
  // RVC quadrant 1.
  _alu(
    'c.addi',
    _ci(0, 1, 7, -32),
    _a.byName('add'),
    rd: 7,
    rs1: 7,
    imm: -32,
    useImm: true,
  ),
  _alu(
    'c.addiw',
    _ci(1, 1, 7, 31),
    RiscVAluFunct.addw,
    rd: 7,
    rs1: 7,
    imm: 31,
    useImm: true,
  ),
  _alu(
    'c.li',
    _ci(2, 1, 12, -1),
    _a.byName('add'),
    rd: 12,
    imm: -1,
    useImm: true,
  ),
  _alu(
    'c.addi16sp',
    _caddi16sp(-512),
    _a.byName('add'),
    rd: 2,
    rs1: 2,
    imm: -512,
    useImm: true,
  ),
  _Case(
    'c.lui',
    _clui(3, 0x1f000),
    _K.lui,
    rd: 3,
    imm: 0x1f000,
    writes: true,
    useImm: true,
  ),
  _alu(
    'c.srli',
    _cbAlu(0, 8, 63),
    RiscVAluFunct.srl,
    rd: 8,
    rs1: 8,
    imm: 63,
    useImm: true,
  ),
  _alu(
    'c.srai',
    _cbAlu(1, 9, 1),
    RiscVAluFunct.sra,
    rd: 9,
    rs1: 9,
    imm: 1,
    useImm: true,
  ),
  _alu(
    'c.andi',
    _cbAlu(2, 10, -16),
    RiscVAluFunct.and_,
    rd: 10,
    rs1: 10,
    imm: -16,
    useImm: true,
  ),
  _alu(
    'c.sub',
    _ca(0x23, 0, 11, 12),
    RiscVAluFunct.sub,
    rd: 11,
    rs1: 11,
    rs2: 12,
  ),
  _alu(
    'c.xor',
    _ca(0x23, 1, 11, 12),
    RiscVAluFunct.xor_,
    rd: 11,
    rs1: 11,
    rs2: 12,
  ),
  _alu(
    'c.or',
    _ca(0x23, 2, 11, 12),
    RiscVAluFunct.or_,
    rd: 11,
    rs1: 11,
    rs2: 12,
  ),
  _alu(
    'c.and',
    _ca(0x23, 3, 11, 12),
    RiscVAluFunct.and_,
    rd: 11,
    rs1: 11,
    rs2: 12,
  ),
  _alu(
    'c.subw',
    _ca(0x27, 0, 13, 14),
    RiscVAluFunct.subw,
    rd: 13,
    rs1: 13,
    rs2: 14,
  ),
  _alu(
    'c.addw',
    _ca(0x27, 1, 13, 14),
    RiscVAluFunct.addw,
    rd: 13,
    rs1: 13,
    rs2: 14,
  ),
  _Case('c.j', _cj(-2048), _K.jal, imm: -2048, useImm: true),
  _br('c.beqz', _cb(6, 15, -256), 0, 15, 0, -256),
  _br('c.bnez', _cb(7, 8, 254), 1, 8, 0, 254),
  // RVC quadrant 2.
  _alu(
    'c.slli',
    _ci(0, 2, 17, 33),
    RiscVAluFunct.sll,
    rd: 17,
    rs1: 17,
    imm: 33,
    useImm: true,
  ),
  _ld('c.lwsp', _clwsp(18, 0xfc), 2, false, 18, 2, 0xfc),
  _ld('c.ldsp', _cldsp(19, 0x1f8), 3, false, 19, 2, 0x1f8),
  _st('c.swsp', _cswsp(20, 0xfc), 2, 2, 20, 0xfc),
  _st('c.sdsp', _csdsp(21, 0x1f8), 3, 2, 21, 0x1f8),
  _Case('c.jr', _cr(8, 22, 0), _K.jalr, rd: 22, rs1: 22, useImm: true),
  _alu('c.mv', _cr(8, 23, 24), _a.byName('add'), rd: 23, rs2: 24),
  _Case(
    'c.jalr',
    _cr(9, 25, 0),
    _K.jalr,
    rd: 1,
    rs1: 25,
    writes: true,
    useImm: true,
  ),
  _alu('c.add', _cr(9, 26, 27), _a.byName('add'), rd: 26, rs1: 26, rs2: 27),
  // Zcb.
  _ld('c.lbu', _zcbMem(0x20, 9, 1, 1, 10), 0, true, 10, 9, 3),
  _ld('c.lhu', _zcbMem(0x21, 9, 0, 1, 10), 1, true, 10, 9, 2),
  _ld('c.lh', _zcbMem(0x21, 9, 1, 1, 10), 1, false, 10, 9, 2),
  _st('c.sb', _zcbMem(0x22, 11, 1, 0, 12), 0, 11, 12, 1),
  _st('c.sh', _zcbMem(0x23, 11, 0, 1, 12), 1, 11, 12, 2),
  _alu('c.zext.b', _zcbUnary(13, 0), RiscVAluFunct.zextb, rd: 13, rs1: 13),
  _alu('c.sext.b', _zcbUnary(13, 1), RiscVAluFunct.sextb, rd: 13, rs1: 13),
  _alu('c.zext.h', _zcbUnary(13, 2), RiscVAluFunct.zexth, rd: 13, rs1: 13),
  _alu('c.sext.h', _zcbUnary(13, 3), RiscVAluFunct.sexth, rd: 13, rs1: 13),
  _alu('c.zext.w', _zcbUnary(13, 4), RiscVAluFunct.zextw, rd: 13, rs1: 13),
  _alu('c.not', _zcbUnary(13, 5), RiscVAluFunct.notOp, rd: 13, rs1: 13),
  // M. EX runs these, so they are not long ops.
  for (final (n, f3, w) in [
    ('mul', 0, false),
    ('mulh', 1, false),
    ('mulhsu', 2, false),
    ('mulhu', 3, false),
    ('mulw', 0, true),
    ('div', 4, false),
    ('divu', 5, false),
    ('rem', 6, false),
    ('remu', 7, false),
    ('divw', 4, true),
    ('divuw', 5, true),
    ('remw', 6, true),
    ('remuw', 7, true),
  ])
    _Case(
      n,
      (w ? rtypeW : rtype)(1, 3 + f3, 2, f3, 20 + f3),
      f3 < 4 ? _K.mul : _K.div,
      rd: 20 + f3,
      rs1: 2,
      rs2: 3 + f3,
      writes: true,
      funct: _a.byName(n),
    ),
];

// One instruction of each long-op class.
final _longCases = <String, int>{
  'c.mul': (0x27 << 10) | (1 << 7) | (2 << 5) | (2 << 2) | 1,
  'lr.d': amo(0x02, 0, 2, 3, 1),
  'sc.w': amo(0x03, 3, 2, 2, 1),
  'amoadd.d': amo(0x00, 3, 2, 3, 1),
  'flw': flw(4, 2, 1),
  'fld': fld(8, 2, 1),
  'fsw': fsw(4, 1, 2, 2),
  'fadd.s': fpOp(0x00, 2, 1, 0, 3),
  'fadd.d': fpOp(0x01, 2, 1, 0, 3),
  'c.fld': _clsd(1, 8, 9, 8),
  'c.fsdsp': (5 << 13) | (1 << 10) | (3 << 2) | 2,
  'csrrw': csr(0x300, 1, 1, 2),
  'csrrsi': csri(0x300, 1, 6, 2),
  'fence': 0x0ff0000f,
  'fence.i': 0x0000100f,
  'ecall': 0x00000073,
  'ebreak': 0x00100073,
  'c.ebreak': 0x9002,
  'mret': 0x30200073,
  'sret': 0x10200073,
  'wfi': 0x10500073,
  'sfence.vma': 0x12000073,
};

var _running = false;

class _Rig {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final inValid = Logic(name: 'in_valid');
  final pc = Logic(name: 'pc_in', width: 64);
  final instr = Logic(name: 'instr_in', width: 32);
  final comp = Logic(name: 'comp_in');
  final predTaken = Logic(name: 'pred_taken_in');
  final predTarget = Logic(name: 'pred_target_in', width: 64);
  final fault = Logic(name: 'fault_in');
  final access = Logic(name: 'access_in');
  final tval = Logic(name: 'tval_in', width: 64);
  final stall = Logic(name: 'stall_in');
  final flush = Logic(name: 'flush_in');
  final rs1Read = DataPortInterface(64, 5);
  final rs2Read = DataPortInterface(64, 5);
  final regs = List<int>.generate(32, (i) => i == 0 ? 0 : 0x1000 + i);
  late final MicrocodeRom microcode;
  late final InOrderIdStage id;
  final int latency;
  var _next = [0, 0];

  _Rig(this.microcode, {this.latency = 0}) {
    id = InOrderIdStage(
      clk,
      reset,
      microcode: microcode,
      mxlen: RiscVMxlen.rv64,
      inValid: inValid,
      pc: pc,
      instr: instr,
      isCompressed: comp,
      predTaken: predTaken,
      predTarget: predTarget,
      fetchFault: fault,
      fetchAccessFault: access,
      fetchFaultTval: tval,
      stall: stall,
      flush: flush,
      rs1Read: rs1Read,
      rs2Read: rs2Read,
      regfileReadLatency: latency,
    );
  }

  Future<void> start() async {
    await id.build();
    for (final l in [inValid, comp, predTaken, fault, access, stall, flush]) {
      l.put(0);
    }
    pc.put(0);
    instr.put(0x13);
    predTarget.put(0);
    tval.put(0);
    reset.put(1);
    for (final p in [rs1Read, rs2Read]) {
      p.data.put(0);
      p.done.put(0);
      p.valid.put(0);
    }
    Simulator.setMaxSimTime(100000000);
    _running = true;
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    reset.put(0);
  }

  // With latency 0 the data comes back in the same cycle. With latency 1 it
  // is the entry at the address before the clock edge. As in the core, the
  // data is 0 while en is low.
  void serve() {
    for (final (i, p) in [rs1Read, rs2Read].indexed) {
      final en = p.en.value.toBool();
      final data = latency == 0 ? regs[p.addr.value.toInt()] : _next[i];
      p.data.put(en ? data : 0);
      p.done.put(en ? 1 : 0);
      p.valid.put(en ? 1 : 0);
    }
  }

  void feed(int word, {int pcv = 0x80000000, bool valid = true}) {
    inValid.put(valid ? 1 : 0);
    instr.put(word);
    comp.put(word & 3 != 3 ? 1 : 0);
    pc.put(pcv);
  }

  // Loads one instruction into ID and returns at the next negedge.
  Future<void> step(int word, {int pcv = 0x80000000, bool valid = true}) async {
    feed(word, pcv: pcv, valid: valid);
    _next = [
      for (final p in [rs1Read, rs2Read]) regs[p.addr.value.toInt()],
    ];
    await clk.nextPosedge;
    await clk.nextNegedge;
    serve();
  }

  int v(Logic l) => l.value.toInt();
  bool b(Logic l) => l.value.toBool();
  int simm(Logic l) => l.value.toBigInt().toSigned(64).toInt();
  String opName() => microcode.execLookup[v(id.index)]?.mnemonic ?? '?';
}

MicrocodeRom _rom() {
  final config = RiverCoreConfigV1.full(
    interrupts: [],
    mmu: HarborMmuConfig(
      mxlen: RiscVMxlen.rv64,
      pagingModes: const [RiscVPagingMode.bare, RiscVPagingMode.sv39],
      tlbLevels: const [],
      pmp: HarborPmpConfig.none,
    ),
    clock: const HarborClockConfig(
      name: 'sysclk',
      rate: HarborFixedClockRate(48000000),
    ),
  );
  final isa = config.isa;
  return MicrocodeRom(
    RiscVIsaConfig(
      mxlen: isa.mxlen,
      extensions: [...isa.extensions, rvZcb],
      hasSupervisor: isa.hasSupervisor,
      hasUser: isa.hasUser,
      pagingModes: isa.pagingModes,
      executionOverrides: isa.executionOverrides,
    ),
    encodings: kMicroOpTable,
    slotRows: config.microcodeSlotRows,
    endInRow: config.microcodeEndInRow,
    stepBits: config.microcodeStepBits,
    aluBits: config.microcodeAluBits,
  );
}

void main() {
  final rom = _rom();

  tearDown(() async {
    if (_running) await Simulator.endSimulation();
    _running = false;
    await Simulator.reset();
  });

  test('emits SystemVerilog', () async {
    final rig = _Rig(rom);
    await rig.id.build();
    final sv = SynthBuilder(rig.id, SystemVerilogSynthesizer()).synthesisResults
        .expand((r) => r.toSynthFileContents())
        .map((r) => r.contents)
        .join("\n");
    expect(sv, contains('module InOrderIdStage'));
  });

  for (final lat in [0, 1]) {
    test(
      'every pipelined form decodes to the right controls, latency $lat',
      () async {
        final rig = _Rig(rom, latency: lat);
        await rig.start();
        final id = rig.id;
        final seen = <String>{};
        for (final c in _cases()) {
          await rig.step(c.word);
          final why = '${c.name} 0x${c.word.toRadixString(16)}';
          expect(rig.opName(), c.name, reason: why);
          seen.add(c.name);
          expect(rig.b(id.valid), isTrue, reason: why);
          expect(rig.b(id.isLongOp), isFalse, reason: why);
          expect(rig.b(id.illegal), isFalse, reason: why);
          expect(rig.v(id.rd), c.writes ? c.rd : 0, reason: '$why rd');
          expect(rig.v(id.rs1), c.rs1, reason: '$why rs1');
          expect(rig.v(id.rs2), c.rs2, reason: '$why rs2');
          expect(rig.simm(id.imm), c.imm, reason: '$why imm');
          expect(rig.b(id.writesRd), c.writes, reason: '$why writesRd');
          final usesRs1 = c.rs1 != 0;
          final usesRs2 = c.rs2 != 0;
          expect(rig.b(id.usesRs1), usesRs1, reason: '$why usesRs1');
          expect(rig.b(id.usesRs2), usesRs2, reason: '$why usesRs2');
          // The used register indexes are the decoder fields.
          if (usesRs1) expect(rig.v(id.fields['rs1']!), c.rs1, reason: why);
          if (usesRs2) expect(rig.v(id.fields['rs2']!), c.rs2, reason: why);
          expect(rig.v(id.fields['rd']!), c.rd, reason: why);
          expect(rig.simm(id.fields['imm']!), c.imm, reason: why);
          expect(rig.v(id.aluFunct), c.funct.index, reason: '$why funct');
          expect(rig.b(id.useImm), c.useImm, reason: '$why useImm');
          expect(rig.b(id.isBranch), c.kind == _K.branch, reason: why);
          expect(rig.b(id.isJal), c.kind == _K.jal, reason: why);
          expect(rig.b(id.isJalr), c.kind == _K.jalr, reason: why);
          expect(rig.b(id.isLui), c.kind == _K.lui, reason: why);
          expect(rig.b(id.isAuipc), c.kind == _K.auipc, reason: why);
          expect(rig.b(id.isLoad), c.kind == _K.load, reason: why);
          expect(rig.b(id.isStore), c.kind == _K.store, reason: why);
          expect(rig.b(id.isMul), c.kind == _K.mul, reason: why);
          expect(rig.b(id.isDiv), c.kind == _K.div, reason: why);
          final mem = c.kind == _K.load || c.kind == _K.store;
          expect(rig.v(id.memSize), mem ? c.size : 0, reason: '$why size');
          expect(rig.b(id.memUnsigned), c.unsigned, reason: '$why unsigned');
          expect(
            rig.v(id.branchCond),
            c.kind == _K.branch ? c.cond : 0,
            reason: '$why cond',
          );
          expect(rig.b(id.isCompressed), c.word & 3 != 3, reason: why);
          // Operands come from the register file in the same cycle.
          expect(rig.v(id.rs1Data), rig.regs[c.rs1], reason: '$why rs1Data');
          expect(rig.v(id.rs2Data), rig.regs[c.rs2], reason: '$why rs2Data');
        }
        // c.jal is RV32 only and this ROM is RV64.
        expect(seen, _pipelined.difference({'c.jal'}));
      },
    );
  }

  test('every op in the ROM is pipelined or a long op', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    final random = Random(5);
    final covered = <String>{};
    final all = {
      for (final p in rom.decodeLookup.values)
        rom.execLookup[p.opIndex]!.mnemonic,
    };
    for (final p in rom.decodeLookup.values) {
      final want = rom.execLookup[p.opIndex]!.mnemonic;
      for (var n = 0; n < 8 && !covered.contains(want); n++) {
        var word = (p.value & p.mask) | (random.nextInt(1 << 32) & ~p.mask);
        word &= ~p.zfMask;
        if (p.nzfMask != 0 && word & p.nzfMask == 0) {
          word |= p.nzfMask & -p.nzfMask;
        }
        if (word & 3 != 3) word &= 0xffff;
        await rig.step(word);
        if (rig.opName() != want) continue;
        covered.add(want);
        final why = '$want 0x${word.toRadixString(16)}';
        expect(rig.b(id.illegal), isFalse, reason: why);
        expect(rig.b(id.isLongOp), !_pipelined.contains(want), reason: why);
        if (!_pipelined.contains(want)) {
          expect(rig.b(id.usesRs1), isFalse, reason: why);
          expect(rig.b(id.usesRs2), isFalse, reason: why);
          expect(rig.b(id.writesRd), isFalse, reason: why);
          expect(rig.b(id.isLoad) || rig.b(id.isStore), isFalse, reason: why);
          expect(rig.b(id.isBranch) || rig.b(id.isJal), isFalse, reason: why);
          expect(rig.b(id.isJalr), isFalse, reason: why);
        }
      }
    }
    expect(covered, all);
  });

  test('c.mul is in the mul and div long-op class', () {
    expect(InOrderLongClass.of('c.mul'), InOrderLongClass.mulDiv);
  });

  test('each long-op class is a long op', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    for (final e in _longCases.entries) {
      await rig.step(e.value);
      final why = '${e.key} 0x${e.value.toRadixString(16)}';
      expect(rig.opName(), e.key, reason: why);
      expect(rig.b(id.valid), isTrue, reason: why);
      expect(rig.b(id.isLongOp), isTrue, reason: why);
      expect(rig.b(id.illegal), isFalse, reason: why);
      expect(rig.b(id.writesRd), isFalse, reason: why);
      expect(rig.b(id.usesRs1), isFalse, reason: why);
      expect(rig.b(id.usesRs2), isFalse, reason: why);
    }
  });

  test('x0 as rd never writes', () async {
    final rig = _Rig(rom);
    await rig.start();
    for (final w in [
      iimm(5, 1, 0, 0),
      rtype(0, 2, 1, 0, 0),
      lui(1, 0),
      auipc(1, 0),
      jal(8, 0),
      jalr(0, 1, 0),
      load(0, 1, 3, 0),
      0x0001, // c.nop
      _ci(2, 1, 0, 3), // c.li x0 hint
      _cr(8, 0, 5), // c.mv x0 hint
      _cr(9, 0, 5), // c.add x0 hint
    ]) {
      await rig.step(w);
      final why = '0x${w.toRadixString(16)} ${rig.opName()}';
      expect(rig.b(rig.id.valid), isTrue, reason: why);
      expect(rig.b(rig.id.isLongOp), isFalse, reason: why);
      expect(rig.b(rig.id.writesRd), isFalse, reason: why);
    }
  });

  test('no flag is set while valid is 0', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    rig.predTaken.put(1);
    rig.fault.put(1);
    rig.access.put(1);
    for (final w in [
      rtype(0, 3, 2, 0, 1),
      load(0, 2, 3, 3),
      rtype(1, 3, 2, 0, 1),
      0,
    ]) {
      await rig.step(w, valid: false);
      expect(rig.b(id.valid), isFalse);
      for (final f in [
        id.usesRs1,
        id.usesRs2,
        id.writesRd,
        id.isLongOp,
        id.illegal,
        id.isLoad,
        id.isStore,
        id.isMul,
        id.isDiv,
        id.isBranch,
        id.isJal,
        id.isJalr,
        id.isLui,
        id.isAuipc,
        id.fetchFault,
        id.fetchAccessFault,
        id.predTaken,
        id.trapTag,
        rig.rs1Read.en,
        rig.rs2Read.en,
      ]) {
        expect(rig.b(f), isFalse, reason: '${f.name} 0x${w.toRadixString(16)}');
      }
    }
  });

  test('a fetch fault is a trap tag with no other effect', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    for (final access in [false, true]) {
      rig.fault.put(1);
      rig.access.put(access ? 1 : 0);
      rig.tval.put(0x80000006);
      rig.predTaken.put(0);
      await rig.step(0x13, pcv: 0x80000004);
      expect(rig.b(id.valid), isTrue);
      expect(rig.b(id.fetchFault), isTrue);
      expect(rig.b(id.fetchAccessFault), access);
      expect(rig.b(id.trapTag), isTrue);
      expect(rig.v(id.fetchFaultTval), 0x80000006);
      expect(rig.v(id.pc), 0x80000004);
      for (final f in [
        id.isLongOp,
        id.illegal,
        id.usesRs1,
        id.usesRs2,
        id.writesRd,
        id.isLoad,
        id.isStore,
        id.isBranch,
        id.isJal,
        id.isJalr,
      ]) {
        expect(rig.b(f), isFalse, reason: f.name);
      }
    }
    rig.fault.put(0);
    rig.access.put(0);
    await rig.step(iimm(1, 1, 0, 1));
    expect(rig.b(id.fetchFault), isFalse);
    expect(rig.b(id.fetchAccessFault), isFalse);
  });

  test('an illegal word is a trap tag with no other effect', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    for (final w in [
      0x00000000,
      0xffffffff,
      0x0004,
      0x6101,
      0x8002,
      0x4002,
      0x0000007f,
    ]) {
      await rig.step(w);
      final why = '0x${w.toRadixString(16)}';
      expect(rig.b(id.valid), isTrue, reason: why);
      expect(rig.b(id.illegal), isTrue, reason: why);
      expect(rig.b(id.trapTag), isTrue, reason: why);
      for (final f in [
        id.isLongOp,
        id.usesRs1,
        id.usesRs2,
        id.writesRd,
        id.isLoad,
        id.isStore,
        id.isBranch,
        id.isJal,
        id.isJalr,
        id.isLui,
        id.isAuipc,
      ]) {
        expect(rig.b(f), isFalse, reason: '$why ${f.name}');
      }
    }
  });

  test('pc and prediction pass through', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    rig.predTaken.put(1);
    rig.predTarget.put(0x80000100);
    await rig.step(branch(-8, 2, 1, 0), pcv: 0x80000108);
    expect(rig.v(id.pc), 0x80000108);
    expect(rig.b(id.predTaken), isTrue);
    expect(rig.v(id.predTarget), 0x80000100);
    expect(rig.b(id.isCompressed), isFalse);
    rig.predTaken.put(0);
    await rig.step(_cr(9, 25, 0), pcv: 0x8000010a);
    expect(rig.v(id.pc), 0x8000010a);
    expect(rig.b(id.predTaken), isFalse);
    expect(rig.b(id.isCompressed), isTrue);
    expect(rig.v(id.instr), _cr(9, 25, 0));
  });

  for (final lat in [0, 1]) {
    test(
      'stall holds ID, flush clears it, flush beats stall, latency $lat',
      () async {
        final rig = _Rig(rom, latency: lat);
        await rig.start();
        final id = rig.id;
        await rig.step(rtype(0, 3, 2, 0, 1), pcv: 0x100);
        rig.stall.put(1);
        for (var n = 0; n < 3; n++) {
          await rig.step(load(4, 5, 3, 6), pcv: 0x104);
          expect(rig.b(id.valid), isTrue);
          expect(rig.v(id.pc), 0x100);
          expect(rig.opName(), 'add');
          expect(rig.v(id.rd), 1);
          expect(rig.b(id.isLoad), isFalse);
        }
        rig.stall.put(0);
        await rig.step(load(4, 5, 3, 6), pcv: 0x104);
        expect(rig.v(id.pc), 0x104);
        expect(rig.b(id.isLoad), isTrue);
        rig.flush.put(1);
        await rig.step(rtype(0, 3, 2, 0, 1), pcv: 0x108);
        expect(rig.b(id.valid), isFalse);
        rig.flush.put(0);
        await rig.step(rtype(0, 3, 2, 0, 1), pcv: 0x108);
        expect(rig.b(id.valid), isTrue);
        rig.stall.put(1);
        rig.flush.put(1);
        await rig.step(load(4, 5, 3, 6), pcv: 0x10c);
        expect(rig.b(id.valid), isFalse);
        expect(rig.b(id.usesRs1), isFalse);
        expect(rig.b(id.writesRd), isFalse);
        rig.flush.put(0);
        await rig.step(load(4, 5, 3, 6), pcv: 0x10c);
        expect(rig.b(id.valid), isFalse);
        rig.stall.put(0);
        await rig.step(load(4, 5, 3, 6), pcv: 0x10c);
        expect(rig.b(id.valid), isTrue);
        expect(rig.v(id.pc), 0x10c);
      },
    );
  }

  for (final lat in [0, 1]) {
    test('a held operand sees a register write during the hold, '
        'latency $lat', () async {
      final rig = _Rig(rom, latency: lat);
      await rig.start();
      final id = rig.id;
      await rig.step(rtype(0, 3, 2, 0, 1)); // add x1, x2, x3
      expect(rig.v(id.rs1Data), 0x1002);
      rig.stall.put(1);
      // IF shows add x7, x8, x9 while ID holds.
      await rig.step(rtype(0, 9, 8, 0, 7));
      expect(rig.v(id.rs1Data), 0x1002);
      expect(rig.v(id.rs2Data), 0x1003);
      rig.regs[2] = 0xdead;
      await rig.step(rtype(0, 9, 8, 0, 7));
      expect(rig.v(id.rs1Data), 0xdead);
      expect(rig.v(id.rs2Data), 0x1003);
      rig.stall.put(0);
      await rig.step(rtype(0, 9, 8, 0, 7));
      expect(rig.v(id.rs1Data), 0x1008, reason: 'the word that IF held');
      expect(rig.v(id.rs2Data), 0x1009);
    });
  }

  test('only a fault or an illegal word sets trapTag', () async {
    final rig = _Rig(rom);
    await rig.start();
    final id = rig.id;
    for (final w in [
      0x0001,
      rtype(0, 3, 2, 0, 1),
      load(0, 2, 3, 3),
      rtype(1, 3, 2, 0, 1),
      0x0000100f,
    ]) {
      await rig.step(w);
      expect(rig.b(id.valid), isTrue);
      expect(rig.b(id.trapTag), isFalse, reason: '0x${w.toRadixString(16)}');
    }
    rig.access.put(1);
    await rig.step(0x0001);
    expect(rig.b(id.fetchAccessFault), isTrue);
    expect(rig.b(id.trapTag), isTrue);
    rig.access.put(0);
    rig.fault.put(1);
    await rig.step(0x0001, valid: false);
    expect(rig.b(id.trapTag), isFalse);
  });

  test('a register file read latency of 2 is refused', () {
    final p1 = DataPortInterface(64, 5);
    final p2 = DataPortInterface(64, 5);
    expect(
      () => InOrderIdStage(
        Logic(),
        Logic(),
        microcode: rom,
        mxlen: RiscVMxlen.rv64,
        inValid: Logic(),
        pc: Logic(width: 64),
        instr: Logic(width: 32),
        isCompressed: Logic(),
        predTaken: Logic(),
        predTarget: Logic(width: 64),
        fetchFault: Logic(),
        fetchAccessFault: Logic(),
        fetchFaultTval: Logic(width: 64),
        stall: Logic(),
        flush: Logic(),
        rs1Read: p1,
        rs2Read: p2,
        regfileReadLatency: 2,
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.name,
          'name',
          'regfileReadLatency',
        ),
      ),
    );
  });
}
