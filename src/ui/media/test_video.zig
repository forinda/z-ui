// SPDX-License-Identifier: MIT

//! #982: zui's test video, the playback core's stand-in until real containers and codecs come (#983, #984, #985):
//! a container of packets and an intra-and-delta codec small enough to check by eye, so `media.Video`, its player,
//! seeking and frame dropping are tested without a real codec. `media.sniff` takes it in test builds only.
//!
//! The container, little-endian:
//!
//!     "ZTV1"  u16 width  u16 height  u32 packet count
//!     each packet: u32 pts in ms (non-decreasing)  u8 flags (bit 0: keyframe)  u16 length  data[length]
//!
//! The codec: a keyframe's data is a colour (3 bytes, R G B) filling the frame; a delta frame's 3 bytes are added
//! to the frame before it, channel by channel, wrapping. A delta frame decoded with no keyframe before it fails, so
//! a seek that doesn't start at a keyframe shows: the colour comes out wrong or not at all.

const std = @import("std");

pub const signature = "ZTV1";
const header_len = 12;
const packet_header = 7;

/// At most this many packets: past it `Malformed`.
pub const max_packets = 1 << 16;

pub const Error = error{ Malformed, TooLarge, OutOfMemory };

pub fn isTestVideo(bytes: []const u8) bool {
    return bytes.len >= header_len and std.mem.startsWith(u8, bytes, signature);
}

/// A packet as stored: its time, whether it starts a picture on its own, its bytes (in the container's).
pub const Packet = struct { pts_ms: u32, keyframe: bool, data: []const u8 };

/// The packets, read once and checked; they borrow the bytes.
pub const Container = struct {
    width: u32,
    height: u32,
    packets: []Packet,

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, max_pixels: u64) Error!Container {
        if (!isTestVideo(bytes)) return error.Malformed;
        const width = std.mem.readInt(u16, bytes[4..6], .little);
        const height = std.mem.readInt(u16, bytes[6..8], .little);
        if (width == 0 or height == 0) return error.Malformed;
        if (@as(u64, width) * height > max_pixels) return error.TooLarge;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        if (count > max_packets) return error.Malformed;
        // Each packet is at least its header: a count the bytes can't hold is refused before anything is made.
        if (@as(u64, count) * packet_header > bytes.len - header_len) return error.Malformed;
        const packets = try gpa.alloc(Packet, count);
        errdefer gpa.free(packets);
        var at: usize = header_len;
        var last: u32 = 0;
        for (packets) |*p| {
            if (bytes.len - at < packet_header) return error.Malformed;
            const pts = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const flags = bytes[at + 4];
            const len = std.mem.readInt(u16, bytes[at + 5 ..][0..2], .little);
            at += packet_header;
            if (bytes.len - at < len) return error.Malformed;
            if (pts < last) return error.Malformed; // time doesn't go back
            last = pts;
            p.* = .{ .pts_ms = pts, .keyframe = flags & 1 != 0, .data = bytes[at..][0..len] };
            at += len;
        }
        return .{ .width = width, .height = height, .packets = packets };
    }

    pub fn deinit(c: *Container, gpa: std.mem.Allocator) void {
        gpa.free(c.packets);
    }
};

/// The codec's state: the last colour, or none before a keyframe.
pub const Decoder = struct {
    colour: ?[3]u8 = null,

    pub fn reset(d: *Decoder) void {
        d.colour = null;
    }

    /// `p` decoded into `out`'s pixels (premultiplied ARGB, opaque). A packet that isn't 3 bytes, or a delta with
    /// no picture before it, `Malformed`: the frame is skipped and the decoder keeps what it had.
    pub fn decode(d: *Decoder, keyframe: bool, data: []const u8, out: []u32) error{Malformed}!void {
        if (data.len != 3) return error.Malformed;
        const c: [3]u8 = if (keyframe) data[0..3].* else if (d.colour) |was| .{ was[0] +% data[0], was[1] +% data[1], was[2] +% data[2] } else return error.Malformed;
        d.colour = c;
        @memset(out, argb(c));
    }
};

pub fn argb(c: [3]u8) u32 {
    return 0xFF000000 | @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
}

/// Test-only: a container of these packets at this size.
pub fn encode(gpa: std.mem.Allocator, width: u16, height: u16, packets: []const Packet) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, signature);
    var b: [4]u8 = undefined;
    std.mem.writeInt(u16, b[0..2], width, .little);
    try out.appendSlice(gpa, b[0..2]);
    std.mem.writeInt(u16, b[0..2], height, .little);
    try out.appendSlice(gpa, b[0..2]);
    std.mem.writeInt(u32, &b, @intCast(packets.len), .little);
    try out.appendSlice(gpa, &b);
    for (packets) |p| {
        std.mem.writeInt(u32, &b, p.pts_ms, .little);
        try out.appendSlice(gpa, &b);
        try out.append(gpa, @intFromBool(p.keyframe));
        std.mem.writeInt(u16, b[0..2], @intCast(p.data.len), .little);
        try out.appendSlice(gpa, b[0..2]);
        try out.appendSlice(gpa, p.data);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "#982: the test container read back; counts, lengths and times checked" {
    const gpa = testing.allocator;
    const bytes = try encode(gpa, 4, 2, &.{
        .{ .pts_ms = 0, .keyframe = true, .data = &.{ 10, 20, 30 } },
        .{ .pts_ms = 40, .keyframe = false, .data = &.{ 1, 1, 1 } },
    });
    defer gpa.free(bytes);
    var c = try Container.parse(gpa, bytes, 1 << 20);
    defer c.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), c.packets.len);
    try testing.expectEqual(@as(u32, 40), c.packets[1].pts_ms);
    try testing.expectError(error.TooLarge, Container.parse(gpa, bytes, 7));
    var lying = try gpa.dupe(u8, bytes);
    defer gpa.free(lying);
    std.mem.writeInt(u32, lying[8..12], 0xFFFF, .little);
    try testing.expectError(error.Malformed, Container.parse(gpa, lying, 1 << 20));
    std.mem.writeInt(u32, lying[8..12], 2, .little);
    // The first packet's time after the second's.
    std.mem.writeInt(u32, lying[header_len..][0..4], 50, .little);
    try testing.expectError(error.Malformed, Container.parse(gpa, lying, 1 << 20));
}

test "#982: the test codec: a keyframe's colour, deltas added, a delta first refused" {
    var d: Decoder = .{};
    var px: [2]u32 = undefined;
    try testing.expectError(error.Malformed, d.decode(false, &.{ 1, 1, 1 }, &px));
    try d.decode(true, &.{ 250, 0, 9 }, &px);
    try d.decode(false, &.{ 10, 1, 1 }, &px);
    try testing.expectEqual(argb(.{ 4, 1, 10 }), px[1]);
    try testing.expectError(error.Malformed, d.decode(true, &.{ 1, 2 }, &px));
    try testing.expectEqual(argb(.{ 4, 1, 10 }), px[0]);
}
