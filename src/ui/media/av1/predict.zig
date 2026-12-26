// SPDX-License-Identifier: MIT

//! AV1's intra prediction (§7.11.2): paeth, the recursive filter, the
//! directional predictors with their edge filters and upsampling, DC and
//! the smooth predictors; chroma from luma (§7.11.5) and palettes
//! (§7.11.4).

const std = @import("std");
const t = @import("tables.zig");

/// One plane of the frame being decoded: samples a row apart by `stride`.
pub const Plane = struct {
    data: []u16,
    stride: usize,

    pub fn at(p: Plane, x: usize, y: usize) u16 {
        return p.data[y * p.stride + x];
    }

    pub fn put(p: Plane, x: usize, y: usize, v: u16) void {
        p.data[y * p.stride + x] = v;
    }
};

/// What predict_intra takes beyond the block's place and mode.
pub const Intra = struct {
    plane: Plane,
    /// The plane's last column and row inside the frame's mode-info grid.
    max_x: usize,
    max_y: usize,
    bit_depth: u5,
    have_left: bool,
    have_above: bool,
    have_above_right: bool,
    have_below_left: bool,
    angle_delta: i32 = 0,
    /// Filter intra's mode, luma only; null when not used.
    filter_mode: ?u3 = null,
    edge_filter: bool,
    /// get_filter_type: a smooth-predicted neighbour above or to the left.
    smooth_near: bool = false,
};

fn clip1(v: i64, bd: u5) u16 {
    return @intCast(std.math.clamp(v, 0, (@as(i64, 1) << bd) - 1));
}

fn round2(x: i64, n: u6) i64 {
    if (n == 0) return x;
    return (x + (@as(i64, 1) << (n - 1))) >> n;
}

fn round2Signed(x: i64, n: u6) i64 {
    return if (x >= 0) round2(x, n) else -round2(-x, n);
}

/// The edges, with room before index 0 (-1 the corner, -2 for upsampling).
const Edge = struct {
    v: [16 + 288]i32 = @splat(0),
    /// A read the specification's ranges never reach (a hostile angle)
    /// lands on the ends, never outside.
    fn at(e: *Edge, i: isize) *i32 {
        return &e.v[@intCast(std.math.clamp(i + 16, 0, 16 + 287))];
    }
};

fn isDirectional(mode: u8) bool {
    return mode >= t.V_PRED and mode <= t.D67_PRED;
}

/// predict_intra: the block at (x, y), 2^log2w × 2^log2h, written into the plane.
pub fn intra(p: Intra, x: usize, y: usize, mode: u8, log2w: u3, log2h: u3) void {
    const w = @as(usize, 1) << log2w;
    const h = @as(usize, 1) << log2h;
    const bd = p.bit_depth;
    const pl = p.plane;
    var above: Edge = .{};
    var left: Edge = .{};
    const n = w + h;
    for (0..n) |i| {
        above.at(@intCast(i)).* = if (!p.have_above and p.have_left)
            pl.at(x - 1, y)
        else if (!p.have_above)
            (@as(i32, 1) << (bd - 1)) - 1
        else blk: {
            const limit = @min(p.max_x, x + (if (p.have_above_right) 2 * w else w) - 1);
            break :blk pl.at(@min(limit, x + i), y - 1);
        };
        left.at(@intCast(i)).* = if (!p.have_left and p.have_above)
            pl.at(x, y - 1)
        else if (!p.have_left)
            (@as(i32, 1) << (bd - 1)) + 1
        else blk: {
            const limit = @min(p.max_y, y + (if (p.have_below_left) 2 * h else h) - 1);
            break :blk pl.at(x - 1, @min(limit, y + i));
        };
    }
    const corner: i32 = if (p.have_above and p.have_left)
        pl.at(x - 1, y - 1)
    else if (p.have_above)
        pl.at(x, y - 1)
    else if (p.have_left)
        pl.at(x - 1, y)
    else
        @as(i32, 1) << (bd - 1);
    above.at(-1).* = corner;
    left.at(-1).* = corner;

    var pred: [64 * 64]u16 = undefined;
    if (p.filter_mode) |fm| {
        recursive(&pred, &above, &left, fm, w, h, bd);
    } else if (isDirectional(mode)) {
        directional(&pred, &above, &left, p, x, y, mode, w, h);
    } else if (mode == t.SMOOTH_PRED or mode == t.SMOOTH_V_PRED or mode == t.SMOOTH_H_PRED) {
        smooth(&pred, &above, &left, mode, log2w, log2h);
    } else if (mode == t.DC_PRED) {
        dc(&pred, &above, &left, p.have_left, p.have_above, log2w, log2h, bd);
    } else {
        for (0..h) |i| for (0..w) |j| {
            const base = above.at(@intCast(j)).* + left.at(@intCast(i)).* - corner;
            const pl_ = @abs(base - left.at(@intCast(i)).*);
            const pt = @abs(base - above.at(@intCast(j)).*);
            const ptl = @abs(base - corner);
            pred[i * w + j] = @intCast(if (pl_ <= pt and pl_ <= ptl) left.at(@intCast(i)).* else if (pt <= ptl) above.at(@intCast(j)).* else corner);
        };
    }
    for (0..h) |i| @memcpy(pl.data[(y + i) * pl.stride + x ..][0..w], pred[i * w ..][0..w]);
}

fn recursive(pred: *[64 * 64]u16, above: *Edge, left: *Edge, fm: u3, w: usize, h: usize, bd: u5) void {
    const w4 = w >> 2;
    const h2 = h >> 1;
    for (0..h2) |i_2| for (0..w4) |j4| {
        var pv: [7]i64 = undefined;
        for (0..7) |i| {
            pv[i] = if (i < 5) blk: {
                if (i_2 == 0) break :blk above.at(@as(isize, @intCast(j4 << 2)) + @as(isize, @intCast(i)) - 1).*;
                if (j4 == 0 and i == 0) break :blk left.at(@as(isize, @intCast(i_2 << 1)) - 1).*;
                break :blk pred[((i_2 << 1) - 1) * w + (j4 << 2) + i - 1];
            } else blk: {
                if (j4 == 0) break :blk left.at(@intCast((i_2 << 1) + i - 5)).*;
                break :blk pred[((i_2 << 1) + i - 5) * w + (j4 << 2) - 1];
            };
        }
        for (0..2) |i_1| for (0..4) |j1| {
            var pr: i64 = 0;
            for (0..7) |i| pr += @as(i64, t.Intra_Filter_Taps[fm][(i_1 << 2) + j1][i]) * pv[i];
            pred[((i_2 << 1) + i_1) * w + (j4 << 2) + j1] = clip1(round2Signed(pr, t.INTRA_FILTER_SCALE_BITS), bd);
        };
    };
}

fn edgeStrength(w: usize, h: usize, filter_type: bool, delta: i32) u2 {
    const d = @abs(delta);
    const blk = w + h;
    var s: u2 = 0;
    if (!filter_type) {
        if (blk <= 8) {
            if (d >= 56) s = 1;
        } else if (blk <= 16) {
            if (d >= 40) s = 1;
        } else if (blk <= 24) {
            if (d >= 8) s = 1;
            if (d >= 16) s = 2;
            if (d >= 32) s = 3;
        } else if (blk <= 32) {
            s = 1;
            if (d >= 4) s = 2;
            if (d >= 32) s = 3;
        } else s = 3;
    } else {
        if (blk <= 8) {
            if (d >= 40) s = 1;
            if (d >= 64) s = 2;
        } else if (blk <= 16) {
            if (d >= 20) s = 1;
            if (d >= 48) s = 2;
        } else if (blk <= 24) {
            if (d >= 4) s = 3;
        } else s = 3;
    }
    return s;
}

fn useUpsample(w: usize, h: usize, filter_type: bool, delta: i32) bool {
    const d = @abs(delta);
    if (d == 0 or d >= 40) return false;
    return if (!filter_type) w + h <= 16 else w + h <= 8;
}

fn edgeFilter(e: *Edge, sz: usize, strength: u2) void {
    if (strength == 0) return;
    var edge: [300]i32 = undefined;
    for (0..sz) |i| edge[i] = e.at(@as(isize, @intCast(i)) - 1).*;
    for (1..sz) |i| {
        var s: i32 = 0;
        for (0..t.INTRA_EDGE_TAPS) |j| {
            const k = std.math.clamp(@as(isize, @intCast(i + j)) - 2, 0, @as(isize, @intCast(sz - 1)));
            s += t.Intra_Edge_Kernel[strength - 1][j] * edge[@intCast(k)];
        }
        e.at(@as(isize, @intCast(i)) - 1).* = (s + 8) >> 4;
    }
}

fn upsample(e: *Edge, num: usize, bd: u5) void {
    var dup: [300]i32 = undefined;
    dup[0] = e.at(-1).*;
    for (0..num + 1) |k| dup[k + 1] = e.at(@as(isize, @intCast(k)) - 1).*;
    dup[num + 2] = e.at(@as(isize, @intCast(num)) - 1).*;
    e.at(-2).* = dup[0];
    for (0..num) |i| {
        const s = -dup[i] + 9 * dup[i + 1] + 9 * dup[i + 2] - dup[i + 3];
        e.at(2 * @as(isize, @intCast(i)) - 1).* = clip1(round2(s, 4), bd);
        e.at(2 * @as(isize, @intCast(i))).* = dup[i + 2];
    }
}

fn directional(pred: *[64 * 64]u16, above: *Edge, left: *Edge, p: Intra, x: usize, y: usize, mode: u8, w: usize, h: usize) void {
    const angle: i32 = @as(i32, t.Mode_To_Angle[mode]) + p.angle_delta * t.ANGLE_STEP;
    var up_above: u1 = 0;
    var up_left: u1 = 0;
    if (p.edge_filter and angle != 90 and angle != 180) {
        if (angle > 90 and angle < 180 and w + h >= 24) {
            const s = left.at(0).* * 5 + above.at(-1).* * 6 + above.at(0).* * 5;
            const c: i32 = @intCast(round2(s, 4));
            left.at(-1).* = c;
            above.at(-1).* = c;
        }
        const ft = p.smooth_near;
        if (p.have_above) {
            const strength = edgeStrength(w, h, ft, angle - 90);
            const num = @min(w, p.max_x - x + 1) + (if (angle < 90) h else 0) + 1;
            edgeFilter(above, num, strength);
        }
        if (p.have_left) {
            const strength = edgeStrength(w, h, ft, angle - 180);
            const num = @min(h, p.max_y - y + 1) + (if (angle > 180) w else 0) + 1;
            edgeFilter(left, num, strength);
        }
        if (useUpsample(w, h, ft, angle - 90)) {
            up_above = 1;
            upsample(above, w + (if (angle < 90) h else 0), p.bit_depth);
        }
        if (useUpsample(w, h, ft, angle - 180)) {
            up_left = 1;
            upsample(left, h + (if (angle > 180) w else 0), p.bit_depth);
        }
    }
    const dx: i64 = if (angle < 90) t.Dr_Intra_Derivative[@intCast(angle)] else if (angle > 90 and angle < 180) t.Dr_Intra_Derivative[@intCast(180 - angle)] else 0;
    const dy: i64 = if (angle > 90 and angle < 180) t.Dr_Intra_Derivative[@intCast(angle - 90)] else if (angle > 180) t.Dr_Intra_Derivative[@intCast(270 - angle)] else 0;
    for (0..h) |i_| for (0..w) |j_| {
        const i: i64 = @intCast(i_);
        const j: i64 = @intCast(j_);
        const v: i64 = if (angle < 90) blk: {
            const idx = (i + 1) * dx;
            const base = (idx >> (6 - @as(u6, up_above))) + (j << up_above);
            const shift = ((idx << up_above) >> 1) & 0x1f;
            const max_base: i64 = @intCast((w + h - 1) << up_above);
            if (base < max_base)
                break :blk round2(above.at(@intCast(base)).* * (32 - shift) + above.at(@intCast(base + 1)).* * shift, 5);
            break :blk above.at(@intCast(max_base)).*;
        } else if (angle > 90 and angle < 180) blk: {
            const idx = (j << 6) - (i + 1) * dx;
            const base = idx >> (6 - @as(u6, up_above));
            if (base >= -(@as(i64, 1) << up_above)) {
                const shift = ((idx << up_above) >> 1) & 0x1f;
                break :blk round2(above.at(@intCast(base)).* * (32 - shift) + above.at(@intCast(base + 1)).* * shift, 5);
            }
            const idx2 = (i << 6) - (j + 1) * dy;
            const base2 = idx2 >> (6 - @as(u6, up_left));
            const shift = ((idx2 << up_left) >> 1) & 0x1f;
            break :blk round2(left.at(@intCast(base2)).* * (32 - shift) + left.at(@intCast(base2 + 1)).* * shift, 5);
        } else if (angle > 180) blk: {
            const idx = (j + 1) * dy;
            const base = (idx >> (6 - @as(u6, up_left))) + (i << up_left);
            const shift = ((idx << up_left) >> 1) & 0x1f;
            break :blk round2(left.at(@intCast(base)).* * (32 - shift) + left.at(@intCast(base + 1)).* * shift, 5);
        } else if (angle == 90) above.at(@intCast(j)).* else left.at(@intCast(i)).*;
        pred[i_ * w + j_] = @intCast(v);
    };
}

fn weights(log2: u3) []const u8 {
    return switch (log2) {
        2 => &t.Sm_Weights_Tx_4x4,
        3 => &t.Sm_Weights_Tx_8x8,
        4 => &t.Sm_Weights_Tx_16x16,
        5 => &t.Sm_Weights_Tx_32x32,
        else => &t.Sm_Weights_Tx_64x64,
    };
}

fn smooth(pred: *[64 * 64]u16, above: *Edge, left: *Edge, mode: u8, log2w: u3, log2h: u3) void {
    const w = @as(usize, 1) << log2w;
    const h = @as(usize, 1) << log2h;
    const wx = weights(log2w);
    const wy = weights(log2h);
    const bl: i64 = left.at(@intCast(h - 1)).*;
    const tr: i64 = above.at(@intCast(w - 1)).*;
    for (0..h) |i| for (0..w) |j| {
        const a: i64 = above.at(@intCast(j)).*;
        const l: i64 = left.at(@intCast(i)).*;
        pred[i * w + j] = @intCast(switch (mode) {
            t.SMOOTH_PRED => round2(wy[i] * a + (256 - @as(i64, wy[i])) * bl + wx[j] * l + (256 - @as(i64, wx[j])) * tr, 9),
            t.SMOOTH_V_PRED => round2(wy[i] * a + (256 - @as(i64, wy[i])) * bl, 8),
            else => round2(wx[j] * l + (256 - @as(i64, wx[j])) * tr, 8),
        });
    };
}

fn dc(pred: *[64 * 64]u16, above: *Edge, left: *Edge, have_left: bool, have_above: bool, log2w: u3, log2h: u3, bd: u5) void {
    const w = @as(usize, 1) << log2w;
    const h = @as(usize, 1) << log2h;
    var sum: i64 = 0;
    const avg: u16 = if (have_left and have_above) blk: {
        for (0..h) |k| sum += left.at(@intCast(k)).*;
        for (0..w) |k| sum += above.at(@intCast(k)).*;
        sum += @intCast((w + h) >> 1);
        break :blk @intCast(@divTrunc(sum, @as(i64, @intCast(w + h))));
    } else if (have_left) blk: {
        for (0..h) |k| sum += left.at(@intCast(k)).*;
        break :blk clip1((sum + @as(i64, @intCast(h >> 1))) >> log2h, bd);
    } else if (have_above) blk: {
        for (0..w) |k| sum += above.at(@intCast(k)).*;
        break :blk clip1((sum + @as(i64, @intCast(w >> 1))) >> log2w, bd);
    } else @as(u16, 1) << @intCast(bd - 1);
    @memset(pred[0 .. w * h], avg);
}

/// predict_chroma_from_luma: the chroma block at (x, y), w × h, given its
/// DC prediction already, from the luma plane reconstructed so far.
pub fn cfl(chroma: Plane, luma: Plane, x: usize, y: usize, log2w: u3, log2h: u3, sub_x: u1, sub_y: u1, max_luma_w: usize, max_luma_h: usize, alpha: i32, bd: u5) void {
    const w = @as(usize, 1) << log2w;
    const h = @as(usize, 1) << log2h;
    var l: [32 * 32]i64 = undefined;
    var avg: i64 = 0;
    for (0..h) |i| {
        const ly = @min((y + i) << sub_y, max_luma_h -| (@as(usize, 1) << sub_y));
        for (0..w) |j| {
            const lx = @min((x + j) << sub_x, max_luma_w -| (@as(usize, 1) << sub_x));
            var s: i64 = 0;
            for (0..@as(usize, sub_y) + 1) |dy| for (0..@as(usize, sub_x) + 1) |dx| {
                s += luma.at(lx + dx, ly + dy);
            };
            const v = s << (3 - @as(u2, sub_x) - @as(u2, sub_y));
            l[i * w + j] = v;
            avg += v;
        }
    }
    avg = round2(avg, @as(u6, log2w) + log2h);
    for (0..h) |i| for (0..w) |j| {
        const d: i64 = chroma.at(x + j, y + i);
        const scaled = round2Signed(alpha * (l[i * w + j] - avg), 6);
        chroma.put(x + j, y + i, clip1(d + scaled, bd));
    };
}

test "DC with no neighbours is mid-grey; vertical copies the row above" {
    var buf: [16 * 16]u16 = @splat(0);
    const pl: Plane = .{ .data = &buf, .stride = 16 };
    intra(.{ .plane = pl, .max_x = 15, .max_y = 15, .bit_depth = 8, .have_left = false, .have_above = false, .have_above_right = false, .have_below_left = false, .edge_filter = true }, 0, 0, t.DC_PRED, 2, 2);
    try std.testing.expectEqual(128, buf[0]);
    try std.testing.expectEqual(128, buf[3 * 16 + 3]);
    for (0..8) |j| buf[3 * 16 + 4 + j] = @intCast(10 * j);
    intra(.{ .plane = pl, .max_x = 15, .max_y = 15, .bit_depth = 8, .have_left = false, .have_above = true, .have_above_right = false, .have_below_left = false, .edge_filter = true }, 4, 4, t.V_PRED, 2, 2);
    for (0..4) |i| for (0..4) |j| try std.testing.expectEqual(@as(u16, @intCast(10 * j)), buf[(4 + i) * 16 + 4 + j]);
}
