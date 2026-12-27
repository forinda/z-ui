// SPDX-License-Identifier: MIT

//! The AV1 specification's bit-level descriptors (§4.10): `f(n)` bits most
//! significant first, `uvlc()`, `le(n)`, `leb128()`, `su(n)` and `ns(n)`,
//! over untrusted bytes: reading past the end is `error.Truncated`.

const std = @import("std");

pub const Error = error{ Truncated, Malformed };

pub const Reader = struct {
    bytes: []const u8,
    /// The next bit's position.
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    /// `f(n)`, n at most 32.
    pub fn f(r: *Reader, n: u6) Error!u32 {
        std.debug.assert(n <= 32);
        if (r.pos + n > r.bytes.len * 8) return error.Truncated;
        var v: u32 = 0;
        for (0..n) |_| {
            const bit = (r.bytes[r.pos >> 3] >> @intCast(7 - (r.pos & 7))) & 1;
            v = (v << 1) | bit;
            r.pos += 1;
        }
        return v;
    }

    pub fn flag(r: *Reader) Error!bool {
        return try r.f(1) == 1;
    }

    /// `uvlc()`.
    pub fn uvlc(r: *Reader) Error!u32 {
        var zeros: u6 = 0;
        while (true) {
            if (try r.f(1) == 1) break;
            zeros += 1;
            if (zeros >= 32) return std.math.maxInt(u32);
        }
        if (zeros == 0) return 0;
        return try r.f(zeros) + ((@as(u32, 1) << @intCast(zeros)) - 1);
    }

    /// `su(n)`: n bits, two's complement.
    pub fn su(r: *Reader, n: u6) Error!i32 {
        const v: i64 = try r.f(n);
        const sign: i64 = @as(i64, 1) << @intCast(n - 1);
        return @intCast(if (v & sign != 0) v - 2 * sign else v);
    }

    /// `ns(n)`: a value below n, n at least 1.
    pub fn ns(r: *Reader, n: u32) Error!u32 {
        if (n <= 1) return 0;
        const w: u6 = @intCast(std.math.log2_int(u32, n) + 1);
        const m = (@as(u32, 1) << @intCast(w)) - n;
        const v = try r.f(w - 1);
        if (v < m) return v;
        return (v << 1) - m + try r.f(1);
    }

    /// `le(n)`: n bytes, little-endian, from a byte boundary.
    pub fn le(r: *Reader, n: u3) Error!u32 {
        var v: u32 = 0;
        for (0..n) |i| v |= try r.f(8) << @intCast(8 * i);
        return v;
    }

    /// `leb128()`: at most 8 bytes, the value within 32 bits.
    pub fn leb128(r: *Reader) Error!u32 {
        var v: u64 = 0;
        for (0..8) |i| {
            const b = try r.f(8);
            v |= @as(u64, b & 0x7f) << @intCast(i * 7);
            if (b & 0x80 == 0) {
                if (v > std.math.maxInt(u32)) return error.Malformed;
                return @intCast(v);
            }
        }
        return error.Malformed;
    }

    /// `byte_alignment()`: to the next byte boundary.
    pub fn alignByte(r: *Reader) Error!void {
        while (r.pos & 7 != 0) _ = try r.f(1);
    }

    /// The byte the next bit is in (call aligned).
    pub fn bytePos(r: *const Reader) usize {
        return (r.pos + 7) >> 3;
    }
};

test "f, uvlc, su, ns, le and leb128 read as the spec says; past the end is Truncated" {
    var r: Reader = .init(&.{ 0b1011_0000, 0x00 });
    try std.testing.expectEqual(0b101, try r.f(3));
    try std.testing.expectEqual(true, try r.flag());
    // uvlc: 0001 xxx: three zeros, then a 1, then 3 bits.
    r = .init(&.{ 0b0001_1010, 0 });
    try std.testing.expectEqual(0b101 + 7, try r.uvlc());
    r = .init(&.{0b1100_0000});
    try std.testing.expectEqual(-2, try r.su(3));
    // ns(5): w = 3, m = 3; 0b10 = 2 < 3 → 2; 0b11 then 1 → (3 << 1) - 3 + 1 = 4.
    r = .init(&.{0b1011_1000});
    try std.testing.expectEqual(2, try r.ns(5));
    try std.testing.expectEqual(4, try r.ns(5));
    r = .init(&.{ 0x34, 0x12 });
    try std.testing.expectEqual(0x1234, try r.le(2));
    r = .init(&.{ 0xe5, 0x8e, 0x26 });
    try std.testing.expectEqual(624485, try r.leb128());
    r = .init(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 });
    try std.testing.expectError(error.Malformed, r.leb128());
    r = .init(&.{0xff});
    try std.testing.expectError(error.Truncated, r.f(9));
}
