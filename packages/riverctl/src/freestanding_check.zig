const proto = @import("rcp_proto");

var decoder: proto.Decoder = .{};

export fn rcp_check_encode(out: [*]u8, out_len: usize, payload: [*]const u8, payload_len: usize) usize {
    return proto.encode(out[0..out_len], .ok, 0, payload[0..payload_len]) catch 0;
}

export fn rcp_check_feed(byte: u8) usize {
    const frame = decoder.feed(byte) orelse return 0;
    return frame.payload.len + 1;
}
