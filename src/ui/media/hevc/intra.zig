// SPDX-License-Identifier: MIT

//! HEVC's intra sample prediction (Rec. ITU-T H.265 §8.4.4.2): the
//! reference samples' substitution (8.4.4.2.2), their filtering and strong
//! smoothing (8.4.4.2.3), and the planar (8.4.4.2.5), DC (8.4.4.2.6) and 33
//! angular (8.4.4.2.6, Table 8-5) modes with their edge filters.

const std = @import("std");

/// A block's reference samples: `left[i]` is p[−1][i − 1] (so `left[0]` the corner) for i = 0..2N, `top[i]`
/// p[i − 1][−1] (`top[0]` the corner too), each with whether it was available.
pub const Refs = struct {
    left: [65]u16 = undefined,
    top: [65]u16 = undefined,
    left_ok: [65]bool = @splat(false),
    top_ok: [65]bool = @splat(false),
};

const angles = [35]i32{ 0, 0, 32, 26, 21, 17, 13, 9, 5, 2, 0, -2, -5, -9, -13, -17, -21, -26, -32, -26, -21, -17, -13, -9, -5, -2, 0, 2, 5, 9, 13, 17, 21, 26, 32 };
const inv_angles = [15]i32{ -4096, -1638, -910, -630, -482, -390, -315, -256, -315, -390, -482, -630, -910, -1638, -4096 };

/// 8.4.4.2.2: unavailable samples taken from the nearest available one before them in the order
/// p[−1][2N−1] up to p[−1][−1], then p[0][−1] to p[2N−1][−1]; none: the mid value.
pub fn substitute(r: *Refs, n: usize, bit_depth: u4) void {
    // The order as one list: left from the bottom (left[2N]..left[1]), the corner, then top[1..2N].
    const total = 4 * n + 1;
    var any = false;
    for (0..total) |i| any = any or ok(r, n, i);
    if (!any) {
        const mid: u16 = @as(u16, 1) << (bit_depth - 1);
        @memset(r.left[0 .. 2 * n + 1], mid);
        @memset(r.top[0 .. 2 * n + 1], mid);
        return;
    }
    if (!ok(r, n, 0)) {
        var i: usize = 1;
        while (!ok(r, n, i)) i += 1;
        set(r, n, 0, get(r, n, i));
    }
    for (1..total) |i| if (!ok(r, n, i)) set(r, n, i, get(r, n, i - 1));
}

fn ok(r: *const Refs, n: usize, i: usize) bool {
    if (i < 2 * n) return r.left_ok[2 * n - i];
    if (i == 2 * n) return r.left_ok[0];
    return r.top_ok[i - 2 * n];
}
fn get(r: *const Refs, n: usize, i: usize) u16 {
    if (i < 2 * n) return r.left[2 * n - i];
    if (i == 2 * n) return r.left[0];
    return r.top[i - 2 * n];
}
fn set(r: *Refs, n: usize, i: usize, v: u16) void {
    if (i < 2 * n) {
        r.left[2 * n - i] = v;
    } else if (i == 2 * n) {
        r.left[0] = v;
        r.top[0] = v;
    } else r.top[i - 2 * n] = v;
}

/// 8.4.4.2.3: the samples filtered for luma blocks of 8 and more, by the mode's distance from horizontal and
/// vertical; strong bilinear smoothing for a 32×32 whose edges are near straight.
pub fn filter(r: *Refs, n: usize, mode: u6, strong_enabled: bool, bit_depth: u4) void {
    if (mode == 1 or n == 4) return;
    const dist = @min(@abs(@as(i32, mode) - 26), @abs(@as(i32, mode) - 10));
    const thres: u32 = switch (n) {
        8 => 7,
        16 => 1,
        else => 0,
    };
    if (dist <= thres) return;
    r.top[0] = r.left[0];
    const c: i32 = r.left[0];
    const bl: i32 = r.left[2 * n];
    const tr: i32 = r.top[2 * n];
    const lim: i32 = @as(i32, 1) << (bit_depth - 5);
    if (strong_enabled and n == 32 and @abs(c + tr - 2 * @as(i32, r.top[n])) < lim and @abs(c + bl - 2 * @as(i32, r.left[n])) < lim) {
        for (1..64) |i| {
            const w: i32 = @intCast(i);
            r.left[i] = @intCast(((64 - w) * c + w * bl + 32) >> 6);
            r.top[i] = @intCast(((64 - w) * c + w * tr + 32) >> 6);
        }
        return;
    }
    var nl: [65]u16 = undefined;
    var nt: [65]u16 = undefined;
    nl[0] = @intCast((@as(u32, r.left[1]) + 2 * @as(u32, r.left[0]) + r.top[1] + 2) >> 2);
    nt[0] = nl[0];
    for (1..2 * n) |i| {
        nl[i] = @intCast((@as(u32, r.left[i + 1]) + 2 * @as(u32, r.left[i]) + r.left[i - 1] + 2) >> 2);
        nt[i] = @intCast((@as(u32, r.top[i + 1]) + 2 * @as(u32, r.top[i]) + r.top[i - 1] + 2) >> 2);
    }
    nl[2 * n] = r.left[2 * n];
    nt[2 * n] = r.top[2 * n];
    @memcpy(r.left[0 .. 2 * n + 1], nl[0 .. 2 * n + 1]);
    @memcpy(r.top[0 .. 2 * n + 1], nt[0 .. 2 * n + 1]);
}

fn clip(v: i32, bit_depth: u4) u16 {
    return @intCast(std.math.clamp(v, 0, (@as(i32, 1) << bit_depth) - 1));
}

/// The prediction of an n × n block of `mode` into `dst` (stride `stride`); `luma`: the DC and straight
/// modes' edge filters apply (luma below 32).
pub fn predict(r: *const Refs, n: usize, mode: u6, luma: bool, bit_depth: u4, dst: []u16, stride: usize) void {
    const ni: i32 = @intCast(n);
    const log2: u5 = @intCast(std.math.log2_int(usize, n));
    // p[x][−1] = top[x + 1], p[−1][y] = left[y + 1].
    if (mode == 0) {
        for (0..n) |y| for (0..n) |x| {
            const xi: i32 = @intCast(x);
            const yi: i32 = @intCast(y);
            const v = (ni - 1 - xi) * @as(i32, r.left[y + 1]) + (xi + 1) * @as(i32, r.top[n + 1]) +
                (ni - 1 - yi) * @as(i32, r.top[x + 1]) + (yi + 1) * @as(i32, r.left[n + 1]) + ni;
            dst[y * stride + x] = @intCast(v >> (log2 + 1));
        };
        return;
    }
    if (mode == 1) {
        var sum: u32 = @intCast(n);
        for (1..n + 1) |i| sum += @as(u32, r.left[i]) + r.top[i];
        const dc: u32 = sum >> (log2 + 1);
        for (0..n) |y| for (0..n) |x| {
            dst[y * stride + x] = @intCast(dc);
        };
        if (luma and n < 32) {
            dst[0] = @intCast((@as(u32, r.left[1]) + 2 * dc + r.top[1] + 2) >> 2);
            for (1..n) |x| dst[x] = @intCast((@as(u32, r.top[x + 1]) + 3 * dc + 2) >> 2);
            for (1..n) |y| dst[y * stride] = @intCast((@as(u32, r.left[y + 1]) + 3 * dc + 2) >> 2);
        }
        return;
    }
    const angle = angles[mode];
    const vertical = mode >= 18;
    // ref[k] for k = −N..2N, stored at k + 64.
    var ref: [129 + 64]i32 = undefined;
    const main = if (vertical) &r.top else &r.left;
    const side = if (vertical) &r.left else &r.top;
    for (0..n + 1) |k| ref[k + 64] = main[k];
    if (angle < 0) {
        const inv = inv_angles[mode - 11];
        const last = (ni * angle) >> 5;
        if (last < -1) {
            var k: i32 = last;
            while (k <= -1) : (k += 1) {
                const idx = (k * inv + 128) >> 8; // p[−1][−1 + idx], side[idx]
                ref[@intCast(k + 64)] = side[@intCast(idx)];
            }
        }
    } else for (n + 1..2 * n + 1) |k| {
        ref[k + 64] = main[k];
    }
    for (0..n) |a| for (0..n) |b| {
        // a: the position along the reference's axis (x for vertical modes), b across it.
        const pos: i32 = (@as(i32, @intCast(b)) + 1) * angle;
        const idx = pos >> 5;
        const fact = pos & 31;
        const at: i32 = @as(i32, @intCast(a)) + idx + 1 + 64;
        const v = if (fact != 0) ((32 - fact) * ref[@intCast(at)] + fact * ref[@intCast(at + 1)] + 16) >> 5 else ref[@intCast(at)];
        if (vertical) dst[b * stride + a] = @intCast(v) else dst[a * stride + b] = @intCast(v);
    };
    if (luma and n < 32) {
        if (mode == 26) {
            for (0..n) |y| dst[y * stride] = clip(@as(i32, r.top[1]) + ((@as(i32, r.left[y + 1]) - r.left[0]) >> 1), bit_depth);
        } else if (mode == 10) {
            for (0..n) |x| dst[x] = clip(@as(i32, r.left[1]) + ((@as(i32, r.top[x + 1]) - r.top[0]) >> 1), bit_depth);
        }
    }
}

test "#977: no reference available predicts the mid value; one available fills every other" {
    var r: Refs = .{};
    substitute(&r, 4, 8);
    try std.testing.expectEqual(@as(u16, 128), r.top[8]);
    var s: Refs = .{};
    s.top[3] = 77;
    s.top_ok[3] = true;
    substitute(&s, 4, 8);
    try std.testing.expectEqual(@as(u16, 77), s.left[8]);
    try std.testing.expectEqual(@as(u16, 77), s.top[8]);
}
