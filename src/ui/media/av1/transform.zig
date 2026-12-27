// SPDX-License-Identifier: MIT

//! AV1's inverse transforms (§7.13.2, §7.13.3): the DCT of 4 to 64
//! points, the ADST of 4, 8 and 16, the identity transforms, the
//! Walsh-Hadamard transform of lossless blocks, and the 2D process that
//! runs them over a block's rows and then its columns.
//!
//! Values are kept in `i64`: a conforming stream fits the ranges the
//! specification gives, and a hostile one can't overflow on the way to
//! the clip that ends each row and the reconstruction's own.

const std = @import("std");
const t = @import("tables.zig");

const Kind = enum { dct, adst, identity };

fn rowKind(tx_type: u8) Kind {
    return switch (tx_type) {
        t.DCT_DCT, t.ADST_DCT, t.FLIPADST_DCT, t.H_DCT => .dct,
        t.DCT_ADST, t.ADST_ADST, t.DCT_FLIPADST, t.FLIPADST_FLIPADST, t.ADST_FLIPADST, t.FLIPADST_ADST, t.H_ADST, t.H_FLIPADST => .adst,
        else => .identity,
    };
}

fn colKind(tx_type: u8) Kind {
    return switch (tx_type) {
        t.DCT_DCT, t.DCT_ADST, t.DCT_FLIPADST, t.V_DCT => .dct,
        t.ADST_DCT, t.ADST_ADST, t.FLIPADST_DCT, t.FLIPADST_FLIPADST, t.ADST_FLIPADST, t.FLIPADST_ADST, t.V_ADST, t.V_FLIPADST => .adst,
        else => .identity,
    };
}

pub fn round2(x: i64, n: u6) i64 {
    if (n == 0) return x;
    return (x + (@as(i64, 1) << (n - 1))) >> n;
}

fn brev(n: u3, x: usize) usize {
    var r: usize = 0;
    for (0..n) |i| r |= ((x >> @intCast(i)) & 1) << @intCast(n - 1 - i);
    return r;
}

fn cos128(angle: i64) i64 {
    const a: usize = @intCast(angle & 255);
    if (a <= 64) return t.Cos128_Lookup[a];
    if (a <= 128) return -@as(i64, t.Cos128_Lookup[128 - a]);
    if (a <= 192) return -@as(i64, t.Cos128_Lookup[a - 128]);
    return t.Cos128_Lookup[256 - a];
}

fn sin128(angle: i64) i64 {
    return cos128(angle - 64);
}

const Ctx = struct {
    v: *[64]i64,
    r: u6,

    fn b(c: Ctx, a: usize, bb: usize, angle: i64, flip: bool) void {
        const x = c.v[a] * cos128(angle) - c.v[bb] * sin128(angle);
        const y = c.v[a] * sin128(angle) + c.v[bb] * cos128(angle);
        c.v[a] = round2(x, 12);
        c.v[bb] = round2(y, 12);
        if (flip) std.mem.swap(i64, &c.v[a], &c.v[bb]);
    }

    fn h(c: Ctx, a: usize, bb: usize, flip: bool) void {
        const i = if (flip) bb else a;
        const j = if (flip) a else bb;
        const x = c.v[i];
        const y = c.v[j];
        const lo = -(@as(i64, 1) << (c.r - 1));
        const hi = (@as(i64, 1) << (c.r - 1)) - 1;
        c.v[i] = std.math.clamp(x + y, lo, hi);
        c.v[j] = std.math.clamp(x - y, lo, hi);
    }
};

/// The inverse DCT of 2^n points (§7.13.2.3), n from 2 to 6.
fn dct(v: *[64]i64, n: u3, r: u6) void {
    const len = @as(usize, 1) << n;
    var copy: [64]i64 = undefined;
    @memcpy(copy[0..len], v[0..len]);
    for (0..len) |i| v[i] = copy[brev(n, i)];
    const c: Ctx = .{ .v = v, .r = r };
    const I = i64;
    if (n == 6) for (0..16) |i| c.b(32 + i, 63 - i, 63 - 4 * @as(I, @intCast(brev(4, i))), false);
    if (n >= 5) for (0..8) |i| c.b(16 + i, 31 - i, 6 + (@as(I, @intCast(brev(3, 7 - i))) << 3), false);
    if (n == 6) for (0..16) |i| c.h(32 + i * 2, 33 + i * 2, i & 1 == 1);
    if (n >= 4) for (0..4) |i| c.b(8 + i, 15 - i, 12 + (@as(I, @intCast(brev(2, 3 - i))) << 4), false);
    if (n >= 5) for (0..8) |i| c.h(16 + 2 * i, 17 + 2 * i, i & 1 == 1);
    if (n == 6) for (0..4) |i| for (0..2) |j| c.b(62 - i * 4 - j, 33 + i * 4 + j, 60 - 16 * @as(I, @intCast(brev(2, i))) + 64 * @as(I, @intCast(j)), true);
    if (n >= 3) for (0..2) |i| c.b(4 + i, 7 - i, 56 - 32 * @as(I, @intCast(i)), false);
    if (n >= 4) for (0..4) |i| c.h(8 + 2 * i, 9 + 2 * i, i & 1 == 1);
    if (n >= 5) for (0..2) |i| for (0..2) |j| c.b(30 - 4 * i - j, 17 + 4 * i + j, 24 + (@as(I, @intCast(j)) << 6) + ((1 - @as(I, @intCast(i))) << 5), true);
    if (n == 6) for (0..8) |i| for (0..2) |j| c.h(32 + i * 4 + j, 35 + i * 4 - j, i & 1 == 1);
    for (0..2) |i| c.b(2 * i, 2 * i + 1, 32 + 16 * @as(I, @intCast(i)), i == 0);
    if (n >= 3) for (0..2) |i| c.h(4 + 2 * i, 5 + 2 * i, i == 1);
    if (n >= 4) for (0..2) |i| c.b(14 - i, 9 + i, 48 + 64 * @as(I, @intCast(i)), true);
    if (n >= 5) for (0..4) |i| for (0..2) |j| c.h(16 + 4 * i + j, 19 + 4 * i - j, i & 1 == 1);
    if (n == 6) for (0..2) |i| for (0..4) |j| c.b(61 - i * 8 - j, 34 + i * 8 + j, 56 - @as(I, @intCast(i)) * 32 + @as(I, @intCast(j >> 1)) * 64, true);
    for (0..2) |i| c.h(i, 3 - i, false);
    if (n >= 3) c.b(6, 5, 32, true);
    if (n >= 4) for (0..2) |i| for (0..2) |j| c.h(8 + 4 * i + j, 11 + 4 * i - j, i == 1);
    if (n >= 5) for (0..4) |i| c.b(29 - i, 18 + i, 48 + @as(I, @intCast(i >> 1)) * 64, true);
    if (n == 6) for (0..4) |i| for (0..4) |j| c.h(32 + 8 * i + j, 39 + 8 * i - j, i & 1 == 1);
    if (n >= 3) for (0..4) |i| c.h(i, 7 - i, false);
    if (n >= 4) for (0..2) |i| c.b(13 - i, 10 + i, 32, true);
    if (n >= 5) for (0..2) |i| for (0..4) |j| c.h(16 + i * 8 + j, 23 + i * 8 - j, i == 1);
    if (n == 6) for (0..8) |i| c.b(59 - i, 36 + i, if (i < 4) 48 else 112, true);
    if (n >= 4) for (0..8) |i| c.h(i, 15 - i, false);
    if (n >= 5) for (0..4) |i| c.b(27 - i, 20 + i, 32, true);
    if (n == 6) for (0..8) |i| {
        c.h(32 + i, 47 - i, false);
        c.h(48 + i, 63 - i, true);
    };
    if (n >= 5) for (0..16) |i| c.h(i, 31 - i, false);
    if (n == 6) for (0..8) |i| c.b(55 - i, 40 + i, 32, true);
    if (n == 6) for (0..32) |i| c.h(i, 63 - i, false);
}

fn adst4(v: *[64]i64) void {
    var s: [7]i64 = undefined;
    s[0] = t.SINPI_1_9 * v[0];
    s[1] = t.SINPI_2_9 * v[0];
    s[2] = t.SINPI_3_9 * v[1];
    s[3] = t.SINPI_4_9 * v[2];
    s[4] = t.SINPI_1_9 * v[2];
    s[5] = t.SINPI_2_9 * v[3];
    s[6] = t.SINPI_4_9 * v[3];
    const a7 = v[0] - v[2];
    const b7 = a7 + v[3];
    s[0] = s[0] + s[3];
    s[1] = s[1] - s[4];
    s[3] = s[2];
    s[2] = t.SINPI_3_9 * b7;
    s[0] = s[0] + s[5];
    s[1] = s[1] - s[6];
    const x0 = s[0] + s[3];
    const x1 = s[1] + s[3];
    const x2 = s[2];
    const x3 = s[0] + s[1] - s[3];
    v[0] = round2(x0, 12);
    v[1] = round2(x1, 12);
    v[2] = round2(x2, 12);
    v[3] = round2(x3, 12);
}

fn adstIn(v: *[64]i64, n: u3) void {
    const n0 = @as(usize, 1) << n;
    var copy: [16]i64 = undefined;
    @memcpy(copy[0..n0], v[0..n0]);
    for (0..n0) |i| v[i] = copy[if (i & 1 == 1) i - 1 else n0 - i - 1];
}

fn adstOut(v: *[64]i64, n: u3) void {
    const n0 = @as(usize, 1) << n;
    var copy: [16]i64 = undefined;
    @memcpy(copy[0..n0], v[0..n0]);
    for (0..n0) |i| {
        const a = (i >> 3) & 1;
        const b = ((i >> 2) & 1) ^ ((i >> 3) & 1);
        const c = ((i >> 1) & 1) ^ ((i >> 2) & 1);
        const d = (i & 1) ^ ((i >> 1) & 1);
        const idx = ((d << 3) | (c << 2) | (b << 1) | a) >> @intCast(4 - @as(u4, n));
        v[i] = if (i & 1 == 1) -copy[idx] else copy[idx];
    }
}

fn adst(v: *[64]i64, n: u3, r: u6) void {
    const c: Ctx = .{ .v = v, .r = r };
    switch (n) {
        2 => adst4(v),
        3 => {
            adstIn(v, 3);
            for (0..4) |i| c.b(2 * i, 2 * i + 1, 60 - 16 * @as(i64, @intCast(i)), true);
            for (0..4) |i| c.h(i, 4 + i, false);
            for (0..2) |i| c.b(4 + 3 * i, 5 + i, 48 - 32 * @as(i64, @intCast(i)), true);
            for (0..2) |i| for (0..2) |j| c.h(4 * j + i, 2 + 4 * j + i, false);
            for (0..2) |i| c.b(2 + 4 * i, 3 + 4 * i, 32, true);
            adstOut(v, 3);
        },
        else => {
            adstIn(v, 4);
            for (0..8) |i| c.b(2 * i, 2 * i + 1, 62 - 8 * @as(i64, @intCast(i)), true);
            for (0..8) |i| c.h(i, 8 + i, false);
            for (0..2) |i| {
                c.b(8 + 2 * i, 9 + 2 * i, 56 - 32 * @as(i64, @intCast(i)), true);
                c.b(13 + 2 * i, 12 + 2 * i, 8 + 32 * @as(i64, @intCast(i)), true);
            }
            for (0..4) |i| for (0..2) |j| c.h(8 * j + i, 4 + 8 * j + i, false);
            for (0..2) |i| for (0..2) |j| c.b(4 + 8 * j + 3 * i, 5 + 8 * j + i, 48 - 32 * @as(i64, @intCast(i)), true);
            for (0..2) |i| for (0..4) |j| c.h(4 * j + i, 2 + 4 * j + i, false);
            for (0..4) |i| c.b(2 + 4 * i, 3 + 4 * i, 32, true);
            adstOut(v, 4);
        },
    }
}

fn identity(v: *[64]i64, n: u3) void {
    const len = @as(usize, 1) << n;
    for (v[0..len]) |*x| x.* = switch (n) {
        2 => round2(x.* * 5793, 12),
        3 => x.* * 2,
        4 => round2(x.* * 11586, 12),
        else => x.* * 4,
    };
}

fn wht(v: *[64]i64, shift: u6) void {
    var a = v[0] >> shift;
    var c = v[1] >> shift;
    var d = v[2] >> shift;
    var b = v[3] >> shift;
    a += c;
    d -= b;
    const e = (a - d) >> 1;
    b = e - b;
    c = e - c;
    a -= b;
    d += c;
    v[0] = a;
    v[1] = b;
    v[2] = c;
    v[3] = d;
}

fn run(v: *[64]i64, kind: Kind, n: u3, r: u6) void {
    switch (kind) {
        .dct => dct(v, n, r),
        // An ADST past 16 points or an identity past 32 isn't in any set
        // a stream can choose; `compute_tx_type` gives DCT there.
        .adst => if (n <= 4) adst(v, n, r) else dct(v, n, r),
        .identity => if (n <= 5) identity(v, n) else dct(v, n, r),
    }
}

/// The 2D inverse transform (§7.13.3): `coef` holds the dequantized
/// coefficients, `min(32, w)` a row (the rest are zero); `out` gets the
/// residual, w × h.
pub fn inverse(out: []i32, coef: []const i32, tx_sz: usize, tx_type: u8, lossless: bool, bit_depth: u5) void {
    const log2w: u3 = @intCast(t.Tx_Width_Log2[tx_sz]);
    const log2h: u3 = @intCast(t.Tx_Height_Log2[tx_sz]);
    const w = @as(usize, 1) << log2w;
    const h = @as(usize, 1) << log2h;
    const tw = @min(32, w);
    const row_shift: u6 = if (lossless) 0 else @intCast(t.Transform_Row_Shift[tx_sz]);
    const col_shift: u6 = if (lossless) 0 else 4;
    const row_r: u6 = @as(u6, bit_depth) + 8;
    const col_r: u6 = @max(@as(u6, bit_depth) + 6, 16);
    const col_lo = -(@as(i64, 1) << (col_r - 1));
    const col_hi = (@as(i64, 1) << (col_r - 1)) - 1;
    const row_lo = -(@as(i64, 1) << (row_r - 1));
    const row_hi = (@as(i64, 1) << (row_r - 1)) - 1;
    const rect = @abs(@as(i8, log2w) - @as(i8, log2h)) == 1;
    var v: [64]i64 = undefined;
    for (0..h) |i| {
        for (0..w) |j| {
            v[j] = if (i < 32 and j < 32) coef[i * tw + j] else 0;
            // ponytail: the row's input held to its range as libaom and
            // dav1d hold it; the specification leaves that to conformance.
            if (!lossless) v[j] = std.math.clamp(v[j], row_lo, row_hi);
            if (rect) v[j] = round2(v[j] * 2896, 12);
        }
        if (lossless) wht(&v, 2) else run(&v, rowKind(tx_type), log2w, row_r);
        for (0..w) |j| out[i * w + j] = @intCast(std.math.clamp(round2(v[j], row_shift), col_lo, col_hi));
    }
    for (0..w) |j| {
        for (0..h) |i| v[i] = out[i * w + j];
        if (lossless) wht(&v, 0) else run(&v, colKind(tx_type), log2h, col_r);
        for (0..h) |i| out[i * w + j] = @intCast(std.math.clamp(round2(v[i], col_shift), std.math.minInt(i32), std.math.maxInt(i32)));
    }
}

test "a DC coefficient alone gives a flat block; the WHT puts a lossless DC back" {
    var out: [64]i32 = undefined;
    var coef: [64]i32 = @splat(0);
    coef[0] = 64 * 8;
    inverse(&out, &coef, t.TX_8X8, t.DCT_DCT, false, 8);
    for (out) |x| try std.testing.expectEqual(out[0], x);
    try std.testing.expect(out[0] != 0);
    var o4: [16]i32 = undefined;
    var c4: [16]i32 = @splat(0);
    c4[0] = 4 * 4;
    inverse(&o4, &c4, t.TX_4X4, t.DCT_DCT, true, 8);
    var sum: i64 = 0;
    for (o4) |x| sum += x;
    try std.testing.expect(sum != 0);
}

test "hostile coefficients don't overflow any transform" {
    var out: [64 * 64]i32 = undefined;
    const coef: [32 * 32]i32 = @splat(std.math.maxInt(i32));
    for (0..t.TX_SIZES_ALL) |sz| for (0..16) |ty| {
        inverse(&out, &coef, sz, @intCast(ty), false, 12);
        if (sz == t.TX_4X4) inverse(&out, &coef, sz, @intCast(ty), true, 12);
    };
}

test "the 4- and 8-point DCTs match libaom's butterflies" {
    var v: [64]i64 = @splat(0);
    const in = [8]i64{ 1000, -500, 300, 70, -900, 20, 450, -333 };
    for (0..8) |i| v[i] = in[i];
    dct(&v, 3, 16);
    try std.testing.expectEqualSlices(i64, &.{ 34, 778, 1025, -171, -585, 2263, 1306, 1006 }, v[0..8]);
    v = @splat(0);
    for (0..4) |i| v[i] = in[i];
    dct(&v, 2, 16);
    try std.testing.expectEqualSlices(i64, &.{ 484, 239, 751, 1354 }, v[0..4]);
}
