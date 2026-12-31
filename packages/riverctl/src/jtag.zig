//! JTAG TAP access for one device on the chain, a Xilinx 7-series part or
//! the River ASIC TAP. Every operation starts and ends in Run-Test/Idle.

const std = @import("std");
const assert = std.debug.assert;
const mpsse = @import("mpsse.zig");
const log = std.log.scoped(.jtag);
const Commands = mpsse.Commands;

pub const xilinx_ir_len = 6;
pub const asic_ir_len = 5;
pub const max_ir_len = xilinx_ir_len;

pub const ir = struct {
    pub const idcode = 0x09;
    pub const user1 = 0x02;
    pub const user2 = 0x03;
    pub const user3 = 0x22;
    pub const user4 = 0x23;
};

/// The River ASIC TAP. An instruction it does not know selects a 1-bit
/// bypass register.
pub const asic_ir = struct {
    pub const idcode = 0x01;
    pub const rcp = 0x18;
    pub const bypass = 0x1f;
};

/// The IR value that selects BSCANE2 JTAG_CHAIN 1 to 4.
pub fn userIr(chain: u3) error{InvalidChain}!u6 {
    return switch (chain) {
        1 => ir.user1,
        2 => ir.user2,
        3 => ir.user3,
        4 => ir.user4,
        else => error.InvalidChain,
    };
}

/// The TAP and the instruction that select the RCP data register.
pub const Chain = union(enum) {
    /// BSCANE2 JTAG_CHAIN 1 to 4 on a Xilinx 7-series TAP.
    bscan: u3,
    /// The instruction of the RCP register on the River ASIC TAP.
    asic: u5,

    pub fn irLen(self: Chain) u3 {
        return switch (self) {
            .bscan => xilinx_ir_len,
            .asic => asic_ir_len,
        };
    }

    pub fn idcodeIr(self: Chain) u6 {
        return switch (self) {
            .bscan => ir.idcode,
            .asic => asic_ir.idcode,
        };
    }

    pub fn rcpIr(self: Chain) error{InvalidChain}!u6 {
        return switch (self) {
            .bscan => |chain| userIr(chain),
            .asic => |value| value,
        };
    }
};

pub const Part = struct {
    idcode: u32,
    name: []const u8,
};

/// IDCODEs with the version nibble clear.
pub const known_parts = [_]Part{
    .{ .idcode = 0x0362d093, .name = "xc7a35t" },
    .{ .idcode = 0x03631093, .name = "xc7a100t" },
    .{ .idcode = 0x03636093, .name = "xc7a200t" },
    .{ .idcode = 0x0362f093, .name = "xc7s50" },
    .{ .idcode = 0x03651093, .name = "xc7k325t" },
};

pub fn knownPart(idcode: u32) ?[]const u8 {
    const masked = idcode & 0x0fff_ffff;
    for (known_parts) |part| {
        if (part.idcode == masked) return part.name;
    }
    return null;
}

pub fn appendReset(cmds: *Commands) void {
    // Five TMS ones reach Test-Logic-Reset from any state, a zero goes to Idle.
    cmds.tms(6, 0b011111, 0, false);
}

pub fn appendIrScan(cmds: *Commands, len: u3, value: u6) void {
    assert(len >= 2 and len <= max_ir_len);
    const last: u3 = len - 1;
    assert(value >> last <= 1);
    // Idle, Select-DR, Select-IR, Capture-IR, Shift-IR.
    cmds.tms(4, 0b0011, 0, false);
    cmds.shiftBits(last, value & ((@as(u8, 1) << last) - 1), false);
    // The last bit shifts on the clock to Exit1-IR, then Update-IR, Idle.
    cmds.tms(3, 0b011, @truncate(value >> last), false);
}

pub const dr32_cmd_len = 15;
pub const dr32_reply_len = 5;

pub fn appendDrScan32(cmds: *Commands, out: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, out, .little);
    // Idle, Select-DR, Capture-DR, Shift-DR.
    cmds.tms(3, 0b001, 0, false);
    cmds.shiftBytesIo(bytes[0..3]);
    cmds.shiftBits(7, bytes[3] & 0x7f, true);
    // Bit 31 shifts on the clock to Exit1-DR, then Update-DR, Idle.
    cmds.tms(3, 0b011, @truncate(out >> 31), true);
}

pub fn unpackDr32(reply: *const [dr32_reply_len]u8) u32 {
    // A read of n bits leaves the first bit at bit 8 - n of its byte.
    const low = std.mem.readInt(u24, reply[0..3], .little);
    const mid: u32 = reply[3] >> 1;
    const top: u32 = (reply[4] >> 5) & 1;
    return low | mid << 24 | top << 31;
}

pub const max_scans = 512;

comptime {
    // The host reads only after the last command is written, so the whole
    // reply must fit in the 4 KiB FT2232H read buffer of the channel.
    assert(max_scans * dr32_reply_len <= 4096);
}

pub const ShiftKind = enum { dr, ir };

/// Puts the TAP in Idle with `user_ir` selected after a write that stopped
/// between two commands, in Idle, Shift-DR or Shift-IR. Every way out of
/// a shift state goes through an update, so the register is first filled
/// with a value that does nothing: zeros for the RCP chain, which is a
/// word with no byte and no command, and ones for the IR, which is BYPASS.
pub fn appendRecover(cmds: *Commands, kind: ShiftKind, ir_len: u3, user_ir: ?u6) void {
    const fill: u1 = switch (kind) {
        .dr => 0,
        .ir => 1,
    };
    // 42 clocks fill the 32-bit chain and an IR of up to 6 bits.
    for (0..6) |_| cmds.tms(7, 0, fill, false);
    // The reset walk also shifts one bit on its first clock, so TDI keeps the fill.
    cmds.tms(6, 0b011111, fill, false);
    if (user_ir) |value| appendIrScan(cmds, ir_len, value);
    cmds.syncMarker();
}

pub const Error = mpsse.Error || std.mem.Allocator.Error || error{LinkFailed};

pub const Tap = struct {
    alloc: std.mem.Allocator,
    mpsse: mpsse.Mpsse,
    cmd_buf: []u8,
    reply_buf: []u8,
    ir_len: u3,
    // The IR the last scan selected, set again after a recovery.
    ir: ?u6 = null,
    // A recovery that failed leaves the TAP state unknown until reopen.
    failed: bool = false,

    pub fn open(alloc: std.mem.Allocator, serial: []const u8, port: mpsse.Port, tck_khz: u32, ir_len: u3) Error!Tap {
        var dev: mpsse.Mpsse = try .open(serial, port, tck_khz);
        errdefer dev.close();
        const cmd_len = Commands.capacityFor(max_scans * dr32_cmd_len + 1, dev.packet_size);
        const cmd_buf = try alloc.alloc(u8, cmd_len);
        errdefer alloc.free(cmd_buf);
        const reply_buf = try alloc.alloc(u8, max_scans * dr32_reply_len);
        errdefer alloc.free(reply_buf);

        var self: Tap = .{ .alloc = alloc, .mpsse = dev, .cmd_buf = cmd_buf, .reply_buf = reply_buf, .ir_len = ir_len };
        try self.reset();
        return self;
    }

    pub fn close(self: *Tap) void {
        self.mpsse.close();
        self.alloc.free(self.cmd_buf);
        self.alloc.free(self.reply_buf);
        self.* = undefined;
    }

    fn commands(self: *Tap) Commands {
        return .init(self.cmd_buf, self.mpsse.packet_size);
    }

    fn run(self: *Tap, kind: ShiftKind, cmds: []const u8, reply: []u8) Error!void {
        if (self.failed) return error.LinkFailed;
        self.mpsse.transfer(cmds, reply) catch |err| {
            var recover = self.commands();
            appendRecover(&recover, kind, self.ir_len, self.ir);
            self.mpsse.resync(recover.bytes()) catch |recover_err| {
                log.err("JTAG recovery failed: {t}", .{recover_err});
                self.failed = true;
            };
            return err;
        };
    }

    pub fn reset(self: *Tap) Error!void {
        var cmds = self.commands();
        appendReset(&cmds);
        self.ir = null;
        try self.run(.dr, cmds.bytes(), &.{});
    }

    pub fn irScan(self: *Tap, value: u6) Error!void {
        var cmds = self.commands();
        appendIrScan(&cmds, self.ir_len, value);
        self.ir = value;
        try self.run(.ir, cmds.bytes(), &.{});
    }

    pub fn drScan32(self: *Tap, out: u32) Error!u32 {
        var in: [1]u32 = undefined;
        try self.scan(&.{out}, &in);
        return in[0];
    }

    /// Runs one DR scan for each word of `outs` in one USB round trip.
    pub fn scan(self: *Tap, outs: []const u32, ins: []u32) Error!void {
        assert(outs.len == ins.len and outs.len <= max_scans);
        var cmds = self.commands();
        for (outs) |out| appendDrScan32(&cmds, out);
        cmds.sendImmediate();
        const reply = self.reply_buf[0 .. outs.len * dr32_reply_len];
        try self.run(.dr, cmds.bytes(), reply);
        for (ins, 0..) |*in, i| in.* = unpackDr32(reply[i * dr32_reply_len ..][0..dr32_reply_len]);
    }

    pub fn readIdcode(self: *Tap, idcode_ir: u6) Error!u32 {
        try self.irScan(idcode_ir);
        return self.drScan32(0);
    }
};

/// A TAP and its 32-bit data register, driven by the MPSSE commands the
/// encoders above emit. Tests use it to walk the state machine.
const TapModel = struct {
    const State = enum {
        reset,
        idle,
        select_dr,
        capture_dr,
        shift_dr,
        exit1_dr,
        pause_dr,
        exit2_dr,
        update_dr,
        select_ir,
        capture_ir,
        shift_ir,
        exit1_ir,
        pause_ir,
        exit2_ir,
        update_ir,
    };

    state: State = .idle,
    tms_pin: u1 = 1,
    dr: u32 = 0,
    capture_value: u32 = 0,
    ir: u6 = 0,
    ir_shift: u6 = 0,
    ir_len: u3 = xilinx_ir_len,
    dr_shifts: usize = 0,
    captures: usize = 0,
    // The last Update-DR value, the count of them, and all their bits ORed.
    updates: ?u32 = null,
    update_count: usize = 0,
    update_or: u32 = 0,
    ir_loads: [8]u6 = undefined,
    ir_load_count: usize = 0,
    reply: [4096]u8 = undefined,
    reply_len: usize = 0,

    fn next(state: State, tms: u1) State {
        return switch (state) {
            .reset => if (tms == 1) .reset else .idle,
            .idle => if (tms == 1) .select_dr else .idle,
            .select_dr => if (tms == 1) .select_ir else .capture_dr,
            .capture_dr => if (tms == 1) .exit1_dr else .shift_dr,
            .shift_dr => if (tms == 1) .exit1_dr else .shift_dr,
            .exit1_dr => if (tms == 1) .update_dr else .pause_dr,
            .pause_dr => if (tms == 1) .exit2_dr else .pause_dr,
            .exit2_dr => if (tms == 1) .update_dr else .shift_dr,
            .update_dr => if (tms == 1) .select_dr else .idle,
            .select_ir => if (tms == 1) .reset else .capture_ir,
            .capture_ir => if (tms == 1) .exit1_ir else .shift_ir,
            .shift_ir => if (tms == 1) .exit1_ir else .shift_ir,
            .exit1_ir => if (tms == 1) .update_ir else .pause_ir,
            .pause_ir => if (tms == 1) .exit2_ir else .pause_ir,
            .exit2_ir => if (tms == 1) .update_ir else .shift_ir,
            .update_ir => if (tms == 1) .select_dr else .idle,
        };
    }

    fn clock(self: *TapModel, tms: u1, tdi: u1) u1 {
        var tdo: u1 = 0;
        switch (self.state) {
            .capture_dr => {
                self.dr = self.capture_value;
                self.captures += 1;
            },
            .shift_dr => {
                tdo = @truncate(self.dr);
                self.dr = self.dr >> 1 | @as(u32, tdi) << 31;
                self.dr_shifts += 1;
            },
            .update_dr => {
                self.updates = self.dr;
                self.update_count += 1;
                self.update_or |= self.dr;
            },
            .shift_ir => {
                tdo = @truncate(self.ir_shift);
                self.ir_shift = self.ir_shift >> 1 | @as(u6, tdi) << (self.ir_len - 1);
            },
            .update_ir => {
                self.ir = self.ir_shift;
                self.ir_loads[self.ir_load_count] = self.ir;
                self.ir_load_count += 1;
            },
            else => {},
        }
        self.tms_pin = tms;
        self.state = next(self.state, tms);
        return tdo;
    }

    fn pushReply(self: *TapModel, byte: u8) void {
        self.reply[self.reply_len] = byte;
        self.reply_len += 1;
    }

    fn bitsInto(self: *TapModel, count: usize, bits: u8, tms_bits: ?u8, read: bool) void {
        var in: u8 = 0;
        for (0..count) |i| {
            const shift: u3 = @intCast(i);
            const tdi: u1 = if (tms_bits == null) @truncate(bits >> shift) else @truncate(bits >> 7);
            const tms: u1 = if (tms_bits) |t| @truncate(t >> shift) else self.tms_pin;
            in = in >> 1 | @as(u8, self.clock(tms, tdi)) << 7;
        }
        if (read) self.pushReply(in);
    }

    /// Runs whole commands. A command cut short is an error.
    fn run(self: *TapModel, cmds: []const u8) !void {
        var at: usize = 0;
        while (at < cmds.len) {
            const opcode = cmds[at];
            const len: usize = switch (opcode) {
                mpsse.op.tms_out, mpsse.op.tms_io, mpsse.op.bits_out, mpsse.op.bits_io => 3,
                mpsse.op.bytes_io => if (at + 3 > cmds.len)
                    return error.Truncated
                else
                    4 + @as(usize, std.mem.readInt(u16, cmds[at + 1 ..][0..2], .little)),
                mpsse.op.send_immediate, mpsse.sync_opcodes[0], mpsse.sync_opcodes[1] => 1,
                else => return error.UnknownOpcode,
            };
            if (at + len > cmds.len) return error.Truncated;
            const command = cmds[at..][0..len];
            switch (opcode) {
                mpsse.op.tms_out, mpsse.op.tms_io => {
                    self.bitsInto(@as(usize, command[1]) + 1, command[2], command[2] & 0x7f, opcode == mpsse.op.tms_io);
                },
                mpsse.op.bits_out, mpsse.op.bits_io => {
                    self.bitsInto(@as(usize, command[1]) + 1, command[2], null, opcode == mpsse.op.bits_io);
                },
                mpsse.op.bytes_io => for (command[3..]) |byte| {
                    var in: u8 = 0;
                    for (0..8) |i| {
                        const shift: u3 = @intCast(i);
                        in |= @as(u8, self.clock(self.tms_pin, @truncate(byte >> shift))) << shift;
                    }
                    self.pushReply(in);
                },
                mpsse.sync_opcodes[0], mpsse.sync_opcodes[1] => {
                    self.pushReply(mpsse.op.bad_command);
                    self.pushReply(opcode);
                },
                else => {},
            }
            at += len;
        }
    }
};

test "a 32-bit DR scan is this exact MPSSE byte sequence" {
    var buf: [dr32_cmd_len]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendDrScan32(&cmds, 0xa5c30f81);
    try std.testing.expectEqualSlices(u8, &.{
        0x4b, 0x02, 0x01,
        0x39, 0x02, 0x00,
        0x81, 0x0f, 0xc3,
        0x3b, 0x06, 0x25,
        0x6b, 0x02, 0x83,
    }, cmds.bytes());
}

test "the DR reply bytes unpack to the captured word" {
    const reply = [dr32_reply_len]u8{ 0x81, 0x0f, 0xc3, 0x25 << 1, 1 << 5 };
    try std.testing.expectEqual(@as(u32, 0xa5c30f81), unpackDr32(&reply));
    const high_junk = [dr32_reply_len]u8{ 0, 0, 0, 0x01, 0xdf };
    try std.testing.expectEqual(@as(u32, 0), unpackDr32(&high_junk));
}

test "a DR scan through the TAP model shifts 32 bits and returns the capture" {
    var model: TapModel = .{ .capture_value = 0xc7a5_5aa5 };
    var buf: [dr32_cmd_len]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendDrScan32(&cmds, 0x8000_1235);
    try model.run(cmds.bytes());
    try std.testing.expectEqual(TapModel.State.idle, model.state);
    try std.testing.expectEqual(@as(usize, 32), model.dr_shifts);
    try std.testing.expectEqual(@as(usize, 1), model.captures);
    try std.testing.expectEqual(@as(?u32, 0x8000_1235), model.updates);
    try std.testing.expectEqual(@as(usize, dr32_reply_len), model.reply_len);
    try std.testing.expectEqual(@as(u32, 0xc7a5_5aa5), unpackDr32(model.reply[0..dr32_reply_len]));
}

test "an IR scan through the TAP model loads USER3 and ends in Idle" {
    var model: TapModel = .{};
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendIrScan(&cmds, xilinx_ir_len, ir.user3);
    try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0x03, 0x03, 0x1b, 0x04, 0x02, 0x4b, 0x02, 0x83 }, cmds.bytes());
    try model.run(cmds.bytes());
    try std.testing.expectEqual(TapModel.State.idle, model.state);
    try std.testing.expectEqual(@as(u6, ir.user3), model.ir);
}

test "the reset walk reaches Idle from every state" {
    var buf: [3]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendReset(&cmds);
    try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0x05, 0x1f }, cmds.bytes());
    for (std.enums.values(TapModel.State)) |state| {
        var model: TapModel = .{ .state = state };
        try model.run(cmds.bytes());
        try std.testing.expectEqual(TapModel.State.idle, model.state);
    }
}

test "the known parts match with any version nibble" {
    try std.testing.expectEqualStrings("xc7k325t", knownPart(0x43651093).?);
    try std.testing.expectEqualStrings("xc7k325t", knownPart(0x03651093).?);
    try std.testing.expectEqualStrings("xc7s50", knownPart(0x0362f093).?);
    try std.testing.expectEqual(@as(?[]const u8, null), knownPart(0x0362f092));
    try std.testing.expectEqual(@as(?[]const u8, null), knownPart(0xffffffff));
}

test "user chains map to the Xilinx USER instructions" {
    try std.testing.expectEqual(@as(u6, 0x22), try userIr(3));
    try std.testing.expectEqual(@as(u6, 0x23), try userIr(4));
    try std.testing.expectError(error.InvalidChain, userIr(0));
    try std.testing.expectError(error.InvalidChain, userIr(5));
}

test "a 5-bit IR scan of the RCP instruction is this exact MPSSE byte sequence" {
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendIrScan(&cmds, asic_ir_len, asic_ir.rcp);
    try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0x03, 0x03, 0x1b, 0x03, 0x08, 0x4b, 0x02, 0x83 }, cmds.bytes());
}

test "5-bit IR scans through a 5-bit TAP model load the ASIC instructions" {
    for ([_]u6{ asic_ir.idcode, asic_ir.rcp, asic_ir.bypass }) |value| {
        var model: TapModel = .{ .ir_len = asic_ir_len };
        var buf: [16]u8 = undefined;
        var cmds: Commands = .init(&buf, 512);
        appendIrScan(&cmds, asic_ir_len, value);
        try model.run(cmds.bytes());
        try std.testing.expectEqual(TapModel.State.idle, model.state);
        try std.testing.expectEqual(value, model.ir);
    }
}

test "regression: a 6-bit IR scan of the RCP instruction does not select it on the ASIC TAP" {
    // The scan length was fixed at 6, which puts 0x0c in a 5-bit IR.
    var model: TapModel = .{ .ir_len = asic_ir_len };
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendIrScan(&cmds, xilinx_ir_len, asic_ir.rcp);
    try model.run(cmds.bytes());
    try std.testing.expectEqual(@as(u6, 0x0c), model.ir);
}

test "the chains give the IR length and the IDCODE and RCP instructions of their TAP" {
    const fpga: Chain = .{ .bscan = 3 };
    try std.testing.expectEqual(@as(u3, 6), fpga.irLen());
    try std.testing.expectEqual(@as(u6, ir.idcode), fpga.idcodeIr());
    try std.testing.expectEqual(@as(u6, ir.user3), try fpga.rcpIr());
    const asic: Chain = .{ .asic = 0x18 };
    try std.testing.expectEqual(@as(u3, 5), asic.irLen());
    try std.testing.expectEqual(@as(u6, 0x01), asic.idcodeIr());
    try std.testing.expectEqual(@as(u6, 0x18), try asic.rcpIr());
    try std.testing.expectError(error.InvalidChain, (Chain{ .bscan = 0 }).rcpIr());
}

test "recovery from a 5-bit IR scan cut in Shift-IR loads BYPASS, then the RCP instruction" {
    var model: TapModel = .{ .ir_len = asic_ir_len };
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendIrScan(&cmds, asic_ir_len, asic_ir.rcp);
    try model.run(cmds.bytes()[0..6]);
    try std.testing.expectEqual(TapModel.State.shift_ir, model.state);

    var recover_buf: [128]u8 = undefined;
    var recover: Commands = .init(&recover_buf, 512);
    appendRecover(&recover, .ir, asic_ir_len, asic_ir.rcp);
    try model.run(recover.bytes());
    try std.testing.expectEqual(TapModel.State.idle, model.state);
    try std.testing.expectEqualSlices(u6, &.{ asic_ir.bypass, asic_ir.rcp }, model.ir_loads[0..model.ir_load_count]);
}

test "recovery from a batch cut in Shift-DR updates only a zero word, then a scan updates once" {
    var model: TapModel = .{ .capture_value = 0xc7a0_0000 };
    var buf: [64]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendDrScan32(&cmds, 0);
    appendDrScan32(&cmds, 0x0000_0fff);
    // The cut comes after the byte shift of the second scan.
    try model.run(cmds.bytes()[0 .. dr32_cmd_len + 3 + 6]);
    try std.testing.expectEqual(TapModel.State.shift_dr, model.state);
    try std.testing.expectEqual(@as(usize, 1), model.update_count);

    model.update_count = 0;
    model.reply_len = 0;
    var recover_buf: [128]u8 = undefined;
    var recover: Commands = .init(&recover_buf, 512);
    appendRecover(&recover, .dr, xilinx_ir_len, ir.user3);
    try model.run(recover.bytes());
    try std.testing.expectEqual(TapModel.State.idle, model.state);
    try std.testing.expectEqual(@as(usize, 1), model.update_count);
    try std.testing.expectEqual(@as(u32, 0), model.update_or);
    try std.testing.expectEqual(@as(u6, ir.user3), model.ir);
    try std.testing.expectEqualSlices(u8, &.{ 0xfa, 0xaa, 0xfa, 0xab }, model.reply[0..model.reply_len]);

    const word: u32 = 1 | 0x5a << 1 | 1 << 9;
    var scan_buf: [dr32_cmd_len]u8 = undefined;
    var scan: Commands = .init(&scan_buf, 512);
    appendDrScan32(&scan, word);
    try model.run(scan.bytes());
    try std.testing.expectEqual(@as(usize, 2), model.update_count);
    try std.testing.expectEqual(@as(?u32, word), model.updates);
}

test "recovery from an IR scan cut in Shift-IR loads BYPASS, then the user IR" {
    var model: TapModel = .{};
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    appendIrScan(&cmds, xilinx_ir_len, ir.user3);
    try model.run(cmds.bytes()[0..6]);
    try std.testing.expectEqual(TapModel.State.shift_ir, model.state);

    var recover_buf: [128]u8 = undefined;
    var recover: Commands = .init(&recover_buf, 512);
    appendRecover(&recover, .ir, xilinx_ir_len, ir.user3);
    try model.run(recover.bytes());
    try std.testing.expectEqual(TapModel.State.idle, model.state);
    try std.testing.expectEqual(@as(usize, 0), model.update_count);
    try std.testing.expectEqualSlices(u6, &.{ 0x3f, ir.user3 }, model.ir_loads[0..model.ir_load_count]);
}

test "every packet boundary of a full batch falls between commands" {
    const len = comptime Commands.capacityFor(max_scans * dr32_cmd_len + 1, 512);
    var buf: [len]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    for (0..max_scans) |i| appendDrScan32(&cmds, @truncate(i * 0x9e37_79b9));
    cmds.sendImmediate();
    try std.testing.expect(cmds.len > max_scans * dr32_cmd_len);

    var at: usize = 512;
    while (at < cmds.len) : (at += 512) {
        var model: TapModel = .{};
        try model.run(cmds.bytes()[0..at]);
        try std.testing.expect(model.state == .idle or model.state == .shift_dr);
    }
    var model: TapModel = .{};
    try model.run(cmds.bytes());
    try std.testing.expectEqual(@as(usize, max_scans), model.update_count);
    try std.testing.expectEqual(@as(usize, max_scans * dr32_reply_len), model.reply_len);
}
