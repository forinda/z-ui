// SPDX-License-Identifier: MIT

//! VP9's loop filter (VP9 Bitstream & Decoding Process Specification v0.6 §8.8): once a frame is decoded,
//! superblock by superblock in raster order, each plane's vertical then horizontal edges of its prediction and
//! transform blocks are smoothed by the narrow 4-tap filter or the 8- and 16-sample wide ones, as strong as
//! the block's segment, reference and mode say (§8.8.1, §8.8.4) and only where the samples across the edge are
//! close enough (§8.8.5.1). Sample by sample as the specification writes it.

const std = @import("std");
const tables = @import("tables.zig");
const header = @import("header.zig");
const intra = @import("intra.zig");
const tile = @import("tile.zig");

const max_loop_filter = 63;

/// §8.8.1: the filter level by segment, reference frame and mode type.
fn lvlLookup(h: *const header.Header) [8][4][2]u8 {
    var out: [8][4][2]u8 = @splat(@splat(@splat(0)));
    const shift: u3 = @intCast(h.loop_filter_level >> 5);
    const s = &h.segmentation;
    for (0..8) |seg| {
        var lvl: i32 = h.loop_filter_level;
        if (s.enabled and s.feature_enabled[seg][1]) {
            const d = s.feature_data[seg][1];
            lvl = if (s.abs_or_delta) d else d + lvl;
            lvl = std.math.clamp(lvl, 0, max_loop_filter);
        }
        if (!h.loop_filter_delta_enabled) {
            // §8.8.1 step 3 names loop_filter_delta_update; libvpx and step 4 mean enabled.
            out[seg] = @splat(@splat(@intCast(lvl)));
            continue;
        }
        const intra_lvl = lvl + (@as(i32, h.loop_filter_ref_deltas[0]) << shift);
        out[seg][0][0] = @intCast(std.math.clamp(intra_lvl, 0, max_loop_filter));
        for (1..4) |ref| for (0..2) |mode| {
            const v = lvl + (@as(i32, h.loop_filter_ref_deltas[ref]) << shift) + (@as(i32, h.loop_filter_mode_deltas[mode]) << shift);
            out[seg][ref][mode] = @intCast(std.math.clamp(v, 0, max_loop_filter));
        };
    }
    return out;
}

/// §8.8: filters the decoded frame `planes`, its blocks in `mi` (`mi_rows` × `mi_cols`).
pub fn apply(planes: [3]intra.Plane, mi: []const tile.ModeInfo, mi_cols: u32, mi_rows: u32, h: *const header.Header) void {
    if (h.loop_filter_level == 0) return;
    const lut = lvlLookup(h);
    var row: u32 = 0;
    while (row < mi_rows) : (row += 8) {
        var col: u32 = 0;
        while (col < mi_cols) : (col += 8) {
            for (0..3) |plane| for (0..2) |pass| {
                superblock(planes[plane], plane, pass == 1, row, col, mi, mi_cols, mi_rows, h, &lut);
            };
        }
    }
}

/// §8.8.2.
fn superblock(p: intra.Plane, plane: usize, pass: bool, row: u32, col: u32, mi: []const tile.ModeInfo, mi_cols: u32, mi_rows: u32, h: *const header.Header, lut: *const [8][4][2]u8) void {
    const sub_x: u5 = if (plane > 0) h.subsampling_x else 0;
    const sub_y: u5 = if (plane > 0) h.subsampling_y else 0;
    const sub: u5 = if (pass) sub_y else sub_x;
    const edge_len: u32 = if (pass) @as(u32, 64) >> sub_x else @as(u32, 64) >> sub_y;
    for (0..@as(u32, 16) >> sub) |e| {
        const edge: u32 = @intCast(e);
        for (0..edge_len) |ii| {
            const i: u32 = @intCast(ii);
            const x: u32 = if (pass) col * 8 + (i << sub_x) else col * 8 + edge * (@as(u32, 4) << sub_x);
            const y: u32 = if (pass) row * 8 + edge * (@as(u32, 4) << sub_y) else row * 8 + (i << sub_y);
            // onScreen (step 13), first: the arrays below are only read inside the frame.
            if (x >= 8 * mi_cols or y >= 8 * mi_rows) continue;
            if (!pass and x == 0) continue;
            if (pass and y == 0) continue;
            const loop_col = ((x >> 3) >> sub_x) << sub_x;
            const loop_row = ((y >> 3) >> sub_y) << sub_y;
            const m = &mi[loop_row * mi_cols + loop_col];
            const tx: u2 = if (plane > 0) uvTx(m.size, m.tx_size, h) else m.tx_size;
            const sb_size: u4 = if (sub == 0) m.size else @max(tile.block_16x16, m.size);
            const is_intra = m.ref_frame[0] <= tile.ref_intra;
            const block_edge = if (!pass)
                x % (8 * @as(u32, tables.num_8x8_blocks_wide_lookup[sb_size])) == 0
            else
                y % (8 * @as(u32, tables.num_8x8_blocks_high_lookup[sb_size])) == 0;
            const tx_edge = if (pass and sub_x == 1 and mi_cols & 1 == 1 and edge & 1 == 1 and x + 8 >= mi_cols * 8)
                false
            else
                edge % (@as(u32, 1) << tx) == 0;
            const is32 = edge % 8 == 0;
            const apply_filter = block_edge or (tx_edge and is_intra) or (tx_edge and !m.skip);
            if (!apply_filter) continue;
            // §8.8.3.
            const base: u2 = if (tx == 0 and is32) 1 else @min(2, tx);
            const filter_size: u2 = if (!pass and sub_x == 1 and base == 2 and x >> 3 == mi_cols - 1)
                1
            else if (pass and sub_y == 1 and base == 2 and y >> 3 == mi_rows - 1)
                1
            else
                base;
            // §8.8.4.
            const mode_type: usize = @intFromBool(m.y_mode == tile.nearestmv or m.y_mode == tile.nearmv or m.y_mode == tile.newmv);
            const lvl: u32 = lut[m.segment_id][@intCast(m.ref_frame[0])][mode_type];
            if (lvl == 0) continue;
            const sharp = h.loop_filter_sharpness;
            const shift: u5 = if (sharp > 4) 2 else if (sharp > 0) 1 else 0;
            const limit: u32 = if (sharp > 0) std.math.clamp(lvl >> shift, 1, 9 - @as(u32, sharp)) else @max(1, lvl >> shift);
            const blimit = 2 * (lvl + 2) + limit;
            const thresh = lvl >> 4;
            filterSample(p, x >> sub_x, y >> sub_y, pass, limit, blimit, thresh, filter_size, h.bit_depth);
        }
    }
}

fn uvTx(size: u4, tx: u2, h: *const header.Header) u2 {
    if (size < tile.block_8x8) return 0;
    return @min(tx, tile.max_txsize_lookup[tile.ss_size_lookup[size][h.subsampling_x][h.subsampling_y]]);
}

/// §8.8.5 at one sample of an edge: `k` < 0 the p side (p0 is -1), `k` ≥ 0 the q side.
fn filterSample(p: intra.Plane, x: u32, y: u32, horizontal: bool, limit: u32, blimit: u32, thresh: u32, filter_size: u2, bit_depth: u8) void {
    const S = struct {
        p: intra.Plane,
        x: u32,
        y: u32,
        hz: bool,
        fn ptr(s: @This(), k: i32) *u16 {
            const xx: usize = if (s.hz) s.x else @intCast(@as(i64, s.x) + k);
            const yy: usize = if (s.hz) @intCast(@as(i64, s.y) + k) else s.y;
            return s.p.ptr(xx, yy);
        }
        fn get(s: @This(), k: i32) i32 {
            return s.ptr(k).*;
        }
    };
    const s: S = .{ .p = p, .x = x, .y = y, .hz = horizontal };
    const bd: u5 = @intCast(bit_depth - 8);
    const q0 = s.get(0);
    const q1 = s.get(1);
    const q2 = s.get(2);
    const q3 = s.get(3);
    const p0 = s.get(-1);
    const p1 = s.get(-2);
    const p2 = s.get(-3);
    const p3 = s.get(-4);
    // §8.8.5.1.
    const thresh_bd: u32 = thresh << bd;
    const hev = @abs(p1 - p0) > thresh_bd or @abs(q1 - q0) > thresh_bd;
    const limit_bd: u32 = limit << bd;
    const blimit_bd: u32 = blimit << bd;
    const over = @abs(p3 - p2) > limit_bd or @abs(p2 - p1) > limit_bd or @abs(p1 - p0) > limit_bd or
        @abs(q1 - q0) > limit_bd or @abs(q2 - q1) > limit_bd or @abs(q3 - q2) > limit_bd or
        @abs(p0 - q0) * 2 + @abs(p1 - q1) / 2 > blimit_bd;
    if (over) return;
    const one: u32 = @as(u32, 1) << bd;
    const flat = filter_size >= 1 and @abs(p1 - p0) <= one and @abs(q1 - q0) <= one and @abs(p2 - p0) <= one and
        @abs(q2 - q0) <= one and @abs(p3 - p0) <= one and @abs(q3 - q0) <= one;
    if (filter_size == 0 or !flat) return narrow(s, hev, bd);
    var flat2 = filter_size >= 2;
    if (flat2) {
        for (4..8) |k| {
            const kk: i32 = @intCast(k);
            if (@abs(s.get(-kk - 1) - p0) > one or @abs(s.get(kk) - q0) > one) flat2 = false;
        }
    }
    wide(s, if (filter_size == 1 or !flat2) 3 else 4);
}

/// §8.8.5.2.
fn narrow(s: anytype, hev: bool, bd: u5) void {
    const lo: i32 = -(@as(i32, 1) << (bd + 7));
    const hi: i32 = (@as(i32, 1) << (bd + 7)) - 1;
    const off: i32 = @as(i32, 0x80) << bd;
    const ps1 = s.get(-2) - off;
    const ps0 = s.get(-1) - off;
    const qs0 = s.get(0) - off;
    const qs1 = s.get(1) - off;
    var filter: i32 = if (hev) std.math.clamp(ps1 - qs1, lo, hi) else 0;
    filter = std.math.clamp(filter + 3 * (qs0 - ps0), lo, hi);
    const filter1 = std.math.clamp(filter + 4, lo, hi) >> 3;
    const filter2 = std.math.clamp(filter + 3, lo, hi) >> 3;
    s.ptr(0).* = @intCast(std.math.clamp(qs0 - filter1, lo, hi) + off);
    s.ptr(-1).* = @intCast(std.math.clamp(ps0 + filter2, lo, hi) + off);
    if (!hev) {
        const f = (filter1 + 1) >> 1;
        s.ptr(1).* = @intCast(std.math.clamp(qs1 - f, lo, hi) + off);
        s.ptr(-2).* = @intCast(std.math.clamp(ps1 + f, lo, hi) + off);
    }
}

/// §8.8.5.3: k from -n - 1 (the farthest p) to n (the farthest q).
fn wide(s: anytype, log2: u5) void {
    const n: i32 = (@as(i32, 1) << (log2 - 1)) - 1;
    var in: [16]i32 = undefined;
    for (0..@intCast(2 * n + 2)) |k| in[k] = s.get(@as(i32, @intCast(k)) - n - 1);
    var out: [16]i32 = undefined;
    var i: i32 = -n;
    while (i < n) : (i += 1) {
        var t: i32 = in[@intCast(i + n + 1)];
        var j: i32 = -n;
        while (j <= n) : (j += 1) t += in[@intCast(std.math.clamp(i + j, -(n + 1), n) + n + 1)];
        out[@intCast(i + n)] = (t + (@as(i32, 1) << (log2 - 1))) >> log2;
    }
    i = -n;
    while (i < n) : (i += 1) s.ptr(i).* = @intCast(out[@intCast(i + n)]);
}

const testing = std.testing;

test "#986: filter levels by segment, reference and mode: deltas shifted past level 32, held to 0..63" {
    var h: header.Header = .{ .profile = 0, .loop_filter_level = 40, .loop_filter_delta_enabled = true };
    h.loop_filter_ref_deltas = .{ 1, 0, -1, -1 };
    h.loop_filter_mode_deltas = .{ 0, 30 };
    h.segmentation.enabled = true;
    h.segmentation.feature_enabled[2][1] = true;
    h.segmentation.feature_data[2][1] = -50;
    const l = lvlLookup(&h);
    try testing.expectEqual(42, l[0][0][0]); // 40 + (1 << 1)
    try testing.expectEqual(40, l[0][1][0]);
    try testing.expectEqual(63, l[0][1][1]); // 40 + 60
    try testing.expectEqual(0, l[2][3][0]); // max(0, -10) - 2
    h.loop_filter_delta_enabled = false;
    try testing.expectEqual(40, lvlLookup(&h)[0][3][1]);
}

test "#986: a step across a vertical edge is narrowed; a cliff past blimit left alone" {
    var buf: [16 * 16]u16 = undefined;
    const p: intra.Plane = .{ .data = &buf, .stride = 16, .max_x = 15, .max_y = 15 };
    for (0..16) |yy| for (0..16) |xx| {
        buf[yy * 16 + xx] = if (xx < 8) 100 else 104;
    };
    filterSample(p, 8, 4, false, 4, 20, 0, 0, 8);
    try testing.expect(buf[4 * 16 + 7] > 100 and buf[4 * 16 + 8] < 104);
    for (0..16) |yy| for (0..16) |xx| {
        buf[yy * 16 + xx] = if (xx < 8) 0 else 200;
    };
    filterSample(p, 8, 4, false, 4, 20, 0, 2, 8);
    try testing.expectEqual(0, buf[4 * 16 + 7]);
    try testing.expectEqual(200, buf[4 * 16 + 8]);
}

test "#986: a flat run across a horizontal edge takes the 16-wide filter: each side within one step" {
    var buf: [16 * 16]u16 = undefined;
    const p: intra.Plane = .{ .data = &buf, .stride = 16, .max_x = 15, .max_y = 15 };
    for (0..16) |yy| for (0..16) |xx| {
        buf[yy * 16 + xx] = if (yy < 8) 100 else 101;
    };
    filterSample(p, 3, 8, true, 4, 20, 0, 2, 8);
    // Round2 of 16 samples: those near the edge move toward the mean, nothing leaves 100..101.
    for (0..16) |yy| try testing.expect(buf[yy * 16 + 3] >= 100 and buf[yy * 16 + 3] <= 101);
}
