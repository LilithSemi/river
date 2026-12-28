//! River Control Protocol frame codec. Pure Zig, no allocation, no OS use.
//!
//! Frame, little endian: magic, type u8, seq u16, len u32, flags u8 (0 in v1),
//! payload, crc32 over everything before it.

const std = @import("std");
const assert = std.debug.assert;

pub const magic = [2]u8{ 0x52, 0x43 };
pub const header_len = 10;
pub const trailer_len = 4;
pub const max_payload: u32 = 64 * 1024 + 16;

const offset_type = 2;
const offset_seq = 3;
const offset_len = 5;
const offset_flags = 9;

comptime {
    assert(offset_flags + 1 == header_len);
}

pub const Type = enum(u8) {
    info = 1,
    blk_write = 2,
    blk_read = 3,
    blk_hash = 4,
    reboot = 5,
    net_up = 6,
    hello = 7,
    blk_stream = 8,
    blk_zero = 9,
    ok = 0x80,
    err = 0x81,
};

pub const ErrCode = enum(u16) {
    bad_request = 1,
    bad_length = 2,
    no_device = 3,
    io = 4,
    too_large = 5,
    out_of_range = 6,
    not_a_request = 7,
    no_link = 8,
    no_lease = 9,
    bad_token = 10,
    not_open = 11,
    _,
};

pub const ParseError = error{ Truncated, Invalid };

/// Writes one frame to `out` and returns its length.
pub fn encode(out: []u8, kind: Type, seq: u16, payload: []const u8) error{NoSpace}!usize {
    if (payload.len > max_payload) return error.NoSpace;
    const total = header_len + payload.len + trailer_len;
    if (out.len < total) return error.NoSpace;

    out[0..2].* = magic;
    out[offset_type] = @backingInt(kind);
    std.mem.writeInt(u16, out[offset_seq..][0..2], seq, .little);
    std.mem.writeInt(u32, out[offset_len..][0..4], @intCast(payload.len), .little);
    out[offset_flags] = 0;
    @memcpy(out[header_len..][0..payload.len], payload);

    const crc_at = header_len + payload.len;
    const crc = std.hash.Crc32.hash(out[0..crc_at]);
    std.mem.writeInt(u32, out[crc_at..][0..4], crc, .little);
    return total;
}

pub const Frame = struct {
    kind: Type,
    seq: u16,
    payload: []const u8,
};

pub const Decoder = struct {
    buf: [header_len + max_payload + trailer_len]u8 = undefined,
    len: usize = 0,
    delivered: bool = false,

    /// Drops any partial frame so the next byte starts a new one.
    pub fn reset(self: *Decoder) void {
        self.len = 0;
        self.delivered = false;
    }

    /// Takes one byte. Returns a frame when the byte completes a valid one.
    /// The payload points into the decoder and stays valid until the next call.
    pub fn feed(self: *Decoder, byte: u8) ?Frame {
        if (self.delivered) {
            self.len = 0;
            self.delivered = false;
        }
        assert(self.len < self.buf.len);
        self.buf[self.len] = byte;
        self.len += 1;

        while (true) {
            if (self.buf[0] != magic[0]) {
                self.dropToMagic();
                if (self.len == 0) return null;
                continue;
            }
            if (self.len >= 2 and self.buf[1] != magic[1]) {
                self.drop(1);
                continue;
            }
            if (self.len < header_len) return null;

            const kind = std.enums.fromInt(Type, self.buf[offset_type]);
            const payload_len = std.mem.readInt(u32, self.buf[offset_len..][0..4], .little);
            if (kind == null or payload_len > max_payload or self.buf[offset_flags] != 0) {
                self.drop(1);
                continue;
            }

            const crc_at = header_len + payload_len;
            if (self.len < crc_at + trailer_len) return null;

            const want = std.mem.readInt(u32, self.buf[crc_at..][0..4], .little);
            if (want != std.hash.Crc32.hash(self.buf[0..crc_at])) {
                self.drop(1);
                continue;
            }

            self.delivered = true;
            return .{
                .kind = kind.?,
                .seq = std.mem.readInt(u16, self.buf[offset_seq..][0..2], .little),
                .payload = self.buf[header_len..crc_at],
            };
        }
    }

    fn drop(self: *Decoder, count: usize) void {
        assert(count <= self.len);
        std.mem.copyForwards(u8, self.buf[0 .. self.len - count], self.buf[count..self.len]);
        self.len -= count;
    }

    fn dropToMagic(self: *Decoder) void {
        const next = std.mem.indexOfScalarPos(u8, self.buf[0..self.len], 1, magic[0]) orelse self.len;
        self.drop(next);
    }
};

fn checkLen(bytes: []const u8, min: usize) ParseError!void {
    if (bytes.len < min) return error.Truncated;
}

pub const BlkWrite = struct {
    dev: u8,
    lba: u64,
    data: []const u8,

    const fixed = 9;

    pub fn read(bytes: []const u8) ParseError!BlkWrite {
        try checkLen(bytes, fixed);
        return .{
            .dev = bytes[0],
            .lba = std.mem.readInt(u64, bytes[1..9], .little),
            .data = bytes[fixed..],
        };
    }

    /// `out` must hold `fixed + data.len` bytes.
    pub fn write(self: BlkWrite, out: []u8) usize {
        assert(out.len >= fixed + self.data.len);
        out[0] = self.dev;
        std.mem.writeInt(u64, out[1..9], self.lba, .little);
        @memcpy(out[fixed..][0..self.data.len], self.data);
        return fixed + self.data.len;
    }
};

/// Shared by BlkRead and BlkHash, which have the same layout.
fn DevRange(comptime Self: type) type {
    return struct {
        const size = 13;

        fn read(bytes: []const u8) ParseError!Self {
            try checkLen(bytes, size);
            if (bytes.len != size) return error.Invalid;
            return .{
                .dev = bytes[0],
                .lba = std.mem.readInt(u64, bytes[1..9], .little),
                .count = std.mem.readInt(u32, bytes[9..13], .little),
            };
        }

        fn write(self: Self, out: []u8) usize {
            assert(out.len >= size);
            out[0] = self.dev;
            std.mem.writeInt(u64, out[1..9], self.lba, .little);
            std.mem.writeInt(u32, out[9..13], self.count, .little);
            return size;
        }
    };
}

pub const BlkRead = struct {
    dev: u8,
    lba: u64,
    count: u32,

    const Impl = DevRange(BlkRead);

    pub fn read(bytes: []const u8) ParseError!BlkRead {
        return Impl.read(bytes);
    }

    /// `out` must hold 13 bytes.
    pub fn write(self: BlkRead, out: []u8) usize {
        return Impl.write(self, out);
    }
};

pub const BlkHash = struct {
    dev: u8,
    lba: u64,
    count: u32,

    const Impl = DevRange(BlkHash);

    pub fn read(bytes: []const u8) ParseError!BlkHash {
        return Impl.read(bytes);
    }

    /// `out` must hold 13 bytes.
    pub fn write(self: BlkHash, out: []u8) usize {
        return Impl.write(self, out);
    }
};

/// The block data of a BLK_STREAM follows the frame as raw bytes, after zero
/// pad bytes that put its first byte at a stream offset that is a multiple of
/// 4. The stream offset counts from the first byte of the connection.
pub const BlkStream = struct {
    dev: u8,
    lba: u64,
    count: u32,

    const Impl = DevRange(BlkStream);

    pub const block_len = 512;

    pub fn read(bytes: []const u8) ParseError!BlkStream {
        return Impl.read(bytes);
    }

    /// `out` must hold 13 bytes.
    pub fn write(self: BlkStream, out: []u8) usize {
        return Impl.write(self, out);
    }

    /// The pad bytes after a frame that ends at `stream_offset`.
    pub fn pad(stream_offset: u64) u2 {
        return @truncate(0 -% stream_offset);
    }

    /// The reply to a BLK_STREAM. Over the data as 64-bit little endian
    /// words, from zero: a = a + w, then b = b + a, both mod 2^64.
    pub const Sum = struct {
        a: u64 = 0,
        b: u64 = 0,

        pub const size = 16;

        /// `bytes.len` must be a multiple of 8.
        pub fn update(self: *Sum, bytes: []const u8) void {
            assert(bytes.len % 8 == 0);
            var at: usize = 0;
            while (at < bytes.len) : (at += 8) {
                self.a +%= std.mem.readInt(u64, bytes[at..][0..8], .little);
                self.b +%= self.a;
            }
        }

        pub fn read(bytes: []const u8) ParseError!Sum {
            try checkLen(bytes, size);
            if (bytes.len != size) return error.Invalid;
            return .{
                .a = std.mem.readInt(u64, bytes[0..8], .little),
                .b = std.mem.readInt(u64, bytes[8..16], .little),
            };
        }

        /// `out` must hold 16 bytes.
        pub fn write(self: Sum, out: []u8) usize {
            assert(out.len >= size);
            std.mem.writeInt(u64, out[0..8], self.a, .little);
            std.mem.writeInt(u64, out[8..16], self.b, .little);
            return size;
        }
    };
};

/// Writes `count` zero blocks from `lba`.
pub const BlkZero = struct {
    dev: u8,
    lba: u64,
    count: u32,

    const Impl = DevRange(BlkZero);

    pub fn read(bytes: []const u8) ParseError!BlkZero {
        return Impl.read(bytes);
    }

    /// `out` must hold 13 bytes.
    pub fn write(self: BlkZero, out: []u8) usize {
        return Impl.write(self, out);
    }
};

pub const Reboot = struct {
    mode: Mode,

    pub const Mode = enum(u8) {
        normal = 0,
        stay_rcp = 1,
        /// The board leaves RCP and starts its shell with no reset.
        shell = 2,
    };

    pub fn read(bytes: []const u8) ParseError!Reboot {
        try checkLen(bytes, 1);
        if (bytes.len != 1) return error.Invalid;
        const mode = std.enums.fromInt(Mode, bytes[0]) orelse return error.Invalid;
        return .{ .mode = mode };
    }

    /// `out` must hold 1 byte.
    pub fn write(self: Reboot, out: []u8) usize {
        assert(out.len >= 1);
        out[0] = @backingInt(self.mode);
        return 1;
    }
};

pub const token_len = 16;

pub const NetUp = struct {
    mode: Mode,
    ip: u32,
    prefix: u8,
    gw: u32,
    /// The host makes the session token, because the board has no source of
    /// random bits. An all-zero token is not valid.
    token: [token_len]u8,

    pub const Mode = enum(u8) { dhcp = 0, static = 1 };

    pub const size = 10 + token_len;

    pub fn read(bytes: []const u8) ParseError!NetUp {
        try checkLen(bytes, size);
        if (bytes.len != size or bytes[5] > 32) return error.Invalid;
        const mode = std.enums.fromInt(Mode, bytes[0]) orelse return error.Invalid;
        const token = bytes[10..size].*;
        if (std.mem.allEqual(u8, &token, 0)) return error.Invalid;
        return .{
            .mode = mode,
            .ip = std.mem.readInt(u32, bytes[1..5], .little),
            .prefix = bytes[5],
            .gw = std.mem.readInt(u32, bytes[6..10], .little),
            .token = token,
        };
    }

    /// `out` must hold `size` bytes.
    pub fn write(self: NetUp, out: []u8) usize {
        assert(out.len >= size);
        assert(self.prefix <= 32);
        assert(!std.mem.allEqual(u8, &self.token, 0));
        out[0] = @backingInt(self.mode);
        std.mem.writeInt(u32, out[1..5], self.ip, .little);
        out[5] = self.prefix;
        std.mem.writeInt(u32, out[6..10], self.gw, .little);
        out[10..size].* = self.token;
        return size;
    }
};

/// The OK reply to NET_UP.
pub const NetUpReply = struct {
    ip: u32,
    prefix: u8,
    gw: u32,
    port: u16,
    token: [token_len]u8,

    pub const size = 11 + token_len;

    pub fn read(bytes: []const u8) ParseError!NetUpReply {
        try checkLen(bytes, size);
        if (bytes.len != size or bytes[4] > 32) return error.Invalid;
        return .{
            .ip = std.mem.readInt(u32, bytes[0..4], .little),
            .prefix = bytes[4],
            .gw = std.mem.readInt(u32, bytes[5..9], .little),
            .port = std.mem.readInt(u16, bytes[9..11], .little),
            .token = bytes[11..size].*,
        };
    }

    /// `out` must hold `size` bytes.
    pub fn write(self: NetUpReply, out: []u8) usize {
        assert(out.len >= size);
        assert(self.prefix <= 32);
        std.mem.writeInt(u32, out[0..4], self.ip, .little);
        out[4] = self.prefix;
        std.mem.writeInt(u32, out[5..9], self.gw, .little);
        std.mem.writeInt(u16, out[9..11], self.port, .little);
        out[11..size].* = self.token;
        return size;
    }
};

pub const Hello = struct {
    token: [token_len]u8,

    pub fn read(bytes: []const u8) ParseError!Hello {
        try checkLen(bytes, token_len);
        if (bytes.len != token_len) return error.Invalid;
        return .{ .token = bytes[0..token_len].* };
    }

    /// `out` must hold 16 bytes.
    pub fn write(self: Hello, out: []u8) usize {
        assert(out.len >= token_len);
        out[0..token_len].* = self.token;
        return token_len;
    }
};

pub const Err = struct {
    code: u16,
    lba: u64,
    msg: []const u8,

    const fixed = 10;

    pub fn read(bytes: []const u8) ParseError!Err {
        try checkLen(bytes, fixed);
        return .{
            .code = std.mem.readInt(u16, bytes[0..2], .little),
            .lba = std.mem.readInt(u64, bytes[2..10], .little),
            .msg = bytes[fixed..],
        };
    }

    /// `out` must hold `10 + msg.len` bytes.
    pub fn write(self: Err, out: []u8) usize {
        assert(out.len >= fixed + self.msg.len);
        std.mem.writeInt(u16, out[0..2], self.code, .little);
        std.mem.writeInt(u64, out[2..10], self.lba, .little);
        @memcpy(out[fixed..][0..self.msg.len], self.msg);
        return fixed + self.msg.len;
    }
};

/// The INFO reply: the status page at MMIO 0x100 and the genip constants at
/// 0x200, packed without the gaps between them.
pub const Info = struct {
    stage: u32,
    mem_size: u64,
    mode: u32,
    soc_name: [32]u8,
    core_type: u8,
    hart_count: u8,
    transports: u32,

    pub const size = 54;

    pub fn read(bytes: []const u8) ParseError!Info {
        try checkLen(bytes, size);
        if (bytes.len != size) return error.Invalid;
        return .{
            .stage = std.mem.readInt(u32, bytes[0..4], .little),
            .mem_size = std.mem.readInt(u64, bytes[4..12], .little),
            .mode = std.mem.readInt(u32, bytes[12..16], .little),
            .soc_name = bytes[16..48].*,
            .core_type = bytes[48],
            .hart_count = bytes[49],
            .transports = std.mem.readInt(u32, bytes[50..54], .little),
        };
    }

    /// `out` must hold `size` bytes.
    pub fn write(self: Info, out: []u8) usize {
        assert(out.len >= size);
        std.mem.writeInt(u32, out[0..4], self.stage, .little);
        std.mem.writeInt(u64, out[4..12], self.mem_size, .little);
        std.mem.writeInt(u32, out[12..16], self.mode, .little);
        out[16..48].* = self.soc_name;
        out[48] = self.core_type;
        out[49] = self.hart_count;
        std.mem.writeInt(u32, out[50..54], self.transports, .little);
        return size;
    }
};

const testing = std.testing;

fn feedAll(dec: *Decoder, bytes: []const u8) ?Frame {
    var last: ?Frame = null;
    for (bytes) |byte| {
        if (dec.feed(byte)) |frame| last = frame;
    }
    return last;
}

test "encode then feed gives the same kind, seq and payload" {
    var dec: Decoder = .{};
    var out: [64]u8 = undefined;
    const payload = "hello rcp";
    const n = try encode(&out, .blk_hash, 0xBEEF, payload);
    try testing.expectEqual(header_len + payload.len + trailer_len, n);

    const frame = feedAll(&dec, out[0..n]).?;
    try testing.expectEqual(Type.blk_hash, frame.kind);
    try testing.expectEqual(@as(u16, 0xBEEF), frame.seq);
    try testing.expectEqualSlices(u8, payload, frame.payload);
}

test "an empty payload round trips" {
    var dec: Decoder = .{};
    var out: [header_len + trailer_len]u8 = undefined;
    const n = try encode(&out, .info, 1, "");
    const frame = feedAll(&dec, out[0..n]).?;
    try testing.expectEqual(Type.info, frame.kind);
    try testing.expectEqual(@as(usize, 0), frame.payload.len);
}

test "the wire bytes are little endian with the magic first" {
    var out: [header_len + trailer_len]u8 = undefined;
    _ = try encode(&out, .ok, 0x0102, "");
    try testing.expectEqualSlices(u8, &.{ 0x52, 0x43, 0x80, 0x02, 0x01, 0, 0, 0, 0, 0 }, out[0..header_len]);
}

test "a flipped payload bit gives no frame and the next frame decodes" {
    var dec: Decoder = .{};
    var bad: [64]u8 = undefined;
    var good: [64]u8 = undefined;
    const bad_len = try encode(&bad, .blk_read, 1, "payload");
    bad[header_len + 2] ^= 0x10;
    const good_len = try encode(&good, .blk_read, 2, "payload");

    try testing.expect(feedAll(&dec, bad[0..bad_len]) == null);
    const frame = feedAll(&dec, good[0..good_len]).?;
    try testing.expectEqual(@as(u16, 2), frame.seq);
}

test "a frame hidden inside a corrupt frame still decodes" {
    var dec: Decoder = .{};
    var inner: [64]u8 = undefined;
    const inner_len = try encode(&inner, .ok, 7, "in");
    var outer: [128]u8 = undefined;
    const outer_len = try encode(&outer, .blk_write, 3, inner[0..inner_len]);
    outer[outer_len - 1] ^= 1;
    const frame = feedAll(&dec, outer[0..outer_len]).?;
    try testing.expectEqual(@as(u16, 7), frame.seq);
}

test "garbage before a frame is skipped" {
    var dec: Decoder = .{};
    var out: [64]u8 = undefined;
    const n = try encode(&out, .reboot, 9, "\x01");
    const garbage = [_]u8{ 0x00, 0x52, 0x52, 0x43, 0xFF, 0x52, 0x13, 0x37 };
    try testing.expect(feedAll(&dec, &garbage) == null);
    const frame = feedAll(&dec, out[0..n]).?;
    try testing.expectEqual(Type.reboot, frame.kind);
    try testing.expectEqual(@as(u16, 9), frame.seq);
}

test "an unknown type and an oversize length are rejected, then the decoder resyncs" {
    var dec: Decoder = .{};
    var good: [64]u8 = undefined;
    const n = try encode(&good, .ok, 5, "x");

    var bad_type = good;
    bad_type[2] = 0x7F;
    try testing.expect(feedAll(&dec, bad_type[0..n]) == null);

    var bad_len = good;
    std.mem.writeInt(u32, bad_len[5..9], max_payload + 1, .little);
    try testing.expect(feedAll(&dec, bad_len[0..n]) == null);

    try testing.expectEqual(@as(u16, 5), feedAll(&dec, good[0..n]).?.seq);
}

test "a nonzero flags byte is rejected" {
    var dec: Decoder = .{};
    var out: [64]u8 = undefined;
    const n = try encode(&out, .ok, 1, "");
    out[9] = 1;
    try testing.expect(feedAll(&dec, out[0..n]) == null);
}

test "back to back frames each decode" {
    var dec: Decoder = .{};
    var out: [128]u8 = undefined;
    const a = try encode(&out, .ok, 1, "aa");
    const b = try encode(out[a..], .err, 2, "bbb");
    var seen: [2]u16 = undefined;
    var count: usize = 0;
    for (out[0 .. a + b]) |byte| {
        if (dec.feed(byte)) |frame| {
            seen[count] = frame.seq;
            count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, &seen);
}

test "a payload over max_payload returns NoSpace" {
    const big = try testing.allocator.alloc(u8, max_payload + 1);
    defer testing.allocator.free(big);
    const out = try testing.allocator.alloc(u8, max_payload + 64);
    defer testing.allocator.free(out);
    try testing.expectError(error.NoSpace, encode(out, .blk_write, 1, big));
}

test "an output buffer that is too small returns NoSpace" {
    var out: [header_len + trailer_len + 2]u8 = undefined;
    try testing.expectError(error.NoSpace, encode(&out, .ok, 1, "abc"));
}

test "a payload of exactly max_payload round trips" {
    const payload = try testing.allocator.alloc(u8, max_payload);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i *% 7);
    const out = try testing.allocator.alloc(u8, header_len + max_payload + trailer_len);
    defer testing.allocator.free(out);
    const dec = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(dec);
    dec.* = .{};

    const n = try encode(out, .blk_write, 0xFFFF, payload);
    const frame = feedAll(dec, out[0..n]).?;
    try testing.expectEqualSlices(u8, payload, frame.payload);
}

test "BlkWrite round trips" {
    var out: [32]u8 = undefined;
    const n = (BlkWrite{ .dev = 3, .lba = 0x1122334455667788, .data = "abcd" }).write(&out);
    const got = try BlkWrite.read(out[0..n]);
    try testing.expectEqual(@as(u8, 3), got.dev);
    try testing.expectEqual(@as(u64, 0x1122334455667788), got.lba);
    try testing.expectEqualSlices(u8, "abcd", got.data);
    try testing.expectError(error.Truncated, BlkWrite.read(out[0..8]));
}

test "BlkRead and BlkHash round trip and reject a wrong length" {
    var out: [16]u8 = undefined;
    const n = (BlkRead{ .dev = 1, .lba = 99, .count = 128 }).write(&out);
    try testing.expectEqual(@as(usize, 13), n);
    const read = try BlkRead.read(out[0..n]);
    try testing.expectEqual(BlkRead{ .dev = 1, .lba = 99, .count = 128 }, read);
    try testing.expectError(error.Truncated, BlkRead.read(out[0..12]));
    try testing.expectError(error.Invalid, BlkRead.read(out[0..14]));

    const m = (BlkHash{ .dev = 2, .lba = 1 << 40, .count = 7 }).write(&out);
    const hash = try BlkHash.read(out[0..m]);
    try testing.expectEqual(BlkHash{ .dev = 2, .lba = 1 << 40, .count = 7 }, hash);
}

test "Reboot round trips and rejects a bad flag" {
    var out: [1]u8 = undefined;
    inline for (.{ Reboot.Mode.normal, Reboot.Mode.stay_rcp, Reboot.Mode.shell }) |mode| {
        _ = (Reboot{ .mode = mode }).write(&out);
        try testing.expectEqual(mode, (try Reboot.read(&out)).mode);
    }
    try testing.expectEqual(@as(u8, 2), out[0]);
    try testing.expectError(error.Invalid, Reboot.read(&.{3}));
    try testing.expectError(error.Truncated, Reboot.read(&.{}));
}

test "Err round trips with and without a message" {
    var out: [64]u8 = undefined;
    const n = (Err{ .code = 2, .lba = 0xABCDEF, .msg = "bad size" }).write(&out);
    const got = try Err.read(out[0..n]);
    try testing.expectEqual(@as(u16, 2), got.code);
    try testing.expectEqual(@as(u64, 0xABCDEF), got.lba);
    try testing.expectEqualSlices(u8, "bad size", got.msg);

    const empty = try Err.read(out[0..(Err{ .code = 1, .lba = 0, .msg = "" }).write(&out)]);
    try testing.expectEqual(@as(usize, 0), empty.msg.len);
    try testing.expectError(error.Truncated, Err.read(out[0..9]));
}

test "Info round trips" {
    var name = std.mem.zeroes([32]u8);
    @memcpy(name[0..12], "Estuary V1\x00\x00");
    const info: Info = .{
        .stage = 3,
        .mem_size = 1 << 30,
        .mode = 1,
        .soc_name = name,
        .core_type = 1,
        .hart_count = 2,
        .transports = 1,
    };
    var out: [Info.size]u8 = undefined;
    try testing.expectEqual(@as(usize, Info.size), info.write(&out));
    try testing.expectEqual(info, try Info.read(&out));
    try testing.expectError(error.Truncated, Info.read(out[0 .. Info.size - 1]));
}

test "a payload struct travels inside a frame" {
    var payload: [32]u8 = undefined;
    const pn = (BlkRead{ .dev = 0, .lba = 2048, .count = 16 }).write(&payload);
    var out: [64]u8 = undefined;
    const n = try encode(&out, .blk_read, 4, payload[0..pn]);

    var dec: Decoder = .{};
    const frame = feedAll(&dec, out[0..n]).?;
    const req = try BlkRead.read(frame.payload);
    try testing.expectEqual(@as(u64, 2048), req.lba);
}

test "reset drops a partial frame so the next frame decodes" {
    var dec: Decoder = .{};
    var out: [64]u8 = undefined;
    const n = try encode(&out, .ok, 6, "abc");
    try testing.expect(feedAll(&dec, out[0 .. n - 3]) == null);
    dec.reset();
    try testing.expectEqual(@as(usize, 0), dec.len);
    try testing.expectEqual(@as(u16, 6), feedAll(&dec, out[0..n]).?.seq);
}

test "NetUp round trips and rejects a bad mode, prefix or token" {
    const up: NetUp = .{
        .mode = .static,
        .ip = 0xC0A80132,
        .prefix = 24,
        .gw = 0xC0A80101,
        .token = .{ 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef },
    };
    var out: [NetUp.size]u8 = undefined;
    try testing.expectEqual(@as(usize, NetUp.size), up.write(&out));
    try testing.expectEqual(up, try NetUp.read(&out));

    var bad = out;
    bad[0] = 2;
    try testing.expectError(error.Invalid, NetUp.read(&bad));
    bad = out;
    bad[5] = 33;
    try testing.expectError(error.Invalid, NetUp.read(&bad));
    bad = out;
    @memset(bad[10..], 0);
    try testing.expectError(error.Invalid, NetUp.read(&bad));
    try testing.expectError(error.Truncated, NetUp.read(out[0 .. NetUp.size - 1]));
}

test "NetUpReply and Hello round trip with the same token" {
    const token: [token_len]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const reply: NetUpReply = .{ .ip = 0xC0A801C0, .prefix = 24, .gw = 0xC0A80101, .port = 7700, .token = token };
    var out: [NetUpReply.size]u8 = undefined;
    try testing.expectEqual(@as(usize, NetUpReply.size), reply.write(&out));
    const got = try NetUpReply.read(&out);
    try testing.expectEqual(reply, got);

    var hello: [token_len]u8 = undefined;
    _ = (Hello{ .token = got.token }).write(&hello);
    try testing.expectEqualSlices(u8, &token, &(try Hello.read(&hello)).token);
    try testing.expectError(error.Truncated, Hello.read(hello[0 .. token_len - 1]));
}

test "BlkStream pad puts the data on a 4-byte stream offset" {
    for (0..9) |end| {
        const offset: u64 = end;
        try testing.expectEqual(@as(u64, 0), (offset + BlkStream.pad(offset)) % 4);
    }
    try testing.expectEqual(@as(u2, 1), BlkStream.pad(header_len + 13 + trailer_len));
}

test "ErrCode values match the board" {
    try testing.expectEqual(@as(u16, 8), @backingInt(ErrCode.no_link));
    try testing.expectEqual(@as(u16, 11), @backingInt(ErrCode.not_open));
}

test {
    _ = @import("proto_vectors.zig");
}

test "BlkStream.Sum adds 64-bit words into a, and each a into b" {
    var sum: BlkStream.Sum = .{};
    var bytes: [24]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], 1, .little);
    std.mem.writeInt(u64, bytes[8..16], 2, .little);
    std.mem.writeInt(u64, bytes[16..24], std.math.maxInt(u64), .little);
    sum.update(&bytes);
    try testing.expectEqual(@as(u64, 2), sum.a);
    try testing.expectEqual(@as(u64, 6), sum.b);

    var out: [BlkStream.Sum.size]u8 = undefined;
    _ = sum.write(&out);
    try testing.expectEqual(sum, try BlkStream.Sum.read(&out));
    try testing.expectError(error.Truncated, BlkStream.Sum.read(out[0..15]));
}

test "BlkZero round trips" {
    const req: BlkZero = .{ .dev = 1, .lba = 0x800000, .count = 0x20000 };
    var out: [13]u8 = undefined;
    const len = req.write(&out);
    try testing.expectEqual(req, try BlkZero.read(out[0..len]));
}
