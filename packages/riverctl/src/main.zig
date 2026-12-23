//! riverctl: talk to a River board over the RCP JTAG chain.

const std = @import("std");
const rcp_link = @import("rcp_link");
const client_mod = @import("client.zig");
const boards = @import("boards.zig");

const rcp_chain = 3;
const default_tck_khz = 30000;
const max_image_bytes = 4 << 30;

pub const usage =
    \\usage: riverctl [options] <command>
    \\
    \\commands:
    \\  info                          show the SoC, memory, cores and transports
    \\  flash-blk <dev> <image> [--lba N]
    \\                                write the image to block device <dev> from
    \\                                sector N (default 0), then compare hashes
    \\  reboot [--rcp]                reset the SoC. With --rcp the board boots
    \\                                into RCP mode, else into its normal boot
    \\
    \\options:
    \\  --serial S      adapter serial string
    \\  --board NAME    adapter serial from the board table
    \\  --tck-khz N     JTAG clock in kHz (default 30000)
    \\  --timeout-scale X  multiply every reply timeout by X (default 1), for slow boards
    \\  --help          show this text
    \\
    \\--serial overrides --board. The board table is the file
    \\$XDG_CONFIG_HOME/riverctl/boards, else ~/.config/riverctl/boards.
    \\Each line holds a board name and an adapter serial, split by spaces:
    \\
    \\  kc705 210203AF54AC
    \\
    \\A line that starts with # is a comment.
    \\
;

const Command = union(enum) {
    help,
    info,
    flash_blk: struct { dev: u8, image: []const u8, lba: u64 },
    reboot: struct { rcp: bool },
};

const Options = struct {
    serial: ?[]const u8 = null,
    board: ?[]const u8 = null,
    tck_khz: u32 = default_tck_khz,
    timeout_scale: f64 = 1,
    command: Command = .help,
};

const ParseError = error{ BadUsage, UnknownOption, UnknownCommand, MissingValue, BadNumber };

/// Options may stand before or after the command.
fn parseArgs(args: []const []const u8) ParseError!Options {
    var options: Options = .{};
    var name: ?[]const u8 = null;
    var rcp = false;
    var lba: u64 = 0;
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            options.command = .help;
            return options;
        } else if (std.mem.eql(u8, arg, "--serial")) {
            i += 1;
            options.serial = if (i < args.len) args[i] else return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--board")) {
            i += 1;
            options.board = if (i < args.len) args[i] else return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--tck-khz")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.tck_khz = std.fmt.parseInt(u32, args[i], 10) catch return error.BadNumber;
            if (options.tck_khz == 0) return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--timeout-scale")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.timeout_scale = std.fmt.parseFloat(f64, args[i]) catch return error.BadNumber;
            if (!std.math.isFinite(options.timeout_scale) or options.timeout_scale <= 0) return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--lba")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            lba = std.fmt.parseInt(u64, args[i], 0) catch return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--rcp")) {
            rcp = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else if (name == null) {
            name = arg;
        } else {
            if (positional_len == positional.len) return error.BadUsage;
            positional[positional_len] = arg;
            positional_len += 1;
        }
    }

    const command = name orelse return error.BadUsage;
    if (std.mem.eql(u8, command, "info")) {
        if (positional_len != 0 or rcp or lba != 0) return error.BadUsage;
        options.command = .info;
    } else if (std.mem.eql(u8, command, "flash-blk")) {
        if (positional_len != 2 or rcp) return error.BadUsage;
        const dev = std.fmt.parseInt(u8, positional[0], 0) catch return error.BadNumber;
        options.command = .{ .flash_blk = .{ .dev = dev, .image = positional[1], .lba = lba } };
    } else if (std.mem.eql(u8, command, "reboot")) {
        if (positional_len != 0 or lba != 0) return error.BadUsage;
        options.command = .{ .reboot = .{ .rcp = rcp } };
    } else {
        return error.UnknownCommand;
    }
    return options;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err = std.Io.File.stderr().writer(io, &err_buf);

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = parseArgs(@ptrCast(args[1..])) catch |e| {
        try err.interface.print("riverctl: {s}\n\n{s}", .{ @errorName(e), usage });
        try err.interface.flush();
        std.process.exit(2);
    };

    if (options.command == .help) {
        try out.interface.writeAll(usage);
        try out.interface.flush();
        return;
    }

    const failure = run(init, options, &out.interface) catch |e| {
        try out.interface.flush();
        try err.interface.print("riverctl: {s}\n", .{@errorName(e)});
        try err.interface.flush();
        std.process.exit(1);
    };
    try out.interface.flush();
    if (failure) std.process.exit(1);
}

/// Returns true when the command ran and its check failed.
fn run(init: std.process.Init, options: Options, out: *std.Io.Writer) !bool {
    const gpa = init.gpa;
    const io = init.io;

    const serial = try pickSerial(init, options);
    defer gpa.free(serial);

    // Read the image before the adapter opens, so a bad path costs no scan.
    var image: []u8 = &.{};
    defer gpa.free(image);
    switch (options.command) {
        .flash_blk => |flash| {
            image = try std.Io.Dir.cwd().readFileAlloc(io, flash.image, gpa, .limited(max_image_bytes));
            if (image.len == 0) return error.EmptyImage;
        },
        else => {},
    }

    var link = try rcp_link.Link.open(gpa, serial, rcp_chain, .{ .tck_khz = options.tck_khz });
    defer link.close();
    var client: client_mod.Client(rcp_link.Link) = try .init(gpa, &link);
    defer client.deinit();
    client.timeout_scale = options.timeout_scale;

    execute(&client, options.command, image, out) catch |e| switch (e) {
        error.HashMismatch => return true,
        error.Remote => {
            const remote = client.remote;
            try out.print("board error {d} at sector {d}: {s}\n", .{ remote.code, remote.lba, remote.msg });
            return true;
        },
        else => return e,
    };
    return false;
}

fn execute(
    client: *client_mod.Client(rcp_link.Link),
    command: Command,
    image: []const u8,
    out: *std.Io.Writer,
) !void {
    switch (command) {
        .help => unreachable,
        .info => try client_mod.writeInfo(out, try client.info()),
        .flash_blk => |flash| try client.flashBlk(flash.dev, flash.lba, image, out),
        .reboot => |reboot| {
            try client.reboot(reboot.rcp);
            try out.writeAll(if (reboot.rcp) "reset, board boots into RCP\n" else "reset\n");
        },
    }
}

/// The caller owns the result.
fn pickSerial(init: std.process.Init, options: Options) ![]u8 {
    const gpa = init.gpa;
    if (options.serial) |serial| return gpa.dupe(u8, serial);
    const name = options.board orelse {
        std.log.err("give --serial or --board", .{});
        return error.NoAdapter;
    };

    const env = init.environ_map;
    const path = try boards.tablePath(gpa, env.get("XDG_CONFIG_HOME"), env.get("HOME"));
    defer gpa.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(64 * 1024)) catch |e| {
        std.log.err("cannot read the board table {s}: {s}", .{ path, @errorName(e) });
        return e;
    };
    defer gpa.free(text);
    const serial = boards.lookup(text, name) orelse {
        std.log.err("board {s} has no serial in {s}", .{ name, path });
        return error.UnknownBoard;
    };
    return gpa.dupe(u8, serial);
}

const testing = std.testing;

test {
    _ = client_mod;
    _ = boards;
}

test "info takes options on either side" {
    const options = try parseArgs(&.{ "--board", "kc705", "info", "--tck-khz", "10000" });
    try testing.expectEqualStrings("kc705", options.board.?);
    try testing.expectEqual(@as(u32, 10000), options.tck_khz);
    try testing.expect(options.command == .info);
}

test "flash-blk takes the device, image and lba" {
    const options = try parseArgs(&.{ "flash-blk", "1", "disk.img", "--lba", "0x800", "--serial", "S" });
    const flash = options.command.flash_blk;
    try testing.expectEqual(@as(u8, 1), flash.dev);
    try testing.expectEqualStrings("disk.img", flash.image);
    try testing.expectEqual(@as(u64, 0x800), flash.lba);
    try testing.expectEqualStrings("S", options.serial.?);
}

test "reboot takes --rcp and the default clock is 30 MHz" {
    const options = try parseArgs(&.{ "reboot", "--rcp" });
    try testing.expect(options.command.reboot.rcp);
    try testing.expectEqual(@as(u32, 30000), options.tck_khz);
    try testing.expect(!(try parseArgs(&.{"reboot"})).command.reboot.rcp);
}

test "bad arguments give a named error" {
    try testing.expectError(error.BadUsage, parseArgs(&.{}));
    try testing.expectError(error.UnknownCommand, parseArgs(&.{"erase"}));
    try testing.expectError(error.UnknownOption, parseArgs(&.{ "reboot", "--soc" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "flash-blk", "0" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--rcp" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{ "info", "--serial" }));
    try testing.expectError(error.BadNumber, parseArgs(&.{ "info", "--tck-khz", "0" }));
    try testing.expectError(error.BadNumber, parseArgs(&.{ "flash-blk", "x", "f" }));
}

test "timeout-scale takes a float or an integer" {
    try testing.expectEqual(@as(f64, 2.5), (try parseArgs(&.{ "info", "--timeout-scale", "2.5" })).timeout_scale);
    try testing.expectEqual(@as(f64, 4), (try parseArgs(&.{ "--timeout-scale", "4", "info" })).timeout_scale);
    try testing.expectEqual(@as(f64, 1), (try parseArgs(&.{"info"})).timeout_scale);
    try testing.expectError(error.BadNumber, parseArgs(&.{ "info", "--timeout-scale", "0" }));
    try testing.expectError(error.BadNumber, parseArgs(&.{ "info", "--timeout-scale", "x" }));
}
