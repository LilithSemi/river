//! The RCP byte link on the `river,ctrl-proto` JTAG user chain. Each DR scan
//! moves at most one byte each way.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const jtag = @import("jtag.zig");
const mpsse = @import("mpsse.zig");
const log = std.log.scoped(.link);

pub const capture_magic = 0xc7a;
pub const fifo_depth = 512;

pub const HostWord = packed struct(u32) {
    valid: bool = false,
    data: u8 = 0,
    mode_set: bool = false,
    mode_clear: bool = false,
    core_reset_req: bool = false,
    soc_reset_req: bool = false,
    zero: u19 = 0,

    pub fn pack(self: HostWord) u32 {
        assert(!(self.mode_set and self.mode_clear));
        assert(!(self.core_reset_req and self.soc_reset_req));
        return @bitCast(self);
    }
};

pub const DeviceWord = packed struct(u32) {
    valid: bool,
    data: u8,
    free: u10,
    mode: bool,
    magic: u12,

    /// A word without the magic, or with more free space than the FIFO
    /// has, did not come from the device.
    pub fn unpack(word: u32) error{WrongChain}!DeviceWord {
        const self: DeviceWord = @bitCast(word);
        if (self.magic != capture_magic or self.free > fifo_depth) return error.WrongChain;
        return self;
    }
};

comptime {
    assert(@bitOffsetOf(HostWord, "data") == 1);
    assert(@bitOffsetOf(HostWord, "mode_set") == 9);
    assert(@bitOffsetOf(HostWord, "mode_clear") == 10);
    assert(@bitOffsetOf(HostWord, "core_reset_req") == 11);
    assert(@bitOffsetOf(HostWord, "soc_reset_req") == 12);
    assert(@bitOffsetOf(DeviceWord, "free") == 9);
    assert(@bitOffsetOf(DeviceWord, "mode") == 19);
    assert(@bitOffsetOf(DeviceWord, "magic") == 20);
}

// One FIFO of bytes in each round trip.
pub const batch_max = fifo_depth;
pub const rx_capacity = 4096;
const mode_attempts = 8;
const reselect_attempts = 8;
const send_stall_ms = 2000;

comptime {
    assert(batch_max <= jtag.max_scans);
    assert(rx_capacity >= batch_max);
}

fn monotonicMs() u64 {
    var ts: linux.timespec = undefined;
    // CLOCK_MONOTONIC does not fail on Linux.
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// The link logic over a scanner with
/// `scan(outs: []const u32, ins: []u32) !void`, one DR scan for each word.
pub fn Channel(comptime Scanner: type) type {
    return struct {
        const Self = @This();

        scanner: Scanner,
        rx: std.Deque(u8),
        // Free space in the device FIFO after the last scan. Board side pops
        // only make it larger.
        free: u16 = 0,
        mode: bool = false,
        // The IR to load again after a SoC reset, for a TAP that the reset
        // also resets. Null for a TAP that the SoC reset leaves alone.
        reselect_ir: ?u6 = null,

        pub fn init(scanner: Scanner, rx_buf: []u8) Self {
            return .{ .scanner = scanner, .rx = .initBuffer(rx_buf) };
        }

        fn rxRoom(self: *const Self) usize {
            return self.rx.buffer.len - self.rx.len;
        }

        fn run(self: *Self, outs: []const u32, ins: []u32) !void {
            assert(outs.len >= 1 and outs.len == ins.len and outs.len <= batch_max);
            // Every scan can pop a board byte.
            if (self.rxRoom() < outs.len) return error.RxOverflow;
            try self.scanner.scan(outs, ins);
            for (ins) |in| {
                const word = try DeviceWord.unpack(in);
                if (word.valid) self.rx.pushBackAssumeCapacity(word.data);
            }
            const last_out: HostWord = @bitCast(outs[outs.len - 1]);
            const last = DeviceWord.unpack(ins[ins.len - 1]) catch unreachable;
            self.free = last.free - @intFromBool(last_out.valid and last.free != 0);
            self.mode = last.mode;
        }

        pub fn poll(self: *Self, count: usize) !void {
            const outs: [batch_max]u32 = @splat(0);
            var ins: [batch_max]u32 = undefined;
            try self.run(outs[0..count], ins[0..count]);
        }

        /// Sends every byte, in order. Free space of 0, as after a reset,
        /// only makes it scan again. A reset that is shorter than one scan
        /// refuses no byte, so the loss shows only as a bad frame or a
        /// timeout in the layer above.
        pub fn send(self: *Self, bytes: []const u8) !void {
            var sent: usize = 0;
            var stall_start = monotonicMs();
            while (sent < bytes.len) {
                const count = @min(bytes.len - sent, self.free, batch_max, self.rxRoom());
                if (count == 0) {
                    if (monotonicMs() - stall_start > send_stall_ms) return error.Timeout;
                    try self.poll(1);
                    continue;
                }

                var outs: [batch_max]u32 = undefined;
                var ins: [batch_max]u32 = undefined;
                for (outs[0..count], bytes[sent..][0..count]) |*out, byte| {
                    out.* = (HostWord{ .valid = true, .data = byte }).pack();
                }
                try self.run(outs[0..count], ins[0..count]);
                // The device takes the byte of a scan when that capture shows
                // free space. A refused byte means a long reset held the FIFO.
                for (ins[0..count]) |in| {
                    const word = DeviceWord.unpack(in) catch unreachable;
                    if (word.free == 0) return error.DeviceReset;
                }
                sent += count;
                stall_start = monotonicMs();
            }
        }

        /// Copies board bytes to `buf`. Scans until a byte comes or
        /// `timeout_ms` passes, and returns 0 at the timeout.
        pub fn recv(self: *Self, buf: []u8, timeout_ms: u32) !usize {
            assert(buf.len > 0);
            const deadline = monotonicMs() + timeout_ms;
            while (self.rx.len == 0) {
                try self.poll(batch_max);
                if (self.rx.len == 0 and monotonicMs() >= deadline) return 0;
            }
            var count: usize = 0;
            while (count < buf.len) : (count += 1) {
                buf[count] = self.rx.popFront() orelse break;
            }
            return count;
        }

        /// The device drops a command that comes in the two clocks after a
        /// reset releases, so the mode bit is read back and sent again.
        pub fn setMode(self: *Self, on: bool) !void {
            const word = (HostWord{ .mode_set = on, .mode_clear = !on }).pack();
            for (0..mode_attempts) |_| {
                var in: [1]u32 = undefined;
                try self.run(&.{word}, &in);
                // A second round trip gives the mode bit time to cross back.
                try self.poll(1);
                if (self.mode == on) return;
            }
            return error.ModeNotSet;
        }

        /// Pulses the all-cores reset. The debug module, DDR3 and the
        /// peripherals keep running. See `dropAfterReset`.
        pub fn resetCores(self: *Self) !void {
            try self.pulseReset(.{ .core_reset_req = true });
        }

        /// Pulses the whole-SoC reset. See `dropAfterReset`.
        pub fn resetSoc(self: *Self) !void {
            try self.pulseReset(.{ .soc_reset_req = true });
            if (self.reselect_ir) |ir| try self.reselect(ir);
        }

        // The SoC reset leaves the TAP in Test-Logic-Reset with IDCODE
        // selected. Select the RCP again and wait for its capture magic.
        fn reselect(self: *Self, ir: u6) !void {
            try self.scanner.reset();
            try self.scanner.irScan(ir);
            for (0..reselect_attempts) |_| {
                self.poll(1) catch |err| switch (err) {
                    error.WrongChain => continue,
                    else => return err,
                };
                while (self.rx.popFront()) |_| {}
                self.free = 0;
                return;
            }
            return error.WrongChain;
        }

        // The reset empties both device FIFOs, so the bytes held here go
        // too. The caller must also drop any partial frame it holds.
        fn pulseReset(self: *Self, word: HostWord) !void {
            var in: [1]u32 = undefined;
            try self.run(&.{word.pack()}, &in);
            while (self.rx.popFront()) |_| {}
            self.free = 0;
        }
    };
}

pub const Chain = jtag.Chain;

/// A bus clock below this gives no TCK rate on the ASIC TAP.
pub const Port = mpsse.Port;

pub const min_bus_khz = 8;

/// The bus clock that the limit assumes when none is known.
pub const default_bus_khz = 12_000;

/// The fastest safe TCK for the ASIC TAP. The TAP samples TCK on the bus
/// clock, so TCK must be at most 1/8 of that clock. Without the bus clock,
/// the limit is the one for a 12 MHz bus.
pub fn asicMaxTckKhz(bus_khz: ?u32) u32 {
    return (bus_khz orelse default_bus_khz) / 8;
}

pub const Options = struct {
    tck_khz: u32 = mpsse.max_tck_khz,
    port: mpsse.Port = .a,
};

pub const Link = struct {
    alloc: std.mem.Allocator,
    rx_buf: []u8,
    channel: Channel(jtag.Tap),

    /// Opens the adapter with this serial string and selects `chain`. A
    /// BSCANE2 chain needs a known Xilinx part. The chain must show the
    /// capture magic, else `error.WrongChain`.
    pub fn open(alloc: std.mem.Allocator, serial: []const u8, chain: Chain, options: Options) !Link {
        if (serial.len == 0) return error.NoSerial;
        const rcp_ir = try chain.rcpIr();
        const rx_buf = try alloc.alloc(u8, rx_capacity);
        errdefer alloc.free(rx_buf);

        var tap: jtag.Tap = try .open(alloc, serial, options.port, options.tck_khz, chain.irLen());
        errdefer tap.close();
        const idcode = try tap.readIdcode(chain.idcodeIr());
        switch (chain) {
            .bscan => {
                const part = jtag.knownPart(idcode) orelse {
                    log.err("IDCODE 0x{x:0>8} is not a known Xilinx part. For an ASIC TAP give --jtag-ir or --board", .{idcode});
                    return error.WrongChain;
                };
                log.debug("found {s}, IDCODE 0x{x:0>8}", .{ part, idcode });
            },
            .asic => {
                // IEEE 1149.1 sets bit 0 of an IDCODE. All ones is a TDO held high.
                if (idcode & 1 == 0 or idcode == 0xffff_ffff) {
                    log.err("IDCODE 0x{x:0>8} is not a JTAG TAP", .{idcode});
                    return error.WrongChain;
                }
                log.debug("found an ASIC TAP, IDCODE 0x{x:0>8}", .{idcode});
            },
        }
        try tap.irScan(rcp_ir);

        var self: Link = .{ .alloc = alloc, .rx_buf = rx_buf, .channel = .init(tap, rx_buf) };
        if (chain == .asic) self.channel.reselect_ir = rcp_ir;
        self.channel.poll(1) catch |err| {
            if (err == error.WrongChain) log.err("IR 0x{x:0>2} has no river,ctrl-proto device", .{rcp_ir});
            return err;
        };
        return self;
    }

    pub fn send(self: *Link, bytes: []const u8) !void {
        return self.channel.send(bytes);
    }

    pub fn recv(self: *Link, buf: []u8, timeout_ms: u32) !usize {
        return self.channel.recv(buf, timeout_ms);
    }

    pub fn setMode(self: *Link, on: bool) !void {
        return self.channel.setMode(on);
    }

    pub fn resetCores(self: *Link) !void {
        return self.channel.resetCores();
    }

    pub fn resetSoc(self: *Link) !void {
        return self.channel.resetSoc();
    }

    pub fn close(self: *Link) void {
        self.channel.scanner.close();
        self.alloc.free(self.rx_buf);
        self.* = undefined;
    }
};

/// The device as the RTL behaves, at the level of whole scans.
const FakeDevice = struct {
    magic: u12 = capture_magic,
    // Host bytes the device took, in order.
    taken: [8192]u8 = undefined,
    taken_len: usize = 0,
    level: u16 = 0,
    // Bytes the board side pops at the start of each round trip.
    drain: u16 = fifo_depth,
    board: []const u8 = "",
    board_at: usize = 0,
    mode: bool = false,
    // Scans left with the FIFOs held in reset.
    reset_scans: u32 = 0,
    // Scans that a reset holds the FIFOs for. The RTL releases two TCK edges
    // after the SoC reset ends, inside the same scan, so a short reset
    // holds none. Only a long SoC reset holds a scan.
    reset_window: u32 = 0,
    // Commands to drop, as in the clocks after a reset releases.
    drop_commands: u32 = 0,
    reset_at_scan: ?usize = null,
    scans: usize = 0,
    round_trips: usize = 0,
    resets: u32 = 0,
    core_resets: u32 = 0,
    soc_resets: u32 = 0,
    // A SoC reset leaves the TAP in Test-Logic-Reset with IDCODE selected.
    tap_resets_on_soc: bool = false,
    rcp_selected: bool = true,
    tap_resets: u32 = 0,
    ir_scans: u32 = 0,
    last_ir: u6 = 0,

    fn scan(self: *FakeDevice, outs: []const u32, ins: []u32) !void {
        self.round_trips += 1;
        self.level -= @min(self.level, self.drain);
        for (outs, ins) |out, *in| {
            if (self.reset_at_scan == self.scans) self.softReset();
            self.scans += 1;
            const host: HostWord = @bitCast(out);
            if (!self.rcp_selected) {
                in.* = 0;
                continue;
            }
            const in_reset = self.reset_scans > 0;
            const free: u10 = if (in_reset) 0 else @intCast(fifo_depth - self.level);
            const board_valid = !in_reset and self.board_at < self.board.len;
            in.* = @bitCast(DeviceWord{
                .valid = board_valid,
                .data = if (board_valid) self.board[self.board_at] else 0,
                .free = free,
                .mode = self.mode,
                .magic = self.magic,
            });
            if (in_reset) {
                self.reset_scans -= 1;
                continue;
            }
            if (board_valid) self.board_at += 1;
            if (host.valid and free != 0) {
                self.taken[self.taken_len] = host.data;
                self.taken_len += 1;
                self.level += 1;
            }
            if (host.mode_set or host.mode_clear or host.core_reset_req or host.soc_reset_req) {
                if (self.drop_commands > 0) {
                    self.drop_commands -= 1;
                    continue;
                }
            }
            if (host.mode_set) self.mode = true;
            if (host.mode_clear) self.mode = false;
            if (host.core_reset_req) {
                self.core_resets += 1;
                self.softReset();
            }
            if (host.soc_reset_req) {
                self.soc_resets += 1;
                self.softReset();
                if (self.tap_resets_on_soc) self.rcp_selected = false;
            }
        }
    }

    fn reset(self: *FakeDevice) !void {
        self.tap_resets += 1;
    }

    fn irScan(self: *FakeDevice, value: u6) !void {
        self.ir_scans += 1;
        self.last_ir = value;
        self.rcp_selected = value == 0x18;
    }

    fn softReset(self: *FakeDevice) void {
        self.level = 0;
        self.board_at = self.board.len;
        self.reset_scans = self.reset_window;
        self.resets += 1;
    }
};

const TestChannel = Channel(*FakeDevice);

fn testChannel(fake: *FakeDevice, rx_buf: []u8) TestChannel {
    return .init(fake, rx_buf);
}

test "host words pack to the documented bits" {
    const word = (HostWord{ .valid = true, .data = 0xa5, .mode_set = true }).pack();
    try std.testing.expectEqual(@as(u32, 1 | 0xa5 << 1 | 1 << 9), word);
    try std.testing.expectEqual(@as(u32, 1 << 10), (HostWord{ .mode_clear = true }).pack());
    try std.testing.expectEqual(@as(u32, 1 << 11), (HostWord{ .core_reset_req = true }).pack());
    try std.testing.expectEqual(@as(u32, 1 << 12), (HostWord{ .soc_reset_req = true }).pack());
}

test "a device word unpacks every field and packs back to the same bits" {
    const raw: u32 = 0xc7a << 20 | 1 << 19 | 512 << 9 | 0x5a << 1 | 1;
    const word = try DeviceWord.unpack(raw);
    try std.testing.expect(word.valid);
    try std.testing.expectEqual(@as(u8, 0x5a), word.data);
    try std.testing.expectEqual(@as(u10, 512), word.free);
    try std.testing.expect(word.mode);
    try std.testing.expectEqual(raw, @as(u32, @bitCast(word)));
}

test "a word without the magic or with free above the depth is the wrong chain" {
    try std.testing.expectError(error.WrongChain, DeviceWord.unpack(0));
    try std.testing.expectError(error.WrongChain, DeviceWord.unpack(0xffff_ffff));
    try std.testing.expectError(error.WrongChain, DeviceWord.unpack(0xc7a << 20 | 513 << 9));
}

test "send delivers every byte in order through a slow board" {
    var fake: FakeDevice = .{ .drain = 37 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var bytes: [3000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7);
    try channel.send(&bytes);
    try std.testing.expectEqualSlices(u8, &bytes, fake.taken[0..fake.taken_len]);
}

test "send waits through the reset window where free reads 0" {
    var fake: FakeDevice = .{ .reset_scans = 5 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.send("RC hello");
    try std.testing.expectEqualStrings("RC hello", fake.taken[0..fake.taken_len]);
}

test "a long reset that refuses a byte in a batch is an error" {
    var fake: FakeDevice = .{ .reset_at_scan = 10, .reset_window = 2 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var bytes: [100]u8 = @splat(0x55);
    try std.testing.expectError(error.DeviceReset, channel.send(&bytes));
}

test "a short reset in a batch refuses no byte and the board keeps only the bytes after it" {
    var fake: FakeDevice = .{ .reset_at_scan = 10 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var bytes: [100]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    try channel.send(&bytes);
    try std.testing.expectEqual(@as(u32, 1), fake.resets);
    // Scan 0 was the first poll, so bytes 0 to 8 went into the FIFO the reset emptied.
    try std.testing.expectEqual(@as(u16, 91), fake.level);
}

test "one FIFO of send bytes goes in one round trip" {
    var fake: FakeDevice = .{};
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.poll(1);
    var bytes: [fifo_depth]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 3);
    const before = fake.round_trips;
    try channel.send(&bytes);
    try std.testing.expectEqual(before + 1, fake.round_trips);
    try std.testing.expectEqualSlices(u8, &bytes, fake.taken[0..fake.taken_len]);
}

test "recv drains one FIFO of board bytes in one round trip" {
    var board: [fifo_depth]u8 = undefined;
    for (&board, 0..) |*b, i| b.* = @truncate(i * 5);
    var fake: FakeDevice = .{ .board = &board };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var buf: [fifo_depth]u8 = undefined;
    const n = try channel.recv(&buf, 0);
    try std.testing.expectEqual(@as(usize, 1), fake.round_trips);
    try std.testing.expectEqualSlices(u8, &board, buf[0..n]);
}

test "board bytes popped during a send come out of recv" {
    var fake: FakeDevice = .{ .board = "board" };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var bytes: [100]u8 = @splat(0x11);
    try channel.send(&bytes);
    const scans_after_send = fake.scans;
    var buf: [16]u8 = undefined;
    const n = try channel.recv(&buf, 0);
    try std.testing.expectEqualStrings("board", buf[0..n]);
    try std.testing.expectEqual(scans_after_send, fake.scans);
}

test "recv with no board bytes returns 0 at the timeout" {
    var fake: FakeDevice = .{};
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try channel.recv(&buf, 0));
}

test "setMode sends again when the device drops the command" {
    var fake: FakeDevice = .{ .drop_commands = 3 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.setMode(true);
    try std.testing.expect(fake.mode);
    try channel.setMode(false);
    try std.testing.expect(!fake.mode);
}

test "setMode gives up after a bounded number of tries" {
    var fake: FakeDevice = .{ .drop_commands = 1000 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try std.testing.expectError(error.ModeNotSet, channel.setMode(true));
    try std.testing.expectEqual(@as(u32, 1000 - mode_attempts), fake.drop_commands);
}

fn expectResetDropsHeldBytes(core: bool) !void {
    var fake: FakeDevice = .{ .board = "abc" };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try channel.recv(&buf, 0));
    try std.testing.expectEqual(@as(u8, 'a'), buf[0]);
    if (core) try channel.resetCores() else try channel.resetSoc();
    try std.testing.expectEqual(@as(u32, @intFromBool(core)), fake.core_resets);
    try std.testing.expectEqual(@as(u32, @intFromBool(!core)), fake.soc_resets);
    try std.testing.expectEqual(@as(usize, 0), try channel.recv(&buf, 0));
    try channel.send("after");
    try std.testing.expectEqualStrings("after", fake.taken[0..fake.taken_len]);
}

test "resetCores sends one core pulse, drops the board bytes held and the next send still works" {
    try expectResetDropsHeldBytes(true);
}

test "resetSoc sends one SoC pulse, drops the board bytes held and the next send still works" {
    try expectResetDropsHeldBytes(false);
}

test "an ASIC SoC reset selects the RCP again and the next send works" {
    var fake: FakeDevice = .{ .tap_resets_on_soc = true };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    channel.reselect_ir = 0x18;
    try channel.resetSoc();
    try std.testing.expectEqual(@as(u32, 1), fake.tap_resets);
    try std.testing.expectEqual(@as(u32, 1), fake.ir_scans);
    try std.testing.expectEqual(@as(u6, 0x18), fake.last_ir);
    try channel.send("after");
    try std.testing.expectEqualStrings("after", fake.taken[0..fake.taken_len]);
}

test "a SoC reset on the ASIC TAP without a reselect loses the link" {
    var fake: FakeDevice = .{ .tap_resets_on_soc = true };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.resetSoc();
    try std.testing.expectError(error.WrongChain, channel.poll(1));
}

test "a core reset and a BSCANE2 SoC reset scan no IR" {
    var fake: FakeDevice = .{};
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.resetCores();
    try channel.resetSoc();
    try std.testing.expectEqual(@as(u32, 0), fake.tap_resets);
    try std.testing.expectEqual(@as(u32, 0), fake.ir_scans);
}

test "the mode bit survives both resets" {
    var fake: FakeDevice = .{};
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try channel.setMode(true);
    try channel.resetCores();
    try channel.resetSoc();
    try channel.poll(1);
    try std.testing.expect(channel.mode);
    try std.testing.expectEqual(@as(u32, 2), fake.resets);
}

test "a capture without the magic stops the link" {
    var fake: FakeDevice = .{ .magic = 0x123 };
    var rx_buf: [rx_capacity]u8 = undefined;
    var channel = testChannel(&fake, &rx_buf);
    try std.testing.expectError(error.WrongChain, channel.send("x"));
}

test {
    // The hardware paths have no test, so this makes the compiler check them.
    const usbdevfs = @import("usbdevfs.zig");
    std.testing.refAllDecls(Link);
    std.testing.refAllDecls(Channel(jtag.Tap));
    std.testing.refAllDecls(jtag.Tap);
    std.testing.refAllDecls(mpsse.Mpsse);
    std.testing.refAllDecls(usbdevfs);
    std.testing.refAllDecls(usbdevfs.Device);
}
