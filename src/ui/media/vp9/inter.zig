// SPDX-License-Identifier: MIT

//! VP9's inter prediction of one block from one reference (VP9 Bitstream & Decoding Process Specification
//! v0.6 §8.5.2.3, §8.5.2.4): the block's place in the reference scaled by the two frames' sizes, then the
//! eight-tap filter (regular, smooth, sharp, or bilinear) across, into an intermediate array, and down, each
//! pass rounded and held to the sample range. Reads past the reference's visible edge repeat its last
//! sample, as libvpx's extended borders do.

const std = @import("std");
const tables = @import("tables.zig");
const intra = @import("intra.zig");

/// A reference frame's plane: its samples and its visible size.
pub const Ref = struct {
    plane: intra.Plane,
    /// The last visible column and row (§8.5.2.4's lastX, lastY).
    last_x: u32,
    last_y: u32,
};

/// §8.5.2.3's scale of a reference against the frame: 1 << 14 is the same size.
pub const Scale = struct {
    x: u32,
    y: u32,

    pub fn of(ref_w: u32, ref_h: u32, w: u32, h: u32) Scale {
        return .{ .x = (ref_w << 14) / w, .y = (ref_h << 14) / h };
    }

    /// §8.5.2.3's conformance rule: at most twice as big and sixteen times smaller.
    pub fn valid(ref_w: u32, ref_h: u32, w: u32, h: u32) bool {
        return 2 * w >= ref_w and 2 * h >= ref_h and w <= 16 * ref_w and h <= 16 * ref_h;
    }
};

/// Where a block's prediction starts in the reference and how it steps, in sixteenths of a sample.
pub const Start = struct { x: i64, y: i64, step_x: u32, step_y: u32 };

/// §8.5.2.3: the block at `x`, `y` of the plane (`luma_x`, `luma_y` its place in luma samples) moved by the
/// clamped vector `mv` (row, column in sixteenths of the plane's samples).
pub fn start(x: u32, y: u32, luma_x: u32, luma_y: u32, mv: [2]i32, s: Scale) Start {
    const base_x: i64 = (@as(i64, x) * s.x) >> 14;
    const base_y: i64 = (@as(i64, y) * s.y) >> 14;
    const frac_x: i64 = ((16 * @as(i64, luma_x) * s.x) >> 14) & 15;
    const frac_y: i64 = ((16 * @as(i64, luma_y) * s.y) >> 14) & 15;
    const dx = ((@as(i64, mv[1]) * s.x) >> 14) + frac_x;
    const dy = ((@as(i64, mv[0]) * s.y) >> 14) + frac_y;
    return .{
        .x = (base_x << 4) + dx,
        .y = (base_y << 4) + dy,
        .step_x = @intCast((16 * @as(u64, s.x)) >> 14),
        .step_y = @intCast((16 * @as(u64, s.y)) >> 14),
    };
}

/// The most rows the intermediate array needs: a 64-row block stepping at most 80/16 (§8.5.2.4).
pub const max_rows = ((63 * 80 + 15) >> 4) + 8;

/// §8.5.2.4: `w` × `h` (each at most 64) predicted samples into `out`, row by row, `w` wide.
pub fn block(out: []u16, tmp: *[max_rows * 64]u16, ref: Ref, st: Start, w: u32, h: u32, filter: u2, bit_depth: u8) void {
    const max: i32 = (@as(i32, 1) << @intCast(bit_depth)) - 1;
    const filters = tables.subpel_filters[@as(usize, filter) * 128 ..][0..128];
    const rows: u32 = (((h - 1) * st.step_y + 15) >> 4) + 8;
    const y0 = st.y >> 4;
    for (0..rows) |r| {
        const ry: usize = @intCast(std.math.clamp(y0 + @as(i64, @intCast(r)) - 3, 0, ref.last_y));
        const src = ref.plane.data[ry * ref.plane.stride ..];
        for (0..w) |c| {
            const p = st.x + @as(i64, st.step_x) * @as(i64, @intCast(c));
            const k = filters[@as(usize, @intCast(p & 15)) * 8 ..][0..8];
            var s: i32 = 0;
            for (0..8) |t| {
                const xx: usize = @intCast(std.math.clamp((p >> 4) + @as(i64, @intCast(t)) - 3, 0, ref.last_x));
                s += @as(i32, k[t]) * src[xx];
            }
            tmp[r * 64 + c] = @intCast(std.math.clamp((s + 64) >> 7, 0, max));
        }
    }
    for (0..h) |r| for (0..w) |c| {
        const p: u32 = @as(u32, @intCast(st.y & 15)) + st.step_y * @as(u32, @intCast(r));
        const k = filters[@as(usize, p & 15) * 8 ..][0..8];
        var s: i32 = 0;
        for (0..8) |t| s += @as(i32, k[t]) * tmp[((p >> 4) + t) * 64 + c];
        out[r * w + c] = @intCast(std.math.clamp((s + 64) >> 7, 0, max));
    };
}

const testing = std.testing;

test "#986: a whole-sample vector copies the reference, clamped at its visible edge" {
    var buf: [16 * 16]u16 = undefined;
    for (&buf, 0..) |*v, i| v.* = @intCast(i);
    const ref: Ref = .{ .plane = .{ .data = &buf, .stride = 16, .max_x = 15, .max_y = 15 }, .last_x = 9, .last_y = 15 };
    const same = Scale.of(10, 16, 10, 16);
    var out: [16]u16 = undefined;
    var tmp: [max_rows * 64]u16 = undefined;
    // Two samples right, one down: whole samples (the vector in sixteenths).
    block(&out, &tmp, ref, start(4, 4, 4, 4, .{ 16, 32 }, same), 4, 4, 0, 8);
    try testing.expectEqual(buf[5 * 16 + 6], out[0]);
    try testing.expectEqual(buf[8 * 16 + 9], out[15]);
    // Past the last visible column (9) the column repeats.
    block(&out, &tmp, ref, start(8, 0, 8, 0, .{ 0, 0 }, same), 4, 4, 0, 8);
    try testing.expectEqual(buf[9], out[1]);
    try testing.expectEqual(buf[9], out[3]);
}

test "#986: half a sample between two flat areas is their average, for every filter" {
    var buf: [16 * 16]u16 = undefined;
    for (0..16) |y| for (0..16) |x| {
        buf[y * 16 + x] = if (x < 8) 100 else 200;
    };
    const ref: Ref = .{ .plane = .{ .data = &buf, .stride = 16, .max_x = 15, .max_y = 15 }, .last_x = 15, .last_y = 15 };
    var out: [1]u16 = undefined;
    var tmp: [max_rows * 64]u16 = undefined;
    for (0..4) |filter| {
        // x = 7.5: halfway between 100 and 200 (each filter's half-sample taps are symmetric).
        block(&out, &tmp, ref, .{ .x = 7 * 16 + 8, .y = 4 * 16, .step_x = 16, .step_y = 16 }, 1, 1, @intCast(filter), 8);
        try testing.expectEqual(150, out[0]);
    }
}

test "#986: references twice as big step two samples a sample; sixteen times smaller is the limit" {
    try testing.expect(Scale.valid(128, 128, 64, 64));
    try testing.expect(!Scale.valid(129, 128, 64, 64));
    try testing.expect(Scale.valid(4, 4, 64, 64));
    try testing.expect(!Scale.valid(3, 4, 64, 64));
    const s = start(8, 8, 8, 8, .{ 0, 0 }, Scale.of(128, 128, 64, 64));
    try testing.expectEqual(32, s.step_x);
    try testing.expectEqual(16 * 16, s.x);
}
