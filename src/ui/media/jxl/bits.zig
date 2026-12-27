// SPDX-License-Identifier: MIT

//! JPEG XL's bit-level fields (ISO/IEC 18181-1 §9.2, §B): bits least
//! significant first, `U32` with its four distributions, `U64`, `F16`,
//! `Enum`, `Bool` and zero padding to a byte, over untrusted bytes:
//! reading past the end is `error.Truncated`.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec.

const std = @import("std");

pub const Error = error{ Truncated, Malformed };

pub const Reader = struct {
    bytes: []const u8,
    /// The next bit's position, counted from the first byte's least
    /// significant bit.
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    /// Bits left to read.
    pub fn left(r: *const Reader) usize {
        return r.bytes.len * 8 - r.pos;
    }

    /// `u(n)`, n at most 32.
    pub fn u(r: *Reader, n: u6) Error!u32 {
        std.debug.assert(n <= 32);
        if (n == 0) return 0;
        if (n > r.left()) return error.Truncated;
        var v: u64 = 0;
        var got: u6 = 0;
        while (got < n) {
            const byte = r.bytes[r.pos >> 3];
            const at: u3 = @intCast(r.pos & 7);
            const take: u6 = @min(n - got, 8 - @as(u6, at));
            const bits = (@as(u64, byte) >> at) & ((@as(u64, 1) << take) - 1);
            v |= bits << got;
            got += take;
            r.pos += take;
        }
        return @intCast(v);
    }

    /// `u(n)` for n up to 64.
    pub fn u64n(r: *Reader, n: u7) Error!u64 {
        std.debug.assert(n <= 64);
        if (n <= 32) return try r.u(@intCast(n));
        const lo: u64 = try r.u(32);
        const hi: u64 = try r.u(@intCast(n - 32));
        return lo | (hi << 32);
    }

    pub fn flag(r: *Reader) Error!bool {
        return try r.u(1) == 1;
    }

    /// One of a `U32`'s four distributions: `offset + u(bits)`.
    pub const Dist = struct { offset: u32 = 0, bits: u6 = 0 };

    /// `U32(d0, d1, d2, d3)`: two bits pick a distribution. The sum
    /// wraps at 2^32, as the spec's (J40's `64u32`).
    pub fn u32d(r: *Reader, d: [4]Dist) Error!u32 {
        const sel = try r.u(2);
        const v = try r.u(d[sel].bits);
        return v +% d[sel].offset;
    }

    /// `U32` written as four (offset, bits) pairs, for brevity.
    pub fn u32of(r: *Reader, o0: u32, n0: u6, o1: u32, n1: u6, o2: u32, n2: u6, o3: u32, n3: u6) Error!u32 {
        return r.u32d(.{ .{ .offset = o0, .bits = n0 }, .{ .offset = o1, .bits = n1 }, .{ .offset = o2, .bits = n2 }, .{ .offset = o3, .bits = n3 } });
    }

    /// `U64()` (§B.2.3).
    pub fn u64v(r: *Reader) Error!u64 {
        const sel = try r.u(2);
        switch (sel) {
            0 => return 0,
            1 => return 1 + @as(u64, try r.u(4)),
            2 => return 17 + @as(u64, try r.u(8)),
            else => {
                var v: u64 = try r.u(12);
                var shift: u7 = 12;
                while (shift < 64 and try r.flag()) {
                    const n: u7 = if (shift < 56) 8 else 64 - shift;
                    v |= try r.u64n(n) << @intCast(shift);
                    shift += 8;
                }
                return v;
            },
        }
    }

    /// `Enum()`: a `U32(0, 1, 2 + u(4), 18 + u(6))`; values the format
    /// names are all under 31, so larger ones are refused here.
    pub fn enumv(r: *Reader) Error!u32 {
        const v = try r.u32of(0, 0, 1, 0, 2, 4, 18, 6);
        if (v >= 31) return error.Malformed;
        return v;
    }

    /// `F16()`: an IEEE half; infinities and NaN refused.
    pub fn f16v(r: *Reader) Error!f32 {
        const bits = try r.u(16);
        const exp = (bits >> 10) & 0x1f;
        if (exp == 31) return error.Malformed;
        const mant: f32 = @floatFromInt((bits & 0x3ff) | (if (exp > 0) @as(u32, 0x400) else 0));
        const e: i32 = @as(i32, @intCast(if (exp == 0) 1 else exp)) - 25;
        const v = std.math.ldexp(mant, e);
        return if (bits >> 15 != 0) -v else v;
    }

    /// The value `u(ceil(log2(max + 1)))` reads, refused past `max`.
    pub fn atMost(r: *Reader, max: u32) Error!u32 {
        if (max == 0) return 0;
        const n: u6 = @intCast(32 - @clz(max));
        const v = try r.u(n);
        if (v > max) return error.Malformed;
        return v;
    }

    /// `U8()` of ANS distributions: 0, or `2^n + u(n)` for n in 0..7.
    pub fn u8v(r: *Reader) Error!u32 {
        if (!try r.flag()) return 0;
        const n: u6 = @intCast(try r.u(3));
        return (@as(u32, 1) << @intCast(n)) + try r.u(n);
    }

    /// `ZeroPadToByte()`: the padding bits must be zero.
    pub fn padToByte(r: *Reader) Error!void {
        const n: u6 = @intCast((8 - (r.pos & 7)) & 7);
        if (try r.u(n) != 0) return error.Malformed;
    }

    /// Skips `n` bits.
    pub fn skip(r: *Reader, n: usize) Error!void {
        if (n > r.left()) return error.Truncated;
        r.pos += n;
    }
};

const testing = std.testing;

test "jxl bits: least significant first, across bytes" {
    var r: Reader = .init(&.{ 0b1010_1100, 0b0000_0011 });
    try testing.expectEqual(@as(u32, 0b100), try r.u(3));
    try testing.expectEqual(@as(u32, 0b10101), try r.u(5));
    try testing.expectEqual(@as(u32, 0b11), try r.u(2));
    try testing.expectError(error.Truncated, r.u(7));
}

test "jxl bits: U32, U64, Enum, F16, padding" {
    // sel 2 (bits 01 read as 2? lsb first: 0b10 = 2), then u(4) = 5: 2 + 5 = 7 with Enum's dist.
    var r: Reader = .init(&.{ 0b0101_10, 0 });
    try testing.expectEqual(@as(u32, 7), try r.enumv());
    // U64 sel 1 then u(4)=3: 4.
    var q: Reader = .init(&.{0b0011_01});
    try testing.expectEqual(@as(u64, 4), try q.u64v());
    // F16 1.0 = 0x3c00, -2.0 = 0xc000; an infinity refused.
    var h: Reader = .init(&.{ 0x00, 0x3c, 0x00, 0xc0, 0x00, 0x7c });
    try testing.expectEqual(@as(f32, 1.0), try h.f16v());
    try testing.expectEqual(@as(f32, -2.0), try h.f16v());
    try testing.expectError(error.Malformed, h.f16v());
    // A smallest subnormal.
    var s: Reader = .init(&.{ 0x01, 0x00 });
    try testing.expectEqual(std.math.ldexp(@as(f32, 1), -24), try s.f16v());
    var p: Reader = .init(&.{ 0b0000_0101, 0xff });
    _ = try p.u(3);
    try p.padToByte();
    try testing.expectEqual(@as(usize, 8), p.pos);
    var bad: Reader = .init(&.{0b0001_0101});
    _ = try bad.u(3);
    try testing.expectError(error.Malformed, bad.padToByte());
}
