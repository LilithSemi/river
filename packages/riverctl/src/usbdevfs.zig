//! One USB interface through Linux usbdevfs ioctls. Structs and request
//! numbers come from linux/usbdevice_fs.h.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const IOCTL = linux.IOCTL;
const log = std.log.scoped(.usbdevfs);

pub const Error = error{
    NotFound,
    DuplicateSerial,
    AccessDenied,
    Busy,
    NoDevice,
    Timeout,
    Pipe,
    Interrupted,
    Unexpected,
};

const CtrlTransfer = extern struct {
    request_type: u8,
    request: u8,
    value: u16,
    index: u16,
    length: u16,
    timeout_ms: u32,
    data: ?*anyopaque,
};

const BulkTransfer = extern struct {
    ep: c_uint,
    len: c_uint,
    timeout_ms: c_uint,
    data: ?*anyopaque,
};

const IoctlArg = extern struct {
    ifno: c_int,
    ioctl_code: c_int,
    data: ?*anyopaque,
};

const max_driver_name = 255;

const GetDriver = extern struct {
    interface: c_uint,
    driver: [max_driver_name + 1]u8,
};

const DisconnectClaim = extern struct {
    interface: c_uint,
    flags: c_uint,
    driver: [max_driver_name + 1]u8,
};

const control_req = IOCTL.IOWR('U', 0, CtrlTransfer);
const bulk_req = IOCTL.IOWR('U', 2, BulkTransfer);
const getdriver_req = IOCTL.IOW('U', 8, GetDriver);
const release_req = IOCTL.IOR('U', 16, c_uint);
const ioctl_req = IOCTL.IOWR('U', 18, IoctlArg);
const connect_req = IOCTL.IO('U', 23);
const disconnect_claim_req = IOCTL.IOR('U', 27, DisconnectClaim);
const disconnect_claim_except_driver = 0x02;

comptime {
    if (builtin.cpu.arch == .x86_64) {
        std.debug.assert(control_req == 0xc0185500);
        std.debug.assert(bulk_req == 0xc0185502);
        std.debug.assert(getdriver_req == 0x41045508);
        std.debug.assert(release_req == 0x80045510);
        std.debug.assert(ioctl_req == 0xc0105512);
        std.debug.assert(connect_req == 0x5517);
        std.debug.assert(disconnect_claim_req == 0x8108551b);
    }
}

fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOENT => error.NotFound,
        .ACCES, .PERM => error.AccessDenied,
        .BUSY => error.Busy,
        .NODEV => error.NoDevice,
        .TIMEDOUT => error.Timeout,
        .PIPE => error.Pipe,
        .INTR => error.Interrupted,
        else => |e| {
            log.err("usbdevfs call failed, errno {d}", .{@backingInt(e)});
            return error.Unexpected;
        },
    };
}

fn ioctl(fd: linux.fd_t, request: u32, arg: anytype) Error!usize {
    return check(linux.ioctl(fd, request, @intFromPtr(arg)));
}

pub const Device = struct {
    fd: linux.fd_t,
    interface: u8,
    reattach: bool,

    /// Claims `interface`. A kernel driver such as ftdi_sio is detached and
    /// comes back at `close`. An interface that an other usbdevfs user holds
    /// gives `error.Busy`, so a live debug session keeps its adapter.
    pub fn open(path: [*:0]const u8, interface: u8) Error!Device {
        const fd_rc = try check(linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0));
        const fd: linux.fd_t = @intCast(fd_rc);
        errdefer _ = linux.close(fd);

        var driver: GetDriver = .{ .interface = interface, .driver = @splat(0) };
        const driver_rc = linux.ioctl(fd, getdriver_req, @intFromPtr(&driver));
        const bound = switch (linux.errno(driver_rc)) {
            .NODATA => false,
            else => (try check(driver_rc)) == 0,
        };
        if (bound and std.mem.eql(u8, std.mem.sliceTo(&driver.driver, 0), "usbfs")) {
            return error.Busy;
        }

        var claim: DisconnectClaim = .{
            .interface = interface,
            .flags = disconnect_claim_except_driver,
            .driver = @splat(0),
        };
        @memcpy(claim.driver[0..5], "usbfs");
        _ = try ioctl(fd, disconnect_claim_req, &claim);
        return .{ .fd = fd, .interface = interface, .reattach = bound };
    }

    pub fn close(self: *Device) void {
        var interface: c_uint = self.interface;
        _ = ioctl(self.fd, release_req, &interface) catch {};
        if (self.reattach) {
            var arg: IoctlArg = .{ .ifno = self.interface, .ioctl_code = connect_req, .data = null };
            _ = ioctl(self.fd, ioctl_req, &arg) catch |err| {
                log.warn("kernel driver not attached again: {t}", .{err});
            };
        }
        _ = linux.close(self.fd);
        self.* = undefined;
    }

    pub fn control(
        self: *Device,
        request_type: u8,
        request: u8,
        value: u16,
        index: u16,
        data: []u8,
        timeout_ms: u32,
    ) Error!usize {
        var xfer: CtrlTransfer = .{
            .request_type = request_type,
            .request = request,
            .value = value,
            .index = index,
            .length = @intCast(data.len),
            .timeout_ms = timeout_ms,
            .data = if (data.len == 0) null else data.ptr,
        };
        return ioctl(self.fd, control_req, &xfer);
    }

    pub fn bulkOut(self: *Device, ep: u8, data: []const u8, timeout_ms: u32) Error!usize {
        std.debug.assert(ep & 0x80 == 0);
        // The kernel only reads the buffer of an OUT transfer.
        return self.bulk(ep, @constCast(data), timeout_ms);
    }

    pub fn bulkIn(self: *Device, ep: u8, data: []u8, timeout_ms: u32) Error!usize {
        std.debug.assert(ep & 0x80 != 0);
        return self.bulk(ep, data, timeout_ms);
    }

    fn bulk(self: *Device, ep: u8, data: []u8, timeout_ms: u32) Error!usize {
        var xfer: BulkTransfer = .{
            .ep = ep,
            .len = @intCast(data.len),
            .timeout_ms = timeout_ms,
            .data = data.ptr,
        };
        return ioctl(self.fd, bulk_req, &xfer);
    }
};

pub const Found = struct {
    path_buf: [32]u8,
    path_len: usize,
    high_speed: bool,

    pub fn path(self: *const Found) [:0]const u8 {
        return self.path_buf[0..self.path_len :0];
    }
};

const sysfs_root = "/sys/bus/usb/devices";

/// Finds the one device with this vendor, product and serial string.
pub fn find(vendor: u16, product: u16, serial: []const u8) Error!Found {
    const dir_rc = try check(linux.open(sysfs_root, .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    const dir: linux.fd_t = @intCast(dir_rc);
    defer _ = linux.close(dir);

    var found: ?Found = null;
    var entries: [4096]u8 align(8) = undefined;
    // A bus has at most 127 devices on each of a few hundred buses.
    for (0..1024) |_| {
        const len = try check(linux.getdents64(dir, &entries, entries.len));
        if (len == 0) return found orelse error.NotFound;

        var offset: usize = 0;
        while (offset < len) {
            const reclen = std.mem.readInt(u16, entries[offset + 16 ..][0..2], builtin.cpu.arch.endian());
            const name = std.mem.sliceTo(entries[offset + 19 .. offset + reclen], 0);
            offset += reclen;

            if (name.len == 0 or name[0] == '.') continue;
            // Interface entries such as 1-2:1.0 carry no device attributes.
            if (std.mem.indexOfScalar(u8, name, ':') != null) continue;
            const candidate = matchDevice(name, vendor, product, serial) orelse continue;
            if (found != null) return error.DuplicateSerial;
            found = candidate;
        }
    }
    return error.Unexpected;
}

fn matchDevice(name: []const u8, vendor: u16, product: u16, serial: []const u8) ?Found {
    var buf: [128]u8 = undefined;
    if (readHex(name, "idVendor", &buf) != vendor) return null;
    if (readHex(name, "idProduct", &buf) != product) return null;
    const got = readAttr(name, "serial", &buf) orelse return null;
    if (!std.mem.eql(u8, got, serial)) return null;

    const bus = readDecimal(name, "busnum", &buf) orelse return null;
    const dev = readDecimal(name, "devnum", &buf) orelse return null;
    const speed = readAttr(name, "speed", &buf) orelse return null;

    var found: Found = .{ .path_buf = undefined, .path_len = 0, .high_speed = std.mem.eql(u8, speed, "480") };
    const path = std.fmt.bufPrintSentinel(&found.path_buf, "/dev/bus/usb/{d:0>3}/{d:0>3}", .{ bus, dev }, 0) catch return null;
    found.path_len = path.len;
    return found;
}

fn readHex(name: []const u8, attr: []const u8, buf: []u8) ?u16 {
    const text = readAttr(name, attr, buf) orelse return null;
    return std.fmt.parseInt(u16, text, 16) catch null;
}

fn readDecimal(name: []const u8, attr: []const u8, buf: []u8) ?u16 {
    const text = readAttr(name, attr, buf) orelse return null;
    return std.fmt.parseInt(u16, text, 10) catch null;
}

fn readAttr(name: []const u8, attr: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, sysfs_root ++ "/{s}/{s}", .{ name, attr }, 0) catch return null;
    const fd_rc = check(linux.open(path, .{ .CLOEXEC = true }, 0)) catch return null;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    const len = check(linux.read(fd, buf.ptr, buf.len)) catch return null;
    return std.mem.trimEnd(u8, buf[0..len], "\n");
}
