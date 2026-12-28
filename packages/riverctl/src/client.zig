//! Request and reply over an RCP byte link. One request is in flight, and a
//! reply is matched by its seq. `L` is a link with the methods of
//! `link.Link`: send, recv, setMode and resetSoc.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const proto = @import("rcp_proto");

pub const sector_size = 512;
pub const chunk_size = 64 * 1024;
/// An all-zero run of this size goes as BLK_ZERO.
pub const zero_unit = 4096;
// The largest runs in one request, so the progress lines come often.
const stream_run_max = 4 * 1024 * 1024;
const zero_run_max = 64 * 1024 * 1024;
pub const info_timeout_ms = 5000;
const block_base_ms = 10_000;
// Floor rates in bytes for each second.
const write_rate = 4_000;
const read_rate = 200_000;
const poll_ms = 50;
// The board waits up to 10 s for a DHCP answer.
const net_up_timeout_ms = 15_000;

comptime {
    assert(chunk_size % sector_size == 0);
    assert(zero_unit % sector_size == 0);
    assert(stream_run_max % zero_unit == 0 and zero_run_max % zero_unit == 0);
    assert(zero_run_max / sector_size <= std.math.maxInt(u32));
    assert(9 + chunk_size <= proto.max_payload);
}

/// How long to wait for a reply, and how many times to send the request.
pub const Policy = struct {
    timeout_ms: u32,
    attempts: u8,
};

/// A write may be sent again, because a write to the same sectors gives the
/// same disk. A hash is not sent again, because a second send queues a
/// second hash of the whole range.
pub fn policyFor(kind: proto.Type, payload: []const u8) Policy {
    const write_fixed = 9;
    const range_count_at = 9;
    switch (kind) {
        .blk_write => {
            const len: u64 = payload.len -| write_fixed;
            return .{ .timeout_ms = clampMs(block_base_ms + len * 1000 / write_rate), .attempts = 2 };
        },
        .blk_read, .blk_hash, .blk_stream, .blk_zero => {
            // The raw data of a stream cannot go again with its frame.
            const attempts: u8 = if (kind == .blk_read or kind == .blk_zero) 2 else 1;
            if (payload.len < range_count_at + 4) return .{ .timeout_ms = block_base_ms, .attempts = attempts };
            const count = std.mem.readInt(u32, payload[range_count_at..][0..4], .little);
            const bytes: u64 = @as(u64, count) * sector_size;
            const rate: u64 = if (kind == .blk_stream or kind == .blk_zero) write_rate else read_rate;
            return .{ .timeout_ms = clampMs(block_base_ms + bytes * 1000 / rate), .attempts = attempts };
        },
        // A second send would start the network again.
        .net_up => return .{ .timeout_ms = net_up_timeout_ms, .attempts = 1 },
        else => return .{ .timeout_ms = info_timeout_ms, .attempts = 2 },
    }
}

fn clampMs(ms: u64) u32 {
    return @intCast(@min(ms, std.math.maxInt(u32)));
}

pub const FlashOptions = struct {
    /// Send data as BLK_STREAM and zero runs as BLK_ZERO. Only a TCP link
    /// takes them.
    stream: bool = false,
    /// Read the range back as a SHA-256 after the writes.
    verify: bool = false,
};

/// The `zero_unit` bytes from `at`, fewer at the end of `image`.
fn unitAt(image: []const u8, at: usize) []const u8 {
    return image[at..][0..@min(zero_unit, image.len - at)];
}

fn isZero(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}

pub const Error = error{
    Timeout,
    /// The board answered with an err frame. See `Client.remote`.
    Remote,
    BadReply,
    HashMismatch,
    /// The sum in a BLK_STREAM reply is not the sum of the data sent.
    SumMismatch,
    ImageTooLarge,
};

fn monotonicMs() u64 {
    var ts: linux.timespec = undefined;
    // CLOCK_MONOTONIC does not fail on Linux.
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn Client(comptime L: type) type {
    return struct {
        const Self = @This();

        alloc: std.mem.Allocator,
        link: *L,
        decoder: *proto.Decoder,
        tx: []u8,
        seq: u16 = 0,
        /// Multiplies every reply timeout, for slow boards.
        timeout_scale: f64 = 1,
        /// The last err frame. `msg` points into `remote_msg`.
        remote: proto.Err = .{ .code = 0, .lba = 0, .msg = "" },
        remote_msg: [128]u8 = undefined,

        pub fn init(alloc: std.mem.Allocator, link: *L) !Self {
            const decoder = try alloc.create(proto.Decoder);
            errdefer alloc.destroy(decoder);
            decoder.* = .{};
            const tx = try alloc.alloc(u8, proto.header_len + proto.max_payload + proto.trailer_len);
            return .{ .alloc = alloc, .link = link, .decoder = decoder, .tx = tx };
        }

        pub fn deinit(self: *Self) void {
            self.alloc.free(self.tx);
            self.alloc.destroy(self.decoder);
            self.* = undefined;
        }

        /// Sends one request and returns the first ok frame with the same seq.
        /// The frame payload stays valid until the next call. `policyFor` gives
        /// the wait and the sends. A resend keeps the seq, so a late reply to an
        /// earlier send answers it.
        pub fn request(self: *Self, kind: proto.Type, payload: []const u8) !proto.Frame {
            self.seq +%= 1;
            const len = try proto.encode(self.tx, kind, self.seq, payload);
            const policy = policyFor(kind, payload);
            const timeout_ms = self.scaled(policy.timeout_ms);
            for (0..policy.attempts) |_| {
                try self.link.send(self.tx[0..len]);
                const frame = (try self.await(self.seq, timeout_ms)) orelse continue;
                if (frame.kind == .err) return self.fail(frame.payload);
                if (frame.kind != .ok) return error.BadReply;
                return frame;
            }
            return error.Timeout;
        }

        fn scaled(self: *const Self, timeout_ms: u32) u32 {
            const ms = @as(f64, @floatFromInt(timeout_ms)) * self.timeout_scale;
            return @intFromFloat(@max(1, @min(ms, 4e9)));
        }

        /// Sends BLK_STREAM, its pad and `data` as raw bytes, then checks the
        /// sum in the reply. A partial last sector is sent with zeros after it.
        fn blkStream(self: *Self, dev: u8, lba: u64, data: []const u8) !void {
            if (comptime !@hasDecl(L, "sendStream")) return error.StreamNeedsTcp;
            assert(data.len > 0);
            const whole = data.len / sector_size * sector_size;
            var tail: [sector_size]u8 = @splat(0);
            @memcpy(tail[0 .. data.len - whole], data[whole..]);
            const count = std.math.cast(u32, std.math.divCeil(usize, data.len, sector_size) catch unreachable) orelse
                return error.ImageTooLarge;

            var sum: proto.BlkStream.Sum = .{};
            sum.update(data[0..whole]);
            if (whole < data.len) sum.update(&tail);

            var req: [13]u8 = undefined;
            _ = (proto.BlkStream{ .dev = dev, .lba = lba, .count = count }).write(&req);
            self.seq +%= 1;
            const len = try proto.encode(self.tx, .blk_stream, self.seq, &req);
            const pad = proto.BlkStream.pad(self.link.streamOffset() + len);
            @memset(self.tx[len..][0..pad], 0);
            try self.link.sendStream(self.tx[0 .. len + pad]);
            try self.link.sendStream(data[0..whole]);
            if (whole < data.len) try self.link.sendStream(&tail);

            const timeout_ms = self.scaled(policyFor(.blk_stream, &req).timeout_ms);
            const frame = (try self.await(self.seq, timeout_ms)) orelse return error.Timeout;
            if (frame.kind == .err) return self.fail(frame.payload);
            if (frame.kind != .ok) return error.BadReply;
            const got = proto.BlkStream.Sum.read(frame.payload) catch return error.BadReply;
            if (got.a != sum.a or got.b != sum.b) return error.SumMismatch;
        }

        fn blkZero(self: *Self, dev: u8, lba: u64, count: u32) !void {
            var req: [13]u8 = undefined;
            _ = (proto.BlkZero{ .dev = dev, .lba = lba, .count = count }).write(&req);
            _ = try self.request(.blk_zero, &req);
        }

        fn await(self: *Self, seq: u16, timeout_ms: u32) !?proto.Frame {
            const deadline = monotonicMs() + timeout_ms;
            var buf: [256]u8 = undefined;
            while (true) {
                const count = try self.link.recv(&buf, poll_ms);
                for (buf[0..count]) |byte| {
                    const frame = self.decoder.feed(byte) orelse continue;
                    // A late reply to an earlier request has an older seq.
                    if (frame.seq == seq) return frame;
                }
                if (monotonicMs() >= deadline) return null;
            }
        }

        fn fail(self: *Self, payload: []const u8) error{ Remote, BadReply } {
            const err = proto.Err.read(payload) catch return error.BadReply;
            const len = @min(err.msg.len, self.remote_msg.len);
            @memcpy(self.remote_msg[0..len], err.msg[0..len]);
            self.remote = .{ .code = err.code, .lba = err.lba, .msg = self.remote_msg[0..len] };
            return error.Remote;
        }

        pub fn info(self: *Self) !proto.Info {
            const frame = try self.request(.info, "");
            return proto.Info.read(frame.payload) catch error.BadReply;
        }

        pub fn netUp(self: *Self, up: proto.NetUp) !proto.NetUpReply {
            var payload: [proto.NetUp.size]u8 = undefined;
            const len = up.write(&payload);
            const frame = try self.request(.net_up, payload[0..len]);
            return proto.NetUpReply.read(frame.payload) catch error.BadReply;
        }

        /// Writes `image` to block device `dev` from sector `lba`. The last
        /// sector is padded with zeros. With `verify`, the board then hashes
        /// the whole range and the hash must equal the local SHA-256.
        pub fn flashBlk(
            self: *Self,
            dev: u8,
            lba: u64,
            image: []const u8,
            options: FlashOptions,
            progress: *std.Io.Writer,
        ) !void {
            assert(image.len > 0);
            const sectors = std.math.divCeil(usize, image.len, sector_size) catch unreachable;
            const count = std.math.cast(u32, sectors) orelse return error.ImageTooLarge;

            if (options.stream) {
                try self.writeRuns(dev, lba, image, progress);
            } else {
                try self.writeChunks(dev, lba, image, progress);
            }
            if (!options.verify) return;

            var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
            sha.update(image);
            const zeros: [sector_size]u8 = @splat(0);
            sha.update(zeros[0 .. sectors * sector_size - image.len]);
            var hash_req: [13]u8 = undefined;
            _ = (proto.BlkHash{ .dev = dev, .lba = lba, .count = count }).write(&hash_req);
            const frame = try self.request(.blk_hash, &hash_req);
            const want = sha.finalResult();
            if (frame.payload.len != want.len) return error.BadReply;
            if (!std.mem.eql(u8, frame.payload, &want)) {
                try progress.print("hash mismatch\n  local {x}\n  board {x}\n", .{ &want, frame.payload });
                try progress.flush();
                return error.HashMismatch;
            }
            try progress.print("hash {x} matches\n", .{&want});
            try progress.flush();
        }

        fn writeChunks(self: *Self, dev: u8, lba: u64, image: []const u8, progress: *std.Io.Writer) !void {
            const chunk = try self.alloc.alloc(u8, chunk_size);
            defer self.alloc.free(chunk);
            const payload = try self.alloc.alloc(u8, 9 + chunk_size);
            defer self.alloc.free(payload);

            var done: usize = 0;
            while (done < image.len) {
                const take = @min(image.len - done, chunk_size);
                const padded = std.mem.alignForward(usize, take, sector_size);
                @memcpy(chunk[0..take], image[done..][0..take]);
                @memset(chunk[take..padded], 0);

                const at = lba + done / sector_size;
                const len = (proto.BlkWrite{ .dev = dev, .lba = at, .data = chunk[0..padded] }).write(payload);
                _ = try self.request(.blk_write, payload[0..len]);

                done += take;
                try progress.print("written {d} of {d} KiB\n", .{ done / 1024, image.len / 1024 });
                try progress.flush();
            }
        }

        /// Each all-zero `zero_unit` run goes as BLK_ZERO and each other
        /// run as BLK_STREAM, so every sector gets written.
        fn writeRuns(self: *Self, dev: u8, lba: u64, image: []const u8, progress: *std.Io.Writer) !void {
            var done: usize = 0;
            while (done < image.len) {
                const zero = isZero(unitAt(image, done));
                const max: usize = if (zero) zero_run_max else stream_run_max;
                var end = done;
                while (end < image.len and end - done < max) {
                    const unit = unitAt(image, end);
                    if (isZero(unit) != zero) break;
                    end += unit.len;
                }

                const at = lba + done / sector_size;
                if (zero) {
                    const count: u32 = @intCast(std.math.divCeil(usize, end - done, sector_size) catch unreachable);
                    try self.blkZero(dev, at, count);
                } else {
                    try self.blkStream(dev, at, image[done..end]);
                }

                done = end;
                try progress.print("written {d} of {d} KiB\n", .{ done / 1024, image.len / 1024 });
                try progress.flush();
            }
        }

        /// Sets the mode request for the next boot, then resets the whole
        /// SoC. The board does not answer, so no frame is sent.
        pub fn reboot(self: *Self, stay_rcp: bool) !void {
            try self.link.setMode(stay_rcp);
            try self.link.resetSoc();
            // The reset drops the link bytes, so a partial frame is stale.
            self.decoder.reset();
        }
    };
}

fn coreName(core_type: u8) []const u8 {
    return switch (core_type) {
        1 => "RC1.f",
        2 => "RC1.ma",
        else => "unknown core",
    };
}

pub const Transport = enum { jtag, ethernet };

/// Prints the `riverctl info` text. `current` is the transport in use.
pub fn writeInfo(writer: *std.Io.Writer, info: proto.Info, current: Transport) !void {
    try writer.print("SoC: {s}\n", .{std.mem.sliceTo(&info.soc_name, 0)});
    if (info.mem_size == 0) {
        try writer.writeAll("Memory: unknown\n");
    } else {
        const mib = info.mem_size >> 20;
        if (mib >= 1024 and mib % 1024 == 0) {
            try writer.print("Memory: {d}GB\n", .{mib >> 10});
        } else {
            try writer.print("Memory: {d}MB\n", .{mib});
        }
    }
    try writer.print("Cores: {d} {s}\n", .{ info.hart_count, coreName(info.core_type) });
    try writer.writeAll("RCP transports:\n");
    // The link in use is listed, whatever the board lists.
    try writer.print("  - JTAG{s}\n", .{if (current == .jtag) " (current)" else ""});
    if (info.transports & 2 != 0 or current == .ethernet) {
        try writer.print("  - Ethernet{s}\n", .{if (current == .ethernet) " (current)" else ""});
    }
}

const testing = std.testing;

const FakeLink = struct {
    alloc: std.mem.Allocator,
    decoder: *proto.Decoder,
    out: [1024]u8 = undefined,
    out_len: usize = 0,
    out_pos: usize = 0,
    disk: []u8,
    // Fault knobs.
    drop_replies: u32 = 0,
    stray_first: bool = false,
    silent: bool = false,
    // Requests after which the board stops answering.
    silent_after: ?u32 = null,
    corrupt_hash: bool = false,
    corrupt_sum: bool = false,
    // What the board saw.
    requests: u32 = 0,
    writes: u32 = 0,
    hashes: u32 = 0,
    streams: u32 = 0,
    zeros: u32 = 0,
    // Bytes from the link, for the stream pad.
    received: u64 = 0,
    // The BLK_STREAM that takes the next raw bytes.
    stream: ?struct { seq: u16, pad: u2, at: usize, left: usize, start: usize } = null,
    mode: ?bool = null,
    soc_resets: u32 = 0,
    core_resets: u32 = 0,
    calls: [4]u8 = undefined,
    call_len: usize = 0,

    const device_info: proto.Info = .{
        .stage = 3,
        .mem_size = 1 << 30,
        .mode = 0,
        .soc_name = ("Estuary V1" ++ @as([22]u8, @splat(0))).*,
        .core_type = 1,
        .hart_count = 1,
        .transports = 3,
    };

    fn init(alloc: std.mem.Allocator, disk_len: usize) !FakeLink {
        const decoder = try alloc.create(proto.Decoder);
        decoder.* = .{};
        const disk = try alloc.alloc(u8, disk_len);
        @memset(disk, 0);
        return .{ .alloc = alloc, .decoder = decoder, .disk = disk };
    }

    fn deinit(self: *FakeLink) void {
        self.alloc.free(self.disk);
        self.alloc.destroy(self.decoder);
    }

    pub fn send(self: *FakeLink, bytes: []const u8) !void {
        for (bytes) |byte| {
            self.received += 1;
            if (self.takeStream(byte)) continue;
            const frame = self.decoder.feed(byte) orelse continue;
            self.requests += 1;
            if (self.silent) continue;
            if (self.silent_after) |limit| {
                if (self.requests > limit) continue;
            }
            self.handle(frame);
        }
    }

    pub fn sendStream(self: *FakeLink, bytes: []const u8) !void {
        return self.send(bytes);
    }

    pub fn streamOffset(self: *const FakeLink) u64 {
        return self.received;
    }

    fn takeStream(self: *FakeLink, byte: u8) bool {
        const s = if (self.stream) |*s| s else return false;
        if (s.pad > 0) {
            s.pad -= 1;
            return true;
        }
        self.disk[s.at] = byte;
        s.at += 1;
        s.left -= 1;
        if (s.left == 0) {
            var sum: proto.BlkStream.Sum = .{};
            sum.update(self.disk[s.start..s.at]);
            if (self.corrupt_sum) sum.b +%= 1;
            var buf: [proto.BlkStream.Sum.size]u8 = undefined;
            _ = sum.write(&buf);
            const seq = s.seq;
            self.stream = null;
            self.reply(.ok, seq, &buf);
        }
        return true;
    }

    pub fn recv(self: *FakeLink, buf: []u8, timeout_ms: u32) !usize {
        _ = timeout_ms;
        const count = @min(buf.len, self.out_len - self.out_pos);
        @memcpy(buf[0..count], self.out[self.out_pos..][0..count]);
        self.out_pos += count;
        return count;
    }

    pub fn setMode(self: *FakeLink, on: bool) !void {
        self.mode = on;
        self.calls[self.call_len] = 'm';
        self.call_len += 1;
    }

    pub fn resetSoc(self: *FakeLink) !void {
        self.soc_resets += 1;
        self.calls[self.call_len] = 's';
        self.call_len += 1;
    }

    pub fn resetCores(self: *FakeLink) !void {
        self.core_resets += 1;
    }

    fn reply(self: *FakeLink, kind: proto.Type, seq: u16, payload: []const u8) void {
        if (self.drop_replies > 0) {
            self.drop_replies -= 1;
            return;
        }
        if (self.stray_first) {
            self.stray_first = false;
            self.emit(.ok, seq +% 100, "");
        }
        self.emit(kind, seq, payload);
    }

    fn emit(self: *FakeLink, kind: proto.Type, seq: u16, payload: []const u8) void {
        const len = proto.encode(self.out[self.out_len..], kind, seq, payload) catch unreachable;
        self.out_len += len;
    }

    fn replyErr(self: *FakeLink, seq: u16, code: u16, lba: u64, msg: []const u8) void {
        var buf: [64]u8 = undefined;
        const len = (proto.Err{ .code = code, .lba = lba, .msg = msg }).write(&buf);
        self.reply(.err, seq, buf[0..len]);
    }

    fn handle(self: *FakeLink, frame: proto.Frame) void {
        switch (frame.kind) {
            .info => {
                var buf: [proto.Info.size]u8 = undefined;
                const len = device_info.write(&buf);
                self.reply(.ok, frame.seq, buf[0..len]);
            },
            .blk_write => {
                const req = proto.BlkWrite.read(frame.payload) catch unreachable;
                const at = req.lba * sector_size;
                if (at + req.data.len > self.disk.len) {
                    return self.replyErr(frame.seq, 7, req.lba, "out of range");
                }
                @memcpy(self.disk[at..][0..req.data.len], req.data);
                self.writes += 1;
                self.reply(.ok, frame.seq, "");
            },
            .blk_stream => {
                const req = proto.BlkStream.read(frame.payload) catch unreachable;
                const at = req.lba * sector_size;
                self.streams += 1;
                self.stream = .{
                    .seq = frame.seq,
                    .pad = proto.BlkStream.pad(self.received),
                    .at = at,
                    .left = req.count * sector_size,
                    .start = at,
                };
            },
            .blk_zero => {
                const req = proto.BlkZero.read(frame.payload) catch unreachable;
                const at = req.lba * sector_size;
                @memset(self.disk[at..][0 .. req.count * sector_size], 0);
                self.zeros += 1;
                self.reply(.ok, frame.seq, "");
            },
            .blk_hash => {
                const req = proto.BlkHash.read(frame.payload) catch unreachable;
                self.hashes += 1;
                const at = req.lba * sector_size;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(self.disk[at..][0 .. req.count * sector_size], &digest, .{});
                if (self.corrupt_hash) digest[0] ^= 1;
                self.reply(.ok, frame.seq, &digest);
            },
            else => self.replyErr(frame.seq, 1, 0, "unsupported"),
        }
    }
};

fn testClient(fake: *FakeLink) !Client(FakeLink) {
    var client: Client(FakeLink) = try .init(testing.allocator, fake);
    client.timeout_scale = 0.002;
    return client;
}

test "info returns the board constants" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    const info = try client.info();
    try testing.expectEqual(FakeLink.device_info, info);
}

test "an err frame gives error.Remote with its code and message" {
    var fake: FakeLink = try .init(testing.allocator, 512);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    try testing.expectError(error.Remote, client.request(.blk_read, ""));
    try testing.expectEqual(@as(u16, 1), client.remote.code);
    try testing.expectEqualStrings("unsupported", client.remote.msg);
}

test "a lost reply is answered by one retry" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    fake.drop_replies = 1;
    var client = try testClient(&fake);
    defer client.deinit();

    _ = try client.info();
    try testing.expectEqual(@as(u32, 2), fake.requests);
}

test "a silent board gives error.Timeout after the retry" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    fake.silent = true;
    var client = try testClient(&fake);
    defer client.deinit();

    try testing.expectError(error.Timeout, client.info());
    try testing.expectEqual(@as(u32, 2), fake.requests);
}

test "a reply with another seq is skipped" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    fake.stray_first = true;
    var client = try testClient(&fake);
    defer client.deinit();

    const info = try client.info();
    try testing.expectEqual(FakeLink.device_info, info);
    try testing.expectEqual(@as(u32, 1), fake.requests);
}

test "flash-blk writes 64 KiB chunks and the hash matches" {
    const image_len = 150_000;
    var fake: FakeLink = try .init(testing.allocator, 1024 * 1024);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    const image = try testing.allocator.alloc(u8, image_len);
    defer testing.allocator.free(image);
    for (image, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 1);

    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    try client.flashBlk(0, 16, image, .{ .verify = true }, &progress.writer);

    try testing.expectEqual(@as(u32, 3), fake.writes);
    const at = 16 * sector_size;
    try testing.expectEqualSlices(u8, image, fake.disk[at..][0..image_len]);
    // The last sector is padded with zeros.
    const padded = comptime std.mem.alignForward(usize, image_len, sector_size);
    try testing.expectEqualSlices(u8, &@as([padded - image_len]u8, @splat(0)), fake.disk[at + image_len ..][0 .. padded - image_len]);
    try testing.expect(std.mem.indexOf(u8, progress.written(), "matches") != null);
}

test "flash-blk reports a hash mismatch" {
    var fake: FakeLink = try .init(testing.allocator, 8192);
    defer fake.deinit();
    fake.corrupt_hash = true;
    var client = try testClient(&fake);
    defer client.deinit();

    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    const image: [1000]u8 = @splat(0xa5);
    try testing.expectError(error.HashMismatch, client.flashBlk(0, 0, &image, .{ .verify = true }, &progress.writer));
}

test "flash-blk stops on a board error and names the failure" {
    var fake: FakeLink = try .init(testing.allocator, 1024);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    const image: [4096]u8 = @splat(1);
    try testing.expectError(error.Remote, client.flashBlk(0, 0, &image, .{ .verify = true }, &progress.writer));
    try testing.expectEqualStrings("out of range", client.remote.msg);
    try testing.expectEqual(@as(u16, 7), client.remote.code);
}

test "reboot sets the mode, then resets the SoC and never the cores" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    try client.reboot(true);
    try testing.expectEqual(@as(?bool, true), fake.mode);
    try testing.expectEqualStrings("ms", fake.calls[0..fake.call_len]);
    try testing.expectEqual(@as(u32, 1), fake.soc_resets);
    try testing.expectEqual(@as(u32, 0), fake.core_resets);
    try testing.expectEqual(@as(u32, 0), fake.requests);

    try client.reboot(false);
    try testing.expectEqual(@as(?bool, false), fake.mode);
}

test "reboot drops a partial frame in the decoder" {
    var fake: FakeLink = try .init(testing.allocator, 0);
    defer fake.deinit();
    var client = try testClient(&fake);
    defer client.deinit();

    for (proto.magic ++ [_]u8{ 1, 0 }) |byte| _ = client.decoder.feed(byte);
    try testing.expect(client.decoder.len > 0);
    try client.reboot(false);
    try testing.expectEqual(@as(usize, 0), client.decoder.len);
    _ = try client.info();
}

test "info text has the board shape" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeInfo(&out.writer, FakeLink.device_info, .jtag);
    try testing.expectEqualStrings(
        \\SoC: Estuary V1
        \\Memory: 1GB
        \\Cores: 1 RC1.f
        \\RCP transports:
        \\  - JTAG (current)
        \\  - Ethernet
        \\
    , out.written());
}

test "info text says unknown memory and sizes in MB" {
    var info = FakeLink.device_info;
    info.mem_size = 0;
    info.transports = 1;
    info.core_type = 2;
    info.hart_count = 2;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeInfo(&out.writer, info, .jtag);
    try testing.expectEqualStrings(
        \\SoC: Estuary V1
        \\Memory: unknown
        \\Cores: 2 RC1.ma
        \\RCP transports:
        \\  - JTAG (current)
        \\
    , out.written());

    info.mem_size = 256 << 20;
    out.clearRetainingCapacity();
    try writeInfo(&out.writer, info, .jtag);
    try testing.expect(std.mem.indexOf(u8, out.written(), "Memory: 256MB\n") != null);
}

fn fillImage(image: []u8) void {
    for (image, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
}

fn flashChecked(fake: *FakeLink, lba: u64, image: []const u8) !void {
    var client = try testClient(fake);
    defer client.deinit();
    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    try client.flashBlk(0, lba, image, .{ .verify = true }, &progress.writer);
    const at = lba * sector_size;
    try testing.expectEqualSlices(u8, image, fake.disk[at..][0..image.len]);
}

test "a dropped write reply is resent and the disk is right" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    fake.drop_replies = 1;
    const image = try testing.allocator.alloc(u8, 4096);
    defer testing.allocator.free(image);
    fillImage(image);

    try flashChecked(&fake, 2, image);
    // The first send was written and its reply lost, then the resend wrote
    // the same bytes.
    try testing.expectEqual(@as(u32, 2), fake.writes);
    try testing.expectEqual(@as(u32, 1), fake.hashes);
}

test "a timeout inside a flash is an error and no hash runs" {
    var fake: FakeLink = try .init(testing.allocator, 1024 * 1024);
    defer fake.deinit();
    fake.silent_after = 1;
    var client = try testClient(&fake);
    defer client.deinit();
    const image = try testing.allocator.alloc(u8, 150_000);
    defer testing.allocator.free(image);
    fillImage(image);

    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    try testing.expectError(error.Timeout, client.flashBlk(0, 0, image, .{ .verify = true }, &progress.writer));
    try testing.expectEqual(@as(u32, 1), fake.writes);
    try testing.expectEqual(@as(u32, 0), fake.hashes);
}

test "a hash that gets no reply is sent once" {
    var fake: FakeLink = try .init(testing.allocator, 4096);
    defer fake.deinit();
    fake.silent_after = 1;
    var client = try testClient(&fake);
    defer client.deinit();
    const image: [512]u8 = @splat(9);

    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    try testing.expectError(error.Timeout, client.flashBlk(0, 0, &image, .{ .verify = true }, &progress.writer));
    // One write, then one hash request with no resend.
    try testing.expectEqual(@as(u32, 2), fake.requests);
}

test "a reply with a stray seq during a flash is skipped" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    fake.stray_first = true;
    const image = try testing.allocator.alloc(u8, 3000);
    defer testing.allocator.free(image);
    fillImage(image);

    try flashChecked(&fake, 0, image);
    try testing.expectEqual(@as(u32, 1), fake.writes);
    try testing.expectEqual(@as(u32, 2), fake.requests);
}

test "images of exact sector and chunk multiples flash without padding" {
    const lens = [_]usize{ 512, 1024, chunk_size, 2 * chunk_size, chunk_size + sector_size };
    const writes = [_]u32{ 1, 1, 1, 2, 2 };
    for (lens, writes) |len, want_writes| {
        var fake: FakeLink = try .init(testing.allocator, 4 * chunk_size);
        defer fake.deinit();
        const image = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(image);
        fillImage(image);

        try flashChecked(&fake, 1, image);
        try testing.expectEqual(want_writes, fake.writes);
        // The sector after the image stays zero.
        const end = sector_size + len;
        try testing.expectEqual(@as(u8, 0), fake.disk[end]);
    }
}

test "reply timeouts follow the size of the request" {
    var write_payload: [9 + chunk_size]u8 = undefined;
    const write = policyFor(.blk_write, &write_payload);
    // 10 s plus 64 KiB at 4 kB/s.
    try testing.expectEqual(@as(u32, 10_000 + 16_384), write.timeout_ms);
    try testing.expectEqual(@as(u8, 2), write.attempts);

    var hash_payload: [13]u8 = undefined;
    _ = (proto.BlkHash{ .dev = 0, .lba = 0, .count = (256 << 20) / sector_size }).write(&hash_payload);
    const hash = policyFor(.blk_hash, &hash_payload);
    // 10 s plus 256 MiB at 200 kB/s.
    try testing.expectEqual(@as(u32, 10_000 + 1_342_177), hash.timeout_ms);
    try testing.expectEqual(@as(u8, 1), hash.attempts);

    const read = policyFor(.blk_read, &hash_payload);
    try testing.expectEqual(hash.timeout_ms, read.timeout_ms);
    try testing.expectEqual(@as(u8, 2), read.attempts);

    const info = policyFor(.info, "");
    try testing.expectEqual(@as(u32, 5000), info.timeout_ms);
    try testing.expectEqual(@as(u8, 2), info.attempts);

    const net_up = policyFor(.net_up, "");
    try testing.expect(net_up.timeout_ms > 10_000);
    try testing.expectEqual(@as(u8, 1), net_up.attempts);
}

test "info text marks JTAG current even when the board does not list it" {
    var info = FakeLink.device_info;
    info.transports = 0;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeInfo(&out.writer, info, .jtag);
    try testing.expect(std.mem.indexOf(u8, out.written(), "  - JTAG (current)\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "Ethernet") == null);
}

test "info text marks Ethernet current over the network" {
    var info = FakeLink.device_info;
    info.transports = 3;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeInfo(&out.writer, info, .ethernet);
    try testing.expect(std.mem.indexOf(u8, out.written(), "  - JTAG\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "  - Ethernet (current)\n") != null);
}

// 4 KiB data, 8 KiB zero, 4 KiB data, 4 KiB zero, then 1000 data bytes.
fn mixedImage(image: []u8) void {
    fillImage(image);
    @memset(image[4096..12288], 0);
    @memset(image[16384..20480], 0);
}

fn flashStream(fake: *FakeLink, lba: u64, image: []const u8, verify: bool) !void {
    var client = try testClient(fake);
    defer client.deinit();
    var progress: std.Io.Writer.Allocating = .init(testing.allocator);
    defer progress.deinit();
    try client.flashBlk(0, lba, image, .{ .stream = true, .verify = verify }, &progress.writer);
}

test "a streamed flash sends zero runs as BLK_ZERO and the rest as BLK_STREAM" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    // A zero run must write its zeros, so the disk starts with other bytes.
    @memset(fake.disk, 0xA5);
    // The HELLO of a real connection puts the first frame at an odd offset.
    fake.received = 3;
    var image: [20480 + 1000]u8 = undefined;
    mixedImage(&image);

    try flashStream(&fake, 1, &image, false);
    const at = sector_size;
    try testing.expectEqualSlices(u8, &image, fake.disk[at..][0..image.len]);
    // The rest of the last sector is zero, and the sector after it stays.
    const end = at + image.len;
    try testing.expect(std.mem.allEqual(u8, fake.disk[end..][0 .. 1024 - 1000], 0));
    try testing.expectEqual(@as(u8, 0xA5), fake.disk[at + 21504]);
    try testing.expectEqual(@as(u32, 3), fake.streams);
    try testing.expectEqual(@as(u32, 2), fake.zeros);
    try testing.expectEqual(@as(u32, 0), fake.writes);
    try testing.expectEqual(@as(u32, 0), fake.hashes);
}

test "a streamed image that ends in zeros writes them as BLK_ZERO" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    @memset(fake.disk, 0xA5);
    var image: [4096 + 700]u8 = undefined;
    fillImage(&image);
    @memset(image[4096..], 0);

    try flashStream(&fake, 0, &image, false);
    try testing.expectEqualSlices(u8, &image, fake.disk[0..image.len]);
    try testing.expect(std.mem.allEqual(u8, fake.disk[image.len..5120], 0));
    try testing.expectEqual(@as(u8, 0xA5), fake.disk[5120]);
    try testing.expectEqual(@as(u32, 1), fake.streams);
    try testing.expectEqual(@as(u32, 1), fake.zeros);
}

test "verify hashes the range after a streamed flash" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    var image: [20480 + 1000]u8 = undefined;
    mixedImage(&image);

    try flashStream(&fake, 0, &image, true);
    try testing.expectEqual(@as(u32, 1), fake.hashes);
}

test "a stream sum that does not match is an error" {
    var fake: FakeLink = try .init(testing.allocator, 64 * 1024);
    defer fake.deinit();
    fake.corrupt_sum = true;
    var image: [4096]u8 = undefined;
    fillImage(&image);

    try testing.expectError(error.SumMismatch, flashStream(&fake, 0, &image, false));
}

test "stream and zero timeouts follow the block count" {
    var payload: [13]u8 = undefined;
    _ = (proto.BlkStream{ .dev = 0, .lba = 0, .count = 128 }).write(&payload);
    const stream = policyFor(.blk_stream, &payload);
    // 10 s plus 64 KiB at 4 kB/s, and no resend of raw data.
    try testing.expectEqual(@as(u32, 10_000 + 16_384), stream.timeout_ms);
    try testing.expectEqual(@as(u8, 1), stream.attempts);

    const zero = policyFor(.blk_zero, &payload);
    try testing.expectEqual(@as(u32, 10_000 + 16_384), zero.timeout_ms);
    try testing.expectEqual(@as(u8, 2), zero.attempts);
}
