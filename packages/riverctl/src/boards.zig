//! The board table maps a board name to an adapter serial. One entry per
//! line, the name, the serial, then optional `key=value` fields, split by
//! spaces or tabs. A line that starts with `#` and an empty line are skipped.
//!
//! `jtag-ir=N` puts the RCP on instruction N of the River ASIC TAP, and
//! `bus-khz=N` gives the SoC bus clock that the TAP samples TCK on.
//! `channel=b` puts JTAG on FTDI channel B, as on the Nexys Video.

const std = @import("std");
const rcp_link = @import("rcp_link");

pub const Entry = struct {
    serial: []const u8,
    jtag_ir: ?u5 = null,
    bus_khz: ?u32 = null,
    port: ?rcp_link.Port = null,
};

/// The entry for `name`, or null. The result points into `text`.
pub fn lookup(text: []const u8, name: []const u8) error{BadEntry}!?Entry {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const first = fields.next() orelse continue;
        if (first[0] == '#') continue;
        if (!std.mem.eql(u8, first, name)) continue;
        var entry: Entry = .{ .serial = fields.next() orelse return null };
        while (fields.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.BadEntry;
            const key = field[0..eq];
            const value = field[eq + 1 ..];
            if (std.mem.eql(u8, key, "jtag-ir")) {
                entry.jtag_ir = std.fmt.parseInt(u5, value, 0) catch return error.BadEntry;
            } else if (std.mem.eql(u8, key, "channel")) {
                entry.port = std.meta.stringToEnum(rcp_link.Port, value) orelse return error.BadEntry;
            } else if (std.mem.eql(u8, key, "bus-khz")) {
                const khz = std.fmt.parseInt(u32, value, 10) catch return error.BadEntry;
                if (khz < rcp_link.min_bus_khz) return error.BadEntry;
                entry.bus_khz = khz;
            } else {
                return error.BadEntry;
            }
        }
        return entry;
    }
    return null;
}

/// `$XDG_CONFIG_HOME/riverctl/boards`, else `$HOME/.config/riverctl/boards`.
pub fn tablePath(alloc: std.mem.Allocator, xdg: ?[]const u8, home: ?[]const u8) ![]u8 {
    if (xdg) |dir| {
        if (dir.len > 0) return std.fmt.allocPrint(alloc, "{s}/riverctl/boards", .{dir});
    }
    const dir = home orelse return error.NoConfigDir;
    return std.fmt.allocPrint(alloc, "{s}/.config/riverctl/boards", .{dir});
}

const testing = std.testing;

test "lookup finds a name and skips comments and blank lines" {
    const text =
        \\# adapters
        \\
        \\kc705 SERIAL-A
        \\arty-s7  SERIAL-B
        \\
    ;
    const kc705 = (try lookup(text, "kc705")).?;
    try testing.expectEqualStrings("SERIAL-A", kc705.serial);
    try testing.expectEqual(@as(?u5, null), kc705.jtag_ir);
    try testing.expectEqual(@as(?u32, null), kc705.bus_khz);
    try testing.expectEqualStrings("SERIAL-B", (try lookup(text, "arty-s7")).?.serial);
    try testing.expectEqual(@as(?Entry, null), try lookup(text, "nexys"));
}

test "lookup does not match a comment or a name prefix" {
    const text = "#kc705 HIDDEN\nkc705x OTHER\nkc705\n";
    try testing.expectEqual(@as(?Entry, null), try lookup(text, "kc705"));
}

test "lookup reads the ASIC TAP instruction and the bus clock" {
    const text = "stream SERIAL-C\tjtag-ir=0x18 bus-khz=12000\n";
    const entry = (try lookup(text, "stream")).?;
    try testing.expectEqualStrings("SERIAL-C", entry.serial);
    try testing.expectEqual(@as(?u5, 0x18), entry.jtag_ir);
    try testing.expectEqual(@as(?u32, 12000), entry.bus_khz);
}

test "lookup rejects a field it does not know or cannot read" {
    try testing.expectError(error.BadEntry, lookup("b S jtag-ir=32\n", "b"));
    try testing.expectError(error.BadEntry, lookup("b S jtag-ir\n", "b"));
    try testing.expectError(error.BadEntry, lookup("b S bus-khz=7\n", "b"));
    try testing.expectError(error.BadEntry, lookup("b S tck=1\n", "b"));
    // A bad field on another board does not stop the lookup.
    try testing.expectEqualStrings("S", (try lookup("a S tck=1\nb S\n", "b")).?.serial);
}

test "tablePath prefers XDG_CONFIG_HOME then HOME" {
    const a = try tablePath(testing.allocator, "/x", "/h");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("/x/riverctl/boards", a);
    const b = try tablePath(testing.allocator, null, "/h");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("/h/.config/riverctl/boards", b);
    const c = try tablePath(testing.allocator, "", "/h");
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("/h/.config/riverctl/boards", c);
    try testing.expectError(error.NoConfigDir, tablePath(testing.allocator, null, null));
}

test "lookup reads the ftdi channel" {
    const entry = (try lookup("nexys SERIAL-N channel=b\n", "nexys")).?;
    try testing.expectEqual(@as(?rcp_link.Port, .b), entry.port);
    try testing.expectError(error.BadEntry, lookup("b S channel=c\n", "b"));
}
