// SPDX-License-Identifier: MIT

//! H.264's intra prediction (Rec. ITU-T H.264 §8.3): the nine Intra_4x4
//! and Intra_8x8 modes (8x8's references filtered first, §8.3.2.2.1), the
//! four Intra_16x16 modes and the four chroma modes, from the
//! neighbouring samples an `Edge` holds.

const std = @import("std");

/// The samples around a block: `top[1 + x]` is p[x, −1] (x up to 2N − 1: the top right), `left[1 + y]` is
/// p[−1, y], `top[0]` and `left[0]` p[−1, −1]; and which of them may be used.
pub const Edge = struct {
    top: [33]i32 = @splat(128),
    left: [17]i32 = @splat(128),
    has_top: bool = false,
    has_left: bool = false,
    has_corner: bool = false,
    has_top_right: bool = false,

    fn t(e: *const Edge, x: i32) i32 {
        return e.top[@intCast(x + 1)];
    }
    fn l(e: *const Edge, y: i32) i32 {
        return e.left[@intCast(y + 1)];
    }
    /// p[x, y] for x or y −1.
    fn p(e: *const Edge, x: i32, y: i32) i32 {
        return if (y < 0) e.t(x) else e.l(y);
    }
};

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn r2(a: i32, b: i32, c: i32) i32 {
    return (a + 2 * b + c + 2) >> 2;
}

/// An N×N block's directional and DC modes (Intra_4x4 §8.3.1.2, Intra_8x8 §8.3.2.2), the 4×4's and 8×8's
/// formulas alike for N 4 and 8. `e` already filtered for 8×8.
pub fn angular(comptime n: i32, mode: u4, e: *const Edge, dst: []u8, stride: usize) void {
    var y: i32 = 0;
    while (y < n) : (y += 1) {
        var x: i32 = 0;
        while (x < n) : (x += 1) {
            const v: i32 = switch (mode) {
                0 => e.t(x),
                1 => e.l(y),
                2 => dc(n, e),
                3 => if (x == n - 1 and y == n - 1) (e.t(2 * n - 2) + 3 * e.t(2 * n - 1) + 2) >> 2 else r2(e.t(x + y), e.t(x + y + 1), e.t(x + y + 2)),
                4 => if (x > y) r2(e.t(x - y - 2), e.t(x - y - 1), e.t(x - y)) else if (x < y) r2(e.l(y - x - 2), e.l(y - x - 1), e.l(y - x)) else r2(e.t(0), e.t(-1), e.l(0)),
                5 => blk: {
                    const z = 2 * x - y;
                    if (z >= 0 and z & 1 == 0) break :blk (e.t(x - (y >> 1) - 1) + e.t(x - (y >> 1)) + 1) >> 1;
                    if (z >= 0) break :blk r2(e.t(x - (y >> 1) - 2), e.t(x - (y >> 1) - 1), e.t(x - (y >> 1)));
                    if (z == -1) break :blk r2(e.l(0), e.l(-1), e.t(0));
                    break :blk r2(e.l(y - 2 * x - 1), e.l(y - 2 * x - 2), e.l(y - 2 * x - 3));
                },
                6 => blk: {
                    const z = 2 * y - x;
                    if (z >= 0 and z & 1 == 0) break :blk (e.l(y - (x >> 1) - 1) + e.l(y - (x >> 1)) + 1) >> 1;
                    if (z >= 0) break :blk r2(e.l(y - (x >> 1) - 2), e.l(y - (x >> 1) - 1), e.l(y - (x >> 1)));
                    if (z == -1) break :blk r2(e.l(0), e.l(-1), e.t(0));
                    break :blk r2(e.t(x - 2 * y - 1), e.t(x - 2 * y - 2), e.t(x - 2 * y - 3));
                },
                7 => if (y & 1 == 0) (e.t(x + (y >> 1)) + e.t(x + (y >> 1) + 1) + 1) >> 1 else r2(e.t(x + (y >> 1)), e.t(x + (y >> 1) + 1), e.t(x + (y >> 1) + 2)),
                8 => blk: {
                    const z = x + 2 * y;
                    const lim = 2 * n - 3;
                    if (z < lim and z & 1 == 0) break :blk (e.l(y + (x >> 1)) + e.l(y + (x >> 1) + 1) + 1) >> 1;
                    if (z < lim) break :blk r2(e.l(y + (x >> 1)), e.l(y + (x >> 1) + 1), e.l(y + (x >> 1) + 2));
                    if (z == lim) break :blk (e.l(n - 2) + 3 * e.l(n - 1) + 2) >> 2;
                    break :blk e.l(n - 1);
                },
                else => 128,
            };
            dst[@as(usize, @intCast(y)) * stride + @as(usize, @intCast(x))] = clip(v);
        }
    }
}

fn dc(comptime n: i32, e: *const Edge) i32 {
    var st: i32 = 0;
    var sl: i32 = 0;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        st += e.t(i);
        sl += e.l(i);
    }
    const sh: u5 = if (n == 4) 2 else if (n == 8) 3 else 4;
    if (e.has_top and e.has_left) return (st + sl + n) >> (sh + 1);
    if (e.has_left) return (sl + (n >> 1)) >> sh;
    if (e.has_top) return (st + (n >> 1)) >> sh;
    return 128;
}

/// The top right's stand-in when it can't be used (§8.3.1.2: p[3, −1] for 4×4, §8.3.2.2: p[7, −1] for 8×8).
pub fn fillTopRight(comptime n: usize, e: *Edge) void {
    if (e.has_top_right) return;
    for (n..2 * n) |x| e.top[1 + x] = e.top[n];
}

/// Intra_8x8's reference filtering (§8.3.2.2.1), in place.
pub fn filter8(e: *Edge) void {
    const old = e.*;
    if (e.has_top) {
        e.top[1] = if (e.has_corner) r2(old.top[0], old.top[1], old.top[2]) else (3 * old.top[1] + old.top[2] + 2) >> 2;
        for (1..15) |x| e.top[1 + x] = r2(old.top[x], old.top[x + 1], old.top[x + 2]);
        e.top[16] = (old.top[15] + 3 * old.top[16] + 2) >> 2;
    }
    if (e.has_corner) {
        const c: i32 = if (old.has_top and old.has_left) r2(old.top[1], old.top[0], old.left[1]) else if (old.has_top) (3 * old.top[0] + old.top[1] + 2) >> 2 else if (old.has_left) (3 * old.top[0] + old.left[1] + 2) >> 2 else old.top[0];
        e.top[0] = c;
        e.left[0] = c;
    }
    if (e.has_left) {
        e.left[1] = if (old.has_corner) r2(old.left[0], old.left[1], old.left[2]) else (3 * old.left[1] + old.left[2] + 2) >> 2;
        for (1..7) |y| e.left[1 + y] = r2(old.left[y], old.left[y + 1], old.left[y + 2]);
        e.left[8] = (old.left[7] + 3 * old.left[8] + 2) >> 2;
    }
}

/// Intra_16x16 (§8.3.3): 0 vertical, 1 horizontal, 2 DC, 3 plane.
pub fn luma16(mode: u2, e: *const Edge, dst: []u8, stride: usize) void {
    switch (mode) {
        0, 1 => for (0..16) |y| for (0..16) |x| {
            dst[y * stride + x] = clip(if (mode == 0) e.top[1 + x] else e.left[1 + y]);
        },
        2 => {
            const v = clip(dc(16, e));
            for (0..16) |y| @memset(dst[y * stride ..][0..16], v);
        },
        3 => plane(16, e, dst, stride),
    }
}

fn plane(comptime n: i32, e: *const Edge, dst: []u8, stride: usize) void {
    const half = n / 2;
    var hh: i32 = 0;
    var vv: i32 = 0;
    var k: i32 = 0;
    while (k < half) : (k += 1) {
        hh += (k + 1) * (e.t(half + k) - e.t(half - 2 - k));
        vv += (k + 1) * (e.l(half + k) - e.p(-1, half - 2 - k));
    }
    const a = 16 * (e.l(n - 1) + e.t(n - 1));
    const m: i32 = if (n == 16) 5 else 34;
    const b = (m * hh + 32) >> 6;
    const c = (m * vv + 32) >> 6;
    var y: i32 = 0;
    while (y < n) : (y += 1) {
        var x: i32 = 0;
        while (x < n) : (x += 1) {
            dst[@as(usize, @intCast(y)) * stride + @as(usize, @intCast(x))] = clip((a + b * (x - (half - 1)) + c * (y - (half - 1)) + 16) >> 5);
        }
    }
}

/// 4:2:0 chroma (§8.3.4) of one 8×8 component: 0 DC (per 4×4 block, each by its own rule), 1 horizontal,
/// 2 vertical, 3 plane.
pub fn chroma(mode: u2, e: *const Edge, dst: []u8, stride: usize) void {
    switch (mode) {
        0 => for (0..2) |by| for (0..2) |bx| {
            var st: i32 = 0;
            var sl: i32 = 0;
            for (0..4) |i| {
                st += e.top[1 + bx * 4 + i];
                sl += e.left[1 + by * 4 + i];
            }
            const v: i32 = if ((bx == 0 and by == 0) or (bx == 1 and by == 1))
                (if (e.has_top and e.has_left) (st + sl + 4) >> 3 else if (e.has_left) (sl + 2) >> 2 else if (e.has_top) (st + 2) >> 2 else 128)
            else if (bx == 1)
                (if (e.has_top) (st + 2) >> 2 else if (e.has_left) (sl + 2) >> 2 else 128)
            else
                (if (e.has_left) (sl + 2) >> 2 else if (e.has_top) (st + 2) >> 2 else 128);
            for (0..4) |y| @memset(dst[(by * 4 + y) * stride + bx * 4 ..][0..4], clip(v));
        },
        1, 2 => for (0..8) |y| for (0..8) |x| {
            dst[y * stride + x] = clip(if (mode == 2) e.top[1 + x] else e.left[1 + y]);
        },
        3 => plane(8, e, dst, stride),
    }
}

test "#988: DC of a 4×4 block with only its left: the left's mean" {
    var e: Edge = .{ .has_left = true };
    for (0..4) |y| e.left[1 + y] = @intCast(10 * (y + 1));
    var px: [16]u8 = undefined;
    angular(4, 2, &e, &px, 4);
    for (px) |v| try std.testing.expectEqual(@as(u8, 25), v);
}

test "#988: the 16×16 plane of a ramp is that ramp" {
    var e: Edge = .{ .has_top = true, .has_left = true, .has_corner = true };
    for (0..17) |i| {
        e.top[i] = @as(i32, @intCast(i)) * 4 + 40; // p[x, -1] = 4x + 44, p[-1, -1] = 40
        e.left[i] = @as(i32, @intCast(i)) * 4 + 40;
    }
    var px: [256]u8 = undefined;
    luma16(3, &e, &px, 16);
    try std.testing.expectEqual(@as(u8, 48), px[0]);
    try std.testing.expectEqual(@as(u8, 48 + 4 * 15 * 2), px[255]);
}
