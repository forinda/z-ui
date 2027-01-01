// SPDX-License-Identifier: MIT

//! H.264's bit descriptors (Rec. ITU-T H.264 §7.2): u(n), Exp-Golomb
//! ue(v) and se(v) (§9.1), te(v), more_rbsp_data, over an RBSP with its
//! emulation prevention bytes removed (§7.4.1, `unescape`).
//!
//! Untrusted input: every read is checked against the bytes; a read past
//! them, or an Exp-Golomb code of more than 31 leading zeros, is
//! `Malformed`.

const std = @import("std");

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// A NAL unit's payload (after its header) with every emulation prevention byte (0x03 after two zero bytes)
/// removed, into `out` (as long as `nal` at least): the RBSP.
pub fn unescape(nal: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var zeros: u8 = 0;
    for (nal) |b| {
        if (zeros >= 2 and b == 3) {
            zeros = 0;
            continue;
        }
        out[n] = b;
        n += 1;
        zeros = if (b == 0) @min(zeros + 1, 2) else 0;
    }
    return out[0..n];
}

/// Reads bits most significant first.
pub const Reader = struct {
    b: []const u8,
    /// The next bit's place.
    at: usize = 0,

    pub fn left(r: *const Reader) usize {
        return r.b.len * 8 -| r.at;
    }

    pub fn bit(r: *Reader) Error!u1 {
        if (r.at >= r.b.len * 8) return error.Malformed;
        const v: u1 = @intCast((r.b[r.at >> 3] >> @intCast(7 - (r.at & 7))) & 1);
        r.at += 1;
        return v;
    }

    pub fn flag(r: *Reader) Error!bool {
        return try r.bit() == 1;
    }

    /// u(n), n ≤ 32.
    pub fn u(r: *Reader, n: u6) Error!u32 {
        if (n > r.left()) return error.Malformed;
        var v: u64 = 0;
        for (0..n) |_| v = (v << 1) | try r.bit();
        return @intCast(v);
    }

    pub fn skip(r: *Reader, n: usize) Error!void {
        if (n > r.left()) return error.Malformed;
        r.at += n;
    }

    /// ue(v) (§9.1): up to 2^32 − 2.
    pub fn ue(r: *Reader) Error!u32 {
        var zeros: u6 = 0;
        while (try r.bit() == 0) {
            zeros += 1;
            if (zeros > 31) return error.Malformed;
        }
        if (zeros == 0) return 0;
        const rest = try r.u(zeros);
        return @intCast((@as(u64, 1) << zeros) - 1 + rest);
    }

    /// ue(v) no more than `max`.
    pub fn ueMax(r: *Reader, max: u32) Error!u32 {
        const v = try r.ue();
        if (v > max) return error.Malformed;
        return v;
    }

    /// se(v) (§9.1.1).
    pub fn se(r: *Reader) Error!i32 {
        const k = try r.ue();
        const m: i64 = @intCast((@as(u64, k) + 1) / 2);
        return @intCast(if (k & 1 == 1) m else -m);
    }

    /// se(v) within `min`..`max`.
    pub fn seRange(r: *Reader, min: i32, max: i32) Error!i32 {
        const v = try r.se();
        if (v < min or v > max) return error.Malformed;
        return v;
    }

    /// te(v) (§9.1): a flag inverted when the range is 1, else ue(v), held to `max`.
    pub fn te(r: *Reader, max: u32) Error!u32 {
        if (max == 0) return 0;
        if (max == 1) return 1 - @as(u32, try r.bit());
        return r.ueMax(max);
    }

    pub fn aligned(r: *const Reader) bool {
        return r.at & 7 == 0;
    }

    /// more_rbsp_data (§7.2): bits left before the RBSP's stop bit (its last 1 and the zeros after it).
    pub fn moreRbspData(r: *const Reader) bool {
        var end = r.b.len;
        while (end > 0 and r.b[end - 1] == 0) end -= 1;
        if (end == 0) return false;
        const last = r.b[end - 1];
        const stop = (end - 1) * 8 + (7 - @as(usize, @ctz(last)));
        return r.at < stop;
    }
};

test "#988: Exp-Golomb codes as §9.1 lists them" {
    // 1, 010, 011, 00100, 00101: 0, 1, 2, 3, 4; as se: 0, 1, -1, 2, -2.
    const bytes = [_]u8{ 0b1010_0110, 0b0100_0010, 0b1000_0000 };
    var r: Reader = .{ .b = &bytes };
    for ([_]u32{ 0, 1, 2, 3, 4 }) |want| try std.testing.expectEqual(want, try r.ue());
    r = .{ .b = &bytes };
    for ([_]i32{ 0, 1, -1, 2, -2 }) |want| try std.testing.expectEqual(want, try r.se());
    var z: Reader = .{ .b = &.{ 0, 0, 0, 0, 0 } };
    try std.testing.expectError(error.Malformed, z.ue());
}

test "security review of #988: a long run of zero bytes unescaped without its count overflowing" {
    const zeros: [600]u8 = @splat(0);
    var out: [600]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 600), unescape(&zeros, &out).len);
}

test "#988: emulation prevention bytes removed; more_rbsp_data stops at the stop bit" {
    var out: [8]u8 = undefined;
    const rbsp = unescape(&.{ 0, 0, 3, 1, 0, 0, 3, 0, 0x80 }, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0, 0, 0, 0x80 }, rbsp);
    var r: Reader = .{ .b = &.{ 0b1011_0000, 0 } };
    try std.testing.expect(r.moreRbspData());
    _ = try r.u(3);
    try std.testing.expect(!r.moreRbspData());
}
