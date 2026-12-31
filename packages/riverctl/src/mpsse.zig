//! FTDI FT2232H MPSSE engine on channel A. Command values come from FTDI
//! AN_108, the vendor requests from the FTDI D2XX and libftdi sources.

const std = @import("std");
const assert = std.debug.assert;
const usbdevfs = @import("usbdevfs.zig");
const log = std.log.scoped(.mpsse);

pub const vendor_id = 0x0403;
pub const product_id = 0x6010;

/// The FT2232H channel that carries JTAG. The Nexys Video adapter uses B.
pub const Port = enum {
    a,
    b,

    fn interface(port: Port) u8 {
        return @backingInt(port);
    }

    // FTDI vendor requests address channel A as index 1.
    fn index(port: Port) u16 {
        return @as(u16, @backingInt(port)) + 1;
    }

    fn epOut(port: Port) u8 {
        return 0x02 + 2 * @as(u8, @backingInt(port));
    }

    fn epIn(port: Port) u8 {
        return 0x81 + 2 * @as(u8, @backingInt(port));
    }

    // Channel B on Digilent adapters also drives bits 5 and 6 high, as
    // openFPGALoader digilent_b.
    fn lowValue(port: Port) u8 {
        return switch (port) {
            .a => low_value,
            .b => 0xe8,
        };
    }

    fn lowDir(port: Port) u8 {
        return switch (port) {
            .a => low_dir,
            .b => 0xeb,
        };
    }
};

const request_out = 0x40;
const sio_reset = 0x00;
const sio_set_latency = 0x09;
const sio_set_bitmode = 0x0b;
const reset_sio = 0;
const reset_purge_rx = 1;
const reset_purge_tx = 2;
const bitmode_reset = 0x00;
const bitmode_mpsse = 0x02;
const latency_ms = 2;
const usb_timeout_ms = 1000;

pub const op = struct {
    pub const bytes_io = 0x39;
    pub const bits_out = 0x1b;
    pub const bits_io = 0x3b;
    pub const tms_out = 0x4b;
    pub const tms_io = 0x6b;
    pub const set_low = 0x80;
    pub const set_high = 0x82;
    pub const loopback_off = 0x85;
    pub const set_divisor = 0x86;
    pub const send_immediate = 0x87;
    pub const div5_off = 0x8a;
    pub const three_phase_off = 0x8d;
    pub const adaptive_off = 0x97;
    pub const bad_command = 0xfa;
};

/// The Digilent JTAG layout of the KC705 and Arty adapters, as OpenOCD
/// `ftdi layout_init 0x0088 0x008b`: TCK, TDI and TMS drive, TDO reads, bit 7
/// drives high.
pub const low_value = 0x88;
pub const low_dir = 0x8b;

/// TCK is 60 MHz / ((1 + divisor) * 2) when divide by 5 is off.
pub const max_tck_khz = 30_000;

pub fn divisorFor(tck_khz: u32) error{InvalidClock}!u16 {
    if (tck_khz == 0 or tck_khz > max_tck_khz) return error.InvalidClock;
    const div = std.math.divCeil(u32, max_tck_khz, tck_khz) catch unreachable;
    return std.math.cast(u16, div - 1) orelse error.InvalidClock;
}

/// MPSSE command bytes, written into a buffer the caller owns. A command
/// never crosses a USB packet boundary. A bulk write that stops part way
/// stops at a packet boundary, so the engine is then between commands.
pub const Commands = struct {
    buf: []u8,
    packet_size: usize,
    len: usize = 0,

    /// The largest command, a 3-byte shift with its header.
    pub const max_command = 6;

    pub fn init(buf: []u8, packet_size: usize) Commands {
        assert(packet_size > max_command);
        return .{ .buf = buf, .packet_size = packet_size };
    }

    /// The buffer size that holds `raw_len` command bytes and the padding.
    pub fn capacityFor(raw_len: usize, packet_size: usize) usize {
        const per_packet = packet_size - (max_command - 1);
        const packets = std.math.divCeil(usize, raw_len, per_packet) catch unreachable;
        return packets * packet_size;
    }

    pub fn bytes(self: *const Commands) []const u8 {
        return self.buf[0..self.len];
    }

    fn put(self: *Commands, command: []const u8) void {
        assert(command.len >= 1 and command.len <= max_command);
        const room = self.packet_size - self.len % self.packet_size;
        if (command.len > room) {
            // Send immediate has no effect on the TAP.
            assert(self.len + room <= self.buf.len);
            @memset(self.buf[self.len..][0..room], op.send_immediate);
            self.len += room;
        }
        assert(self.len + command.len <= self.buf.len);
        @memcpy(self.buf[self.len..][0..command.len], command);
        self.len += command.len;
    }

    /// Clocks `count` TMS bits, bit 0 first, with TDI held at `tdi`. With
    /// `read` set, TDO gives one reply byte, first bit at 8 - count.
    pub fn tms(self: *Commands, count: u3, bits: u7, tdi: u1, read: bool) void {
        assert(count >= 1);
        const data: u8 = @as(u8, tdi) << 7 | bits;
        self.put(&.{ if (read) op.tms_io else op.tms_out, count - 1, data });
    }

    /// Shifts 1 to 3 whole bytes on TDI, bit 0 first, and reads TDO for
    /// each one.
    pub fn shiftBytesIo(self: *Commands, data: []const u8) void {
        assert(data.len >= 1 and data.len <= max_command - 3);
        var command: [max_command]u8 = undefined;
        command[0..3].* = .{ op.bytes_io, @intCast(data.len - 1), 0 };
        @memcpy(command[3..][0..data.len], data);
        self.put(command[0 .. 3 + data.len]);
    }

    /// Shifts `count` bits on TDI, bit 0 first. With `read` set, TDO gives
    /// one reply byte, first bit at 8 - count.
    pub fn shiftBits(self: *Commands, count: u4, bits: u8, read: bool) void {
        assert(count >= 1 and count <= 8);
        self.put(&.{ if (read) op.bits_io else op.bits_out, count - 1, bits });
    }

    pub fn setLow(self: *Commands, value: u8, dir: u8) void {
        self.put(&.{ op.set_low, value, dir });
    }

    pub fn setHigh(self: *Commands, value: u8, dir: u8) void {
        self.put(&.{ op.set_high, value, dir });
    }

    pub fn setDivisor(self: *Commands, divisor: u16) void {
        self.put(&.{ op.set_divisor, @truncate(divisor), @truncate(divisor >> 8) });
    }

    pub fn sendImmediate(self: *Commands) void {
        self.put(&.{op.send_immediate});
    }

    pub fn opcode(self: *Commands, value: u8) void {
        self.put(&.{value});
    }

    /// AN_135: a bad opcode makes the engine reply 0xfa and the opcode. Two
    /// of them mark the end of the reply stream for `Mpsse.resync`.
    pub fn syncMarker(self: *Commands) void {
        self.put(&.{ sync_opcodes[0], sync_opcodes[1], op.send_immediate });
    }
};

pub const sync_opcodes = [2]u8{ 0xaa, 0xab };
const sync_reply: u32 = 0xfa << 24 | @as(u32, sync_opcodes[0]) << 16 | 0xfa << 8 | sync_opcodes[1];

/// Removes the two modem status bytes at the start of each USB packet and
/// returns the data that is left, moved to the front of `buf`.
pub fn stripStatus(buf: []u8, packet_size: usize) error{Malformed}![]u8 {
    assert(packet_size > 2);
    var out: usize = 0;
    var at: usize = 0;
    while (at < buf.len) {
        const end = @min(at + packet_size, buf.len);
        if (end - at < 2) return error.Malformed;
        const data = buf[at + 2 .. end];
        std.mem.copyForwards(u8, buf[out..][0..data.len], data);
        out += data.len;
        at = end;
    }
    return buf[0..out];
}

pub const Error = usbdevfs.Error || error{ InvalidClock, Malformed, Desync, NoSync };

/// The USB timeout for `cmds_len` command bytes at `tck_hz`. No command byte
/// clocks more than 8 TCK. The margin is twice that time and one second.
pub fn timeoutFor(cmds_len: usize, tck_hz: u32) u32 {
    assert(tck_hz > 0);
    const work_ms = cmds_len * 8 * 2 * 1000 / tck_hz;
    return std.math.cast(u32, usb_timeout_ms + work_ms) orelse std.math.maxInt(u32);
}

pub const Mpsse = struct {
    dev: usbdevfs.Device,
    port: Port,
    packet_size: usize,
    tck_hz: u32,

    /// Opens the FT2232H with this serial string and sets `port` to JTAG at
    /// `tck_khz` or the next lower rate.
    pub fn open(serial: []const u8, port: Port, tck_khz: u32) Error!Mpsse {
        const divisor = try divisorFor(tck_khz);
        const found = try usbdevfs.find(vendor_id, product_id, serial);
        var self: Mpsse = .{
            .dev = try usbdevfs.Device.open(found.path(), port.interface()),
            .port = port,
            .packet_size = if (found.high_speed) 512 else 64,
            .tck_hz = max_tck_khz * 1000 / (@as(u32, divisor) + 1),
        };
        errdefer self.close();

        try self.vendor(sio_reset, reset_sio);
        try self.vendor(sio_set_latency, latency_ms);
        try self.vendor(sio_set_bitmode, bitmode_reset << 8);
        try self.vendor(sio_set_bitmode, bitmode_mpsse << 8);
        try self.vendor(sio_reset, reset_purge_rx);
        try self.vendor(sio_reset, reset_purge_tx);

        var buf: [64]u8 = undefined;
        var cmds: Commands = .init(&buf, self.packet_size);
        cmds.syncMarker();
        try self.resync(cmds.bytes());

        cmds = .init(&buf, self.packet_size);
        for ([_]u8{ op.div5_off, op.adaptive_off, op.three_phase_off, op.loopback_off }) |value| {
            cmds.opcode(value);
        }
        cmds.setDivisor(divisor);
        cmds.setLow(port.lowValue(), port.lowDir());
        cmds.setHigh(0, 0);
        try self.transfer(cmds.bytes(), &.{});
        return self;
    }

    pub fn close(self: *Mpsse) void {
        self.vendor(sio_set_bitmode, bitmode_reset << 8) catch {};
        self.dev.close();
        self.* = undefined;
    }

    fn vendor(self: *Mpsse, request: u8, value: u16) Error!void {
        _ = try self.dev.control(request_out, request, value, self.port.index(), &.{}, usb_timeout_ms);
    }

    fn write(self: *Mpsse, cmds: []const u8, timeout_ms: u32) Error!void {
        var sent: usize = 0;
        for (0..16) |_| {
            if (sent == cmds.len) return;
            sent += try self.dev.bulkOut(self.port.epOut(), cmds[sent..], timeout_ms);
        }
        return error.Timeout;
    }

    // Reads one bulk packet group. Returns null after `timeout_ms` with no data.
    fn readSome(self: *Mpsse, raw: *[4096]u8, timeout_ms: u32) Error!?[]u8 {
        // An empty read comes back after one latency period.
        for (0..timeout_ms / latency_ms + 1) |_| {
            const n = try self.dev.bulkIn(self.port.epIn(), raw, timeout_ms);
            const data = try stripStatus(raw[0..n], self.packet_size);
            if (data.len != 0) return data;
        }
        return null;
    }

    /// Writes `cmds` and reads exactly `reply.len` data bytes. When `reply`
    /// is not empty, `cmds` must end with a send immediate. A failed
    /// transfer can leave the TAP between two commands and reply bytes in
    /// the chip. The caller then puts the TAP in a known state and calls
    /// `resync`.
    pub fn transfer(self: *Mpsse, cmds: []const u8, reply: []u8) Error!void {
        const timeout_ms = timeoutFor(cmds.len, self.tck_hz);
        try self.write(cmds, timeout_ms);
        var raw: [4096]u8 = undefined;
        var got: usize = 0;
        while (got < reply.len) {
            const data = try self.readSome(&raw, timeout_ms) orelse return error.Timeout;
            if (data.len > reply.len - got) return error.Desync;
            @memcpy(reply[got..][0..data.len], data);
            got += data.len;
        }
    }

    /// Writes `cmds`, which end with `Commands.syncMarker`, and drops every
    /// reply byte up to the marker reply. The commands run after all the
    /// commands before them, so the stale replies of a failed transfer go too.
    pub fn resync(self: *Mpsse, cmds: []const u8) Error!void {
        const timeout_ms = timeoutFor(cmds.len, self.tck_hz);
        try self.write(cmds, timeout_ms);
        var raw: [4096]u8 = undefined;
        var window: u32 = 0;
        // Stale replies are at most one reply buffer of the chip.
        for (0..8) |_| {
            const data = try self.readSome(&raw, timeout_ms) orelse return error.NoSync;
            for (data, 0..) |byte, i| {
                window = window << 8 | byte;
                if (window == sync_reply) {
                    if (i + 1 != data.len) return error.Desync;
                    return;
                }
            }
        }
        log.err("no mpsse sync reply", .{});
        return error.NoSync;
    }
};

test "the status strip removes two bytes from each 512 byte packet" {
    var buf: [1024]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i);
    const data = try stripStatus(&buf, 512);
    try std.testing.expectEqual(@as(usize, 1020), data.len);
    try std.testing.expectEqual(@as(u8, 2), data[0]);
    try std.testing.expectEqual(@as(u8, 255), data[509]);
    try std.testing.expectEqual(@as(u8, @truncate(514)), data[510]);
    try std.testing.expectEqual(@as(u8, @truncate(1023)), data[1019]);
}

test "the status strip handles a short last packet and a status only packet" {
    var buf = [_]u8{ 0x31, 0x60, 0xaa, 0xbb };
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, try stripStatus(&buf, 512));
    var status = [_]u8{ 0x31, 0x60 };
    try std.testing.expectEqual(@as(usize, 0), (try stripStatus(&status, 512)).len);
}

test "a one byte packet is malformed" {
    var buf: [65]u8 = @splat(0);
    try std.testing.expectError(error.Malformed, stripStatus(&buf, 64));
}

test "the divisor gives 30 MHz at 0 and rounds a rate down" {
    try std.testing.expectEqual(@as(u16, 0), try divisorFor(30_000));
    try std.testing.expectEqual(@as(u16, 1), try divisorFor(20_000));
    try std.testing.expectEqual(@as(u16, 2), try divisorFor(10_000));
    try std.testing.expectEqual(@as(u16, 29), try divisorFor(1_000));
    try std.testing.expectEqual(@as(u16, 29_999), try divisorFor(1));
    try std.testing.expectError(error.InvalidClock, divisorFor(0));
    try std.testing.expectError(error.InvalidClock, divisorFor(30_001));
}

test "tms and bit commands encode the length as count minus one" {
    var buf: [16]u8 = undefined;
    var cmds: Commands = .init(&buf, 512);
    cmds.tms(3, 0b011, 1, true);
    cmds.shiftBits(7, 0x7f, false);
    cmds.setDivisor(0x1234);
    try std.testing.expectEqualSlices(u8, &.{ 0x6b, 2, 0x83, 0x1b, 6, 0x7f, 0x86, 0x34, 0x12 }, cmds.bytes());
}

test "a command that would cross a packet boundary starts the next packet" {
    var buf: [128]u8 = undefined;
    var cmds: Commands = .init(&buf, 8);
    cmds.shiftBits(3, 0x05, false);
    cmds.shiftBytesIo(&.{ 0x11, 0x22, 0x33 });
    try std.testing.expectEqualSlices(u8, &.{
        0x1b, 0x02, 0x05, op.send_immediate, op.send_immediate, op.send_immediate, op.send_immediate, op.send_immediate,
        0x39, 0x02, 0x00, 0x11,              0x22,              0x33,
    }, cmds.bytes());
    try std.testing.expect(Commands.capacityFor(9, 8) >= cmds.len);
}

test "the USB timeout keeps one second and grows at low TCK" {
    try std.testing.expectEqual(@as(u32, 1004), timeoutFor(7681, 30_000_000));
    try std.testing.expectEqual(@as(u32, 1000 + 7681 * 16), timeoutFor(7681, 1000));
}
