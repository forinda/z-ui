// SPDX-License-Identifier: MIT

//! H.264's scaling and inverse transforms (Rec. ITU-T H.264 §8.5.6 to
//! §8.5.13): the level scales from the scaling matrices and normAdjust
//! (8-315, 8-318), the 4×4 and 8×8 residual scaling, the luma DC (a 4×4
//! Hadamard) and chroma DC (2×2) transforms, the 4×4 and 8×8 inverse
//! transforms, all in the Recommendation's integer arithmetic.
//!
//! Untrusted input: coefficients are what the bitstream says, so every
//! sum wraps in 32 bits (`+%`) rather than trap; samples are clipped as
//! they're added.

const std = @import("std");
const params = @import("params.zig");

const v4 = [6][3]i32{ .{ 10, 16, 13 }, .{ 11, 18, 14 }, .{ 13, 20, 16 }, .{ 14, 23, 18 }, .{ 16, 25, 20 }, .{ 18, 29, 23 } };
const v8 = [6][6]i32{
    .{ 20, 18, 32, 19, 25, 24 }, .{ 22, 19, 35, 21, 28, 26 }, .{ 26, 23, 42, 24, 33, 31 },
    .{ 28, 25, 45, 26, 35, 33 }, .{ 32, 28, 51, 30, 40, 38 }, .{ 36, 32, 58, 34, 46, 43 },
};

fn norm4(m: usize, i: usize, j: usize) i32 {
    if (i % 2 == 0 and j % 2 == 0) return v4[m][0];
    if (i % 2 == 1 and j % 2 == 1) return v4[m][1];
    return v4[m][2];
}

fn norm8(m: usize, i: usize, j: usize) i32 {
    if (i % 4 == 0 and j % 4 == 0) return v8[m][0];
    if (i % 2 == 1 and j % 2 == 1) return v8[m][1];
    if (i % 4 == 2 and j % 4 == 2) return v8[m][2];
    if ((i % 4 == 0 and j % 2 == 1) or (i % 2 == 1 and j % 4 == 0)) return v8[m][3];
    if ((i % 4 == 0 and j % 4 == 2) or (i % 4 == 2 and j % 4 == 0)) return v8[m][4];
    return v8[m][5];
}

/// LevelScale4x4 and LevelScale8x8 for a PPS's matrices, raster order (8-315 to 8-318).
pub const Scales = struct {
    /// [list 0..5: Y, Cb, Cr intra, Y, Cb, Cr inter][qP % 6][raster position]
    s4: [6][6][16]i32,
    /// [0 intra, 1 inter][qP % 6][raster position]
    s8: [2][6][64]i32,

    pub fn init(m: *const params.Scaling) Scales {
        var s: Scales = undefined;
        for (0..6) |l| for (0..6) |q| for (0..16) |k| {
            const pos = params.zigzag4[k];
            s.s4[l][q][pos] = @as(i32, m.m4[l][k]) * norm4(q, pos / 4, pos % 4);
        };
        for (0..2) |l| for (0..6) |q| for (0..64) |k| {
            const pos = params.zigzag8[k];
            s.s8[l][q][pos] = @as(i32, m.m8[l][k]) * norm8(q, pos / 8, pos % 8);
        };
        return s;
    }
};

/// A 4×4 block's coefficients (raster) scaled in place (8.5.12.1); `skip_dc`: its DC already scaled (an
/// Intra16x16 or chroma block's).
pub fn scale4(c: *[16]i32, scales: *const [16]i32, qp: i32, skip_dc: bool) void {
    const q6: u5 = @intCast(@divTrunc(qp, 6));
    for (@as(usize, @intFromBool(skip_dc))..16) |k| {
        if (c[k] == 0) continue;
        const x = c[k] *% scales[k];
        c[k] = if (q6 >= 4) x << (q6 - 4) else (x +% (@as(i32, 1) << (3 - q6))) >> (4 - q6);
    }
}

/// An 8×8 block's coefficients (raster) scaled in place (8.5.13.1).
pub fn scale8(c: *[64]i32, scales: *const [64]i32, qp: i32) void {
    const q6: u5 = @intCast(@divTrunc(qp, 6));
    for (c, scales) |*x, s| {
        if (x.* == 0) continue;
        const v = x.* *% s;
        x.* = if (q6 >= 6) v << (q6 - 6) else (v +% (@as(i32, 1) << (5 - q6))) >> (6 - q6);
    }
}

/// Intra16x16's luma DC (8.5.10): the 4×4 Hadamard transform of `c` (raster, a 4×4 matrix of DCs), then
/// scaled by the DC's level scale `s00`.
pub fn lumaDc(c: *[16]i32, s00: i32, qp: i32) void {
    var f: [16]i32 = undefined;
    for (0..4) |i| { // rows
        const a = c[i * 4 + 0];
        const b = c[i * 4 + 1];
        const cc = c[i * 4 + 2];
        const d = c[i * 4 + 3];
        f[i * 4 + 0] = a +% b +% cc +% d;
        f[i * 4 + 1] = a +% b -% cc -% d;
        f[i * 4 + 2] = a -% b -% cc +% d;
        f[i * 4 + 3] = a -% b +% cc -% d;
    }
    for (0..4) |j| { // columns
        const a = f[0 * 4 + j];
        const b = f[1 * 4 + j];
        const cc = f[2 * 4 + j];
        const d = f[3 * 4 + j];
        c[0 * 4 + j] = a +% b +% cc +% d;
        c[1 * 4 + j] = a +% b -% cc -% d;
        c[2 * 4 + j] = a -% b -% cc +% d;
        c[3 * 4 + j] = a -% b +% cc -% d;
    }
    const q6: u5 = @intCast(@divTrunc(qp, 6));
    for (c) |*x| {
        const v = x.* *% s00;
        x.* = if (q6 >= 6) v << (q6 - 6) else (v +% (@as(i32, 1) << (5 - q6))) >> (6 - q6);
    }
}

/// 4:2:0 chroma DC (8.5.11): the 2×2 transform of `c`, then scaled.
pub fn chromaDc(c: *[4]i32, s00: i32, qp: i32) void {
    const a = c[0] +% c[1];
    const b = c[0] -% c[1];
    const cc = c[2] +% c[3];
    const d = c[2] -% c[3];
    const f = [4]i32{ a +% cc, b +% d, a -% cc, b -% d };
    const q6: u5 = @intCast(@divTrunc(qp, 6));
    for (c, f) |*x, v| x.* = ((v *% s00) << q6) >> 5;
}

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// The 4×4 inverse transform (8.5.12.2) of `c` (raster), added to the 4×4 samples at `dst` (`stride` apart).
pub fn idct4Add(c: *[16]i32, dst: []u8, stride: usize) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const d = c[i * 4 ..][0..4];
        const e0 = d[0] +% d[2];
        const e1 = d[0] -% d[2];
        const e2 = (d[1] >> 1) -% d[3];
        const e3 = d[1] +% (d[3] >> 1);
        t[i * 4 + 0] = e0 +% e3;
        t[i * 4 + 1] = e1 +% e2;
        t[i * 4 + 2] = e1 -% e2;
        t[i * 4 + 3] = e0 -% e3;
    }
    for (0..4) |j| {
        const f0 = t[0 * 4 + j];
        const f1 = t[1 * 4 + j];
        const f2 = t[2 * 4 + j];
        const f3 = t[3 * 4 + j];
        const g0 = f0 +% f2;
        const g1 = f0 -% f2;
        const g2 = (f1 >> 1) -% f3;
        const g3 = f1 +% (f3 >> 1);
        const h = [4]i32{ g0 +% g3, g1 +% g2, g1 -% g2, g0 -% g3 };
        for (0..4) |i| {
            const p = &dst[i * stride + j];
            p.* = clip(@as(i32, p.*) +% ((h[i] +% 32) >> 6));
        }
    }
}

fn idct8Line(d: [8]i32) [8]i32 {
    const a0 = d[0] +% d[4];
    const a4 = d[0] -% d[4];
    const a2 = (d[2] >> 1) -% d[6];
    const a6 = d[2] +% (d[6] >> 1);
    const b0 = a0 +% a6;
    const b2 = a4 +% a2;
    const b4 = a4 -% a2;
    const b6 = a0 -% a6;
    const a1 = -%d[3] +% d[5] -% d[7] -% (d[7] >> 1);
    const a3 = d[1] +% d[7] -% d[3] -% (d[3] >> 1);
    const a5 = -%d[1] +% d[7] +% d[5] +% (d[5] >> 1);
    const a7 = d[3] +% d[5] +% d[1] +% (d[1] >> 1);
    const b1 = a1 +% (a7 >> 2);
    const b7 = a7 -% (a1 >> 2);
    const b3 = a3 +% (a5 >> 2);
    const b5 = (a3 >> 2) -% a5;
    return .{ b0 +% b7, b2 +% b5, b4 +% b3, b6 +% b1, b6 -% b1, b4 -% b3, b2 -% b5, b0 -% b7 };
}

/// The 8×8 inverse transform (8.5.13.2) of `c` (raster), added to the samples at `dst`.
pub fn idct8Add(c: *[64]i32, dst: []u8, stride: usize) void {
    var t: [64]i32 = undefined;
    for (0..8) |i| {
        const r = idct8Line(c[i * 8 ..][0..8].*);
        @memcpy(t[i * 8 ..][0..8], &r);
    }
    for (0..8) |j| {
        var col: [8]i32 = undefined;
        for (0..8) |i| col[i] = t[i * 8 + j];
        const h = idct8Line(col);
        for (0..8) |i| {
            const p = &dst[i * stride + j];
            p.* = clip(@as(i32, p.*) +% ((h[i] +% 32) >> 6));
        }
    }
}

test "#988: a lone DC coefficient through the 4×4 transform adds its rounded mean to every sample" {
    var c: [16]i32 = @splat(0);
    c[0] = 64 * 5;
    var px: [16]u8 = @splat(100);
    idct4Add(&c, &px, 4);
    for (px) |p| try std.testing.expectEqual(@as(u8, 105), p);
    var c8: [64]i32 = @splat(0);
    c8[0] = 64 * 3;
    var px8: [64]u8 = @splat(250);
    idct8Add(&c8, &px8, 8);
    for (px8) |p| try std.testing.expectEqual(@as(u8, 253), p);
}

test "#988: flat matrices' level scales are 16 times normAdjust" {
    // 8-315: v(m, 0) for even rows and columns, v(m, 1) for odd ones, v(m, 2) else.
    const s = Scales.init(&.{});
    try std.testing.expectEqual(@as(i32, 160), s.s4[0][0][0]);
    try std.testing.expectEqual(@as(i32, 16 * 16), s.s4[0][0][5]);
    try std.testing.expectEqual(@as(i32, 16 * 13), s.s4[0][0][1]);
    try std.testing.expectEqual(@as(i32, 16 * 20), s.s8[0][0][0]);
}
