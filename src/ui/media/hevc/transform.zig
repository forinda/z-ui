// SPDX-License-Identifier: MIT

//! HEVC's scaling and transforms (Rec. ITU-T H.265 §8.6.2 to §8.6.4): the
//! scaling process (8-309: levelScale, the scaling factor m, bdShift,
//! clipped to 16 bits), the inverse DCT of 4×4 to 32×32 (8-317: the
//! 32-point basis of 8-319, each smaller transform its rows k × 32/N), the
//! 4×4 DST of intra luma (8-315), transform skip, and the residual's final
//! shift (8.6.2: 20 − BitDepth).
//!
//! Untrusted input: coefficients are what the bitstream says, every sum in
//! i64 and clipped as the Recommendation clips.

const std = @import("std");

/// cos(m π / 64) as HEVC's integers (8-319's distinct values), m 0..32.
fn basisValue(m: usize) i32 {
    const c32 = [16]i32{ 90, 90, 88, 85, 82, 78, 73, 67, 61, 54, 46, 38, 31, 22, 13, 4 };
    const c16 = [8]i32{ 90, 87, 80, 70, 57, 43, 25, 9 };
    const c8 = [4]i32{ 89, 75, 50, 18 };
    if (m == 0 or m == 16) return 64;
    if (m == 8) return 83;
    if (m == 24) return 36;
    if (m % 2 == 1) return c32[(m - 1) / 2];
    if (m % 4 == 2) return c16[(m / 2 - 1) / 2];
    return c8[(m / 4 - 1) / 2];
}

/// transMatrix (8-319, 8-320): row k (frequency), column n (sample).
pub const matrix: [32][32]i32 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [32][32]i32 = undefined;
    for (0..32) |k| for (0..32) |n| {
        var a = ((2 * n + 1) * k) % 128;
        var sign: i32 = 1;
        if (a > 64) a = 128 - a;
        if (a > 32) {
            a = 64 - a;
            sign = -1;
        }
        t[k][n] = if (k == 0) 64 else sign * basisValue(a);
    };
    break :blk t;
};

const dst = [4][4]i32{ .{ 29, 55, 74, 84 }, .{ 74, 74, 0, -74 }, .{ 84, -29, -74, 55 }, .{ 55, -84, 74, -29 } };

const level_scale = [6]i32{ 40, 45, 51, 57, 64, 72 };

/// The scaling process (8-309) on a block's coefficients (raster, `n` × `n`, x across): `factor` the scaling
/// factor of each position (16 when flat), `qp` Qp′ (the bit depth's offset included).
pub fn scale(c: []i32, log2: u3, bit_depth: u4, qp: i32, factors: ?[]const u8) void {
    const n = @as(usize, 1) << log2;
    const bd_shift: u6 = @intCast(@as(i32, bit_depth) + log2 - 5);
    const ls: i64 = level_scale[@intCast(@mod(qp, 6))];
    const sh: u6 = @intCast(@divTrunc(qp, 6));
    for (0..n * n) |i| {
        if (c[i] == 0) continue;
        const m: i64 = if (factors) |f| f[i] else 16;
        const v = ((@as(i64, c[i]) * m * ls) << sh) + (@as(i64, 1) << (bd_shift - 1));
        c[i] = @intCast(std.math.clamp(v >> bd_shift, -32768, 32767));
    }
}

fn inverse1d(comptime n: usize, x: []const i32, stride: usize, y: []i64, dst_mode: bool) void {
    const step = 32 / n;
    for (0..n) |i| {
        var s: i64 = 0;
        for (0..n) |j| {
            const v = x[j * stride];
            if (v == 0) continue;
            const m: i64 = if (dst_mode) dst[j][i] else matrix[j * step][i];
            s += m * v;
        }
        y[i] = s;
    }
}

fn inverseN(comptime n: usize, c: []i32, dst_mode: bool, bit_depth: u4) void {
    // 8.6.4.1: columns first, (e + 64) >> 7 clipped, then rows, then 8.6.2's bdShift.
    var g: [n * n]i32 = undefined;
    var col: [n]i64 = undefined;
    for (0..n) |x| {
        inverse1d(n, c[x..], n, &col, dst_mode);
        for (0..n) |y| g[y * n + x] = @intCast(std.math.clamp((col[y] + 64) >> 7, -32768, 32767));
    }
    const shift: u6 = 20 - @as(u6, bit_depth);
    var row: [n]i64 = undefined;
    for (0..n) |y| {
        inverse1d(n, g[y * n ..], 1, &row, dst_mode);
        for (0..n) |x| c[y * n + x] = @intCast((row[x] + (@as(i64, 1) << (shift - 1))) >> shift);
    }
}

/// The residual of a block's scaled coefficients, in place: the inverse DCT, or the DST for an intra luma
/// 4×4 (`dst_mode`).
pub fn inverse(c: []i32, log2: u3, dst_mode: bool, bit_depth: u4) void {
    switch (log2) {
        2 => inverseN(4, c, dst_mode, bit_depth),
        3 => inverseN(8, c, false, bit_depth),
        4 => inverseN(16, c, false, bit_depth),
        else => inverseN(32, c, false, bit_depth),
    }
}

/// Transform skip's residual (8.6.4.2's tsShift, then 8.6.2's shift).
pub fn skip(c: []i32, log2: u3, bit_depth: u4) void {
    const ts: u6 = 5 + @as(u6, log2);
    const shift: u6 = 20 - @as(u6, bit_depth);
    for (c[0 .. @as(usize, 1) << (2 * @as(u6, log2))]) |*v| {
        const r = @as(i64, v.*) << ts;
        v.* = @intCast((r + (@as(i64, 1) << (shift - 1))) >> shift);
    }
}

test "#977: the 32-point basis as 8-319 prints it, and the 4-point its rows 0, 8, 16, 24" {
    try std.testing.expectEqualSlices(i32, &.{ 90, 90, 88, 85, 82, 78, 73, 67, 61, 54, 46, 38, 31, 22, 13, 4 }, matrix[1][0..16]);
    try std.testing.expectEqualSlices(i32, &.{ 90, 87, 80, 70, 57, 43, 25, 9, -9, -25, -43, -57, -70, -80, -87, -90 }, matrix[2][0..16]);
    try std.testing.expectEqualSlices(i32, &.{ 90, 82, 67, 46, 22, -4, -31, -54, -73, -85, -90, -88, -78, -61, -38, -13 }, matrix[3][0..16]);
    try std.testing.expectEqualSlices(i32, &.{ 83, 36, -36, -83 }, matrix[8][0..4]);
    try std.testing.expectEqualSlices(i32, &.{ 64, -64, -64, 64 }, matrix[16][0..4]);
}

test "#977: a DC coefficient alone is a flat residual" {
    var c: [64]i32 = @splat(0);
    c[0] = 64;
    inverse(&c, 3, false, 8);
    for (c) |v| try std.testing.expectEqual(c[0], v);
}
