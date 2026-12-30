// SPDX-License-Identifier: MIT

//! VP9's tiles (VP9 Bitstream & Decoding Process Specification v0.6 §6.4, §7.4, §9.3): each tile's boolean
//! decoder, its superblocks split into blocks (decode_partition), each block's mode info and residual
//! (tokens through the coefficient trees and their contexts), predicted and reconstructed transform block by
//! transform block as the syntax goes (§6.4.21), and every syntax element counted for the probability
//! adaptation at the frame's end (§9.3.4). The per-block state the later blocks, the loop filter and the next
//! frames read is kept in one `ModeInfo` per 8×8.
//!
//! Where the text and libvpx differ, libvpx is followed: an intra frame's partitions are read with
//! `kf_partition_probs` (the text has them the other way round), and `more_coefs` is counted by its value
//! (libvpx's EOB_MODEL count and its eob branch count less it, the special case §9.3.4 names but v0.6 leaves
//! out).

const std = @import("std");
const tables = @import("tables.zig");
const header = @import("header.zig");
const probs = @import("probs.zig");
const intra = @import("intra.zig");
const transform = @import("transform.zig");
const intermode = @import("intermode.zig");
const inter = @import("inter.zig");
const Bools = @import("../vp8.zig").Bools;

/// What a frame's tiles refuse: data that runs out or breaks the syntax, or a feature not decoded.
pub const Error = error{ Malformed, Unsupported };

// §7.4.3's block sizes.
pub const block_4x4 = 0;
pub const block_4x8 = 1;
pub const block_8x4 = 2;
pub const block_8x8 = 3;
pub const block_16x16 = 6;
pub const block_32x32 = 9;
pub const block_64x64 = 12;
const block_invalid = 13;

// §7.4.3's partitions.
const partition_none = 0;
const partition_horz = 1;
const partition_vert = 2;
const partition_split = 3;

/// Reference frames: §7.4.12's, NONE as -1.
pub const ref_none: i8 = -1;
pub const ref_intra: i8 = 0;

/// The inter modes of §7.4.11, after the ten intra ones.
pub const nearestmv = 10;
pub const nearmv = 11;
pub const zeromv = 12;
pub const newmv = 13;

/// A motion vector in eighth samples: row, column.
pub const Mv = [2]i32;

/// What one 8×8 of the frame holds once its block is decoded (§6.4.4's arrays).
pub const ModeInfo = struct {
    size: u4 = 0,
    skip: bool = false,
    tx_size: u2 = 0,
    y_mode: u4 = 0,
    sub_modes: [4]u4 = @splat(0),
    segment_id: u3 = 0,
    ref_frame: [2]i8 = .{ ref_intra, ref_none },
    interp_filter: u2 = 0,
    mv: [2]Mv = @splat(.{ 0, 0 }),
    sub_mvs: [2][4]Mv = @splat(@splat(.{ 0, 0 })),
};

/// §8.3's counts, for §8.4's adaptation.
pub const Counts = struct {
    intra_mode: [4][10]u32 = @splat(@splat(0)),
    uv_mode: [10][10]u32 = @splat(@splat(0)),
    partition: [16][4]u32 = @splat(@splat(0)),
    interp_filter: [4][3]u32 = @splat(@splat(0)),
    inter_mode: [7][4]u32 = @splat(@splat(0)),
    tx: [4][2][4]u32 = @splat(@splat(@splat(0))),
    is_inter: [4][2]u32 = @splat(@splat(0)),
    comp_mode: [5][2]u32 = @splat(@splat(0)),
    single_ref: [5][2][2]u32 = @splat(@splat(@splat(0))),
    comp_ref: [5][2]u32 = @splat(@splat(0)),
    skip: [3][2]u32 = @splat(@splat(0)),
    mv_joint: [4]u32 = @splat(0),
    mv_sign: [2][2]u32 = @splat(@splat(0)),
    mv_class: [2][11]u32 = @splat(@splat(0)),
    mv_class0_bit: [2][2]u32 = @splat(@splat(0)),
    mv_class0_fr: [2][2][4]u32 = @splat(@splat(@splat(0))),
    mv_class0_hp: [2][2]u32 = @splat(@splat(0)),
    mv_bits: [2][10][2]u32 = @splat(@splat(@splat(0))),
    mv_fr: [2][4]u32 = @splat(@splat(0)),
    mv_hp: [2][2]u32 = @splat(@splat(0)),
    token: [4][2][2][6][6][3]u32 = @splat(@splat(@splat(@splat(@splat(@splat(0)))))),
    more_coefs: [4][2][2][6][6][2]u32 = @splat(@splat(@splat(@splat(@splat(@splat(0)))))),
};

// §9.3.1's trees, leaves as negated values (a leaf of 0 written 0).
pub const intra_mode_tree = [18]i8{ 0, 2, -9, 4, -1, 6, 8, 12, -2, 10, -4, -5, -3, 14, -8, 16, -6, -7 };
pub const partition_tree = [6]i8{ -partition_none, 2, -partition_horz, 4, -partition_vert, -partition_split };
pub const tx_size_32_tree = [6]i8{ 0, 2, -1, 4, -2, -3 };
pub const tx_size_16_tree = [4]i8{ 0, 2, -1, -2 };
pub const tx_size_8_tree = [2]i8{ 0, -1 };
const token_tree = [20]i8{ 0, 2, -1, 4, 6, 10, -2, 8, -3, -4, 12, 14, -5, -6, 16, 18, -7, -8, -9, -10 };
/// inter_mode values: ZEROMV, NEARESTMV, NEARMV, NEWMV less NEARESTMV.
pub const inter_mode_tree = [6]i8{ -2, 2, 0, 4, -1, -3 };
pub const interp_filter_tree = [4]i8{ 0, 2, -1, -2 };
pub const mv_joint_tree = [6]i8{ 0, 2, -1, 4, -2, -3 };
pub const mv_class_tree = [20]i8{ 0, 2, -1, 4, 6, 8, -2, -3, 10, 12, -4, -5, -6, 14, 16, 18, -7, -8, -9, -10 };
pub const mv_fr_tree = [6]i8{ 0, 2, -1, 4, -2, -3 };
const segment_tree = tables.segment_tree;

pub const max_txsize_lookup = [13]u2{ 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3 };

/// §6.4.23's ss_size_lookup: [block size][subsampling x][subsampling y].
pub const ss_size_lookup = [13][2][2]u4{
    .{ .{ block_4x4, block_invalid }, .{ block_invalid, block_invalid } },
    .{ .{ 1, block_4x4 }, .{ block_invalid, block_invalid } },
    .{ .{ 2, block_invalid }, .{ block_4x4, block_invalid } },
    .{ .{ 3, 2 }, .{ 1, block_4x4 } },
    .{ .{ 4, 3 }, .{ block_invalid, 1 } },
    .{ .{ 5, block_invalid }, .{ 3, 2 } },
    .{ .{ 6, 5 }, .{ 4, 3 } },
    .{ .{ 7, 6 }, .{ block_invalid, 4 } },
    .{ .{ 8, block_invalid }, .{ 6, 5 } },
    .{ .{ 9, 8 }, .{ 7, 6 } },
    .{ .{ 10, 9 }, .{ block_invalid, 7 } },
    .{ .{ 11, block_invalid }, .{ 9, 8 } },
    .{ .{ 12, 11 }, .{ 10, 9 } },
};

/// §10.2's subsize_lookup: [partition][block size].
const subsize_lookup = [4][13]u4{
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 },
    .{ 13, 13, 13, 2, 13, 13, 5, 13, 13, 8, 13, 13, 11 },
    .{ 13, 13, 13, 1, 13, 13, 4, 13, 13, 7, 13, 13, 10 },
    .{ 13, 13, 13, 0, 13, 13, 3, 13, 13, 6, 13, 13, 9 },
};

/// §10.2's mode2txfm_map, intra modes then the four inter ones.
const mode2txfm = [14]transform.TxType{ .dct_dct, .adst_dct, .dct_adst, .dct_dct, .adst_adst, .adst_dct, .dct_adst, .dct_adst, .adst_dct, .adst_adst, .dct_dct, .dct_dct, .dct_dct, .dct_dct };

// The scans of §10.1 as u16, whatever size the generated tables hold them in.
fn wide(comptime a: anytype) [a.len]u16 {
    @setEvalBranchQuota(4000);
    var w: [a.len]u16 = undefined;
    for (a, 0..) |v, i| w[i] = v;
    return w;
}
const row_scan_4x4 = wide(tables.row_scan_4x4);
const col_scan_4x4 = wide(tables.col_scan_4x4);
const default_scan_4x4 = wide(tables.default_scan_4x4);
const row_scan_8x8 = wide(tables.row_scan_8x8);
const col_scan_8x8 = wide(tables.col_scan_8x8);
const default_scan_8x8 = wide(tables.default_scan_8x8);
const row_scan_16x16 = wide(tables.row_scan_16x16);
const col_scan_16x16 = wide(tables.col_scan_16x16);
const default_scan_16x16 = wide(tables.default_scan_16x16);

/// A reference frame as inter prediction reads it.
pub const Reference = struct {
    planes: [3]intra.Plane,
    width: u16,
    height: u16,
};

/// One frame as its tiles decode it.
pub const Frame = struct {
    h: *const header.Header,
    c: *const probs.Compressed,
    p: *const probs.Probs,
    counts: *Counts,
    mi_cols: u32,
    mi_rows: u32,
    /// MiRows × MiCols, row by row.
    mi: []ModeInfo,
    /// The last frame's segment map (§8.1 step 3), for inter frames' predicted ids; null reads as 0.
    prev_segment_ids: ?[]const u3 = null,
    planes: [3]intra.Plane,
    /// §7.4.1's above contexts: Sb64Cols × 16 per plane, Sb64Cols × 8, MiCols.
    above_nonzero: [3][]u8,
    above_partition: []u8,
    above_seg_pred: []u8,
    /// The last frame's blocks when the header uses its motion vectors (§7.2's UsePrevFrameMvs), else null.
    prev_mi: ?[]const ModeInfo = null,
    /// The reference frames by `ref_frame` (LAST, GOLDEN, ALTREF at 1..3).
    refs: [4]?Reference = @splat(null),

    pub fn miAt(f: *Frame, r: u32, c: u32) *ModeInfo {
        return &f.mi[r * f.mi_cols + c];
    }
};

/// §6.4: the frame's tiles from `data`, the rest of the frame after its compressed header.
pub fn decodeTiles(f: *Frame, data: []const u8) Error!void {
    const h = f.h;
    for (&f.above_nonzero) |a| @memset(a, 0);
    @memset(f.above_partition, 0);
    @memset(f.above_seg_pred, 0);
    const tile_cols = @as(u32, 1) << h.tile_cols_log2;
    const tile_rows = @as(u32, 1) << h.tile_rows_log2;
    var rest = data;
    for (0..tile_rows) |tr| for (0..tile_cols) |tc| {
        const last = tr == tile_rows - 1 and tc == tile_cols - 1;
        var size: usize = rest.len;
        if (!last) {
            if (rest.len < 4) return error.Malformed;
            size = std.mem.readInt(u32, rest[0..4], .big);
            rest = rest[4..];
            if (size > rest.len) return error.Malformed;
        }
        // §9.2.1: the decoder reads at least a byte.
        if (size == 0) return error.Malformed;
        var t: Tile = .{
            .f = f,
            .b = Bools.init(rest[0..size]),
            .row_start = tileOffset(@intCast(tr), f.mi_rows, h.tile_rows_log2),
            .row_end = tileOffset(@intCast(tr + 1), f.mi_rows, h.tile_rows_log2),
            .col_start = tileOffset(@intCast(tc), f.mi_cols, h.tile_cols_log2),
            .col_end = tileOffset(@intCast(tc + 1), f.mi_cols, h.tile_cols_log2),
        };
        rest = rest[size..];
        if (t.b.get(128)) return error.Malformed; // the marker bit
        try t.decode();
    };
}

/// §6.4.1.
fn tileOffset(n: u32, mis: u32, log2: u3) u32 {
    const sbs = (mis + 7) >> 3;
    const offset = ((n * sbs) >> log2) << 3;
    return @min(offset, mis);
}

pub const Tile = struct {
    f: *Frame,
    b: Bools,
    row_start: u32,
    row_end: u32,
    col_start: u32,
    col_end: u32,
    left_nonzero: [3][16]u8 = @splat(@splat(0)),
    left_partition: [8]u8 = @splat(0),
    left_seg_pred: [8]u8 = @splat(0),
    // The block being decoded (§6.4.4).
    mi_row: u32 = 0,
    mi_col: u32 = 0,
    avail_u: bool = false,
    avail_l: bool = false,
    m: ModeInfo = .{},
    uv_mode: u4 = 0,
    is_inter: bool = false,
    // A transform block's coefficients and token cache (§6.4.24).
    coefs: [1024]i32 = undefined,
    token_cache: [1024]u8 = undefined,
    dequant: [1024]i64 = undefined,
    // Inter blocks (§6.4.11–§6.5).
    left_ref: [2]i8 = .{ ref_intra, ref_none },
    above_ref: [2]i8 = .{ ref_intra, ref_none },
    block_mvs: [2][4]Mv = @splat(@splat(.{ 0, 0 })),
    mv: [2]Mv = @splat(.{ 0, 0 }),
    mode_context: [4]u8 = @splat(0),
    nearest_mv: [2]Mv = @splat(.{ 0, 0 }),
    near_mv: [2]Mv = @splat(.{ 0, 0 }),
    best_mv: [2]Mv = @splat(.{ 0, 0 }),
    ref_list_mv: [2]Mv = @splat(.{ 0, 0 }),
    ref_mv_count: usize = 0,
    pred: [2][64 * 64]u16 = undefined,
    inter_tmp: [inter.max_rows * 64]u16 = undefined,

    fn decode(t: *Tile) Error!void {
        var r = t.row_start;
        while (r < t.row_end) : (r += 8) {
            t.left_nonzero = @splat(@splat(0));
            t.left_partition = @splat(0);
            t.left_seg_pred = @splat(0);
            var c = t.col_start;
            while (c < t.col_end) : (c += 8) {
                try t.partition(r, c, block_64x64);
                // Past the tile's data: refused here, not after decoding the rest as zeros.
                if (t.b.missed >= 2) return error.Malformed;
            }
        }
    }

    pub fn bit(t: *Tile, prob: u8) bool {
        return t.b.get(prob);
    }

    pub fn tree(t: *Tile, comptime tr: []const i8, p: []const u8) u8 {
        var n: i8 = 0;
        while (true) {
            n = tr[@as(usize, @intCast(n)) + @intFromBool(t.bit(p[@as(usize, @intCast(n)) >> 1]))];
            if (n <= 0) return @intCast(-n);
        }
    }

    /// §6.4.3.
    fn partition(t: *Tile, r: u32, c: u32, bsize: u4) Error!void {
        const f = t.f;
        if (r >= f.mi_rows or c >= f.mi_cols) return;
        const num8x8: u32 = tables.num_8x8_blocks_wide_lookup[bsize];
        const half = num8x8 >> 1;
        const has_rows = r + half < f.mi_rows;
        const has_cols = c + half < f.mi_cols;
        // §9.3.2's context.
        const bsl: u5 = @intCast(tables.mi_width_log2_lookup[bsize]);
        const boffset: u5 = @as(u5, @intCast(tables.mi_width_log2_lookup[block_64x64])) - bsl;
        var above: u8 = 0;
        var left: u8 = 0;
        for (0..num8x8) |i| {
            above |= f.above_partition[c + i];
            left |= t.left_partition[(r + i) & 7];
        }
        const a: u32 = @intFromBool(above & (@as(u32, 1) << boffset) != 0);
        const l: u32 = @intFromBool(left & (@as(u32, 1) << boffset) != 0);
        const ctx = bsl * 4 + l * 2 + a;
        const p: []const u8 = if (f.h.isIntra()) tables.kf_partition_probs[ctx * 3 ..][0..3] else &f.p.partition[ctx];
        const part: u8 = if (has_rows and has_cols)
            t.tree(&partition_tree, p)
        else if (has_cols)
            (if (t.bit(p[1])) partition_split else partition_horz)
        else if (has_rows)
            (if (t.bit(p[2])) partition_split else partition_vert)
        else
            partition_split;
        f.counts.partition[ctx][part] += 1;
        const subsize = subsize_lookup[part][bsize];
        if (subsize == block_invalid) return error.Malformed;
        if (subsize < block_8x8 or part == partition_none) {
            try t.block(r, c, subsize);
        } else if (part == partition_horz) {
            try t.block(r, c, subsize);
            if (has_rows) try t.block(r + half, c, subsize);
        } else if (part == partition_vert) {
            try t.block(r, c, subsize);
            if (has_cols) try t.block(r, c + half, subsize);
        } else {
            try t.partition(r, c, subsize);
            try t.partition(r, c + half, subsize);
            try t.partition(r + half, c, subsize);
            try t.partition(r + half, c + half, subsize);
        }
        if (bsize == block_8x8 or part != partition_split) {
            for (0..num8x8) |i| {
                f.above_partition[c + i] = @as(u8, 15) >> @intCast(tables.b_width_log2_lookup[subsize]);
                t.left_partition[(r + i) & 7] = @as(u8, 15) >> @intCast(tables.b_height_log2_lookup[subsize]);
            }
        }
    }

    /// §6.4.4.
    fn block(t: *Tile, r: u32, c: u32, subsize: u4) Error!void {
        const f = t.f;
        // §7.4.3: chroma blocks within 1:2 and 2:1.
        if (subsize >= block_8x8 and ss_size_lookup[subsize][f.h.subsampling_x][f.h.subsampling_y] == block_invalid) return error.Malformed;
        t.mi_row = r;
        t.mi_col = c;
        t.avail_u = r > 0;
        t.avail_l = c > t.col_start;
        t.m = .{ .size = subsize };
        if (f.h.isIntra()) try t.intraFrameModeInfo() else try intermode.modeInfo(t);
        const total = try t.residual();
        if (t.is_inter and subsize >= block_8x8 and total == 0) t.m.skip = true;
        const bh = @min(tables.num_8x8_blocks_high_lookup[subsize], f.mi_rows - r);
        const bw = @min(tables.num_8x8_blocks_wide_lookup[subsize], f.mi_cols - c);
        for (0..bh) |y| for (0..bw) |x| {
            f.miAt(r + @as(u32, @intCast(y)), c + @as(u32, @intCast(x))).* = t.m;
        };
    }

    pub fn segFeature(t: *const Tile, feature: usize) bool {
        const s = &t.f.h.segmentation;
        return s.enabled and s.feature_enabled[t.m.segment_id][feature];
    }

    /// §6.4.6.
    fn intraFrameModeInfo(t: *Tile) Error!void {
        const f = t.f;
        const s = &f.h.segmentation;
        t.m.segment_id = if (s.enabled and s.update_map) @intCast(t.tree(&segment_tree, &s.tree_probs)) else 0;
        t.readSkip();
        t.readTxSize(true);
        t.is_inter = false;
        t.m.ref_frame = .{ ref_intra, ref_none };
        if (t.m.size >= block_8x8) {
            const am = if (t.avail_u) f.miAt(t.mi_row - 1, t.mi_col).sub_modes[2] else 0;
            const lm = if (t.avail_l) f.miAt(t.mi_row, t.mi_col - 1).sub_modes[1] else 0;
            const mode: u4 = @intCast(t.tree(&intra_mode_tree, kfYProbs(am, lm)));
            t.m.y_mode = mode;
            t.m.sub_modes = @splat(mode);
        } else {
            const w: usize = tables.num_4x4_blocks_wide_lookup[t.m.size];
            const hh: usize = tables.num_4x4_blocks_high_lookup[t.m.size];
            var mode: u4 = 0;
            var idy: usize = 0;
            while (idy < 2) : (idy += hh) {
                var idx: usize = 0;
                while (idx < 2) : (idx += w) {
                    const am = if (idy > 0) t.m.sub_modes[idx] else if (t.avail_u) f.miAt(t.mi_row - 1, t.mi_col).sub_modes[2 + idx] else 0;
                    const lm = if (idx > 0) t.m.sub_modes[idy * 2] else if (t.avail_l) f.miAt(t.mi_row, t.mi_col - 1).sub_modes[1 + idy * 2] else 0;
                    mode = @intCast(t.tree(&intra_mode_tree, kfYProbs(am, lm)));
                    for (0..hh) |y2| for (0..w) |x2| {
                        t.m.sub_modes[(idy + y2) * 2 + idx + x2] = mode;
                    };
                }
            }
            t.m.y_mode = mode;
        }
        t.uv_mode = @intCast(t.tree(&intra_mode_tree, tables.kf_uv_mode_probs[@as(usize, t.m.y_mode) * 9 ..][0..9]));
    }

    fn kfYProbs(above: u4, left: u4) []const u8 {
        return tables.kf_y_mode_probs[(@as(usize, above) * 10 + left) * 9 ..][0..9];
    }

    /// §6.4.8.
    pub fn readSkip(t: *Tile) void {
        if (t.segFeature(3)) {
            t.m.skip = true;
            return;
        }
        const f = t.f;
        var ctx: usize = 0;
        if (t.avail_u) ctx += @intFromBool(f.miAt(t.mi_row - 1, t.mi_col).skip);
        if (t.avail_l) ctx += @intFromBool(f.miAt(t.mi_row, t.mi_col - 1).skip);
        t.m.skip = t.bit(f.p.skip[ctx]);
        f.counts.skip[ctx][@intFromBool(t.m.skip)] += 1;
    }

    /// §6.4.10.
    pub fn readTxSize(t: *Tile, allow_select: bool) void {
        const f = t.f;
        const max = max_txsize_lookup[t.m.size];
        if (allow_select and f.c.tx_mode == .select and t.m.size >= block_8x8) {
            var above = max;
            var left = max;
            if (t.avail_u) {
                const u = f.miAt(t.mi_row - 1, t.mi_col);
                if (!u.skip) above = u.tx_size;
            }
            if (t.avail_l) {
                const l = f.miAt(t.mi_row, t.mi_col - 1);
                if (!l.skip) left = l.tx_size;
            }
            if (!t.avail_l) left = above;
            if (!t.avail_u) above = left;
            const ctx: usize = @intFromBool(@as(u32, above) + left > max);
            const p = &f.p.tx[max][ctx];
            const tx: u2 = @intCast(switch (max) {
                3 => t.tree(&tx_size_32_tree, p),
                2 => t.tree(&tx_size_16_tree, p),
                else => t.tree(&tx_size_8_tree, p),
            });
            t.m.tx_size = tx;
            f.counts.tx[max][ctx][tx] += 1;
        } else {
            t.m.tx_size = @min(max, probs.biggestTx(f.c.tx_mode));
        }
    }

    fn uvTxSize(t: *const Tile, size: u4, tx: u2) u2 {
        if (size < block_8x8) return 0;
        const uv = ss_size_lookup[size][t.f.h.subsampling_x][t.f.h.subsampling_y];
        return @min(tx, max_txsize_lookup[uv]);
    }

    fn qindex(t: *const Tile) u32 {
        const h = t.f.h;
        if (t.segFeature(0)) {
            var data: i32 = h.segmentation.feature_data[t.m.segment_id][0];
            if (!h.segmentation.abs_or_delta) data += h.base_q_idx;
            return @intCast(std.math.clamp(data, 0, 255));
        }
        return h.base_q_idx;
    }

    fn quant(t: *const Tile, comptime table: []const u16, delta: i8) i64 {
        const q: i32 = @as(i32, @intCast(t.qindex())) + delta;
        const depth_row: usize = (@as(usize, t.f.h.bit_depth) - 8) >> 1;
        return table[depth_row * 256 + @as(usize, @intCast(std.math.clamp(q, 0, 255)))];
    }

    /// §6.4.21: the block's planes, transform block by transform block. Returns how many had coefficients.
    fn residual(t: *Tile) Error!u32 {
        const f = t.f;
        const h = f.h;
        const bsize: u4 = @max(t.m.size, block_8x8);
        var total: u32 = 0;
        for (0..3) |plane| {
            const tx: u2 = if (plane > 0) t.uvTxSize(t.m.size, t.m.tx_size) else t.m.tx_size;
            const step: u32 = @as(u32, 1) << tx;
            const sx: u5 = if (plane > 0) h.subsampling_x else 0;
            const sy: u5 = if (plane > 0) h.subsampling_y else 0;
            const psize = ss_size_lookup[bsize][sx][sy];
            if (psize == block_invalid) return error.Malformed;
            const w4: u32 = tables.num_4x4_blocks_wide_lookup[psize];
            const h4: u32 = tables.num_4x4_blocks_high_lookup[psize];
            const base_x = (t.mi_col * 8) >> sx;
            const base_y = (t.mi_row * 8) >> sy;
            const max_x = (f.mi_cols * 8) >> sx;
            const max_y = (f.mi_rows * 8) >> sy;
            if (t.is_inter) {
                if (t.m.size < block_8x8) {
                    for (0..h4) |yy| for (0..w4) |xx| {
                        const y4: u32 = @intCast(yy);
                        const x4: u32 = @intCast(xx);
                        try intermode.predict(t, plane, base_x + 4 * x4, base_y + 4 * y4, 4, 4, y4 * w4 + x4);
                    };
                } else try intermode.predict(t, plane, base_x, base_y, w4 * 4, h4 * 4, 0);
            }
            var idx: usize = 0;
            var y: u32 = 0;
            while (y < h4) : (y += step) {
                var x: u32 = 0;
                while (x < w4) : (x += step) {
                    const sx0 = base_x + 4 * x;
                    const sy0 = base_y + 4 * y;
                    var nonzero = false;
                    if (sx0 < max_x and sy0 < max_y) {
                        if (!t.is_inter) {
                            const mode: u4 = if (plane > 0) t.uv_mode else if (t.m.size >= block_8x8) t.m.y_mode else t.m.sub_modes[idx];
                            intra.predict(f.planes[plane], sx0, sy0, tx, @fromBackingInt(@intCast(mode)), .{
                                .have_left = t.avail_l or x > 0,
                                .have_above = t.avail_u or y > 0,
                                .not_on_right = x + step < w4,
                            }, @intCast(h.bit_depth));
                        }
                        if (!t.m.skip) {
                            const eob = t.tokens(plane, sx0, sy0, tx, idx);
                            nonzero = eob > 0;
                            total += @intFromBool(nonzero);
                            if (eob > 0) t.reconstruct(plane, sx0, sy0, tx, idx);
                        }
                    }
                    for (0..step) |i| {
                        f.above_nonzero[plane][(sx0 >> 2) + i] = @intFromBool(nonzero);
                        t.left_nonzero[plane][((sy0 >> 2) + i) & 15] = @intFromBool(nonzero);
                    }
                    idx += 1;
                }
            }
        }
        return total;
    }

    fn txType(t: *const Tile, plane: usize, tx: u2, idx: usize) transform.TxType {
        if (plane > 0 or tx == 3) return .dct_dct;
        if (tx == 0) {
            if (t.f.h.lossless or t.is_inter) return .dct_dct;
            return mode2txfm[if (t.m.size < block_8x8) t.m.sub_modes[idx] else t.m.y_mode];
        }
        return mode2txfm[t.m.y_mode];
    }

    fn scanOf(tx: u2, tt: transform.TxType) []const u16 {
        return switch (tx) {
            0 => switch (tt) {
                .adst_dct => &row_scan_4x4,
                .dct_adst => &col_scan_4x4,
                else => &default_scan_4x4,
            },
            1 => switch (tt) {
                .adst_dct => &row_scan_8x8,
                .dct_adst => &col_scan_8x8,
                else => &default_scan_8x8,
            },
            2 => switch (tt) {
                .adst_dct => &row_scan_16x16,
                .dct_adst => &col_scan_16x16,
                else => &default_scan_16x16,
            },
            3 => &tables.default_scan_32x32,
        };
    }

    /// §6.4.24: a transform block's coefficients into `coefs` (raster order); returns the end of block.
    fn tokens(t: *Tile, plane: usize, x: u32, y: u32, tx: u2, idx: usize) u32 {
        const f = t.f;
        const h = f.h;
        const n: u32 = @as(u32, 4) << tx;
        const seg_eob: u32 = n * n;
        @memset(t.coefs[0..seg_eob], 0);
        const tt = t.txType(plane, tx, idx);
        const scan = scanOf(tx, tt);
        const ptype = @intFromBool(plane > 0);
        const ref = @intFromBool(t.is_inter);
        const cp = &f.p.coef[tx][ptype][ref];
        const cc = &f.counts.token[tx][ptype][ref];
        const cm = &f.counts.more_coefs[tx][ptype][ref];
        // The first coefficient's context (§9.3.2's more_coefs, c == 0).
        const sx: u5 = if (plane > 0) h.subsampling_x else 0;
        const sy: u5 = if (plane > 0) h.subsampling_y else 0;
        const max_x4 = (2 * f.mi_cols) >> sx;
        const max_y4 = (2 * f.mi_rows) >> sy;
        const x4 = x >> 2;
        const y4 = y >> 2;
        var above: u8 = 0;
        var left: u8 = 0;
        for (0..@as(u32, 1) << tx) |i| {
            if (x4 + i < max_x4) above |= f.above_nonzero[plane][x4 + i];
            if (y4 + i < max_y4) left |= t.left_nonzero[plane][(y4 + i) & 15];
        }
        var ctx: usize = above + left;
        var check_eob = true;
        var c: u32 = 0;
        while (c < seg_eob) : (c += 1) {
            const pos = scan[c];
            const band: usize = if (tx == 0) tables.coefband_4x4[c] else tables.coefband_8x8plus[c];
            if (c > 0) ctx = t.coefContext(pos, n, tt);
            const p = &cp[band][ctx];
            if (check_eob) {
                const more = t.bit(p[0]);
                cm[band][ctx][@intFromBool(more)] += 1;
                if (!more) break;
            }
            const token = t.readToken(p);
            cc[band][ctx][@min(2, token)] += 1;
            t.token_cache[pos] = tables.energy_class[token];
            if (token == 0) {
                check_eob = false;
            } else {
                const coef = t.readCoef(token);
                t.coefs[pos] = if (t.b.get(128)) -coef else coef;
                check_eob = true;
            }
        }
        return c;
    }

    fn coefContext(t: *const Tile, pos: u16, n: u32, tt: transform.TxType) usize {
        const i = pos / n;
        const j = pos % n;
        var nb0: usize = undefined;
        var nb1: usize = undefined;
        if (i > 0 and j > 0) {
            const a = (i - 1) * n + j;
            const a2 = i * n + j - 1;
            switch (tt) {
                .dct_adst => {
                    nb0 = a;
                    nb1 = a;
                },
                .adst_dct => {
                    nb0 = a2;
                    nb1 = a2;
                },
                else => {
                    nb0 = a;
                    nb1 = a2;
                },
            }
        } else if (i > 0) {
            nb0 = (i - 1) * n + j;
            nb1 = nb0;
        } else {
            nb0 = i * n + j - 1;
            nb1 = nb0;
        }
        return (1 + @as(usize, t.token_cache[nb0]) + t.token_cache[nb1]) >> 1;
    }

    /// The token tree with §9.3.2's Pareto probabilities past its second node.
    fn readToken(t: *Tile, p: *const [3]u8) u8 {
        var n: i8 = 0;
        while (true) {
            const node: usize = @as(usize, @intCast(n)) >> 1;
            const prob = if (node < 2) p[1 + node] else pareto(node, p[2]);
            n = token_tree[@as(usize, @intCast(n)) + @intFromBool(t.bit(prob))];
            if (n <= 0) return @intCast(-n);
        }
    }

    fn pareto(node: usize, prob: u8) u8 {
        const x: usize = (@as(usize, prob) - 1) / 2;
        const col = node - 2;
        if (prob & 1 == 1) return tables.pareto_table[x * 8 + col];
        return @intCast((@as(u32, tables.pareto_table[x * 8 + col]) + tables.pareto_table[(x + 1) * 8 + col]) >> 1);
    }

    /// §6.4.26.
    fn readCoef(t: *Tile, token: u8) i32 {
        const cat: u32 = tables.extra_bits[@as(usize, token) * 3];
        const extra: u32 = tables.extra_bits[@as(usize, token) * 3 + 1];
        var coef: i32 = tables.extra_bits[@as(usize, token) * 3 + 2];
        const bd: u32 = t.f.h.bit_depth;
        if (token == 10) {
            for (0..bd - 8) |e| {
                if (t.bit(255)) coef += @as(i32, 1) << @intCast(5 + bd - e);
            }
        }
        const off: usize = if (cat == 0) 0 else 1 + cat * (cat - 1) / 2;
        for (0..extra) |e| {
            if (t.bit(tables.cat_probs[off + e])) coef += @as(i32, 1) << @intCast(extra - 1 - e);
        }
        return coef;
    }

    /// §8.6.2.
    fn reconstruct(t: *Tile, plane: usize, x: u32, y: u32, tx: u2, idx: usize) void {
        const h = t.f.h;
        const nlog: u3 = @as(u3, tx) + 2;
        const n0: usize = @as(usize, 1) << nlog;
        const denom: i64 = if (tx == 3) 2 else 1;
        const ac = t.quant(&tables.ac_qlookup, if (plane == 0) 0 else h.delta_q_uv_ac);
        const dc = t.quant(&tables.dc_qlookup, if (plane == 0) h.delta_q_y_dc else h.delta_q_uv_dc);
        const d = t.dequant[0 .. n0 * n0];
        for (d, t.coefs[0 .. n0 * n0]) |*o, v| o.* = @divTrunc(@as(i64, v) * ac, denom);
        d[0] = @divTrunc(@as(i64, t.coefs[0]) * dc, denom);
        transform.inverse2d(d, nlog, t.txType(plane, tx, idx), h.lossless);
        const max: i64 = (@as(i64, 1) << @intCast(h.bit_depth)) - 1;
        const pl = t.f.planes[plane];
        for (0..n0) |i| for (0..n0) |j| {
            const s = pl.ptr(x + j, y + i);
            s.* = @intCast(std.math.clamp(@as(i64, s.*) +% d[i * n0 + j], 0, max));
        };
    }
};

test {
    _ = tileOffset;
}
