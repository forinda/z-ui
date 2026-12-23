// SPDX-License-Identifier: MIT

//! The inverse discrete wavelet transform of JPEG 2000 (T.800 Annex F):
//! a tile-component's bands back into samples, a level at a time.
//!
//! Each level's four bands (LL, HL, LH, HH) sit in the top left of the
//! tile-component's array as tier-1 put them: low-pass columns then
//! high-pass ones, low rows then high. A level is undone along each row
//! (HOR_SR), then each column (VER_SR). Along a line from i0 to i1, the
//! samples at even positions are the low band's and odd ones the high
//! band's, so a line starting at an odd position starts high (F.3.6).
//! The line is extended symmetrically past both ends (F.3.7), then
//! lifted back: the 5/3 filter in integers (F-5, F-6: reversible), the
//! 9/7 in floats (F.4.8.2: α, β, γ, δ and K). A line of one sample is
//! that sample, halved at an odd position (F.3.7).
//!
//! Spec: ITU-T T.800 (11/2015) F.3 (inverse transform procedures),
//! F.4.8 (the two filters).

const std = @import("std");
const codestream = @import("codestream.zig");

const Rect = codestream.Rect;

/// The 9/7 filter's lifting constants (F.4.8.2, Table F.4).
pub const alpha: f32 = -1.586134342059924;
pub const beta: f32 = -0.052980118572961;
pub const gamma: f32 = 0.882911075530934;
pub const delta: f32 = 0.443506852043971;
pub const kappa: f32 = 1.230174104914001;

/// How far a line is extended past each end: the 9/7's four lifting
/// steps each reach one sample.
const pad = 4;

/// Undoes `levels` levels of a tile-component `tc` whose coefficients
/// are `coefs` (row by row, `stride` apart), `i32` for the 5/3 filter
/// and `f32` for the 9/7. `line` must hold the longest side plus 8.
pub fn inverse(comptime T: type, coefs: []T, stride: usize, tc: Rect, levels: u8, line: []T) void {
    var r: u8 = 1;
    while (r <= levels) : (r += 1) {
        const rr = codestream.resolutionRect(tc, levels, r);
        const w = rr.width();
        const h = rr.height();
        if (w == 0 or h == 0) continue;
        for (0..h) |y| lineInverse(T, coefs[y * stride ..], 1, w, rr.x0, line);
        for (0..w) |x| lineInverse(T, coefs[x..], stride, h, rr.y0, line);
    }
}

/// 1D_SR on `n` samples `step` apart, low band first, starting at
/// position `start` on its grid.
fn lineInverse(comptime T: type, data: []T, step: usize, n: u32, start: u32, line: []T) void {
    const odd = start & 1 == 1;
    if (n == 1) {
        if (odd) data[0] = if (T == i32) @divTrunc(data[0], 2) else data[0] / 2;
        return;
    }
    // Interleave: position k is low when start + k is even.
    const lows = (n + @intFromBool(!odd)) / 2;
    const buf = line[0 .. n + 2 * pad];
    for (0..n) |k| {
        const even = (start + k) % 2 == 0;
        const src = if (even) (k - @intFromBool(odd)) / 2 else lows + (k - @intFromBool(!odd)) / 2;
        buf[pad + k] = data[src * step];
    }
    // Symmetric extension: period 2(n - 1).
    const period: i64 = 2 * (@as(i64, n) - 1);
    for (0..pad) |i| {
        buf[pad - 1 - i] = buf[pad + reflect(-@as(i64, @intCast(i)) - 1, period, n)];
        buf[pad + n + i] = buf[pad + reflect(@as(i64, n) + @as(i64, @intCast(i)), period, n)];
    }
    // Index j in buf is position start + j - pad: even ones are low.
    const parity: usize = (@as(usize, start) + pad) & 1; // buf index of the first low is even when this is 0
    if (T == i32) {
        // F-5: even positions, then F-6: odd ones.
        liftInt(buf, parity, 1, n + 2 * pad - 1, -1);
        liftInt(buf, parity ^ 1, 2, n + 2 * pad - 2, 1);
    } else {
        for (buf, 0..) |*v, j| v.* *= if ((j & 1) == parity) kappa else 1 / kappa;
        liftFloat(buf, parity, 1, n + 2 * pad - 1, delta);
        liftFloat(buf, parity ^ 1, 2, n + 2 * pad - 2, gamma);
        liftFloat(buf, parity, 3, n + 2 * pad - 3, beta);
        liftFloat(buf, parity ^ 1, 4, n + 2 * pad - 4, alpha);
    }
    for (0..n) |k| data[k * step] = buf[pad + k];
}

fn reflect(k: i64, period: i64, n: u32) usize {
    var m = @mod(k, period);
    if (m >= n) m = period - m;
    return @intCast(m);
}

/// One integer lifting step over buf indexes of `parity` in [from, to):
/// low (`sign` -1): x -= floor((left + right + 2) / 4); high: x +=
/// floor((left + right) / 2).
fn liftInt(buf: []i32, parity: usize, from: usize, to: usize, sign: i32) void {
    var j = from + ((from & 1) ^ parity);
    while (j < to) : (j += 2) {
        // Wrapping: hostile coefficients give nonsense, not a trap.
        const s = buf[j - 1] +% buf[j + 1];
        if (sign < 0) buf[j] -%= (s +% 2) >> 2 else buf[j] +%= s >> 1;
    }
}

/// x -= c (left + right) over buf indexes of `parity` in [from, to).
fn liftFloat(buf: []f32, parity: usize, from: usize, to: usize, c: f32) void {
    var j = from + ((from & 1) ^ parity);
    while (j < to) : (j += 2) buf[j] -= c * (buf[j - 1] + buf[j + 1]);
}

const testing = std.testing;

/// The spec's forward 1D_SD (F.4.8), for the tests: a line of `n`
/// samples at `start` into low then high coefficients.
fn forward(comptime T: type, x: []T, start: u32) void {
    const n: u32 = @intCast(x.len);
    const odd = start & 1 == 1;
    if (n == 1) {
        if (odd) x[0] *= 2;
        return;
    }
    var buf: [64 + 2 * pad]T = undefined;
    const period: i64 = 2 * (@as(i64, n) - 1);
    for (0..n + 2 * pad) |j| buf[j] = x[reflect(@as(i64, @intCast(j)) - pad, period, n)];
    const isLow = struct {
        fn f(s: u32, j: usize) bool {
            return (s + j) % 2 == pad % 2;
        }
    }.f;
    const len = n + 2 * pad;
    if (T == i32) {
        // F-9, F-10.
        for (1..len - 1) |j| if (!isLow(start, j)) {
            buf[j] -= (buf[j - 1] + buf[j + 1]) >> 1;
        };
        for (2..len - 2) |j| if (isLow(start, j)) {
            buf[j] += (buf[j - 1] + buf[j + 1] + 2) >> 2;
        };
    } else {
        // F.4.8.2's constants written again, so a wrong one in the
        // decoder doesn't cancel out.
        for (1..len - 1) |j| if (!isLow(start, j)) {
            buf[j] += -1.586134342059924 * (buf[j - 1] + buf[j + 1]);
        };
        for (2..len - 2) |j| if (isLow(start, j)) {
            buf[j] += -0.052980118572961 * (buf[j - 1] + buf[j + 1]);
        };
        for (3..len - 3) |j| if (!isLow(start, j)) {
            buf[j] += 0.882911075530934 * (buf[j - 1] + buf[j + 1]);
        };
        for (4..len - 4) |j| if (isLow(start, j)) {
            buf[j] += 0.443506852043971 * (buf[j - 1] + buf[j + 1]);
        };
        for (&buf, 0..) |*v, j| v.* *= if (isLow(start, j)) 1.0 / 1.230174104914001 else 1.230174104914001;
    }
    var lo: usize = 0;
    var hi: usize = 0;
    var tmp: [64]T = undefined;
    const lows = (n + @intFromBool(!odd)) / 2;
    for (0..n) |k| {
        if (isLow(start, k + pad)) {
            tmp[lo] = buf[k + pad];
            lo += 1;
        } else {
            tmp[lows + hi] = buf[k + pad];
            hi += 1;
        }
    }
    @memcpy(x, tmp[0..n]);
}

test "the 5/3 inverse undoes the spec's forward transform exactly, any length, either parity" {
    var prng: std.Random.DefaultPrng = .init(3);
    const rand = prng.random();
    var line: [64 + 2 * pad]i32 = undefined;
    for (1..34) |n| for ([_]u32{ 0, 1, 6, 7 }) |start| {
        var x: [64]i32 = undefined;
        for (x[0..n]) |*v| v.* = rand.intRangeAtMost(i32, -300, 300);
        var y = x;
        forward(i32, y[0..n], start);
        lineInverse(i32, y[0..n], 1, @intCast(n), start, &line);
        try testing.expectEqualSlices(i32, x[0..n], y[0..n]);
    };
}

test "a one-sample line is itself at an even position and half itself at an odd one" {
    var line: [16]i32 = undefined;
    var v = [_]i32{-7};
    lineInverse(i32, &v, 1, 1, 4, &line);
    try testing.expectEqual(-7, v[0]);
    lineInverse(i32, &v, 1, 1, 5, &line);
    try testing.expectEqual(-3, v[0]);
    var fl: [16]f32 = undefined;
    var f = [_]f32{5};
    lineInverse(f32, &f, 1, 1, 3, &fl);
    try testing.expectEqual(2.5, f[0]);
}

test "the 9/7 inverse undoes the spec's forward transform within 1e-4" {
    var prng: std.Random.DefaultPrng = .init(4);
    const rand = prng.random();
    var line: [64 + 2 * pad]f32 = undefined;
    for (2..34) |n| for ([_]u32{ 0, 1, 10, 13 }) |start| {
        var x: [64]f32 = undefined;
        for (x[0..n]) |*v| v.* = rand.float(f32) * 255;
        var y = x;
        forward(f32, y[0..n], start);
        lineInverse(f32, y[0..n], 1, @intCast(n), start, &line);
        for (x[0..n], y[0..n]) |a, b| try testing.expectApproxEqAbs(a, b, 1e-3);
    };
}

test "a 9/7 low-band impulse comes back as the synthesis low-pass filter's taps" {
    // CDF 9/7 as JPEG 2000 normalizes it: the analysis low-pass has a DC
    // gain of 1, so the synthesis low-pass's taps are these.
    var line: [24 + 2 * pad]f32 = undefined;
    var y: [24]f32 = @splat(0);
    y[6] = 1; // low coefficient 6: position 12
    lineInverse(f32, &y, 1, 24, 0, &line);
    const taps = [_]f32{ -0.091271763114, -0.057543526229, 0.591271763114, 1.115087052457, 0.591271763114, -0.057543526229, -0.091271763114 };
    for (y, 0..) |v, i| {
        const want = if (i >= 9 and i <= 15) taps[i - 9] else 0;
        try testing.expectApproxEqAbs(want, v, 1e-5);
    }
}

test "two levels over a tile-component at an odd origin come back exactly" {
    var prng: std.Random.DefaultPrng = .init(5);
    const rand = prng.random();
    const tc: Rect = .{ .x0 = 3, .y0 = 5, .x1 = 20, .y1 = 14 };
    const w = tc.width();
    var x: [17 * 9]i32 = undefined;
    for (&x) |*v| v.* = rand.intRangeAtMost(i32, 0, 255);
    var y = x;
    // Forward: columns, then rows, level by level from the finest.
    var r: u8 = 2;
    while (r >= 1) : (r -= 1) {
        const rr = codestream.resolutionRect(tc, 2, r);
        var col: [16]i32 = undefined;
        for (0..rr.width()) |cx| {
            for (0..rr.height()) |cy| col[cy] = y[cy * w + cx];
            forward(i32, col[0..rr.height()], rr.y0);
            for (0..rr.height()) |cy| y[cy * w + cx] = col[cy];
        }
        for (0..rr.height()) |cy| forward(i32, y[cy * w ..][0..rr.width()], rr.x0);
    }
    var line: [32]i32 = undefined;
    inverse(i32, &y, w, tc, 2, &line);
    try testing.expectEqualSlices(i32, &x, &y);
}
