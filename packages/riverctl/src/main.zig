//! riverctl: talk to a River board over the RCP JTAG chain or over Ethernet.

const std = @import("std");
const proto = @import("rcp_proto");
const rcp_link = @import("rcp_link");
const rcp_net = @import("rcp_net");
const client_mod = @import("client.zig");
const boards = @import("boards.zig");
const fdt = @import("fdt.zig");

const rcp_chain = 3;
const default_tck_khz = 30000;
const max_image_bytes = 4 << 30;
const max_dtb_bytes = 1 << 20;

pub const usage =
    \\usage: riverctl [options] <command>
    \\
    \\commands:
    \\  info                          show the SoC, memory, cores and transports
    \\  flash-blk <dev> <image> [--lba N] [--verify]
    \\                                write the image to block device <dev> from
    \\                                sector N (default 0). With --verify the board
    \\                                hashes the range and the hashes must match
    \\  reboot [--rcp]                reset the SoC. With --rcp the board boots
    \\                                into RCP mode, else into its normal boot
    \\  net-up [--ip A.B.C.D/N --gw A.B.C.D]
    \\                                start Ethernet over JTAG, with DHCP or the
    \\                                static address, and print IP, port and token
    \\
    \\options:
    \\  --serial S      adapter serial string. With --board it replaces the
    \\                  table serial and the TAP fields still apply
    \\  --board NAME    adapter serial and TAP fields from the board table
    \\  --tck-khz N     JTAG clock in kHz (default 30000, or the ASIC TAP limit)
    \\  --jtag-ir N     use the River ASIC TAP with the RCP on instruction N
    \\                  (0x18 on Stream), not a BSCANE2 user chain
    \\  --bus-khz N     SoC bus clock in kHz. The ASIC TAP needs TCK at most
    \\                  1/8 of it. Without it the limit is 1500 kHz
    \\  --channel a|b  FTDI channel of the JTAG adapter (default a, b on the Nexys Video)
    \\  --dtb FILE      take the TAP from the river,ctrl-proto node in FILE
    \\  --timeout-scale X  multiply every reply timeout by X (default 1), for slow boards
    \\  --net           start Ethernet over JTAG, then run the command over TCP
    \\  --ip A.B.C.D/N  static address for net-up or --net, needs --gw
    \\                  (without it the board asks for DHCP)
    \\  --gw A.B.C.D    gateway for the static address
    \\  --connect IP:PORT  run the command over TCP with no JTAG, needs --token
    \\  --token HEX     session token for --connect, 32 hex characters
    \\  --help          show this text
    \\
    \\--serial replaces only the adapter serial of --board. The board table is the file
    \\$XDG_CONFIG_HOME/riverctl/boards, else ~/.config/riverctl/boards.
    \\Each line holds a board name and an adapter serial, split by spaces:
    \\
    \\  kc705 210203AF54AC
    \\
    \\An ASIC board adds the fields of --jtag-ir and --bus-khz:
    \\
    \\  stream 210203AF54AD jtag-ir=0x18 bus-khz=12000
    \\
    \\A line that starts with # is a comment. An option overrides the board
    \\table, and the board table overrides --dtb.
    \\
;

const Command = union(enum) {
    help,
    info,
    flash_blk: struct { dev: u8, image: []const u8, lba: u64, verify: bool = false },
    reboot: struct { rcp: bool },
    net_up,
};

const Static = struct { ip: u32, prefix: u8, gw: u32 };
const Target = struct { ip: u32, port: u16 };

const Options = struct {
    serial: ?[]const u8 = null,
    board: ?[]const u8 = null,
    /// Null takes the default of the TAP.
    tck_khz: ?u32 = null,
    jtag_ir: ?u5 = null,
    bus_khz: ?u32 = null,
    port: ?rcp_link.Port = null,
    dtb: ?[]const u8 = null,
    timeout_scale: f64 = 1,
    /// Run the command over TCP after a NET_UP over JTAG.
    net: bool = false,
    /// The address for NET_UP. Null asks for DHCP.
    static: ?Static = null,
    connect: ?Target = null,
    token: ?[proto.token_len]u8 = null,
    command: Command = .help,
};

const ParseError = error{
    BadUsage,
    UnknownOption,
    UnknownCommand,
    MissingValue,
    BadNumber,
    BadAddress,
    BadToken,
};

/// Options may stand before or after the command.
fn parseArgs(args: []const []const u8) ParseError!Options {
    var options: Options = .{};
    var name: ?[]const u8 = null;
    var rcp = false;
    var verify = false;
    var lba: u64 = 0;
    var cidr: ?Cidr = null;
    var gw: ?u32 = null;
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
            const khz = std.fmt.parseInt(u32, args[i], 10) catch return error.BadNumber;
            if (khz == 0) return error.BadNumber;
            options.tck_khz = khz;
        } else if (std.mem.eql(u8, arg, "--jtag-ir")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.jtag_ir = std.fmt.parseInt(u5, args[i], 0) catch return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--bus-khz")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const khz = std.fmt.parseInt(u32, args[i], 10) catch return error.BadNumber;
            if (khz < rcp_link.min_bus_khz) return error.BadNumber;
            options.bus_khz = khz;
        } else if (std.mem.eql(u8, arg, "--channel")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.port = std.meta.stringToEnum(rcp_link.Port, args[i]) orelse return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--dtb")) {
            i += 1;
            options.dtb = if (i < args.len) args[i] else return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--timeout-scale")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.timeout_scale = std.fmt.parseFloat(f64, args[i]) catch return error.BadNumber;
            if (!std.math.isFinite(options.timeout_scale) or options.timeout_scale <= 0) return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--lba")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            lba = std.fmt.parseInt(u64, args[i], 0) catch return error.BadNumber;
        } else if (std.mem.eql(u8, arg, "--verify")) {
            verify = true;
        } else if (std.mem.eql(u8, arg, "--rcp")) {
            rcp = true;
        } else if (std.mem.eql(u8, arg, "--net")) {
            options.net = true;
        } else if (std.mem.eql(u8, arg, "--ip")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cidr = try parseCidr(args[i]);
        } else if (std.mem.eql(u8, arg, "--gw")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            gw = try parseIp4(args[i]);
        } else if (std.mem.eql(u8, arg, "--connect")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.connect = try parseTarget(args[i]);
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            options.token = try parseToken(args[i]);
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
        options.command = .{ .flash_blk = .{ .dev = dev, .image = positional[1], .lba = lba, .verify = verify } };
    } else if (std.mem.eql(u8, command, "reboot")) {
        if (positional_len != 0 or lba != 0) return error.BadUsage;
        options.command = .{ .reboot = .{ .rcp = rcp } };
    } else if (std.mem.eql(u8, command, "net-up")) {
        if (positional_len != 0 or rcp or lba != 0 or options.net or options.connect != null) return error.BadUsage;
        options.command = .net_up;
    } else {
        return error.UnknownCommand;
    }

    // A static address needs both parts, and only a NET_UP uses it.
    if ((cidr == null) != (gw == null)) return error.BadUsage;
    if (cidr) |address| {
        if (options.command != .net_up and !options.net) return error.BadUsage;
        options.static = .{ .ip = address.ip, .prefix = address.prefix, .gw = gw.? };
    }
    if (verify and options.command != .flash_blk) return error.BadUsage;
    if (options.net and options.connect != null) return error.BadUsage;
    if ((options.connect == null) != (options.token == null)) return error.BadUsage;
    return options;
}

const Cidr = struct { ip: u32, prefix: u8 };

/// Reads "A.B.C.D" as a number with the first byte highest.
fn parseIp4(text: []const u8) ParseError!u32 {
    const address = std.Io.net.Ip4Address.parse(text, 0) catch return error.BadAddress;
    return std.mem.readInt(u32, &address.bytes, .big);
}

fn parseCidr(text: []const u8) ParseError!Cidr {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.BadAddress;
    const prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return error.BadAddress;
    if (prefix > 32) return error.BadAddress;
    return .{ .ip = try parseIp4(text[0..slash]), .prefix = prefix };
}

fn parseTarget(text: []const u8) ParseError!Target {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.BadAddress;
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return error.BadAddress;
    if (port == 0) return error.BadAddress;
    return .{ .ip = try parseIp4(text[0..colon]), .port = port };
}

fn parseToken(text: []const u8) ParseError![proto.token_len]u8 {
    var token: [proto.token_len]u8 = undefined;
    if (text.len != token.len * 2) return error.BadToken;
    _ = std.fmt.hexToBytes(&token, text) catch return error.BadToken;
    if (std.mem.allEqual(u8, &token, 0)) return error.BadToken;
    return token;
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

    if (options.connect) |target| {
        return runOverNet(gpa, options, target, options.token.?, image, out);
    }

    var dt_chain: ?rcp_link.Chain = null;
    if (options.dtb) |path| {
        const blob = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_dtb_bytes));
        defer gpa.free(blob);
        const node = fdt.findRcp(blob) catch |e| {
            std.log.err("{s} has no river,ctrl-proto node that riverctl can read: {s}", .{ path, @errorName(e) });
            return e;
        };
        dt_chain = chainFromDt(node) catch |e| {
            std.log.err("the river,ctrl-proto node in {s} gives no JTAG chain", .{path});
            return e;
        };
    }

    const board = try pickBoard(init, options);
    defer gpa.free(board.serial);

    const chain = pickChain(options.jtag_ir orelse board.jtag_ir, dt_chain);
    const bus_khz = options.bus_khz orelse board.bus_khz;
    if (chain == .asic and bus_khz == null) {
        std.log.warn("no bus clock, the TCK limit assumes a {d} kHz bus. Give --bus-khz for another clock", .{rcp_link.default_bus_khz});
    }
    const tck_khz = pickTck(chain, options.tck_khz, bus_khz) catch |e| {
        std.log.err("TCK is above {d} kHz, 1/8 of the ASIC bus clock. Give --bus-khz or a slower --tck-khz", .{
            rcp_link.asicMaxTckKhz(bus_khz),
        });
        return e;
    };

    var link = try rcp_link.Link.open(gpa, board.serial, chain, .{
        .tck_khz = tck_khz,
        .port = options.port orelse board.port orelse .a,
    });
    defer link.close();
    var client: client_mod.Client(rcp_link.Link) = try .init(gpa, &link);
    defer client.deinit();
    client.timeout_scale = options.timeout_scale;

    if (options.command != .net_up and !options.net) {
        return runCommand(&client, options, .jtag, image, out);
    }

    const reply = netUp(&client, io, options.static) catch |e| return outcome(&client, e, out);
    if (options.command == .net_up) {
        try writeNetUp(out, reply);
        return false;
    }
    try out.print("network up at ", .{});
    try writeIp(out, reply.ip);
    try out.print(":{d}\n", .{reply.port});
    return runOverNet(gpa, options, .{ .ip = reply.ip, .port = reply.port }, reply.token, image, out);
}

fn runOverNet(
    gpa: std.mem.Allocator,
    options: Options,
    target: Target,
    token: [proto.token_len]u8,
    image: []const u8,
    out: *std.Io.Writer,
) !bool {
    var link = try rcp_net.Link.open(gpa, target.ip, target.port, token);
    defer link.close();
    var client: client_mod.Client(rcp_net.Link) = try .init(gpa, &link);
    defer client.deinit();
    client.timeout_scale = options.timeout_scale;
    return runCommand(&client, options, .ethernet, image, out);
}

/// Asks the board to start Ethernet. The host makes the token, because the
/// board has no random source.
fn netUp(client: *client_mod.Client(rcp_link.Link), io: std.Io, static: ?Static) !proto.NetUpReply {
    var request: proto.NetUp = .{
        .mode = if (static == null) .dhcp else .static,
        .ip = if (static) |s| s.ip else 0,
        .prefix = if (static) |s| s.prefix else 0,
        .gw = if (static) |s| s.gw else 0,
        .token = undefined,
    };
    while (true) {
        io.random(&request.token);
        if (!std.mem.allEqual(u8, &request.token, 0)) break;
    }
    return client.netUp(request);
}

fn writeIp(out: *std.Io.Writer, ip: u32) !void {
    const bytes: [4]u8 = @bitCast(std.mem.nativeToBig(u32, ip));
    try out.print("{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
}

fn writeNetUp(out: *std.Io.Writer, reply: proto.NetUpReply) !void {
    try out.writeAll("ip ");
    try writeIp(out, reply.ip);
    try out.print("/{d}\ngateway ", .{reply.prefix});
    try writeIp(out, reply.gw);
    try out.print("\nport {d}\ntoken {x}\n", .{ reply.port, &reply.token });
}

fn runCommand(
    client: anytype,
    options: Options,
    transport: client_mod.Transport,
    image: []const u8,
    out: *std.Io.Writer,
) !bool {
    execute(client, options.command, transport, image, out) catch |e| return outcome(client, e, out);
    return false;
}

/// Turns a command error into the failure flag, or passes it on.
fn outcome(client: anytype, e: anyerror, out: *std.Io.Writer) !bool {
    switch (e) {
        error.HashMismatch => return true,
        error.Remote => {
            const remote = client.remote;
            try out.print("board error {d} at sector {d}: {s}\n", .{ remote.code, remote.lba, remote.msg });
            return true;
        },
        else => return e,
    }
}

fn execute(
    client: anytype,
    command: Command,
    transport: client_mod.Transport,
    image: []const u8,
    out: *std.Io.Writer,
) !void {
    switch (command) {
        .help, .net_up => unreachable,
        .info => try client_mod.writeInfo(out, try client.info(), transport),
        .flash_blk => |flash| try client.flashBlk(flash.dev, flash.lba, image, .{
            .stream = transport == .ethernet,
            .verify = flash.verify,
        }, out),
        .reboot => |reboot| {
            try client.reboot(reboot.rcp);
            try out.writeAll(if (reboot.rcp) "reset, board boots into RCP\n" else "reset\n");
        },
    }
}

/// The TAP that a `river,ctrl-proto` node names. genip writes
/// `river,jtag-chain` for a BSCANE2 chain and `river,jtag-ir` for the ASIC TAP.
fn chainFromDt(node: fdt.RcpNode) error{BadChain}!rcp_link.Chain {
    if (node.jtag_ir != null and node.jtag_chain != null) return error.BadChain;
    if (node.jtag_ir) |value| {
        return .{ .asic = std.math.cast(u5, value) orelse return error.BadChain };
    }
    const chain = node.jtag_chain orelse return error.BadChain;
    if (chain < 1 or chain > 4) return error.BadChain;
    return .{ .bscan = @intCast(chain) };
}

/// An ASIC instruction from the options or the board table comes first,
/// then the device tree, then BSCANE2 chain 3.
fn pickChain(jtag_ir: ?u5, dt_chain: ?rcp_link.Chain) rcp_link.Chain {
    if (jtag_ir) |value| return .{ .asic = value };
    return dt_chain orelse .{ .bscan = rcp_chain };
}

/// The TCK rate for `chain`. The ASIC TAP refuses a rate above 1/8 of its
/// bus clock and takes that limit when `requested` is null.
fn pickTck(chain: rcp_link.Chain, requested: ?u32, bus_khz: ?u32) error{TckTooFast}!u32 {
    switch (chain) {
        .bscan => return requested orelse default_tck_khz,
        .asic => {
            const max = rcp_link.asicMaxTckKhz(bus_khz);
            const tck = requested orelse max;
            if (tck > max) return error.TckTooFast;
            return tck;
        },
    }
}

/// The board to use. `serial` replaces the serial of `entry` and keeps its
/// TAP fields. Null when neither gives a serial.
fn mergeBoard(serial: ?[]const u8, entry: ?boards.Entry) ?boards.Entry {
    var merged: boards.Entry = entry orelse .{ .serial = serial orelse return null };
    if (serial) |value| merged.serial = value;
    return merged;
}

/// The caller owns `serial`.
fn pickBoard(init: std.process.Init, options: Options) !boards.Entry {
    const gpa = init.gpa;
    const name = options.board orelse {
        const entry = mergeBoard(options.serial, null) orelse {
            std.log.err("give --serial or --board", .{});
            return error.NoAdapter;
        };
        return .{ .serial = try gpa.dupe(u8, entry.serial) };
    };

    const env = init.environ_map;
    const path = try boards.tablePath(gpa, env.get("XDG_CONFIG_HOME"), env.get("HOME"));
    defer gpa.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(64 * 1024)) catch |e| {
        std.log.err("cannot read the board table {s}: {s}", .{ path, @errorName(e) });
        return e;
    };
    defer gpa.free(text);
    const found = boards.lookup(text, name) catch |e| {
        std.log.err("board {s} has a bad field in {s}", .{ name, path });
        return e;
    } orelse {
        std.log.err("board {s} has no serial in {s}", .{ name, path });
        return error.UnknownBoard;
    };
    var entry = mergeBoard(options.serial, found).?;
    entry.serial = try gpa.dupe(u8, entry.serial);
    return entry;
}

const testing = std.testing;

test {
    _ = client_mod;
    _ = boards;
    _ = fdt;
    _ = rcp_net;
}

test "info takes options on either side" {
    const options = try parseArgs(&.{ "--board", "kc705", "info", "--tck-khz", "10000" });
    try testing.expectEqualStrings("kc705", options.board.?);
    try testing.expectEqual(@as(?u32, 10000), options.tck_khz);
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

test "flash-blk verifies only with --verify, and --verify needs flash-blk" {
    const plain = try parseArgs(&.{ "flash-blk", "0", "d.img" });
    try testing.expect(!plain.command.flash_blk.verify);
    const checked = try parseArgs(&.{ "flash-blk", "0", "d.img", "--verify" });
    try testing.expect(checked.command.flash_blk.verify);
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--verify" }));
}

test "reboot takes --rcp and the default clock is 30 MHz" {
    const options = try parseArgs(&.{ "reboot", "--rcp" });
    try testing.expect(options.command.reboot.rcp);
    try testing.expectEqual(@as(?u32, null), options.tck_khz);
    try testing.expectEqual(@as(u32, 30000), try pickTck(.{ .bscan = rcp_chain }, options.tck_khz, null));
    try testing.expect(!(try parseArgs(&.{"reboot"})).command.reboot.rcp);
}

test "the ASIC TAP options parse, with the instruction in hex" {
    const options = try parseArgs(&.{ "info", "--jtag-ir", "0x18", "--bus-khz", "12000", "--dtb", "s.dtb" });
    try testing.expectEqual(@as(?u5, 0x18), options.jtag_ir);
    try testing.expectEqual(@as(?u32, 12000), options.bus_khz);
    try testing.expectEqualStrings("s.dtb", options.dtb.?);
    try testing.expectError(error.BadNumber, parseArgs(&.{ "info", "--jtag-ir", "32" }));
    try testing.expectError(error.BadNumber, parseArgs(&.{ "info", "--bus-khz", "7" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{ "info", "--dtb" }));
}

test "the FPGA TCK takes any rate the option gives, with no bus clock limit" {
    try testing.expectEqual(@as(u32, 30000), try pickTck(.{ .bscan = 3 }, 30000, 12000));
    try testing.expectEqual(@as(u32, 5000), try pickTck(.{ .bscan = 3 }, 5000, null));
}

test "the ASIC TCK is capped at 1/8 of the bus clock" {
    const asic: rcp_link.Chain = .{ .asic = 0x18 };
    try testing.expectEqual(@as(u32, 1500), try pickTck(asic, null, 12000));
    try testing.expectEqual(@as(u32, 1500), try pickTck(asic, 1500, 12000));
    try testing.expectError(error.TckTooFast, pickTck(asic, 1501, 12000));
    try testing.expectEqual(@as(u32, 6000), try pickTck(asic, null, 48000));
    try testing.expectEqual(@as(u32, 1), try pickTck(asic, null, rcp_link.min_bus_khz));
}

test "the ASIC TCK without the bus clock refuses a rate above 1.5 MHz" {
    const asic: rcp_link.Chain = .{ .asic = 0x18 };
    try testing.expectEqual(@as(u32, 1500), try pickTck(asic, null, null));
    try testing.expectEqual(@as(u32, 1000), try pickTck(asic, 1000, null));
    try testing.expectError(error.TckTooFast, pickTck(asic, 1501, null));
    try testing.expectError(error.TckTooFast, pickTck(asic, 30000, null));
}

test "a device tree with river,jtag-ir chooses the ASIC TAP and its TCK limit" {
    var dtb: fdt.TestDtb = .{};
    dtb.begin("");
    dtb.begin("rcp@10001000");
    dtb.prop("compatible", "river,ctrl-proto\x00");
    dtb.propU32("river,jtag-ir", 0x18);
    dtb.end();
    dtb.end();
    const chain = try chainFromDt(try fdt.findRcp(dtb.finish()));
    try testing.expectEqual(rcp_link.Chain{ .asic = 0x18 }, chain);
    try testing.expectEqual(@as(u3, 5), chain.irLen());
    try testing.expectEqual(@as(u32, 1500), try pickTck(chain, null, null));
}

test "the chain is BSCANE2 chain 3 unless an ASIC instruction or a device tree is given" {
    try testing.expectEqual(rcp_link.Chain{ .bscan = 3 }, pickChain(null, null));
    try testing.expectEqual(rcp_link.Chain{ .asic = 0x18 }, pickChain(0x18, null));
    try testing.expectEqual(rcp_link.Chain{ .asic = 0x18 }, pickChain(null, .{ .asic = 0x18 }));
    try testing.expectEqual(rcp_link.Chain{ .asic = 0x18 }, pickChain(0x18, .{ .bscan = 3 }));
    try testing.expectEqual(rcp_link.Chain{ .bscan = 2 }, pickChain(null, .{ .bscan = 2 }));
}

test "a device tree with river,jtag-chain keeps the BSCANE2 chain" {
    try testing.expectEqual(rcp_link.Chain{ .bscan = 3 }, try chainFromDt(.{ .jtag_chain = 3 }));
    try testing.expectEqual(rcp_link.Chain{ .bscan = 1 }, try chainFromDt(.{ .jtag_chain = 1 }));
}

test "a device tree chain out of range, missing or given twice is refused" {
    try testing.expectError(error.BadChain, chainFromDt(.{}));
    try testing.expectError(error.BadChain, chainFromDt(.{ .jtag_ir = 32 }));
    try testing.expectError(error.BadChain, chainFromDt(.{ .jtag_chain = 0 }));
    try testing.expectError(error.BadChain, chainFromDt(.{ .jtag_chain = 5 }));
    try testing.expectError(error.BadChain, chainFromDt(.{ .jtag_chain = 3, .jtag_ir = 0x18 }));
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

test "net-up takes no address, or a static one with a gateway" {
    const dhcp = try parseArgs(&.{ "net-up", "--serial", "S" });
    try testing.expect(dhcp.command == .net_up);
    try testing.expect(dhcp.static == null);

    const fixed = try parseArgs(&.{ "net-up", "--ip", "192.168.1.192/24", "--gw", "192.168.1.1" });
    try testing.expectEqual(@as(u32, 0xC0A801C0), fixed.static.?.ip);
    try testing.expectEqual(@as(u8, 24), fixed.static.?.prefix);
    try testing.expectEqual(@as(u32, 0xC0A80101), fixed.static.?.gw);
}

test "--net runs a command over TCP and takes the same static address" {
    const dhcp = try parseArgs(&.{ "--net", "info" });
    try testing.expect(dhcp.net);
    try testing.expect(dhcp.static == null);
    try testing.expect(dhcp.command == .info);

    const fixed = try parseArgs(&.{ "flash-blk", "1", "d.img", "--net", "--gw", "10.0.0.1", "--ip", "10.0.0.9/8" });
    try testing.expect(fixed.net);
    try testing.expectEqual(@as(u8, 8), fixed.static.?.prefix);
    try testing.expectEqual(@as(u32, 0x0A000001), fixed.static.?.gw);
}

test "--connect and --token skip JTAG" {
    const options = try parseArgs(&.{
        "info", "--connect", "192.168.1.192:7700", "--token", "000102030405060708090a0b0c0d0e0f",
    });
    try testing.expectEqual(@as(u32, 0xC0A801C0), options.connect.?.ip);
    try testing.expectEqual(@as(u16, 7700), options.connect.?.port);
    try testing.expectEqual(@as(u8, 0x0f), options.token.?[15]);
    try testing.expect(!options.net);
}

test "network options reject a bad mix or a bad value" {
    const token = "000102030405060708090a0b0c0d0e0f";
    try testing.expectError(error.BadUsage, parseArgs(&.{ "net-up", "--ip", "1.2.3.4/24" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "net-up", "--gw", "1.2.3.1" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--ip", "1.2.3.4/24", "--gw", "1.2.3.1" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "net-up", "--net" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "net-up", "--connect", "1.2.3.4:7700", "--token", token }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--net", "--connect", "1.2.3.4:7700", "--token", token }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--connect", "1.2.3.4:7700" }));
    try testing.expectError(error.BadUsage, parseArgs(&.{ "info", "--token", token }));
    try testing.expectError(error.BadAddress, parseArgs(&.{ "net-up", "--ip", "1.2.3.4", "--gw", "1.2.3.1" }));
    try testing.expectError(error.BadAddress, parseArgs(&.{ "net-up", "--ip", "1.2.3.4/33", "--gw", "1.2.3.1" }));
    try testing.expectError(error.BadAddress, parseArgs(&.{ "info", "--connect", "1.2.3.4", "--token", token }));
    try testing.expectError(error.BadAddress, parseArgs(&.{ "info", "--connect", "1.2.3:7700", "--token", token }));
    try testing.expectError(error.BadAddress, parseArgs(&.{ "info", "--connect", "1.2.3.4:0", "--token", token }));
    try testing.expectError(error.BadToken, parseArgs(&.{ "info", "--connect", "1.2.3.4:7700", "--token", "abcd" }));
    try testing.expectError(error.BadToken, parseArgs(&.{ "info", "--connect", "1.2.3.4:7700", "--token", "00000000000000000000000000000000" }));
    try testing.expectError(error.BadToken, parseArgs(&.{ "info", "--connect", "1.2.3.4:7700", "--token", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{ "info", "--connect" }));
}

test "netUp writes IP, port and token in the text riverctl prints" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const token = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try writeNetUp(&out.writer, .{ .ip = 0xC0A801C0, .prefix = 24, .gw = 0xC0A80101, .port = 7700, .token = token });
    try testing.expectEqualStrings(
        \\ip 192.168.1.192/24
        \\gateway 192.168.1.1
        \\port 7700
        \\token 000102030405060708090a0b0c0d0e0f
        \\
    , out.written());
}

test "mergeBoard lets --serial replace only the serial of a board" {
    const board: boards.Entry = .{ .serial = "TABLE", .jtag_ir = 0x18, .bus_khz = 12000 };
    const merged = mergeBoard("CLI", board).?;
    try testing.expectEqualStrings("CLI", merged.serial);
    try testing.expectEqual(@as(?u5, 0x18), merged.jtag_ir);
    try testing.expectEqual(@as(?u32, 12000), merged.bus_khz);
    try testing.expectEqualStrings("TABLE", mergeBoard(null, board).?.serial);
}

test "mergeBoard takes --serial alone with no board table" {
    const merged = mergeBoard("CLI", null).?;
    try testing.expectEqualStrings("CLI", merged.serial);
    try testing.expectEqual(@as(?u5, null), merged.jtag_ir);
    try testing.expectEqual(@as(?boards.Entry, null), mergeBoard(null, null));
}
