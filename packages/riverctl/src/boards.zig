//! The board table maps a board name to an adapter serial. One entry per
//! line, the name then the serial, split by spaces or tabs. A line that
//! starts with `#` and an empty line are skipped.

const std = @import("std");

/// The serial for `name`, or null. The result points into `text`.
pub fn lookup(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const first = fields.next() orelse continue;
        if (first[0] == '#') continue;
        if (!std.mem.eql(u8, first, name)) continue;
        return fields.next();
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
    try testing.expectEqualStrings("SERIAL-A", lookup(text, "kc705").?);
    try testing.expectEqualStrings("SERIAL-B", lookup(text, "arty-s7").?);
    try testing.expectEqual(@as(?[]const u8, null), lookup(text, "nexys"));
}

test "lookup does not match a comment or a name prefix" {
    const text = "#kc705 HIDDEN\nkc705x OTHER\nkc705\n";
    try testing.expectEqual(@as(?[]const u8, null), lookup(text, "kc705"));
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
