// SPDX-License-Identifier: MIT

//! VP9's inter frames' blocks (VP9 Bitstream & Decoding Process Specification v0.6 §6.4.11–§6.4.20, §6.5,
//! §8.5.2): a block's segment (predicted from the last frame's map), whether it's inter, its reference frames,
//! its motion vectors from the candidates around it and in the last frame (find_mv_refs, with their contexts
//! and precision), read as differences from the best candidate, and its prediction from one reference or the
//! average of two. libvpx refuses a new vector outside ±2^14 (is_mv_valid): so does this.

const std = @import("std");
const tables = @import("tables.zig");
const tile = @import("tile.zig");
const inter = @import("inter.zig");
const probs = @import("probs.zig");

const Tile = tile.Tile;
const Mv = tile.Mv;
const Error = tile.Error;
const ref_intra = tile.ref_intra;
const ref_none = tile.ref_none;
const last_frame = probs.last_frame;
const golden_frame = probs.golden_frame;
const altref_frame = probs.altref_frame;
const zero: Mv = .{ 0, 0 };

/// §6.5.1's counter_to_context (INVALID_CASE 9).
const counter_to_context = [19]u8{ 2, 3, 4, 1, 3, 9, 0, 9, 9, 5, 5, 9, 5, 9, 9, 9, 9, 9, 6 };

/// §6.4.11.
pub fn modeInfo(t: *Tile) Error!void {
    const f = t.f;
    t.left_ref = if (t.avail_l) f.miAt(t.mi_row, t.mi_col - 1).ref_frame else .{ ref_intra, ref_none };
    t.above_ref = if (t.avail_u) f.miAt(t.mi_row - 1, t.mi_col).ref_frame else .{ ref_intra, ref_none };
    try segmentId(t);
    t.readSkip();
    readIsInter(t);
    t.readTxSize(!t.m.skip or !t.is_inter);
    if (t.is_inter) try interBlock(t) else intraBlock(t);
}

fn leftIntra(t: *const Tile) bool {
    return t.left_ref[0] <= ref_intra;
}
fn aboveIntra(t: *const Tile) bool {
    return t.above_ref[0] <= ref_intra;
}
fn leftSingle(t: *const Tile) bool {
    return t.left_ref[1] <= ref_none;
}
fn aboveSingle(t: *const Tile) bool {
    return t.above_ref[1] <= ref_none;
}

/// §6.4.12, §6.4.14.
fn segmentId(t: *Tile) Error!void {
    const f = t.f;
    const s = &f.h.segmentation;
    if (!s.enabled) {
        t.m.segment_id = 0;
        return;
    }
    const bw: u32 = tables.num_8x8_blocks_wide_lookup[t.m.size];
    const bh: u32 = tables.num_8x8_blocks_high_lookup[t.m.size];
    var predicted: u3 = 7;
    const ymis = @min(f.mi_rows - t.mi_row, bh);
    const xmis = @min(f.mi_cols - t.mi_col, bw);
    for (0..ymis) |y| for (0..xmis) |x| {
        const prev: u3 = if (f.prev_segment_ids) |p| p[(t.mi_row + y) * f.mi_cols + t.mi_col + x] else 0;
        predicted = @min(predicted, prev);
    };
    if (!s.update_map) {
        t.m.segment_id = predicted;
        return;
    }
    if (!s.temporal_update) {
        t.m.segment_id = @intCast(t.tree(&tables.segment_tree, &s.tree_probs));
        return;
    }
    const ctx = @as(usize, t.left_seg_pred[t.mi_row & 7]) + f.above_seg_pred[t.mi_col];
    const pred = t.bit(s.pred_probs[ctx]);
    t.m.segment_id = if (pred) predicted else @intCast(t.tree(&tables.segment_tree, &s.tree_probs));
    for (0..bw) |i| if (t.mi_col + i < f.above_seg_pred.len) {
        f.above_seg_pred[t.mi_col + i] = @intFromBool(pred);
    };
    for (0..bh) |i| t.left_seg_pred[(t.mi_row + i) & 7] = @intFromBool(pred);
}

/// §6.4.13.
fn readIsInter(t: *Tile) void {
    const f = t.f;
    if (t.segFeature(2)) {
        t.is_inter = f.h.segmentation.feature_data[t.m.segment_id][2] != ref_intra;
        return;
    }
    const ctx: usize = if (t.avail_u and t.avail_l)
        (if (leftIntra(t) and aboveIntra(t)) 3 else @intFromBool(leftIntra(t) or aboveIntra(t)))
    else if (t.avail_u or t.avail_l)
        2 * @as(usize, @intFromBool(if (t.avail_u) aboveIntra(t) else leftIntra(t)))
    else
        0;
    t.is_inter = t.bit(f.p.is_inter[ctx]);
    f.counts.is_inter[ctx][@intFromBool(t.is_inter)] += 1;
}

/// §6.4.15: an intra block in an inter frame.
fn intraBlock(t: *Tile) void {
    const f = t.f;
    t.m.ref_frame = .{ ref_intra, ref_none };
    if (t.m.size >= tile.block_8x8) {
        const ctx = tables.size_group_lookup[t.m.size];
        const mode: u4 = @intCast(t.tree(&tile.intra_mode_tree, &f.p.y_mode[ctx]));
        f.counts.intra_mode[ctx][mode] += 1;
        t.m.y_mode = mode;
        t.m.sub_modes = @splat(mode);
    } else {
        const w: usize = tables.num_4x4_blocks_wide_lookup[t.m.size];
        const h: usize = tables.num_4x4_blocks_high_lookup[t.m.size];
        var mode: u4 = 0;
        var idy: usize = 0;
        while (idy < 2) : (idy += h) {
            var idx: usize = 0;
            while (idx < 2) : (idx += w) {
                mode = @intCast(t.tree(&tile.intra_mode_tree, &f.p.y_mode[0]));
                f.counts.intra_mode[0][mode] += 1;
                for (0..h) |y2| for (0..w) |x2| {
                    t.m.sub_modes[(idy + y2) * 2 + idx + x2] = mode;
                };
            }
        }
        t.m.y_mode = mode;
    }
    t.uv_mode = @intCast(t.tree(&tile.intra_mode_tree, &f.p.uv_mode[t.m.y_mode]));
    f.counts.uv_mode[t.m.y_mode][t.uv_mode] += 1;
}

/// §6.4.16.
fn interBlock(t: *Tile) Error!void {
    const f = t.f;
    try readRefFrames(t);
    const compound = t.m.ref_frame[1] > ref_intra;
    for (0..2) |j| if (t.m.ref_frame[j] > ref_intra) {
        try findMvRefs(t, t.m.ref_frame[j], -1);
        findBestRefMvs(t, j);
    };
    const seg_skip = t.segFeature(3);
    if (seg_skip) {
        // libvpx: "Invalid usage of segment feature on small blocks".
        if (t.m.size < tile.block_8x8) return error.Malformed;
        t.m.y_mode = tile.zeromv;
    } else if (t.m.size >= tile.block_8x8) {
        t.m.y_mode = try readInterMode(t);
    }
    t.m.interp_filter = if (f.h.interp_filter == .switchable) readInterpFilter(t) else @intCast(@backingInt(f.h.interp_filter));
    t.block_mvs = @splat(@splat(zero));
    if (t.m.size < tile.block_8x8) {
        const w: usize = tables.num_4x4_blocks_wide_lookup[t.m.size];
        const h: usize = tables.num_4x4_blocks_high_lookup[t.m.size];
        var idy: usize = 0;
        while (idy < 2) : (idy += h) {
            var idx: usize = 0;
            while (idx < 2) : (idx += w) {
                t.m.y_mode = try readInterMode(t);
                if (t.m.y_mode == tile.nearestmv or t.m.y_mode == tile.nearmv) {
                    for (0..@as(usize, @intFromBool(compound)) + 1) |j| try appendSub8x8Mvs(t, idy * 2 + idx, j);
                }
                try assignMv(t, compound);
                for (0..h) |y2| for (0..w) |x2| {
                    const b = (idy + y2) * 2 + idx + x2;
                    for (0..@as(usize, @intFromBool(compound)) + 1) |l| t.block_mvs[l][b] = t.mv[l];
                };
            }
        }
    } else {
        try assignMv(t, compound);
        for (0..@as(usize, @intFromBool(compound)) + 1) |l| t.block_mvs[l] = @splat(t.mv[l]);
    }
    t.m.sub_mvs = t.block_mvs;
    t.m.mv = .{ t.block_mvs[0][3], t.block_mvs[1][3] };
}

fn readInterMode(t: *Tile) Error!u4 {
    const ctx = t.mode_context[@intCast(t.m.ref_frame[0])];
    if (ctx >= 7) return error.Malformed;
    const v = t.tree(&tile.inter_mode_tree, &t.f.p.inter_mode[ctx]);
    t.f.counts.inter_mode[ctx][v] += 1;
    return @intCast(tile.nearestmv + v);
}

fn readInterpFilter(t: *Tile) u2 {
    const f = t.f;
    const left: u32 = if (t.avail_l and t.left_ref[0] > ref_intra) f.miAt(t.mi_row, t.mi_col - 1).interp_filter else 3;
    const above: u32 = if (t.avail_u and t.above_ref[0] > ref_intra) f.miAt(t.mi_row - 1, t.mi_col).interp_filter else 3;
    const ctx: usize = if (left == above) left else if (left == 3) above else if (above == 3) left else 3;
    const v = t.tree(&tile.interp_filter_tree, &f.p.interp_filter[ctx]);
    f.counts.interp_filter[ctx][v] += 1;
    return @intCast(v);
}

/// §6.4.17.
fn readRefFrames(t: *Tile) Error!void {
    const f = t.f;
    if (t.segFeature(2)) {
        const r = f.h.segmentation.feature_data[t.m.segment_id][2];
        if (r < 0 or r > altref_frame) return error.Malformed;
        t.m.ref_frame = .{ @intCast(r), ref_none };
        return;
    }
    const c = f.c;
    var compound = c.reference_mode == .compound;
    if (c.reference_mode == .select) {
        const ctx = compModeCtx(t);
        compound = t.bit(f.p.comp_mode[ctx]);
        f.counts.comp_mode[ctx][@intFromBool(compound)] += 1;
    }
    if (compound) {
        const idx: usize = @intFromBool(f.h.ref_frame_sign_bias[c.comp_fixed_ref]);
        const ctx = compRefCtx(t);
        const v = t.bit(f.p.comp_ref[ctx]);
        f.counts.comp_ref[ctx][@intFromBool(v)] += 1;
        t.m.ref_frame[idx] = c.comp_fixed_ref;
        t.m.ref_frame[1 - idx] = c.comp_var_ref[@intFromBool(v)];
    } else {
        const ctx1 = singleRefP1Ctx(t);
        const p1 = t.bit(f.p.single_ref[ctx1][0]);
        f.counts.single_ref[ctx1][0][@intFromBool(p1)] += 1;
        if (p1) {
            const ctx2 = singleRefP2Ctx(t);
            const p2 = t.bit(f.p.single_ref[ctx2][1]);
            f.counts.single_ref[ctx2][1][@intFromBool(p2)] += 1;
            t.m.ref_frame[0] = if (p2) altref_frame else golden_frame;
        } else t.m.ref_frame[0] = last_frame;
        t.m.ref_frame[1] = ref_none;
    }
}

fn b2u(b: bool) usize {
    return @intFromBool(b);
}

/// §9.3.2's comp_mode context.
fn compModeCtx(t: *const Tile) usize {
    const fixed = t.f.c.comp_fixed_ref;
    const a = t.above_ref;
    const l = t.left_ref;
    if (t.avail_u and t.avail_l) {
        if (aboveSingle(t) and leftSingle(t)) return b2u(a[0] == fixed) ^ b2u(l[0] == fixed);
        if (aboveSingle(t)) return 2 + b2u(a[0] == fixed or aboveIntra(t));
        if (leftSingle(t)) return 2 + b2u(l[0] == fixed or leftIntra(t));
        return 4;
    }
    if (t.avail_u) return if (aboveSingle(t)) b2u(a[0] == fixed) else 3;
    if (t.avail_l) return if (leftSingle(t)) b2u(l[0] == fixed) else 3;
    return 1;
}

/// §9.3.2's comp_ref context.
fn compRefCtx(t: *const Tile) usize {
    const c = t.f.c;
    const fix_idx = b2u(t.f.h.ref_frame_sign_bias[c.comp_fixed_ref]);
    const var_idx = 1 - fix_idx;
    const var1: i8 = c.comp_var_ref[1];
    const var0: i8 = c.comp_var_ref[0];
    const fixed: i8 = c.comp_fixed_ref;
    const a = t.above_ref;
    const l = t.left_ref;
    if (t.avail_u and t.avail_l) {
        if (aboveIntra(t) and leftIntra(t)) return 2;
        if (leftIntra(t)) {
            return if (aboveSingle(t)) 1 + 2 * b2u(a[0] != var1) else 1 + 2 * b2u(a[var_idx] != var1);
        }
        if (aboveIntra(t)) {
            return if (leftSingle(t)) 1 + 2 * b2u(l[0] != var1) else 1 + 2 * b2u(l[var_idx] != var1);
        }
        const vrfa = if (aboveSingle(t)) a[0] else a[var_idx];
        const vrfl = if (leftSingle(t)) l[0] else l[var_idx];
        if (vrfa == vrfl and var1 == vrfa) return 0;
        if (leftSingle(t) and aboveSingle(t)) {
            if ((vrfa == fixed and vrfl == var0) or (vrfl == fixed and vrfa == var0)) return 4;
            if (vrfa == vrfl) return 3;
            return 1;
        }
        if (leftSingle(t) or aboveSingle(t)) {
            const vrfc = if (leftSingle(t)) vrfa else vrfl;
            const rfs = if (aboveSingle(t)) vrfa else vrfl;
            if (vrfc == var1 and rfs != var1) return 1;
            if (rfs == var1 and vrfc != var1) return 2;
            return 4;
        }
        if (vrfa == vrfl) return 4;
        return 2;
    }
    if (t.avail_u) {
        if (aboveIntra(t)) return 2;
        return if (aboveSingle(t)) 3 * b2u(a[0] != var1) else 4 * b2u(a[var_idx] != var1);
    }
    if (t.avail_l) {
        if (leftIntra(t)) return 2;
        return if (leftSingle(t)) 3 * b2u(l[0] != var1) else 4 * b2u(l[var_idx] != var1);
    }
    return 2;
}

/// §9.3.2's single_ref_p1 context.
fn singleRefP1Ctx(t: *const Tile) usize {
    const a = t.above_ref;
    const l = t.left_ref;
    const last: i8 = last_frame;
    if (t.avail_u and t.avail_l) {
        if (aboveIntra(t) and leftIntra(t)) return 2;
        if (leftIntra(t)) return if (aboveSingle(t)) 4 * b2u(a[0] == last) else 1 + b2u(a[0] == last or a[1] == last);
        if (aboveIntra(t)) return if (leftSingle(t)) 4 * b2u(l[0] == last) else 1 + b2u(l[0] == last or l[1] == last);
        if (aboveSingle(t) and leftSingle(t)) return 2 * b2u(a[0] == last) + 2 * b2u(l[0] == last);
        if (!aboveSingle(t) and !leftSingle(t)) return 1 + b2u(a[0] == last or a[1] == last or l[0] == last or l[1] == last);
        const rfs = if (aboveSingle(t)) a[0] else l[0];
        const crf1 = if (aboveSingle(t)) l[0] else a[0];
        const crf2 = if (aboveSingle(t)) l[1] else a[1];
        if (rfs == last) return 3 + b2u(crf1 == last or crf2 == last);
        return b2u(crf1 == last or crf2 == last);
    }
    if (t.avail_u) {
        if (aboveIntra(t)) return 2;
        return if (aboveSingle(t)) 4 * b2u(a[0] == last) else 1 + b2u(a[0] == last or a[1] == last);
    }
    if (t.avail_l) {
        if (leftIntra(t)) return 2;
        return if (leftSingle(t)) 4 * b2u(l[0] == last) else 1 + b2u(l[0] == last or l[1] == last);
    }
    return 2;
}

/// §9.3.2's single_ref_p2 context.
fn singleRefP2Ctx(t: *const Tile) usize {
    const a = t.above_ref;
    const l = t.left_ref;
    const last: i8 = last_frame;
    const gold: i8 = golden_frame;
    const alt: i8 = altref_frame;
    if (t.avail_u and t.avail_l) {
        if (aboveIntra(t) and leftIntra(t)) return 2;
        if (leftIntra(t)) {
            if (aboveSingle(t)) return if (a[0] == last) 3 else 4 * b2u(a[0] == gold);
            return 1 + 2 * b2u(a[0] == gold or a[1] == gold);
        }
        if (aboveIntra(t)) {
            if (leftSingle(t)) return if (l[0] == last) 3 else 4 * b2u(l[0] == gold);
            return 1 + 2 * b2u(l[0] == gold or l[1] == gold);
        }
        if (aboveSingle(t) and leftSingle(t)) {
            if (a[0] == last and l[0] == last) return 3;
            if (a[0] == last) return 4 * b2u(l[0] == gold);
            if (l[0] == last) return 4 * b2u(a[0] == gold);
            return 2 * b2u(a[0] == gold) + 2 * b2u(l[0] == gold);
        }
        if (!aboveSingle(t) and !leftSingle(t)) {
            if (a[0] == l[0] and a[1] == l[1]) return 3 * b2u(a[0] == gold or a[1] == gold);
            return 2;
        }
        const rfs = if (aboveSingle(t)) a[0] else l[0];
        const crf1 = if (aboveSingle(t)) l[0] else a[0];
        const crf2 = if (aboveSingle(t)) l[1] else a[1];
        if (rfs == gold) return 3 + b2u(crf1 == gold or crf2 == gold);
        if (rfs == alt) return b2u(crf1 == gold or crf2 == gold);
        return 1 + 2 * b2u(crf1 == gold or crf2 == gold);
    }
    if (t.avail_u) {
        if (aboveIntra(t) or (a[0] == last and aboveSingle(t))) return 2;
        if (aboveSingle(t)) return 4 * b2u(a[0] == gold);
        return 3 * b2u(a[0] == gold or a[1] == gold);
    }
    if (t.avail_l) {
        if (leftIntra(t) or (l[0] == last and leftSingle(t))) return 2;
        if (leftSingle(t)) return 4 * b2u(l[0] == gold);
        return 3 * b2u(l[0] == gold or l[1] == gold);
    }
    return 2;
}

/// §6.4.18.
fn assignMv(t: *Tile, compound: bool) Error!void {
    t.mv[1] = zero;
    for (0..@as(usize, @intFromBool(compound)) + 1) |i| {
        t.mv[i] = switch (t.m.y_mode) {
            tile.newmv => try readMv(t, i),
            tile.nearestmv => t.nearest_mv[i],
            tile.nearmv => t.near_mv[i],
            else => zero,
        };
    }
}

fn useMvHp(v: Mv) bool {
    return (@abs(v[0]) >> 3) < 8 and (@abs(v[1]) >> 3) < 8;
}

/// §6.4.19.
fn readMv(t: *Tile, i: usize) Error!Mv {
    const f = t.f;
    const hp = f.h.allow_high_precision_mv and useMvHp(t.best_mv[i]);
    var diff = zero;
    const joint = t.tree(&tile.mv_joint_tree, &f.p.mv_joint);
    f.counts.mv_joint[joint] += 1;
    if (joint == 2 or joint == 3) diff[0] = readMvComponent(t, 0, hp);
    if (joint == 1 or joint == 3) diff[1] = readMvComponent(t, 1, hp);
    const mv: Mv = .{ t.best_mv[i][0] + diff[0], t.best_mv[i][1] + diff[1] };
    // libvpx's is_mv_valid: MV_LOW < v < MV_UPP.
    for (mv) |v| if (v <= -(1 << 14) or v >= (1 << 14) - 1) return error.Malformed;
    return mv;
}

/// §6.4.20.
fn readMvComponent(t: *Tile, comp: usize, hp: bool) i32 {
    const f = t.f;
    const c = f.counts;
    const sign = t.bit(f.p.mv_sign[comp]);
    c.mv_sign[comp][@intFromBool(sign)] += 1;
    const class = t.tree(&tile.mv_class_tree, &f.p.mv_class[comp]);
    c.mv_class[comp][class] += 1;
    var mag: i32 = undefined;
    if (class == 0) {
        const b0 = t.bit(f.p.mv_class0_bit[comp]);
        c.mv_class0_bit[comp][@intFromBool(b0)] += 1;
        const fr = t.tree(&tile.mv_fr_tree, &f.p.mv_class0_fr[comp][@intFromBool(b0)]);
        c.mv_class0_fr[comp][@intFromBool(b0)][fr] += 1;
        // Counted read or not: libvpx counts the 1 it assumes (ffmpeg: "bug in libvpx").
        const h: u1 = if (hp) @intFromBool(t.bit(f.p.mv_class0_hp[comp])) else 1;
        c.mv_class0_hp[comp][h] += 1;
        mag = ((@as(i32, @intFromBool(b0)) << 3) | (@as(i32, fr) << 1) | h) + 1;
    } else {
        var d: i32 = 0;
        for (0..class) |i| {
            const b = t.bit(f.p.mv_bits[comp][i]);
            c.mv_bits[comp][i][@intFromBool(b)] += 1;
            d |= @as(i32, @intFromBool(b)) << @intCast(i);
        }
        mag = @as(i32, 2) << @intCast(class + 2);
        const fr = t.tree(&tile.mv_fr_tree, &f.p.mv_fr[comp]);
        c.mv_fr[comp][fr] += 1;
        const h: u1 = if (hp) @intFromBool(t.bit(f.p.mv_hp[comp])) else 1;
        c.mv_hp[comp][h] += 1;
        mag += ((d << 3) | (@as(i32, fr) << 1) | h) + 1;
    }
    return if (sign) -mag else mag;
}

fn inside(t: *const Tile, r: i64, c: i64) bool {
    return r >= 0 and r < t.f.mi_rows and c >= t.col_start and c < t.col_end;
}

/// §6.5.1: the two candidates for `ref` (`block` a sub-block, or -1 for the whole), and its mode context.
fn findMvRefs(t: *Tile, ref: i8, block: i32) Error!void {
    const f = t.f;
    t.ref_mv_count = 0;
    t.ref_list_mv = .{ zero, zero };
    var different = false;
    var counter: usize = 0;
    const search = tables.mv_ref_blocks[@as(usize, t.m.size) * 16 ..][0..16];
    for (0..2) |i| {
        const r = @as(i64, t.mi_row) + search[2 * i];
        const c = @as(i64, t.mi_col) + search[2 * i + 1];
        if (!inside(t, r, c)) continue;
        const cand = f.miAt(@intCast(r), @intCast(c));
        different = true;
        counter += tables.mode_2_counter[cand.y_mode];
        for (0..2) |j| if (cand.ref_frame[j] == ref) {
            // §6.5.11's get_sub_block_mv.
            const idx: usize = if (block >= 0) tables.idx_n_column_to_subblock[@as(usize, @intCast(block)) * 2 + @intFromBool(search[2 * i + 1] == 0)] else 3;
            addMv(t, cand.sub_mvs[j][idx]);
            break;
        };
    }
    for (2..8) |i| {
        const r = @as(i64, t.mi_row) + search[2 * i];
        const c = @as(i64, t.mi_col) + search[2 * i + 1];
        if (!inside(t, r, c)) continue;
        different = true;
        sameRefAdd(t, f.miAt(@intCast(r), @intCast(c)), ref);
    }
    const prev: ?*const tile.ModeInfo = if (f.prev_mi) |p| &p[t.mi_row * f.mi_cols + t.mi_col] else null;
    if (prev) |p| sameRefAdd(t, p, ref);
    if (different) {
        for (0..8) |i| {
            const r = @as(i64, t.mi_row) + search[2 * i];
            const c = @as(i64, t.mi_col) + search[2 * i + 1];
            if (!inside(t, r, c)) continue;
            diffRefAdd(t, f.miAt(@intCast(r), @intCast(c)), ref);
        }
    }
    if (prev) |p| diffRefAdd(t, p, ref);
    const ctx = counter_to_context[counter];
    if (ctx >= 7) return error.Malformed;
    t.mode_context[@intCast(ref)] = ctx;
    for (&t.ref_list_mv) |*v| {
        v[0] = clampRow(t, v[0], 128);
        v[1] = clampCol(t, v[1], 128);
    }
}

/// §6.5.6.
fn addMv(t: *Tile, mv: Mv) void {
    if (t.ref_mv_count >= 2) return;
    if (t.ref_mv_count > 0 and mv[0] == t.ref_list_mv[0][0] and mv[1] == t.ref_list_mv[0][1]) return;
    t.ref_list_mv[t.ref_mv_count] = mv;
    t.ref_mv_count += 1;
}

/// §6.5.7.
fn sameRefAdd(t: *Tile, cand: *const tile.ModeInfo, ref: i8) void {
    for (0..2) |j| if (cand.ref_frame[j] == ref) {
        addMv(t, cand.mv[j]);
        return;
    };
}

/// §6.5.8, §6.5.9.
fn diffRefAdd(t: *Tile, cand: *const tile.ModeInfo, ref: i8) void {
    const sb = &t.f.h.ref_frame_sign_bias;
    const same = cand.mv[0][0] == cand.mv[1][0] and cand.mv[0][1] == cand.mv[1][1];
    for (0..2) |j| {
        const fr = cand.ref_frame[j];
        if (fr <= ref_intra or fr == ref) continue;
        if (j == 1 and same) continue;
        var mv = cand.mv[j];
        if (sb[@intCast(fr)] != sb[@intCast(ref)]) mv = .{ -mv[0], -mv[1] };
        addMv(t, mv);
    }
}

/// §6.5.4, §6.5.5: a vector kept within `border` eighths past the frame's edges.
fn clampRow(t: *const Tile, v: i32, border: i32) i32 {
    const bh: i32 = tables.num_8x8_blocks_high_lookup[t.m.size];
    const top = -(@as(i32, @intCast(t.mi_row)) * 8 * 8);
    const bottom = (@as(i32, @intCast(t.f.mi_rows)) - bh - @as(i32, @intCast(t.mi_row))) * 8 * 8;
    return std.math.clamp(v, top - border, bottom + border);
}

fn clampCol(t: *const Tile, v: i32, border: i32) i32 {
    const bw: i32 = tables.num_8x8_blocks_wide_lookup[t.m.size];
    const left = -(@as(i32, @intCast(t.mi_col)) * 8 * 8);
    const right = (@as(i32, @intCast(t.f.mi_cols)) - bw - @as(i32, @intCast(t.mi_col))) * 8 * 8;
    return std.math.clamp(v, left - border, right + border);
}

/// §6.5.12.
fn findBestRefMvs(t: *Tile, list: usize) void {
    for (&t.ref_list_mv) |*v| {
        var d = v.*;
        if (!t.f.h.allow_high_precision_mv or !useMvHp(d)) {
            for (&d) |*x| {
                if (x.* & 1 != 0) x.* += if (x.* > 0) -1 else 1;
            }
        }
        v[0] = clampRow(t, d[0], (160 - 4) << 3);
        v[1] = clampCol(t, d[1], (160 - 4) << 3);
    }
    t.nearest_mv[list] = t.ref_list_mv[0];
    t.near_mv[list] = t.ref_list_mv[1];
    t.best_mv[list] = t.ref_list_mv[0];
}

fn eq(a: Mv, b: Mv) bool {
    return a[0] == b[0] and a[1] == b[1];
}

/// §6.5.14.
fn appendSub8x8Mvs(t: *Tile, block: usize, list: usize) Error!void {
    try findMvRefs(t, t.m.ref_frame[list], @intCast(block));
    var out: [3]Mv = undefined;
    var dst: usize = 0;
    if (block == 0) {
        out[0] = t.ref_list_mv[0];
        out[1] = t.ref_list_mv[1];
        dst = 2;
    } else if (block <= 2) {
        out[0] = t.block_mvs[list][0];
        dst = 1;
    } else {
        out[0] = t.block_mvs[list][2];
        dst = 1;
        var idx: i32 = 1;
        while (idx >= 0 and dst < 2) : (idx -= 1) {
            const v = t.block_mvs[list][@intCast(idx)];
            if (!eq(v, out[0])) {
                out[dst] = v;
                dst += 1;
            }
        }
    }
    for (0..2) |n| if (dst < 2 and !eq(t.ref_list_mv[n], out[0])) {
        out[dst] = t.ref_list_mv[n];
        dst += 1;
    };
    if (dst < 2) {
        out[dst] = zero;
        dst += 1;
    }
    t.nearest_mv[list] = out[0];
    t.near_mv[list] = out[1];
}

/// §8.5.2: the `w` × `h` samples at `x`, `y` of `plane` predicted from the block's references.
pub fn predict(t: *Tile, plane: usize, x: u32, y: u32, w: u32, h: u32, block: usize) Error!void {
    const f = t.f;
    const hd = f.h;
    const compound = t.m.ref_frame[1] > ref_intra;
    const sx: u5 = if (plane > 0) hd.subsampling_x else 0;
    const sy: u5 = if (plane > 0) hd.subsampling_y else 0;
    for (0..@as(usize, @intFromBool(compound)) + 1) |list| {
        // §8.5.2.1.
        const bm = &t.block_mvs[list];
        var mv: Mv = bm[block];
        if (plane > 0 and t.m.size < tile.block_8x8) {
            if (sx == 0 and sy == 1) {
                for (0..2) |c| mv[c] = q2(bm[block][c] + bm[block + 2][c]);
            } else if (sx == 1 and sy == 0) {
                for (0..2) |c| mv[c] = q2(bm[block][c] + bm[block + 1][c]);
            } else if (sx == 1 and sy == 1) {
                for (0..2) |c| mv[c] = q4(bm[0][c] + bm[1][c] + bm[2][c] + bm[3][c]);
            }
        }
        // §8.5.2.2.
        const bh: i32 = tables.num_8x8_blocks_high_lookup[t.m.size];
        const bw: i32 = tables.num_8x8_blocks_wide_lookup[t.m.size];
        const mi_row: i32 = @intCast(t.mi_row);
        const mi_col: i32 = @intCast(t.mi_col);
        const top = (-(mi_row * 8) * 16) >> sy;
        const bottom = ((@as(i32, @intCast(f.mi_rows)) - bh - mi_row) * 8 * 16) >> sy;
        const left = (-(mi_col * 8) * 16) >> sx;
        const right = ((@as(i32, @intCast(f.mi_cols)) - bw - mi_col) * 8 * 16) >> sx;
        const spel_left = (4 + ((bw * 8) >> sx)) << 4;
        const spel_right = spel_left - 16;
        const spel_top = (4 + ((bh * 8) >> sy)) << 4;
        const spel_bottom = spel_top - 16;
        const clamped: [2]i32 = .{
            std.math.clamp((2 * mv[0]) >> sy, top - spel_top, bottom + spel_bottom),
            std.math.clamp((2 * mv[1]) >> sx, left - spel_left, right + spel_right),
        };
        // §8.5.2.3, §8.5.2.4.
        const rf = f.refs[@intCast(t.m.ref_frame[list])] orelse return error.Malformed;
        if (!inter.Scale.valid(rf.width, rf.height, hd.width, hd.height)) return error.Malformed;
        const scale = inter.Scale.of(rf.width, rf.height, hd.width, hd.height);
        const st = inter.start(x, y, x << sx, y << sy, clamped, scale);
        const ref: inter.Ref = .{
            .plane = rf.planes[plane],
            .last_x = ((@as(u32, rf.width) + (@as(u32, 1) << sx) - 1) >> sx) - 1,
            .last_y = ((@as(u32, rf.height) + (@as(u32, 1) << sy) - 1) >> sy) - 1,
        };
        inter.block(t.pred[list][0 .. w * h], &t.inter_tmp, ref, st, w, h, t.m.interp_filter, hd.bit_depth);
    }
    const dst = f.planes[plane];
    for (0..h) |i| for (0..w) |j| {
        const p0 = t.pred[0][i * w + j];
        dst.ptr(x + j, y + i).* = if (compound) @intCast((@as(u32, p0) + t.pred[1][i * w + j] + 1) >> 1) else p0;
    };
}

fn q2(v: i32) i32 {
    return @divTrunc(if (v < 0) v - 1 else v + 1, 2);
}

fn q4(v: i32) i32 {
    return @divTrunc(if (v < 0) v - 2 else v + 2, 4);
}
