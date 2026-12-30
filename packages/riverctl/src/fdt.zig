//! Reads the JTAG properties of the RCP node from a flattened device tree
//! blob, as genip writes it. The blob is untrusted, so every offset and
//! length is checked.

const std = @import("std");

pub const magic = 0xd00d_feed;
pub const rcp_compatible = "river,ctrl-proto";

const header_len = 40;
// The dt_struct size field comes in version 17.
const min_version = 17;

const token_begin_node = 1;
const token_end_node = 2;
const token_prop = 3;
const token_nop = 4;
const token_end = 9;

pub const RcpNode = struct {
    jtag_chain: ?u32 = null,
    jtag_ir: ?u32 = null,
};

pub const Error = error{ BadDtb, NoRcpNode };

/// The JTAG properties of the first node whose compatible list holds
/// `river,ctrl-proto`.
pub fn findRcp(blob: []const u8) Error!RcpNode {
    if (blob.len < header_len or be32(blob, 0) != magic) return error.BadDtb;
    const total = be32(blob, 4);
    if (total > blob.len or total < header_len) return error.BadDtb;
    const dt = blob[0..total];
    if (be32(dt, 20) < min_version) return error.BadDtb;
    const structs = try slice(dt, be32(dt, 8), be32(dt, 36));
    const strings = try slice(dt, be32(dt, 12), be32(dt, 32));

    var at: usize = 0;
    var node: RcpNode = .{};
    var is_rcp = false;
    while (at < structs.len) {
        if (at + 4 > structs.len) return error.BadDtb;
        const token = be32(structs, at);
        at += 4;
        switch (token) {
            token_begin_node, token_end_node, token_end => {
                // A node has all its properties before its first child.
                if (is_rcp) return node;
                node = .{};
                if (token == token_end) return error.NoRcpNode;
                if (token == token_begin_node) {
                    const name_end = std.mem.indexOfScalarPos(u8, structs, at, 0) orelse return error.BadDtb;
                    at = std.mem.alignForward(usize, name_end + 1, 4);
                }
            },
            token_prop => {
                if (at + 8 > structs.len) return error.BadDtb;
                const len = be32(structs, at);
                const name = try string(strings, be32(structs, at + 4));
                const value = try slice(structs, at + 8, len);
                at = std.mem.alignForward(usize, at + 8 + len, 4);
                if (std.mem.eql(u8, name, "compatible")) {
                    is_rcp = hasString(value, rcp_compatible);
                } else if (std.mem.eql(u8, name, "river,jtag-chain")) {
                    node.jtag_chain = try cell(value);
                } else if (std.mem.eql(u8, name, "river,jtag-ir")) {
                    node.jtag_ir = try cell(value);
                }
            },
            token_nop => {},
            else => return error.BadDtb,
        }
    }
    return error.BadDtb;
}

fn be32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

fn slice(bytes: []const u8, at: usize, len: usize) Error![]const u8 {
    const end = std.math.add(usize, at, len) catch return error.BadDtb;
    if (end > bytes.len) return error.BadDtb;
    return bytes[at..end];
}

fn string(strings: []const u8, at: usize) Error![]const u8 {
    if (at >= strings.len) return error.BadDtb;
    const end = std.mem.indexOfScalarPos(u8, strings, at, 0) orelse return error.BadDtb;
    return strings[at..end];
}

fn cell(value: []const u8) Error!u32 {
    if (value.len != 4) return error.BadDtb;
    return be32(value, 0);
}

fn hasString(list: []const u8, wanted: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, 0);
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, wanted)) return true;
    }
    return false;
}

/// Builds a small blob for tests.
pub const TestDtb = struct {
    structs: [512]u8 = undefined,
    structs_len: usize = 0,
    strings: [256]u8 = undefined,
    strings_len: usize = 0,
    blob: [1024]u8 = undefined,

    fn word(self: *TestDtb, value: u32) void {
        std.mem.writeInt(u32, self.structs[self.structs_len..][0..4], value, .big);
        self.structs_len += 4;
    }

    fn bytes(self: *TestDtb, data: []const u8) void {
        @memcpy(self.structs[self.structs_len..][0..data.len], data);
        self.structs_len += data.len;
        const padded = std.mem.alignForward(usize, self.structs_len, 4);
        @memset(self.structs[self.structs_len..padded], 0);
        self.structs_len = padded;
    }

    pub fn begin(self: *TestDtb, name: []const u8) void {
        self.word(token_begin_node);
        @memcpy(self.structs[self.structs_len..][0..name.len], name);
        self.structs[self.structs_len + name.len] = 0;
        self.structs_len += name.len + 1;
        self.bytes(&.{});
    }

    pub fn end(self: *TestDtb) void {
        self.word(token_end_node);
    }

    pub fn prop(self: *TestDtb, name: []const u8, value: []const u8) void {
        self.word(token_prop);
        self.word(@intCast(value.len));
        self.word(@intCast(self.strings_len));
        @memcpy(self.strings[self.strings_len..][0..name.len], name);
        self.strings[self.strings_len + name.len] = 0;
        self.strings_len += name.len + 1;
        self.bytes(value);
    }

    pub fn propU32(self: *TestDtb, name: []const u8, value: u32) void {
        var cell_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &cell_bytes, value, .big);
        self.prop(name, &cell_bytes);
    }

    /// Ends the struct block and returns the whole blob.
    pub fn finish(self: *TestDtb) []const u8 {
        self.word(token_end);
        // The header, then an empty memory reservation map of one 16-byte entry.
        const struct_off = header_len + 16;
        const strings_off = struct_off + self.structs_len;
        const total = strings_off + self.strings_len;
        const fields = [_]u32{
            magic,                      @intCast(total), @intCast(struct_off),
            @intCast(strings_off),      header_len,      17,
            16,                         0,               @intCast(self.strings_len),
            @intCast(self.structs_len),
        };
        for (fields, 0..) |field, i| std.mem.writeInt(u32, self.blob[i * 4 ..][0..4], field, .big);
        @memset(self.blob[header_len..struct_off], 0);
        @memcpy(self.blob[struct_off..strings_off], self.structs[0..self.structs_len]);
        @memcpy(self.blob[strings_off..total], self.strings[0..self.strings_len]);
        return self.blob[0..total];
    }
};

const testing = std.testing;

fn rcpTree(dtb: *TestDtb, key: []const u8, value: u32) []const u8 {
    dtb.begin("");
    dtb.prop("compatible", "lilithsemi,stream\x00");
    dtb.begin("soc");
    dtb.begin("uart@10000000");
    dtb.prop("compatible", "ns16550a\x00");
    dtb.propU32("river,jtag-ir", 5);
    dtb.end();
    dtb.begin("rcp@10001000");
    dtb.prop("compatible", "river,ctrl-proto\x00");
    dtb.propU32("river,fifo-depth", 32);
    dtb.propU32(key, value);
    dtb.end();
    dtb.end();
    dtb.end();
    return dtb.finish();
}

test "findRcp reads river,jtag-ir from the RCP node of an ASIC tree" {
    var dtb: TestDtb = .{};
    const node = try findRcp(rcpTree(&dtb, "river,jtag-ir", 0x18));
    try testing.expectEqual(@as(?u32, 0x18), node.jtag_ir);
    try testing.expectEqual(@as(?u32, null), node.jtag_chain);
}

test "findRcp reads river,jtag-chain from the RCP node of an FPGA tree" {
    var dtb: TestDtb = .{};
    const node = try findRcp(rcpTree(&dtb, "river,jtag-chain", 3));
    try testing.expectEqual(@as(?u32, 3), node.jtag_chain);
    try testing.expectEqual(@as(?u32, null), node.jtag_ir);
}

test "findRcp matches the RCP when it is not the first compatible string" {
    var dtb: TestDtb = .{};
    dtb.begin("");
    dtb.begin("rcp");
    dtb.prop("compatible", "lilithsemi,rcp\x00river,ctrl-proto\x00");
    dtb.propU32("river,jtag-ir", 0x18);
    dtb.end();
    dtb.end();
    try testing.expectEqual(@as(?u32, 0x18), (try findRcp(dtb.finish())).jtag_ir);
}

test "findRcp gives NoRcpNode for a tree without the RCP" {
    var dtb: TestDtb = .{};
    dtb.begin("");
    dtb.begin("uart");
    dtb.prop("compatible", "ns16550a\x00");
    dtb.propU32("river,jtag-ir", 0x18);
    dtb.end();
    dtb.end();
    try testing.expectError(error.NoRcpNode, findRcp(dtb.finish()));
}

test "findRcp gives BadDtb for every cut of a blob and for a bad magic" {
    var dtb: TestDtb = .{};
    const blob = rcpTree(&dtb, "river,jtag-ir", 0x18);
    for (0..blob.len) |len| {
        try testing.expectError(error.BadDtb, findRcp(blob[0..len]));
    }
    var bad: [1024]u8 = undefined;
    @memcpy(bad[0..blob.len], blob);
    bad[0] = 0;
    try testing.expectError(error.BadDtb, findRcp(bad[0..blob.len]));
}

test "findRcp gives BadDtb for a jtag-ir cell that is not 4 bytes" {
    var dtb: TestDtb = .{};
    dtb.begin("");
    dtb.begin("rcp");
    dtb.prop("compatible", "river,ctrl-proto\x00");
    dtb.prop("river,jtag-ir", &.{ 0, 0x18 });
    dtb.end();
    dtb.end();
    try testing.expectError(error.BadDtb, findRcp(dtb.finish()));
}

test "findRcp never panics when one byte of a blob is 0xff" {
    var dtb: TestDtb = .{};
    const blob = rcpTree(&dtb, "river,jtag-ir", 0x18);
    var copy: [1024]u8 = undefined;
    for (0..blob.len) |i| {
        @memcpy(copy[0..blob.len], blob);
        copy[i] = 0xff;
        _ = findRcp(copy[0..blob.len]) catch |e| {
            try testing.expect(e == error.BadDtb or e == error.NoRcpNode);
        };
    }
}

fn propBlob(dtb: *TestDtb) []const u8 {
    dtb.begin("");
    dtb.begin("rcp");
    dtb.prop("compatible", "river,ctrl-proto\x00");
    dtb.end();
    dtb.end();
    return dtb.finish();
}

test "findRcp gives BadDtb for a property length past the struct block" {
    var dtb: TestDtb = .{};
    const blob = propBlob(&dtb);
    var copy: [1024]u8 = undefined;
    @memcpy(copy[0..blob.len], blob);
    const prop_at = std.mem.indexOfPos(u8, blob, header_len + 16, &.{ 0, 0, 0, token_prop }).?;
    std.mem.writeInt(u32, copy[prop_at + 4 ..][0..4], 0x7fff_fff0, .big);
    try testing.expectError(error.BadDtb, findRcp(copy[0..blob.len]));
}

test "findRcp gives BadDtb for a property name offset past the strings block" {
    var dtb: TestDtb = .{};
    const blob = propBlob(&dtb);
    var copy: [1024]u8 = undefined;
    @memcpy(copy[0..blob.len], blob);
    const prop_at = std.mem.indexOfPos(u8, blob, header_len + 16, &.{ 0, 0, 0, token_prop }).?;
    std.mem.writeInt(u32, copy[prop_at + 8 ..][0..4], 0x1000, .big);
    try testing.expectError(error.BadDtb, findRcp(copy[0..blob.len]));
}
