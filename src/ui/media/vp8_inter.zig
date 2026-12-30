// SPDX-License-Identifier: MIT

//! VP8 inter frames' own pieces: a macroblock's reference frame, its motion vectors and its prediction from
//! a reference frame (`vp8.zig` decodes the frames).
//!
//! Spec: RFC 6386 §16 (modes and motion vectors: the "near" vectors of the neighbours, split modes), §17 (the
//! vectors' coding), §18 (inter prediction: the six-tap and bilinear filters), and its reference decoder's
//! modemv.c and predict.c (§20.11, §20.14), whose arithmetic this follows.
//! https://www.rfc-editor.org/rfc/rfc6386
//!
//! Motion vectors are kept as §20.11 keeps them: quarter pixels doubled, so eighths of a luma pixel and, halved,
//! of a chroma one. A vector may point anywhere: the reference frame's edge pixels are taken to go on forever
//! (each read clamped into the frame, as the reference decoder's emulated border), so a hostile vector reads
//! nothing outside it.

const std = @import("std");
const Bools = @import("vp8.zig").Bools;

/// A motion vector, in eighths of a luma pixel.
pub const Mv = struct { x: i32 = 0, y: i32 = 0 };

// The inter modes, after the intra ones (§20.5's prediction_mode).
/// NEARESTMV: the nearest neighbour's vector.
pub const nearest = 5;
/// NEARMV: the next nearest's.
pub const near = 6;
/// ZEROMV: no motion.
pub const zero = 7;
/// NEWMV: a vector read, from the best one.
pub const new = 8;
/// SPLITMV: a vector per partition.
pub const split = 9;

/// What a macroblock is to its neighbours and to the loop filter.
pub const Mb = struct {
    /// An intra mode (0 to 4, `vp8.zig`'s) or an inter one.
    ymode: u8 = 0,
    /// 0: intra, 1: the last frame, 2: golden, 3: altref.
    ref: u2 = 0,
    /// The macroblock's vector (a split one's: its last subblock's).
    mv: Mv = .{},
    /// A split macroblock's subblocks' vectors.
    mvs: [16]Mv = @splat(.{}),
};

/// What lies outside the frame: intra, no motion.
pub const outside: Mb = .{};

/// How far a "near" vector may point: a macroblock past the frame's edge, in eighth pixels.
pub const Bounds = struct { left: i32, right: i32, top: i32, bottom: i32 };

/// How far a macroblock's vectors may point: a macroblock past the frame's edges (§20.11's clamps).
pub fn boundsOf(mx: usize, my: usize, mbw: usize, mbh: usize) Bounds {
    const x: i32 = @intCast(mx);
    const y: i32 = @intCast(my);
    return .{
        .left = -((x + 1) << 7),
        .right = (@as(i32, @intCast(mbw)) - x) << 7,
        .top = -((y + 1) << 7),
        .bottom = (@as(i32, @intCast(mbh)) - y) << 7,
    };
}

fn clampMv(v: Mv, b: Bounds) Mv {
    return .{ .x = std.math.clamp(v.x, b.left, b.right), .y = std.math.clamp(v.y, b.top, b.bottom) };
}

// §20.13's tables.
/// §20.12's vector probabilities, rows then columns.
pub const default_mv_probs = [2][19]u8{
    .{ 162, 128, 225, 146, 172, 147, 214, 39, 156, 128, 129, 132, 75, 145, 178, 206, 239, 254, 254 },
    .{ 164, 128, 204, 170, 119, 235, 140, 230, 228, 128, 130, 130, 74, 148, 180, 203, 236, 254, 254 },
};
/// §20.12's chances that a frame updates each vector probability.
pub const mv_update_probs = [2][19]u8{
    .{ 237, 246, 253, 253, 254, 254, 254, 254, 254, 254, 254, 254, 254, 254, 250, 250, 252, 254, 254 },
    .{ 231, 243, 245, 253, 254, 254, 254, 254, 254, 254, 254, 254, 254, 254, 251, 251, 254, 254, 254 },
};
/// Inter frames' intra luma mode probabilities to begin with (§16.2).
pub const default_ymode_probs = [4]u8{ 112, 86, 140, 37 };
/// Inter frames' intra chroma mode probabilities to begin with (§16.2).
pub const default_uvmode_probs = [3]u8{ 162, 101, 204 };
/// Inter frames' subblock mode probabilities (§16.2).
pub const default_bmode_probs = [9]u8{ 120, 90, 79, 133, 87, 85, 80, 111, 151 };
/// An intra macroblock's luma mode in an inter frame (no context, unlike a key frame's).
/// (A leaf of 0 is written 0: the root, index 0, is never a branch's target.)
pub const ymode_tree = [8]i8{ 0, 2, 4, 6, -1, -2, -3, -4 };

const small_mv_tree = [14]i8{ 2, 8, 4, 6, 0, -1, -2, -3, 10, 12, -4, -5, -6, -7 };
const mv_ref_tree = [8]i8{ -zero, 2, -nearest, 4, -near, 6, -new, -split };
const split_tree = [6]i8{ -3, 2, -2, 4, 0, -1 };
const split_probs = [3]u8{ 110, 111, 150 };
const sub_tree = [6]i8{ 0, 2, -1, 4, -2, -3 }; // left, above, zero, new
const sub_probs = [5][3]u8{ .{ 147, 136, 18 }, .{ 106, 145, 1 }, .{ 179, 121, 1 }, .{ 223, 1, 34 }, .{ 208, 1, 1 } };
const counts_to_probs = [6][4]u8{
    .{ 7, 1, 1, 143 },    .{ 14, 18, 14, 107 },   .{ 135, 64, 57, 68 },
    .{ 60, 56, 128, 65 }, .{ 159, 134, 128, 34 }, .{ 234, 188, 128, 28 },
};
/// Each split's subblocks' partition: top and bottom, left and right, quarters, sixteen.
const partitions = [4][16]u8{
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1 },
    .{ 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1 },
    .{ 0, 0, 1, 1, 0, 0, 1, 1, 2, 2, 3, 3, 2, 2, 3, 3 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
};

/// One component of a vector (§17.2, §20.11's read_mv_component), doubled.
fn component(b: *Bools, p: *const [19]u8) i32 {
    var x: i32 = 0;
    if (b.get(p[0])) {
        for (0..3) |i| x += @as(i32, @intFromBool(b.get(p[9 + i]))) << @intCast(i);
        var i: usize = 9;
        while (i > 3) : (i -= 1) x += @as(i32, @intFromBool(b.get(p[9 + i]))) << @intCast(i);
        // Bit 3 is implied when no higher one is set: a long vector is 8 or more.
        if (x & 0xfff0 == 0 or b.get(p[9 + 3])) x += 8;
    } else x = b.tree(&small_mv_tree, p[2..9]);
    if (x != 0 and b.get(p[1])) x = -x;
    return x * 2;
}

/// A vector difference read (§17.2), rows first: quarter pixels doubled, eighths as `Mv` keeps them.
pub fn readMv(b: *Bools, probs: *const [2][19]u8) Mv {
    const y = component(b, &probs[0]);
    return .{ .x = component(b, &probs[1]), .y = y };
}

/// What reading an inter macroblock's modes needs of the frame.
pub const Context = struct {
    prob_last: u8,
    prob_gf: u8,
    /// Per reference frame: its vectors point the other way (golden's and altref's, from the frame header).
    sign_bias: [4]bool,
    mv_probs: *const [2][19]u8,
};

/// A neighbour's vector as this macroblock's reference frame sees it.
fn biased(n: *const Mb, ctx: *const Context, ref: u2) Mv {
    if (ctx.sign_bias[n.ref] != ctx.sign_bias[ref]) return .{ .x = -n.mv.x, .y = -n.mv.y };
    return n.mv;
}

/// The near vectors of the macroblocks above, left and above left, and how many times each came (§20.11's
/// find_near_mvs): [best, nearest, near, and a third], counts [zero, nearest, near, split].
fn findNear(this: *const Mb, ctx: *const Context, left: *const Mb, above: *const Mb, above_left: *const Mb, mvs: *[4]Mv, cnt: *[4]u8) void {
    mvs.* = @splat(.{});
    cnt.* = @splat(0);
    var at: usize = 0;
    if (above.ref != 0) {
        if (above.mv.x != 0 or above.mv.y != 0) {
            at += 1;
            mvs[at] = biased(above, ctx, this.ref);
        }
        cnt[at] += 2;
    }
    inline for (.{ .{ left, 2 }, .{ above_left, 1 } }) |nw| {
        const n: *const Mb = nw[0];
        if (n.ref != 0) {
            if (n.mv.x != 0 or n.mv.y != 0) {
                const v = biased(n, ctx, this.ref);
                if (v.x != mvs[at].x or v.y != mvs[at].y) {
                    at += 1;
                    mvs[at] = v;
                }
                cnt[at] += nw[1];
            } else cnt[0] += nw[1];
        }
    }
    // Three distinct ones: the above left merged into nearest when they're the same.
    if (cnt[3] != 0 and mvs[at].x == mvs[1].x and mvs[at].y == mvs[1].y) cnt[1] += 1;
    cnt[3] = @as(u8, @intFromBool(above.ymode == split)) * 2 + @as(u8, @intFromBool(left.ymode == split)) * 2 + @intFromBool(above_left.ymode == split);
    if (cnt[2] > cnt[1]) {
        std.mem.swap(u8, &cnt[1], &cnt[2]);
        std.mem.swap(Mv, &mvs[1], &mvs[2]);
    }
    if (cnt[1] >= cnt[0]) mvs[0] = mvs[1];
}

fn leftMv(this: *const Mb, left: *const Mb, b: usize) Mv {
    if (b & 3 != 0) return this.mvs[b - 1];
    return if (left.ymode == split) left.mvs[b + 3] else left.mv;
}

fn aboveMv(this: *const Mb, above: *const Mb, b: usize) Mv {
    if (b >= 4) return this.mvs[b - 4];
    return if (above.ymode == split) above.mvs[b + 12] else above.mv;
}

fn same(a: Mv, b: Mv) bool {
    return a.x == b.x and a.y == b.y;
}

/// A split macroblock's partition and its subblocks' vectors (§20.11's decode_split_mv).
fn readSplit(b: *Bools, ctx: *const Context, this: *Mb, left: *const Mb, above: *const Mb, best: Mv) void {
    const part = &partitions[b.tree(&split_tree, &split_probs)];
    var done: u16 = 0;
    var j: u8 = 0;
    while (done != 0xffff) : (j += 1) {
        const k = std.mem.indexOfScalar(u8, part, j).?;
        const l = leftMv(this, left, k);
        const a = aboveMv(this, above, k);
        const lz = l.x == 0 and l.y == 0;
        const az = a.x == 0 and a.y == 0;
        const c: usize = if (same(l, a)) (if (lz) 4 else 3) else if (az) 2 else if (lz) 1 else 0;
        const v: Mv = switch (b.tree(&sub_tree, &sub_probs[c])) {
            0 => l,
            1 => a,
            2 => .{},
            else => blk: {
                const d = readMv(b, ctx.mv_probs);
                break :blk .{ .x = d.x + best.x, .y = d.y + best.y };
            },
        };
        for (k..16) |i| if (part[i] == j) {
            this.mvs[i] = v;
            done |= @as(u16, 1) << @intCast(i);
        };
    }
}

/// An inter macroblock's reference frame, mode and vectors (§20.11's decode_mvs), after the bit saying it's one.
pub fn readInter(b: *Bools, ctx: *const Context, this: *Mb, left: *const Mb, above: *const Mb, above_left: *const Mb, bounds: Bounds) void {
    this.ref = if (b.get(ctx.prob_last)) (if (b.get(ctx.prob_gf)) 3 else 2) else 1;
    var mvs: [4]Mv = undefined;
    var cnt: [4]u8 = undefined;
    findNear(this, ctx, left, above, above_left, &mvs, &cnt);
    var probs: [4]u8 = undefined;
    for (&probs, cnt, 0..) |*p, n, i| p.* = counts_to_probs[n][i];
    this.ymode = b.tree(&mv_ref_tree, &probs);
    switch (this.ymode) {
        nearest => this.mv = clampMv(mvs[1], bounds),
        near => this.mv = clampMv(mvs[2], bounds),
        zero => this.mv = .{},
        new => {
            const best = clampMv(mvs[0], bounds);
            const d = readMv(b, ctx.mv_probs);
            this.mv = .{ .x = d.x + best.x, .y = d.y + best.y };
        },
        else => {
            readSplit(b, ctx, this, left, above, clampMv(mvs[0], bounds));
            this.mv = this.mvs[15];
        },
    }
}

/// A subpixel filter: six taps, the pixel itself the third (§18.3).
pub const Filters = [8][6]i32;

/// Version 0's six-tap filters (§18.3), by eighth-pixel position.
pub const sixtap: Filters = .{
    .{ 0, 0, 128, 0, 0, 0 },     .{ 0, -6, 123, 12, -1, 0 }, .{ 2, -11, 108, 36, -8, 1 }, .{ 0, -9, 93, 50, -6, 0 },
    .{ 3, -16, 77, 77, -16, 3 }, .{ 0, -6, 50, 93, -9, 0 },  .{ 1, -8, 36, 108, -11, 2 }, .{ 0, -1, 12, 123, -6, 0 },
};

/// The other versions' bilinear filters (§18.3; version 3's vectors whole pixels).
pub const bilinear: Filters = .{
    .{ 0, 0, 128, 0, 0, 0 }, .{ 0, 0, 112, 16, 0, 0 }, .{ 0, 0, 96, 32, 0, 0 }, .{ 0, 0, 80, 48, 0, 0 },
    .{ 0, 0, 64, 64, 0, 0 }, .{ 0, 0, 48, 80, 0, 0 },  .{ 0, 0, 32, 96, 0, 0 }, .{ 0, 0, 16, 112, 0, 0 },
};

/// A plane as prediction reads it: pixel (x, y) at `px[origin + y * stride + x]`, `w` × `h` of them.
pub const Plane = struct { px: []u8, origin: usize, stride: usize, w: i32, h: i32 };

fn tap(f: *const [6]i32, s: [6]u8) u8 {
    var t: i32 = 64;
    for (f, s) |c, v| t += c * @as(i32, v);
    return @intCast(std.math.clamp(t >> 7, 0, 255));
}

/// The `bw` × `bh` block at (x, y) of `dst` predicted from `ref` moved by `v` (eighth pixels of this plane):
/// the reference decoder's sixtap_2d, horizontally over the rows the vertical pass needs, then vertically.
pub fn predict(dst: Plane, ref: Plane, x: i32, y: i32, bw: usize, bh: usize, v: Mv, f: *const Filters) void {
    const ix = x + (v.x >> 3);
    const iy = y + (v.y >> 3);
    const fx: usize = @intCast(v.x & 7);
    const fy: usize = @intCast(v.y & 7);
    // The block and the two pixels before and three after it each way, edges clamped.
    var win: [21][21]u8 = undefined;
    for (0..bh + 5) |r| {
        const sy = std.math.clamp(iy + @as(i32, @intCast(r)) - 2, 0, ref.h - 1);
        const row = ref.px[ref.origin + @as(usize, @intCast(sy)) * ref.stride ..];
        for (0..bw + 5) |c| {
            const sx = std.math.clamp(ix + @as(i32, @intCast(c)) - 2, 0, ref.w - 1);
            win[r][c] = row[@intCast(sx)];
        }
    }
    const out = dst.origin + @as(usize, @intCast(y)) * dst.stride + @as(usize, @intCast(x));
    if (fx == 0 and fy == 0) {
        for (0..bh) |r| @memcpy(dst.px[out + r * dst.stride ..][0..bw], win[r + 2][2..][0..bw]);
        return;
    }
    var mid: [21][16]u8 = undefined;
    for (0..bh + 5) |r| for (0..bw) |c| {
        mid[r][c] = tap(&f[fx], win[r][c..][0..6].*);
    };
    for (0..bh) |r| for (0..bw) |c| {
        dst.px[out + r * dst.stride + c] = tap(&f[fy], .{ mid[r][c], mid[r + 1][c], mid[r + 2][c], mid[r + 3][c], mid[r + 4][c], mid[r + 5][c] });
    };
}

/// A non-split macroblock's chroma vector: its luma one halved, rounded away from zero (§20.14); whole pixels
/// only in version 3's full-pixel mode.
pub fn chromaOf(v: Mv, full_pixel: bool) Mv {
    var c: Mv = .{ .x = @divTrunc(v.x + 1 - 2 * @as(i32, @intFromBool(v.x < 0)), 2), .y = @divTrunc(v.y + 1 - 2 * @as(i32, @intFromBool(v.y < 0)), 2) };
    if (full_pixel) c = .{ .x = c.x & ~@as(i32, 7), .y = c.y & ~@as(i32, 7) };
    return c;
}

/// A split macroblock's chroma vector for the 2 × 2 luma subblocks from `b`: their sum over 8, rounded away
/// from zero (§20.14's calculate_chroma_splitmv).
pub fn chromaSplit(mvs: *const [16]Mv, b: usize, full_pixel: bool) Mv {
    var c: Mv = .{};
    inline for (.{ "x", "y" }) |axis| {
        var t = @field(mvs[b], axis) + @field(mvs[b + 1], axis) + @field(mvs[b + 4], axis) + @field(mvs[b + 5], axis);
        t += if (t < 0) -4 else 4;
        @field(c, axis) = @divTrunc(t, 8);
        if (full_pixel) @field(c, axis) &= ~@as(i32, 7);
    }
    return c;
}

const testing = std.testing;

test "#985: near vectors: counted, biased by sign, merged, swapped, the best the nearest once it's counted" {
    const ctx: Context = .{ .prob_last = 128, .prob_gf = 128, .sign_bias = .{ false, false, true, false }, .mv_probs = &default_mv_probs };
    const this: Mb = .{ .ref = 1 };
    var mvs: [4]Mv = undefined;
    var cnt: [4]u8 = undefined;
    // All outside: nothing counted, zero best.
    findNear(&this, &ctx, &outside, &outside, &outside, &mvs, &cnt);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, cnt);
    // Above moved, left the same, above left at rest: one vector counted 4, zero 1.
    const moved: Mb = .{ .ref = 1, .ymode = new, .mv = .{ .x = 6, .y = -4 } };
    const still: Mb = .{ .ref = 1, .ymode = zero };
    findNear(&this, &ctx, &moved, &moved, &still, &mvs, &cnt);
    try testing.expectEqual([4]u8{ 1, 4, 0, 0 }, cnt);
    try testing.expectEqual(Mv{ .x = 6, .y = -4 }, mvs[0]);
    // A golden neighbour's vector, its sign bias the other way: negated.
    const golden: Mb = .{ .ref = 2, .ymode = new, .mv = .{ .x = 6, .y = -4 } };
    findNear(&this, &ctx, &outside, &golden, &outside, &mvs, &cnt);
    try testing.expectEqual(Mv{ .x = -6, .y = 4 }, mvs[1]);
    // Above 2, left another counted 2, above left another 1: near and nearest by count, ties kept in order.
    const other: Mb = .{ .ref = 1, .ymode = split, .mv = .{ .x = 2 } };
    const third: Mb = .{ .ref = 1, .ymode = nearest, .mv = .{ .y = 8 } };
    findNear(&this, &ctx, &other, &moved, &third, &mvs, &cnt);
    try testing.expectEqual([4]u8{ 0, 2, 2, 2 }, cnt);
    try testing.expectEqual(Mv{ .x = 6, .y = -4 }, mvs[1]);
    try testing.expectEqual(Mv{ .x = 2 }, mvs[2]);
    // Intra neighbours count for nothing.
    const intra: Mb = .{ .ymode = 1, .mv = .{ .x = 50 } };
    findNear(&this, &ctx, &intra, &intra, &intra, &mvs, &cnt);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, cnt);
}

test "#985: chroma vectors halved and rounded away from zero, full pixels in version 3" {
    try testing.expectEqual(Mv{ .x = 3, .y = -3 }, chromaOf(.{ .x = 5, .y = -5 }, false));
    try testing.expectEqual(Mv{ .x = 2, .y = -2 }, chromaOf(.{ .x = 4, .y = -4 }, false));
    try testing.expectEqual(Mv{ .x = 8, .y = -16 }, chromaOf(.{ .x = 30, .y = -18 }, true));
    var mvs: [16]Mv = @splat(.{});
    mvs[0] = .{ .x = 3, .y = -3 };
    mvs[1] = .{ .x = 3, .y = -3 };
    mvs[4] = .{ .x = 3, .y = -3 };
    mvs[5] = .{ .x = 2, .y = -2 };
    // 11 + 4 = 15 over 8 is 1; -11 - 4 = -15 over 8 is -1.
    try testing.expectEqual(Mv{ .x = 1, .y = -1 }, chromaSplit(&mvs, 0, false));
}

test "#985: prediction: whole pixels copied, edges repeated past the frame, the filters' sums rounded" {
    var ref_px: [8 * 8]u8 = undefined;
    for (&ref_px, 0..) |*p, i| p.* = @intCast(i * 3);
    const ref: Plane = .{ .px = &ref_px, .origin = 0, .stride = 8, .w = 8, .h = 8 };
    var out_px: [8 * 8]u8 = @splat(0);
    const dst: Plane = .{ .px = &out_px, .origin = 0, .stride = 8, .w = 8, .h = 8 };
    predict(dst, ref, 0, 0, 4, 4, .{ .x = 8, .y = 16 }, &sixtap);
    try testing.expectEqual(ref_px[2 * 8 + 1], out_px[0]);
    // Far outside, up and left: the corner pixel everywhere.
    predict(dst, ref, 0, 0, 4, 4, .{ .x = -1000, .y = -1000 }, &sixtap);
    for (0..4) |r| try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), out_px[r * 8 ..][0..4]);
    // Far right and down, a fraction too: the last pixel (the taps sum to 128).
    predict(dst, ref, 4, 4, 4, 4, .{ .x = 999, .y = 1001 }, &sixtap);
    try testing.expectEqual(ref_px[63], out_px[63]);
    // Half a pixel across a ramp of 3 a pixel.
    predict(dst, ref, 2, 2, 2, 2, .{ .x = 4 }, &sixtap);
    // The ramp is linear, so the filter gives its midpoint: (54 + 57) / 2 = 55.5, rounded.
    try testing.expectEqual(@as(u8, 56), out_px[2 * 8 + 2]);
    predict(dst, ref, 2, 2, 2, 2, .{ .y = 4 }, &bilinear);
    // Rows 2 and 3 at column 2: 54 and 78, their midpoint 66.
    try testing.expectEqual(@as(u8, 66), out_px[2 * 8 + 2]);
}

test "#985: near vectors pointing past the frame are held a macroblock outside it, new and split ones added to that" {
    const gpa = testing.allocator;
    const TestEncoder = @import("vp8.zig").TestEncoder;
    const ctx: Context = .{ .prob_last = 128, .prob_gf = 128, .sign_bias = @splat(false), .mv_probs = &default_mv_probs };
    // Above, far to the left; the macroblock in the first column, second row.
    const above: Mb = .{ .ref = 1, .ymode = new, .mv = .{ .x = -1000, .y = 24 } };
    const bounds = boundsOf(0, 1, 4, 4);
    // Counts [0, 2, 0, 0]: the mode tree's probabilities.
    const p = [4]u8{ counts_to_probs[0][0], counts_to_probs[2][1], counts_to_probs[0][2], counts_to_probs[0][3] };
    const zero_mv = [_][2]u8{ .{ default_mv_probs[0][0], 0 }, .{ default_mv_probs[0][2], 0 }, .{ default_mv_probs[0][3], 0 }, .{ default_mv_probs[0][4], 0 }, .{ default_mv_probs[1][0], 0 }, .{ default_mv_probs[1][2], 0 }, .{ default_mv_probs[1][3], 0 }, .{ default_mv_probs[1][4], 0 } };
    const Case = struct { bits: []const [2]u8, mv: Mv, mv0: Mv = .{}, mv8: Mv = .{} };
    const nearest_bits = [_][2]u8{ .{ 128, 0 }, .{ p[0], 1 }, .{ p[1], 0 } };
    const new_bits = [_][2]u8{ .{ 128, 0 }, .{ p[0], 1 }, .{ p[1], 1 }, .{ p[2], 1 }, .{ p[3], 0 } } ++ zero_mv;
    // Split top and bottom: the top new (left zero, above moved: context 1), the bottom zero.
    const split_bits = [_][2]u8{ .{ 128, 0 }, .{ p[0], 1 }, .{ p[1], 1 }, .{ p[2], 1 }, .{ p[3], 1 }, .{ split_probs[0], 1 }, .{ split_probs[1], 1 }, .{ split_probs[2], 0 }, .{ sub_probs[1][0], 1 }, .{ sub_probs[1][1], 1 }, .{ sub_probs[1][2], 1 } } ++ zero_mv ++ [_][2]u8{ .{ sub_probs[1][0], 1 }, .{ sub_probs[1][1], 1 }, .{ sub_probs[1][2], 0 } };
    const cases = [_]Case{
        .{ .bits = &nearest_bits, .mv = .{ .x = -128, .y = 24 } },
        .{ .bits = &new_bits, .mv = .{ .x = -128, .y = 24 } },
        .{ .bits = &split_bits, .mv = .{}, .mv0 = .{ .x = -128, .y = 24 } },
    };
    for (cases) |c| {
        var e: TestEncoder = .{};
        defer e.out.deinit(gpa);
        for (c.bits) |b| try e.put(gpa, b[0], b[1] != 0);
        try e.flush(gpa);
        var b = Bools.init(e.out.items);
        var this: Mb = .{};
        readInter(&b, &ctx, &this, &outside, &above, &outside, bounds);
        try testing.expectEqual(@as(u2, 1), this.ref);
        try testing.expectEqual(c.mv, this.mv);
        if (this.ymode == split) {
            try testing.expectEqual(c.mv0, this.mvs[0]);
            try testing.expectEqual(c.mv8, this.mvs[8]);
        }
    }
}
