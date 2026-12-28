//! RCP over a TCP socket. The methods are the ones of `link.Link`, so the
//! client does not know which link it has. The socket uses Linux syscalls
//! through `std.os.linux`, with no C library.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const proto = @import("rcp_proto");
const log = std.log.scoped(.net_link);

pub const default_port = 7700;
/// The wait for a connect, a HELLO reply or a stalled send.
pub const reply_timeout_ms = 5000;

const hello_seq = 1;
const reboot_seq = 0;

pub const Error = error{
    SocketFailed,
    ConnectFailed,
    Timeout,
    ConnectionLost,
    /// The board refused the token.
    BadToken,
    HelloRejected,
    BadReply,
};

fn monotonicMs() u64 {
    var ts: linux.timespec = undefined;
    // CLOCK_MONOTONIC does not fail on Linux.
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// Waits until `fd` has one of `events`. Returns false on timeout.
fn pollFd(fd: linux.fd_t, events: i16, timeout_ms: u32) bool {
    const deadline = monotonicMs() + timeout_ms;
    while (true) {
        var fds = [1]linux.pollfd{.{ .fd = fd, .events = events }};
        const left: i32 = @intCast(@min(deadline -| monotonicMs(), std.math.maxInt(i32)));
        const rc = linux.poll(&fds, 1, left);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc != 0) return true else if (monotonicMs() >= deadline) return false,
            .INTR => {},
            else => return false,
        }
    }
}

/// Sends every byte. A stall of `reply_timeout_ms` gives `Timeout`.
fn writeAll(fd: linux.fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.sendto(fd, bytes.ptr + done, bytes.len - done, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => done += rc,
            .INTR => {},
            .AGAIN => if (!pollFd(fd, linux.POLL.OUT, reply_timeout_ms)) return error.Timeout,
            else => return error.ConnectionLost,
        }
    }
}

/// Reads at most `buf.len` bytes. Returns null on timeout. A closed or reset
/// socket gives `ConnectionLost`.
fn readSome(fd: linux.fd_t, buf: []u8, timeout_ms: u32) Error!?usize {
    assert(buf.len > 0);
    if (!pollFd(fd, linux.POLL.IN, timeout_ms)) return null;
    while (true) {
        const rc = linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) error.ConnectionLost else rc,
            .INTR => {},
            .AGAIN => return null,
            else => return error.ConnectionLost,
        }
    }
}

pub const Link = struct {
    alloc: std.mem.Allocator,
    addr: linux.sockaddr.in,
    token: [proto.token_len]u8,
    fd: linux.fd_t = -1,
    decoder: *proto.Decoder,
    /// The last request, sent again after a reconnect.
    last: []u8,
    last_len: usize = 0,
    /// Lost connections since the last byte received.
    drops: u8 = 0,
    /// Bytes sent on this connection, the HELLO frame included.
    sent: u64 = 0,
    stay_rcp: bool = false,

    /// Connects to `ip` (the dotted quad as a number, first byte highest) and
    /// sends HELLO with `token`.
    pub fn open(alloc: std.mem.Allocator, ip: u32, port: u16, token: [proto.token_len]u8) !Link {
        assert(!std.mem.allEqual(u8, &token, 0));
        const decoder = try alloc.create(proto.Decoder);
        errdefer alloc.destroy(decoder);
        decoder.* = .{};
        const last = try alloc.alloc(u8, proto.header_len + proto.max_payload + proto.trailer_len);
        errdefer alloc.free(last);

        var self: Link = .{
            .alloc = alloc,
            .addr = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, ip) },
            .token = token,
            .decoder = decoder,
            .last = last,
        };
        try self.connect();
        return self;
    }

    pub fn close(self: *Link) void {
        self.dropSocket();
        self.alloc.free(self.last);
        self.alloc.destroy(self.decoder);
        self.* = undefined;
    }

    pub fn send(self: *Link, bytes: []const u8) !void {
        assert(bytes.len <= self.last.len);
        @memcpy(self.last[0..bytes.len], bytes);
        self.last_len = bytes.len;
        if (self.fd < 0) try self.connect();
        writeAll(self.fd, bytes) catch |e| switch (e) {
            error.ConnectionLost => {
                try self.redial();
                try writeAll(self.fd, bytes);
            },
            else => return e,
        };
        self.sent += bytes.len;
    }

    /// Sends raw BLK_STREAM bytes. They are not kept for a resend, because the
    /// board takes them only after their frame on the same connection.
    pub fn sendStream(self: *Link, bytes: []const u8) !void {
        self.last_len = 0;
        if (self.fd < 0) return error.ConnectionLost;
        try writeAll(self.fd, bytes);
        self.sent += bytes.len;
    }

    pub fn streamOffset(self: *const Link) u64 {
        return self.sent;
    }

    /// Waits up to `timeout_ms` and returns 0 when no byte came. When the
    /// socket drops, one reconnect with HELLO follows and the last request
    /// goes out again. A second drop with no byte between is an error.
    pub fn recv(self: *Link, buf: []u8, timeout_ms: u32) !usize {
        const deadline = monotonicMs() + timeout_ms;
        while (true) {
            if (self.fd < 0) return error.ConnectionLost;
            const left: u32 = @intCast(@min(deadline -| monotonicMs(), std.math.maxInt(u32)));
            const got = readSome(self.fd, buf, left) catch |e| switch (e) {
                error.ConnectionLost => {
                    if (self.drops >= 1) {
                        self.dropSocket();
                        return e;
                    }
                    self.drops += 1;
                    log.debug("connection lost, reconnecting", .{});
                    try self.redial();
                    try writeAll(self.fd, self.last[0..self.last_len]);
                    self.sent += self.last_len;
                    continue;
                },
                else => return e,
            };
            self.drops = 0;
            return got orelse 0;
        }
    }

    pub fn setMode(self: *Link, on: bool) !void {
        self.stay_rcp = on;
    }

    /// Sends the REBOOT request. The board does not answer, and it drops the
    /// connection when it resets.
    pub fn resetSoc(self: *Link) !void {
        const mode: proto.Reboot.Mode = if (self.stay_rcp) .stay_rcp else .normal;
        var payload: [1]u8 = undefined;
        _ = (proto.Reboot{ .mode = mode }).write(&payload);
        var frame: [proto.header_len + 1 + proto.trailer_len]u8 = undefined;
        const len = try proto.encode(&frame, .reboot, reboot_seq, &payload);
        if (self.fd < 0) try self.connect();
        try writeAll(self.fd, frame[0..len]);
        self.dropSocket();
        self.last_len = 0;
    }

    fn dropSocket(self: *Link) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    fn redial(self: *Link) !void {
        self.dropSocket();
        try self.connect();
    }

    fn connect(self: *Link) !void {
        assert(self.fd < 0);
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);

        switch (linux.errno(linux.connect(fd, &self.addr, @sizeOf(linux.sockaddr.in)))) {
            .SUCCESS => {},
            .INPROGRESS, .INTR => {
                if (!pollFd(fd, linux.POLL.OUT, reply_timeout_ms)) return error.Timeout;
                var pending: i32 = 0;
                var len: linux.socklen_t = @sizeOf(i32);
                const got = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&pending), &len);
                if (linux.errno(got) != .SUCCESS or pending != 0) return error.ConnectFailed;
            },
            else => return error.ConnectFailed,
        }
        // Small frames must not wait for more data. A failure only costs speed.
        const on: i32 = 1;
        _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&on), @sizeOf(i32));

        try self.hello(fd);
        self.fd = fd;
    }

    fn hello(self: *Link, fd: linux.fd_t) !void {
        var payload: [proto.token_len]u8 = undefined;
        _ = (proto.Hello{ .token = self.token }).write(&payload);
        var frame: [proto.header_len + proto.token_len + proto.trailer_len]u8 = undefined;
        const len = try proto.encode(&frame, .hello, hello_seq, &payload);
        try writeAll(fd, frame[0..len]);
        self.sent = len;

        self.decoder.reset();
        const deadline = monotonicMs() + reply_timeout_ms;
        var buf: [64]u8 = undefined;
        while (true) {
            const left: u32 = @intCast(deadline -| monotonicMs());
            const got = (try readSome(fd, &buf, left)) orelse return error.Timeout;
            for (buf[0..got]) |byte| {
                const reply = self.decoder.feed(byte) orelse continue;
                if (reply.seq != hello_seq) continue;
                if (reply.kind == .ok) return;
                if (reply.kind != .err) return error.BadReply;
                const err = proto.Err.read(reply.payload) catch return error.BadReply;
                return if (err.code == @backingInt(proto.ErrCode.bad_token))
                    error.BadToken
                else
                    error.HelloRejected;
            }
        }
    }
};

const testing = std.testing;

const test_token: [proto.token_len]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const loopback: u32 = 0x7F000001;
const server_wait_ms = 5000;

/// A one thread TCP server for the tests. It runs the script of its `mode`.
const FakeServer = struct {
    listen_fd: linux.fd_t,
    port: u16,
    mode: Mode,
    decoder: *proto.Decoder,
    thread: ?std.Thread = null,
    hellos: u32 = 0,
    resent: bool = false,
    failure: ?anyerror = null,

    const Mode = enum {
        /// Answer one request, drop the socket on the second request, then
        /// serve the same request again on a new connection.
        reconnect,
        /// Refuse every HELLO with bad_token.
        reject,
    };

    fn start(mode: Mode) !*FakeServer {
        const self = try testing.allocator.create(FakeServer);
        errdefer testing.allocator.destroy(self);
        const decoder = try testing.allocator.create(proto.Decoder);
        errdefer testing.allocator.destroy(decoder);
        decoder.* = .{};

        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try testing.expect(linux.errno(rc) == .SUCCESS);
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        var addr: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, loopback) };
        try testing.expect(linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) == .SUCCESS);
        try testing.expect(linux.errno(linux.listen(fd, 4)) == .SUCCESS);
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try testing.expect(linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)) == .SUCCESS);

        self.* = .{
            .listen_fd = fd,
            .port = std.mem.bigToNative(u16, addr.port),
            .mode = mode,
            .decoder = decoder,
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn join(self: *FakeServer) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn destroy(self: *FakeServer) void {
        // A shutdown wakes a thread that still waits in accept.
        _ = linux.shutdown(self.listen_fd, 2);
        self.join();
        _ = linux.close(self.listen_fd);
        testing.allocator.destroy(self.decoder);
        testing.allocator.destroy(self);
    }

    fn serve(self: *FakeServer) void {
        self.run() catch |e| {
            self.failure = e;
        };
    }

    fn run(self: *FakeServer) !void {
        switch (self.mode) {
            .reconnect => try self.runReconnect(),
            .reject => {
                const conn = try self.accept();
                defer _ = linux.close(conn);
                _ = try self.readFrame(conn, .hello);
                self.hellos += 1;
                try self.reply(conn, .err, hello_seq, &[_]u8{ 10, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            },
        }
    }

    fn runReconnect(self: *FakeServer) !void {
        const first = try self.accept();
        const info_seq = try self.helloThen(first, .info);
        try self.reply(first, .ok, info_seq, "pong");

        const dropped = try self.readFrame(first, .info);
        _ = linux.close(first);

        const second = try self.accept();
        defer _ = linux.close(second);
        const again = try self.helloThen(second, .info);
        self.resent = again == dropped;
        try self.reply(second, .ok, again, "again");
    }

    fn accept(self: *FakeServer) !linux.fd_t {
        if (!pollFd(self.listen_fd, linux.POLL.IN, server_wait_ms)) return error.Timeout;
        const rc = linux.accept4(self.listen_fd, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.AcceptFailed;
        return @intCast(rc);
    }

    /// Reads and checks the HELLO, answers it, then returns the seq of the
    /// next request, which must be of kind `kind`.
    fn helloThen(self: *FakeServer, conn: linux.fd_t, kind: proto.Type) !u16 {
        const seq = try self.readFrame(conn, .hello);
        self.hellos += 1;
        try self.reply(conn, .ok, seq, "");
        return self.readFrame(conn, kind);
    }

    /// Reads one frame of `kind`, checks a HELLO token, and returns its seq.
    fn readFrame(self: *FakeServer, conn: linux.fd_t, kind: proto.Type) !u16 {
        self.decoder.reset();
        var buf: [64]u8 = undefined;
        while (true) {
            const got = (try readSome(conn, &buf, server_wait_ms)) orelse return error.Timeout;
            for (buf[0..got]) |byte| {
                const frame = self.decoder.feed(byte) orelse continue;
                if (frame.kind != kind) return error.WrongKind;
                if (kind == .hello and !std.mem.eql(u8, frame.payload, &test_token)) return error.WrongToken;
                return frame.seq;
            }
        }
    }

    fn reply(self: *FakeServer, conn: linux.fd_t, kind: proto.Type, seq: u16, payload: []const u8) !void {
        _ = self;
        var frame: [64]u8 = undefined;
        const len = try proto.encode(&frame, kind, seq, payload);
        try writeAll(conn, frame[0..len]);
    }
};

/// Sends one INFO request and returns the seq and payload text of the reply.
fn exchange(link: *Link, seq: u16, out: []u8) !struct { seq: u16, payload: []const u8 } {
    var frame: [proto.header_len + proto.trailer_len]u8 = undefined;
    const len = try proto.encode(&frame, .info, seq, "");
    try link.send(frame[0..len]);

    const decoder = try testing.allocator.create(proto.Decoder);
    defer testing.allocator.destroy(decoder);
    decoder.* = .{};
    const deadline = monotonicMs() + server_wait_ms;
    var buf: [64]u8 = undefined;
    while (monotonicMs() < deadline) {
        const got = try link.recv(&buf, 100);
        for (buf[0..got]) |byte| {
            const reply = decoder.feed(byte) orelse continue;
            try testing.expectEqual(proto.Type.ok, reply.kind);
            @memcpy(out[0..reply.payload.len], reply.payload);
            return .{ .seq = reply.seq, .payload = out[0..reply.payload.len] };
        }
    }
    return error.Timeout;
}

test "link answers a request, then reconnects with HELLO after a drop" {
    const server = try FakeServer.start(.reconnect);
    defer server.destroy();

    var link: Link = try .open(testing.allocator, loopback, server.port, test_token);
    defer link.close();
    // The stream offset counts the HELLO frame.
    const hello_len = proto.header_len + proto.token_len + proto.trailer_len;
    const info_len = proto.header_len + proto.trailer_len;
    try testing.expectEqual(@as(u64, hello_len), link.streamOffset());

    // No byte comes while the board is quiet.
    var idle: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try link.recv(&idle, 20));

    var out: [16]u8 = undefined;
    const first = try exchange(&link, 7, &out);
    try testing.expectEqual(@as(u64, hello_len + info_len), link.streamOffset());
    try testing.expectEqual(@as(u16, 7), first.seq);
    try testing.expectEqualStrings("pong", first.payload);

    const second = try exchange(&link, 8, &out);
    // A new connection counts from its own HELLO.
    try testing.expectEqual(@as(u64, hello_len + info_len), link.streamOffset());
    try testing.expectEqual(@as(u16, 8), second.seq);
    try testing.expectEqualStrings("again", second.payload);

    server.join();
    try testing.expectEqual(@as(?anyerror, null), server.failure);
    try testing.expectEqual(@as(u32, 2), server.hellos);
    try testing.expect(server.resent);
}

test "open fails with BadToken when the board refuses the token" {
    const server = try FakeServer.start(.reject);
    defer server.destroy();

    try testing.expectError(error.BadToken, Link.open(testing.allocator, loopback, server.port, test_token));
    server.join();
    try testing.expectEqual(@as(?anyerror, null), server.failure);
    try testing.expectEqual(@as(u32, 1), server.hellos);
}

test "open fails when nothing listens" {
    const server = try FakeServer.start(.reject);
    const port = server.port;
    server.destroy();
    try testing.expectError(error.ConnectFailed, Link.open(testing.allocator, loopback, port, test_token));
}
