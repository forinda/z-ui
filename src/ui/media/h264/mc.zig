// SPDX-License-Identifier: MIT

//! H.264's fractional sample interpolation (Rec. ITU-T H.264 §8.4.2.2):
//! luma's quarter samples by the 6-tap filter (1, −5, 20, 20, −5, 1) and
//! averages (8.4.2.2.1), chroma's eighth samples bilinearly (8.4.2.2.2);
//! reference samples outside the picture are its edge's (§8.4.2.2.1's
//! Clip3 of the coordinates).

const std = @import("std");

/// A reference plane.
pub const Plane = struct {
    s: []const u8,
    stride: usize,
    w: usize,
    h: usize,

    fn at(p: Plane, x: i64, y: i64) i32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, @as(i64, @intCast(p.w)) - 1));
        const cy: usize = @intCast(std.math.clamp(y, 0, @as(i64, @intCast(p.h)) - 1));
        return p.s[cy * p.stride + cx];
    }
};

fn clip1(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn tap(a: i32, b: i32, c: i32, d: i32, e: i32, f: i32) i32 {
    return a - 5 * b + 20 * c + 20 * d - 5 * e + f;
}

/// b1: the horizontal half sample's sum right of (x, y).
fn hsum(p: Plane, x: i64, y: i64) i32 {
    return tap(p.at(x - 2, y), p.at(x - 1, y), p.at(x, y), p.at(x + 1, y), p.at(x + 2, y), p.at(x + 3, y));
}

/// h1: the vertical half sample's sum below (x, y).
fn vsum(p: Plane, x: i64, y: i64) i32 {
    return tap(p.at(x, y - 2), p.at(x, y - 1), p.at(x, y), p.at(x, y + 1), p.at(x, y + 2), p.at(x, y + 3));
}

/// j: the centre half sample's value right of and below (x, y).
fn centre(p: Plane, x: i64, y: i64) i32 {
    const j1 = tap(hsum(p, x, y - 2), hsum(p, x, y - 1), hsum(p, x, y), hsum(p, x, y + 1), hsum(p, x, y + 2), hsum(p, x, y + 3));
    return clip1((j1 + 512) >> 10);
}

fn half(v: i32) i32 {
    return clip1((v + 16) >> 5);
}

/// A w×h luma block predicted from `p` at quarter-sample position (`qx`, `qy`) of its top left (Table 8-12).
pub fn luma(p: Plane, qx: i64, qy: i64, w: usize, h: usize, out: []u8, out_stride: usize) void {
    const fx = qx & 3;
    const fy = qy & 3;
    const x0 = qx >> 2;
    const y0 = qy >> 2;
    for (0..h) |j| for (0..w) |i| {
        const x = x0 + @as(i64, @intCast(i));
        const y = y0 + @as(i64, @intCast(j));
        const g = p.at(x, y);
        const v: i32 = switch (fy * 4 + fx) {
            0 => g,
            1 => (g + half(hsum(p, x, y)) + 1) >> 1, // a
            2 => half(hsum(p, x, y)), // b
            3 => (half(hsum(p, x, y)) + p.at(x + 1, y) + 1) >> 1, // c
            4 => (g + half(vsum(p, x, y)) + 1) >> 1, // d
            5 => (half(hsum(p, x, y)) + half(vsum(p, x, y)) + 1) >> 1, // e
            6 => (half(hsum(p, x, y)) + centre(p, x, y) + 1) >> 1, // f
            7 => (half(hsum(p, x, y)) + half(vsum(p, x + 1, y)) + 1) >> 1, // g
            8 => half(vsum(p, x, y)), // h
            9 => (half(vsum(p, x, y)) + centre(p, x, y) + 1) >> 1, // i
            10 => centre(p, x, y), // j
            11 => (centre(p, x, y) + half(vsum(p, x + 1, y)) + 1) >> 1, // k
            12 => (half(vsum(p, x, y)) + p.at(x, y + 1) + 1) >> 1, // n
            13 => (half(vsum(p, x, y)) + half(hsum(p, x, y + 1)) + 1) >> 1, // p
            14 => (centre(p, x, y) + half(hsum(p, x, y + 1)) + 1) >> 1, // q
            15 => (half(vsum(p, x + 1, y)) + half(hsum(p, x, y + 1)) + 1) >> 1, // r
            else => unreachable,
        };
        out[j * out_stride + i] = @intCast(v);
    };
}

/// A w×h chroma block predicted from `p` at eighth-sample position (`ex`, `ey`) (8-266).
pub fn chroma(p: Plane, ex: i64, ey: i64, w: usize, h: usize, out: []u8, out_stride: usize) void {
    const fx: i32 = @intCast(ex & 7);
    const fy: i32 = @intCast(ey & 7);
    const x0 = ex >> 3;
    const y0 = ey >> 3;
    for (0..h) |j| for (0..w) |i| {
        const x = x0 + @as(i64, @intCast(i));
        const y = y0 + @as(i64, @intCast(j));
        const v = (8 - fx) * (8 - fy) * p.at(x, y) + fx * (8 - fy) * p.at(x + 1, y) + (8 - fx) * fy * p.at(x, y + 1) + fx * fy * p.at(x + 1, y + 1);
        out[j * out_stride + i] = @intCast((v + 32) >> 6);
    };
}

test "#988: a flat picture interpolates to itself at every fraction" {
    var s: [64]u8 = @splat(77);
    const p: Plane = .{ .s = &s, .stride = 8, .w = 8, .h = 8 };
    var out: [16]u8 = undefined;
    for (0..16) |f| {
        luma(p, @intCast(f & 3), @intCast(f >> 2), 4, 4, &out, 4);
        for (out) |v| try std.testing.expectEqual(@as(u8, 77), v);
    }
    chroma(p, 3, 5, 4, 4, &out, 4);
    for (out) |v| try std.testing.expectEqual(@as(u8, 77), v);
}
