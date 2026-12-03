// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Wayland wire format: encode requests and decode events.
//!
//! Every message is a stream of 32-bit words in host byte order:
//!
//!   word 0: object id the message is sent to / from
//!   word 1: (total size in bytes << 16) | opcode
//!   rest:   arguments
//!
//! Argument encodings:
//!   int, uint, object, new_id, fixed  one word (fixed = 24.8 signed fixed point)
//!   string  word length incl. NUL (0 = null string), bytes, NUL, pad to 4
//!   array   word length, bytes, pad to 4
//!   fd      no bytes; sent out of band (SCM_RIGHTS), see Connection.zig
//!
//! Spec: https://wayland.freedesktop.org/docs/html/ch04.html#sect-Protocol-Wire-Format

const std = @import("std");

/// Largest message the reference implementation accepts.
pub const max_message_size = 4096;

/// 24.8 signed fixed-point number used for coordinates.
pub const Fixed = enum(i32) {
    _,

    pub fn fromInt(v: i24) Fixed {
        return @fromBackingInt(@intCast(@as(i32, v) << 8));
    }

    pub fn fromFloat(v: f64) Fixed {
        return @fromBackingInt(@intCast(@as(i32, @intFromFloat(@round(v * 256.0)))));
    }

    pub fn toFloat(f: Fixed) f64 {
        return @as(f64, @floatFromInt(@backingInt(f))) / 256.0;
    }
};

/// The two header words of every message.
pub const Header = struct {
    object: u32,
    opcode: u16,
    /// Total message size in bytes, header included.
    size: u16,

    pub const len = 8;

    /// Parses the header at the start of `bytes`. Returns null unless the
    /// whole message (as given by its size field) is present, and
    /// `error.Malformed` for a size no valid message has: smaller than the
    /// header, not a whole number of words, or over `max_message_size`.
    /// Rejecting those up front means a receiver always makes progress and
    /// a message always fits its receive buffer.
    pub fn parse(bytes: []const u8) error{Malformed}!?Header {
        if (bytes.len < len) return null;
        const word = readWord(bytes[4..8]);
        const h: Header = .{
            .object = readWord(bytes[0..4]),
            .opcode = @truncate(word),
            .size = @intCast(word >> 16),
        };
        if (h.size < len or h.size % 4 != 0 or h.size > max_message_size) return error.Malformed;
        if (bytes.len < h.size) return null;
        return h;
    }
};

/// Builds one message into a caller-provided buffer.
///
/// Arguments are written in protocol order. Writing past the buffer is a
/// programming error (messages are small and bounded by the protocol), so
/// it asserts instead of returning an error.
pub const Writer = struct {
    buf: []u8,
    len: usize,

    pub fn begin(buf: []u8, object: u32, opcode: u16) Writer {
        var w: Writer = .{ .buf = buf, .len = 0 };
        w.uint(object);
        w.uint(opcode); // size patched in by finish()
        return w;
    }

    pub fn uint(w: *Writer, v: u32) void {
        writeWord(w.buf[w.len..][0..4], v);
        w.len += 4;
    }

    pub fn int(w: *Writer, v: i32) void {
        w.uint(@bitCast(v));
    }

    pub fn fixed(w: *Writer, v: Fixed) void {
        w.int(@backingInt(v));
    }

    /// `null` encodes the protocol's null string (length 0).
    pub fn string(w: *Writer, s: ?[]const u8) void {
        const str = s orelse return w.uint(0);
        w.uint(@intCast(str.len + 1));
        w.bytes(str, 1);
    }

    pub fn array(w: *Writer, a: []const u8) void {
        w.uint(@intCast(a.len));
        w.bytes(a, 0);
    }

    /// Copies `data` followed by `extra_zeros` zero bytes, padded to 4.
    fn bytes(w: *Writer, data: []const u8, extra_zeros: usize) void {
        const padded = std.mem.alignForward(usize, data.len + extra_zeros, 4);
        const dst = w.buf[w.len..][0..padded];
        @memcpy(dst[0..data.len], data);
        @memset(dst[data.len..], 0);
        w.len += padded;
    }

    /// Patches the size into the header and returns the encoded message.
    pub fn finish(w: *Writer) []const u8 {
        std.debug.assert(w.len <= max_message_size);
        const opcode: u16 = @truncate(readWord(w.buf[4..8]));
        writeWord(w.buf[4..8], @as(u32, @intCast(w.len)) << 16 | opcode);
        return w.buf[0..w.len];
    }
};

/// Reads the arguments of one complete message (header included).
/// Slices returned by `string` and `array` point into the message.
pub const Reader = struct {
    msg: []const u8,
    pos: usize,

    pub const Error = error{Truncated};

    pub fn init(msg: []const u8) Reader {
        // A slice shorter than a header has no arguments; every read is Truncated.
        return .{ .msg = msg, .pos = @min(Header.len, msg.len) };
    }

    pub fn uint(r: *Reader) Error!u32 {
        if (r.msg.len - r.pos < 4) return error.Truncated;
        defer r.pos += 4;
        return readWord(r.msg[r.pos..][0..4]);
    }

    pub fn int(r: *Reader) Error!i32 {
        return @bitCast(try r.uint());
    }

    pub fn fixed(r: *Reader) Error!Fixed {
        return @fromBackingInt(@intCast(try r.int()));
    }

    pub fn string(r: *Reader) Error!?[]const u8 {
        const n = try r.uint();
        if (n == 0) return null;
        const s = try r.bytes(n);
        return s[0 .. n - 1]; // drop the NUL
    }

    pub fn array(r: *Reader) Error![]const u8 {
        return r.bytes(try r.uint());
    }

    fn bytes(r: *Reader, n: usize) Error![]const u8 {
        const padded = std.mem.alignForward(usize, n, 4);
        if (r.msg.len - r.pos < padded) return error.Truncated;
        defer r.pos += padded;
        return r.msg[r.pos..][0..n];
    }
};

fn readWord(b: *const [4]u8) u32 {
    return std.mem.readInt(u32, b, .native);
}

fn writeWord(b: *[4]u8, v: u32) void {
    std.mem.writeInt(u32, b, v, .native);
}

test "encode wl_display.get_registry" {
    var buf: [64]u8 align(4) = undefined;
    var w = Writer.begin(&buf, 1, 1);
    w.uint(2);
    const msg = w.finish();
    try std.testing.expectEqualSlices(u32, &.{ 1, (12 << 16) | 1, 2 }, words(msg));
}

test "encode string pads to 4 bytes and counts the NUL" {
    var buf: [64]u8 align(4) = undefined;
    var w = Writer.begin(&buf, 3, 0);
    w.string("abc");
    w.string("abcd");
    w.string(null);
    const msg = w.finish();
    // header(8) + "abc\0"(4+4) + "abcd\0"+pad(4+8) + null(4) = 32
    try std.testing.expectEqual(32, msg.len);
    try std.testing.expectEqualSlices(u8, "abc\x00", msg[12..16]);
    try std.testing.expectEqual(5, words(msg)[4]);
    try std.testing.expectEqualSlices(u8, "abcd\x00\x00\x00\x00", msg[20..28]);
    try std.testing.expectEqual(0, words(msg)[7]);
}

test "decode round trip" {
    var buf: [64]u8 align(4) = undefined;
    var w = Writer.begin(&buf, 7, 3);
    w.int(-5);
    w.fixed(Fixed.fromInt(2));
    w.string("wl_shm");
    w.array(&.{ 1, 2, 3 });
    const msg = w.finish();

    const h = (try Header.parse(msg)).?;
    try std.testing.expectEqual(Header{ .object = 7, .opcode = 3, .size = @intCast(msg.len) }, h);
    var r = Reader.init(msg);
    try std.testing.expectEqual(-5, try r.int());
    try std.testing.expectEqual(2.0, (try r.fixed()).toFloat());
    try std.testing.expectEqualStrings("wl_shm", (try r.string()).?);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, try r.array());
    try std.testing.expectError(error.Truncated, r.uint());
}

test "header of incomplete message is null" {
    try std.testing.expectEqual(null, try Header.parse(&.{ 1, 0, 0 }));
    // header says 12 bytes, only 8 present
    const partial = [_]u32{ 1, (12 << 16) | 0 };
    try std.testing.expectEqual(null, try Header.parse(std.mem.sliceAsBytes(&partial)));
}

/// Test helper: view an encoded message (from an align(4) buffer) as words.
fn words(msg: []const u8) []const u32 {
    return std.mem.bytesAsSlice(u32, @as([]align(4) const u8, @alignCast(msg)));
}

test "header sizes below 8, not a multiple of 4, or above the maximum are malformed" {
    for ([_]u32{ 0, 4, 10, max_message_size + 4 }) |size| {
        var msg: [max_message_size + 8]u8 = @splat(0);
        writeWord(msg[0..4], 1);
        writeWord(msg[4..8], size << 16);
        try std.testing.expectError(error.Malformed, Header.parse(&msg));
    }
}

test "a reader on less than a header reports Truncated" {
    var r = Reader.init(&.{ 1, 2, 3 });
    try std.testing.expectError(error.Truncated, r.uint());
}
