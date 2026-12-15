// IPC bulk chunking codec (SPEC-TECH-AGENT-001 Step 4, IPC v2 groundwork).
// Kernel IPC frames carry at most 48 payload bytes; bulk messages are
// split into numbered chunks reassembled by the receiver. One source
// of truth shared by Ring-3 daemons (libmicros) and the kernel
// supervisor drain (ring3_pilots imports this file).
const std = @import("std");

pub const BULK_KIND: u8 = 0xB1;
pub const FRAME_PAYLOAD_MAX: usize = 48;
pub const CHUNK_HEADER_SIZE: usize = 7;
pub const CHUNK_DATA_MAX: usize = FRAME_PAYLOAD_MAX - CHUNK_HEADER_SIZE;

pub fn encodeChunk(
    out: *[FRAME_PAYLOAD_MAX]u8,
    msg_id: u16,
    offset: u16,
    total: u16,
    data: []const u8,
) usize {
    const n = @min(data.len, CHUNK_DATA_MAX);
    out[0] = BULK_KIND;
    out[1] = @truncate(msg_id);
    out[2] = @truncate(msg_id >> 8);
    out[3] = @truncate(offset);
    out[4] = @truncate(offset >> 8);
    out[5] = @truncate(total);
    out[6] = @truncate(total >> 8);
    @memcpy(out[CHUNK_HEADER_SIZE .. CHUNK_HEADER_SIZE + n], data[0..n]);
    return CHUNK_HEADER_SIZE + n;
}

pub const FeedResult = enum { pending, complete, invalid };

pub const Reassembler = struct {
    msg_id: u16 = 0,
    total: u16 = 0,
    received: u16 = 0,
    active: bool = false,

    pub fn feed(self: *Reassembler, payload: []const u8, sink: []u8) FeedResult {
        if (payload.len < CHUNK_HEADER_SIZE) return .invalid;
        if (payload[0] != BULK_KIND) return .invalid;
        const msg_id = @as(u16, payload[1]) | (@as(u16, payload[2]) << 8);
        const offset = @as(u16, payload[3]) | (@as(u16, payload[4]) << 8);
        const total = @as(u16, payload[5]) | (@as(u16, payload[6]) << 8);
        if (total == 0 or total > sink.len) return .invalid;
        if (self.active and (msg_id != self.msg_id or total != self.total)) return .invalid;
        const data_len = payload.len - CHUNK_HEADER_SIZE;
        if (@as(usize, offset) + data_len > total) return .invalid;
        if (!self.active) {
            self.msg_id = msg_id;
            self.total = total;
            self.received = 0;
            self.active = true;
        }
        const was_received = self.received;
        if (offset == was_received) {
            @memcpy(sink[offset..][0..data_len], payload[CHUNK_HEADER_SIZE..]);
            self.received += @intCast(data_len);
        } else if (offset + @as(u16, @intCast(data_len)) <= was_received) {
            // Duplicate chunk already covered: tolerate, do not double count.
            @memcpy(sink[offset..][0..data_len], payload[CHUNK_HEADER_SIZE..]);
        } else {
            return .invalid;
        }
        if (self.received >= self.total) {
            self.active = false;
            return .complete;
        }
        return .pending;
    }
};

test "bulk chunk codec roundtrips a 512-byte message" {
    var data: [512]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    var sink: [512]u8 = undefined;
    var rx = Reassembler{};
    var offset: usize = 0;
    var result: FeedResult = .pending;
    while (offset < data.len) {
        const end = @min(offset + CHUNK_DATA_MAX, data.len);
        var frame: [FRAME_PAYLOAD_MAX]u8 = undefined;
        const flen = encodeChunk(&frame, 0x4711, @intCast(offset), @intCast(data.len), data[offset..end]);
        result = rx.feed(frame[0..flen], &sink);
        offset = end;
    }
    try std.testing.expectEqual(.complete, result);
    try std.testing.expectEqualSlices(u8, &data, &sink);
}

test "bulk reassembler rejects bad frames" {
    var sink: [64]u8 = undefined;
    var rx = Reassembler{};
    var frame: [FRAME_PAYLOAD_MAX]u8 = undefined;
    const flen = encodeChunk(&frame, 1, 0, 10, "abc");
    frame[0] = 0x00;
    try std.testing.expectEqual(.invalid, rx.feed(frame[0..flen], &sink));
    const huge = encodeChunk(&frame, 1, 0, 60000, "abc");
    try std.testing.expectEqual(.invalid, rx.feed(frame[0..huge], &sink));
    const past = encodeChunk(&frame, 1, 8, 10, "abcd");
    try std.testing.expectEqual(.invalid, rx.feed(frame[0..past], &sink));
}
