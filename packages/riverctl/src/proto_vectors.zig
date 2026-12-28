//! Exact RCP frames. The board firmware carries the same table, so both codecs
//! stay in step. A protocol change updates the codec, this table and the
//! board copy together.

const std = @import("std");
const proto = @import("proto.zig");

pub const Vector = struct {
    name: []const u8,
    kind: proto.Type,
    seq: u16,
    payload: []const u8,
    frame: []const u8,
};

pub const vectors = [_]Vector{
    .{ .name = "info", .kind = .info, .seq = 0x0001, .payload = "", .frame = "52430101000000000000eb0aa9d3" },
    .{ .name = "blk_write", .kind = .blk_write, .seq = 0x0002, .payload = "000008000000000000deadbeef", .frame = "52430202000d00000000000008000000000000deadbeef4fc30252" },
    .{ .name = "blk_read", .kind = .blk_read, .seq = 0x0003, .payload = "01000000000100000010000000", .frame = "52430303000d00000000010000000001000000100000001068810e" },
    .{ .name = "blk_hash", .kind = .blk_hash, .seq = 0x0004, .payload = "00220000000000000080000000", .frame = "52430404000d0000000000220000000000000080000000033554de" },
    .{ .name = "reboot_normal", .kind = .reboot, .seq = 0x0005, .payload = "00", .frame = "524305050001000000000024f1f3f7" },
    .{ .name = "reboot_stay_rcp", .kind = .reboot, .seq = 0x0005, .payload = "01", .frame = "5243050500010000000001b2c1f480" },
    .{ .name = "reboot_shell", .kind = .reboot, .seq = 0x0005, .payload = "02", .frame = "52430505000100000000020890fd19" },
    .{ .name = "net_up_dhcp", .kind = .net_up, .seq = 0x0006, .payload = "000000000000000000001032547698badcfe0123456789abcdef", .frame = "52430606001a00000000000000000000000000001032547698badcfe0123456789abcdef2c2fdce8" },
    .{ .name = "net_up_static", .kind = .net_up, .seq = 0x0007, .payload = "013201a8c0180101a8c01032547698badcfe0123456789abcdef", .frame = "52430607001a00000000013201a8c0180101a8c01032547698badcfe0123456789abcdef73d20793" },
    .{ .name = "net_up_reply", .kind = .ok, .seq = 0x0007, .payload = "c001a8c0180101a8c0141e1032547698badcfe0123456789abcdef", .frame = "52438007001b00000000c001a8c0180101a8c0141e1032547698badcfe0123456789abcdef2aaab625" },
    .{ .name = "hello", .kind = .hello, .seq = 0x0008, .payload = "1032547698badcfe0123456789abcdef", .frame = "524307080010000000001032547698badcfe0123456789abcdeffde01007" },
    .{ .name = "blk_stream", .kind = .blk_stream, .seq = 0x0009, .payload = "00000800000000000000010000", .frame = "52430809000d00000000000008000000000000000100004d465cfd" },
    .{ .name = "blk_zero", .kind = .blk_zero, .seq = 0x000a, .payload = "00000080000000000000000200", .frame = "5243090a000d0000000000000080000000000000000200e8681da2" },
    .{ .name = "err_no_link", .kind = .err, .seq = 0x0006, .payload = "080000000000000000006e6f206c696e6b", .frame = "52438106001100000000080000000000000000006e6f206c696e6b869f6919" },
    .{ .name = "err_bad_token", .kind = .err, .seq = 0x0008, .payload = "0a000000000000000000", .frame = "52438108000a000000000a000000000000000000927e7f29" },
};

const testing = std.testing;

test "every vector encodes and decodes to its exact bytes" {
    for (vectors) |v| {
        var payload: [proto.max_payload]u8 = undefined;
        const want_payload = try std.fmt.hexToBytes(&payload, v.payload);
        var frame: [128]u8 = undefined;
        const want_frame = try std.fmt.hexToBytes(&frame, v.frame);

        var out: [128]u8 = undefined;
        const n = try proto.encode(&out, v.kind, v.seq, want_payload);
        try testing.expectEqualSlices(u8, want_frame, out[0..n]);

        var dec: proto.Decoder = .{};
        var got: ?proto.Frame = null;
        for (want_frame) |byte| {
            if (dec.feed(byte)) |f| got = f;
        }
        try testing.expectEqual(v.kind, got.?.kind);
        try testing.expectEqual(v.seq, got.?.seq);
        try testing.expectEqualSlices(u8, want_payload, got.?.payload);
    }
}
