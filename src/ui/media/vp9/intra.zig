// SPDX-License-Identifier: MIT

//! VP9's intra prediction (VP9 Bitstream & Decoding Process Specification v0.6 §8.5.1): a transform block
//! predicted from the row above it and the column left of it in the frame being decoded, by one of ten modes
//! (DC, vertical, horizontal, six directions, TrueMotion). Edges the block can't see are filled as the
//! specification says: the row above past the frame's right edge repeats its last sample, a missing row is
//! 2^(BitDepth-1) - 1, a missing column 2^(BitDepth-1) + 1.

const std = @import("std");

/// The intra modes of §7.4.5.
pub const Mode = enum(u4) { dc, v, h, d45, d135, d117, d153, d207, d63, tm };

/// A plane of samples, row by row.
pub const Plane = struct {
    data: []u16,
    stride: usize,
    /// The last column and row inside the decoded area (MiCols × 8 and MiRows × 8, subsampled), minus one.
    max_x: usize,
    max_y: usize,

    /// The sample at (`x`, `y`); both within the plane's buffer (`stride` wide, its rows allocated).
    pub fn at(p: Plane, x: usize, y: usize) u16 {
        return p.data[y * p.stride + x];
    }

    /// The sample at (`x`, `y`) to write; both within the plane's buffer, as `at`.
    pub fn ptr(p: Plane, x: usize, y: usize) *u16 {
        return &p.data[y * p.stride + x];
    }
};

/// Where a transform block is and what it may read around it (§6.4.21's predict_intra).
pub const Edges = struct {
    have_left: bool,
    have_above: bool,
    not_on_right: bool,
};

fn r2(x: u32, n: u5) u16 {
    return @intCast((x + (@as(u32, 1) << (n - 1))) >> n);
}

/// Predicts the 2^(2+tx) square at `x`, `y` of `p` by `mode`, writing it into the plane.
pub fn predict(p: Plane, x: usize, y: usize, tx: u2, mode: Mode, e: Edges, bit_depth: u5) void {
    const log2: u5 = @as(u5, tx) + 2;
    const size: usize = @as(usize, 1) << log2;
    const base: u32 = @as(u32, 1) << (bit_depth - 1);
    const max: u32 = (@as(u32, 1) << bit_depth) - 1;
    // above[0] is aboveRow[-1].
    var above_buf: [65]u32 = undefined;
    const above = above_buf[1..];
    var left: [32]u32 = undefined;
    for (0..size) |i| above[i] = if (e.have_above) p.at(@min(p.max_x, x + i), y - 1) else base - 1;
    for (size..2 * size) |i| {
        above[i] = if (e.have_above and e.not_on_right and tx == 0) p.at(@min(p.max_x, x + i), y - 1) else above[size - 1];
    }
    above_buf[0] = if (e.have_above and e.have_left) p.at(@min(p.max_x, x - 1), y - 1) else if (e.have_above) base + 1 else base - 1;
    for (0..size) |i| left[i] = if (e.have_left) p.at(x - 1, @min(p.max_y, y + i)) else base + 1;
    const al = above_buf[0]; // aboveRow[ -1 ]

    var pred: [32][32]u16 = undefined;
    switch (mode) {
        .v => for (0..size) |i| for (0..size) |j| {
            pred[i][j] = @intCast(above[j]);
        },
        .h => for (0..size) |i| for (0..size) |j| {
            pred[i][j] = @intCast(left[i]);
        },
        .d207 => {
            for (0..size) |j| pred[size - 1][j] = @intCast(left[size - 1]);
            for (0..size - 1) |i| pred[i][0] = r2(left[i] + left[i + 1], 1);
            for (0..size - 2) |i| pred[i][1] = r2(left[i] + 2 * left[i + 1] + left[i + 2], 2);
            pred[size - 2][1] = r2(left[size - 2] + 3 * left[size - 1], 2);
            var i: usize = size - 1;
            while (i > 0) {
                i -= 1;
                for (2..size) |j| pred[i][j] = pred[i + 1][j - 2];
            }
        },
        .d45 => for (0..size) |i| for (0..size) |j| {
            pred[i][j] = if (i + j + 2 < size * 2) r2(above[i + j] + above[i + j + 1] * 2 + above[i + j + 2], 2) else @intCast(above[2 * size - 1]);
        },
        .d63 => for (0..size) |i| for (0..size) |j| {
            const k = i / 2 + j;
            pred[i][j] = if (i & 1 == 1) r2(above[k] + above[k + 1] * 2 + above[k + 2], 2) else r2(above[k] + above[k + 1], 1);
        },
        .d117 => {
            for (0..size) |j| pred[0][j] = r2(above_buf[j] + above[j], 1);
            pred[1][0] = r2(left[0] + 2 * al + above[0], 2);
            for (1..size) |j| pred[1][j] = r2(above_buf[j - 1] + 2 * above_buf[j] + above[j], 2);
            pred[2][0] = r2(al + 2 * left[0] + left[1], 2);
            for (3..size) |i| pred[i][0] = r2(left[i - 3] + 2 * left[i - 2] + left[i - 1], 2);
            for (2..size) |i| for (1..size) |j| {
                pred[i][j] = pred[i - 2][j - 1];
            };
        },
        .d135 => {
            pred[0][0] = r2(left[0] + 2 * al + above[0], 2);
            for (1..size) |j| pred[0][j] = r2(above_buf[j - 1] + 2 * above_buf[j] + above[j], 2);
            pred[1][0] = r2(al + 2 * left[0] + left[1], 2);
            for (2..size) |i| pred[i][0] = r2(left[i - 2] + 2 * left[i - 1] + left[i], 2);
            for (1..size) |i| for (1..size) |j| {
                pred[i][j] = pred[i - 1][j - 1];
            };
        },
        .d153 => {
            pred[0][0] = r2(left[0] + al, 1);
            for (1..size) |i| pred[i][0] = r2(left[i - 1] + left[i], 1);
            pred[0][1] = r2(left[0] + 2 * al + above[0], 2);
            pred[1][1] = r2(al + 2 * left[0] + left[1], 2);
            for (2..size) |i| pred[i][1] = r2(left[i - 2] + 2 * left[i - 1] + left[i], 2);
            for (2..size) |j| pred[0][j] = r2(above_buf[j - 2] + 2 * above_buf[j - 1] + above_buf[j], 2);
            for (1..size) |i| for (2..size) |j| {
                pred[i][j] = pred[i - 1][j - 2];
            };
        },
        .tm => for (0..size) |i| for (0..size) |j| {
            const v = @as(i64, above[j]) + left[i] - al;
            pred[i][j] = @intCast(std.math.clamp(v, 0, max));
        },
        .dc => {
            var sum: u32 = 0;
            const avg: u32 = if (e.have_left and e.have_above) blk: {
                for (0..size) |k| sum += left[k] + above[k];
                break :blk (sum + @as(u32, @intCast(size))) >> (log2 + 1);
            } else if (e.have_left) blk: {
                for (0..size) |k| sum += left[k];
                break :blk (sum + (@as(u32, 1) << (log2 - 1))) >> log2;
            } else if (e.have_above) blk: {
                for (0..size) |k| sum += above[k];
                break :blk (sum + (@as(u32, 1) << (log2 - 1))) >> log2;
            } else base;
            for (0..size) |i| for (0..size) |j| {
                pred[i][j] = @intCast(avg);
            };
        },
    }
    for (0..size) |i| @memcpy(p.data[(y + i) * p.stride + x ..][0..size], pred[i][0..size]);
}

const testing = std.testing;

fn testPlane(buf: []u16) Plane {
    return .{ .data = buf, .stride = 16, .max_x = 15, .max_y = 15 };
}

test "#986: no neighbours: DC is 2^(BitDepth-1), V the row's 2^(BitDepth-1) - 1, H the column's + 1" {
    var buf: [256]u16 = @splat(7);
    const p = testPlane(&buf);
    const none: Edges = .{ .have_left = false, .have_above = false, .not_on_right = false };
    predict(p, 0, 0, 0, .dc, none, 8);
    try testing.expectEqual(128, p.at(3, 3));
    predict(p, 4, 0, 0, .v, none, 10);
    try testing.expectEqual(511, p.at(5, 2));
    predict(p, 8, 0, 0, .h, none, 8);
    try testing.expectEqual(129, p.at(9, 3));
}

test "#986: V and H copy their edge, the row above past the frame's edge repeated; TM clipped" {
    var buf: [256]u16 = @splat(0);
    const p = testPlane(&buf);
    for (0..16) |i| buf[3 * 16 + i] = @intCast(10 * i); // row 3, above a block at y = 4
    for (0..16) |i| buf[i * 16 + 3] = @intCast(200 + i); // column 3
    const both: Edges = .{ .have_left = true, .have_above = true, .not_on_right = true };
    predict(p, 4, 4, 0, .v, both, 8);
    for (0..4) |i| try testing.expectEqual(@as(u16, @intCast(10 * (4 + i))), p.at(4 + i, 7));
    // A plane whose decoded area ends at column 5: the row above is read up to it, then repeated.
    var narrow = p;
    narrow.max_x = 5;
    predict(narrow, 4, 4, 0, .v, both, 8);
    try testing.expectEqual(50, narrow.at(7, 4));
    predict(p, 4, 4, 0, .h, both, 8);
    for (0..4) |i| try testing.expectEqual(@as(u16, @intCast(200 + 4 + i)), p.at(6, 4 + i));
    // TM: above + left - corner, held to 0..255 at 8 bits.
    for (0..4) |i| buf[3 * 16 + 4 + i] = 250;
    for (0..4) |i| buf[(4 + i) * 16 + 3] = 250;
    buf[3 * 16 + 3] = 0;
    predict(p, 4, 4, 0, .tm, both, 8);
    try testing.expectEqual(255, p.at(5, 5));
}

test "#986: every mode at every size fills its block from any edges, at 8 and 12 bits" {
    var buf: [64 * 64]u16 = undefined;
    for (&buf, 0..) |*s, i| s.* = @intCast(i * 37 % 4096);
    const p: Plane = .{ .data = &buf, .stride = 64, .max_x = 63, .max_y = 63 };
    for (0..4) |tx| for (std.enums.values(Mode)) |m| for (0..8) |bits| {
        const e: Edges = .{ .have_left = bits & 1 != 0, .have_above = bits & 2 != 0, .not_on_right = bits & 4 != 0 };
        predict(p, 32, 16, @intCast(tx), m, e, 12);
        predict(p, 1, 1, @intCast(tx), m, e, 8);
    };
}
