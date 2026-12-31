// SPDX-License-Identifier: MIT

//! An inter frame's block mode info (AV1 §5.11.18–§5.11.33, §8.3.2's
//! contexts): segment ids predicted from the frame before, skip mode,
//! intra or inter, the reference frames, the inter mode and its motion
//! vectors (their candidates from mvpred.zig), inter-intra, the motion
//! mode, the compound type and the interpolation filters. What it reads
//! is left in the tile's block state for mc.zig to predict from.

const std = @import("std");
const t = @import("tables.zig");
const decode = @import("decode.zig");
const mvpred = @import("mvpred.zig");

const Tile = decode.Tile;
const Mv = decode.Mv;
const NONE = decode.NONE;

/// The left and above blocks' references (§5.11.18's LeftRefFrame...).
pub const Nb = struct {
    left: [2]i8 = .{ t.INTRA_FRAME, NONE },
    above: [2]i8 = .{ t.INTRA_FRAME, NONE },
    avail_l: bool = false,
    avail_u: bool = false,

    fn leftIntra(n: Nb) bool {
        return n.left[0] <= t.INTRA_FRAME;
    }
    fn aboveIntra(n: Nb) bool {
        return n.above[0] <= t.INTRA_FRAME;
    }
    fn leftSingle(n: Nb) bool {
        return n.left[1] <= t.INTRA_FRAME;
    }
    fn aboveSingle(n: Nb) bool {
        return n.above[1] <= t.INTRA_FRAME;
    }

    fn count(n: Nb, ref: i8) u32 {
        var c: u32 = 0;
        if (n.avail_u) {
            if (n.above[0] == ref) c += 1;
            if (n.above[1] == ref) c += 1;
        }
        if (n.avail_l) {
            if (n.left[0] == ref) c += 1;
            if (n.left[1] == ref) c += 1;
        }
        return c;
    }
};

fn neighbours(tl: *const Tile) Nb {
    var n: Nb = .{ .avail_l = tl.avail_l, .avail_u = tl.avail_u };
    if (tl.avail_l) n.left = tl.mi(tl.row, tl.col - 1).ref_frame else n.left = .{ t.INTRA_FRAME, NONE };
    if (tl.avail_u) n.above = tl.mi(tl.row - 1, tl.col).ref_frame else n.above = .{ t.INTRA_FRAME, NONE };
    return n;
}

fn refCountCtx(a: u32, b: u32) usize {
    return if (a < b) 0 else if (a == b) 1 else 2;
}

fn backward(r: i8) bool {
    return r >= t.BWDREF_FRAME and r <= t.ALTREF_FRAME;
}

fn blockW(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_Wide[b]) * 4;
}

fn blockH(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_High[b]) * 4;
}

/// inter_frame_mode_info (§5.11.18).
pub fn frameModeInfo(tl: *Tile) void {
    const h = tl.h();
    const n = neighbours(tl);
    tl.skip = false;
    tl.skip_mode = false;
    tl.use_intrabc = false;
    tl.motion_mode = t.SIMPLE;
    tl.interintra = false;
    tl.compound_type = t.COMPOUND_AVERAGE;
    tl.comp_group = 0;
    tl.compound_idx = 1;
    tl.pal_y = 0;
    tl.pal_uv = 0;
    tl.filter_mode = null;
    segmentId(tl, true);
    readSkipMode(tl);
    if (tl.skip_mode) tl.skip = true else tl.readSkip();
    if (!h.seg.seg_id_pre_skip) segmentId(tl, false);
    tl.lossless = h.lossless[tl.seg];
    tl.readCdef();
    tl.readDeltaQ();
    tl.readDeltaLf();
    tl.read_deltas = false;
    readIsInter(tl, n);
    if (tl.is_inter) blockModeInfo(tl, n) else intraBlockModeInfo(tl);
}

/// inter_segment_id (§5.11.19).
fn segmentId(tl: *Tile, pre_skip: bool) void {
    const h = tl.h();
    if (!h.seg.enabled) {
        tl.seg = 0;
        return;
    }
    const predicted = predictedSegmentId(tl);
    if (!h.seg.update_map) {
        tl.seg = predicted;
        return;
    }
    if (pre_skip and !h.seg.seg_id_pre_skip) {
        tl.seg = 0;
        return;
    }
    const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
    if (!pre_skip and tl.skip) {
        setSegPred(tl, 0, bw4, bh4);
        tl.readSegmentId();
        return;
    }
    if (h.seg.temporal_update) {
        const ctx: usize = @as(usize, tl.left_seg_pred[tl.row & 31]) + tl.above_seg_pred[tl.col];
        const pred = tl.sym(&tl.cdf.segment_id_predicted[@min(ctx, 2)]);
        if (pred == 1) tl.seg = predicted else tl.readSegmentId();
        setSegPred(tl, @intCast(pred), bw4, bh4);
    } else {
        tl.readSegmentId();
    }
}

fn setSegPred(tl: *Tile, v: u8, bw4: usize, bh4: usize) void {
    for (0..bw4) |i| if (tl.col + i < tl.above_seg_pred.len) {
        tl.above_seg_pred[tl.col + i] = v;
    };
    for (0..bh4) |i| tl.left_seg_pred[(tl.row + i) & 31] = v;
}

/// get_segment_id: the least id of PrevSegmentIds under the block.
fn predictedSegmentId(tl: *const Tile) u3 {
    const f = tl.f;
    const prev = if (f.ctx) |c| c.prev_segment_ids else &.{};
    if (prev.len == 0) return 0;
    const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
    const xm = @min(f.h.mi_cols - tl.col, bw4);
    const ym = @min(f.h.mi_rows - tl.row, bh4);
    var seg: u8 = 7;
    for (0..ym) |y| for (0..xm) |x| {
        seg = @min(seg, prev[(tl.row + y) * f.h.mi_cols + tl.col + x]);
    };
    return @intCast(@min(seg, 7));
}

/// read_skip_mode (§5.11.10).
fn readSkipMode(tl: *Tile) void {
    const h = tl.h();
    tl.skip_mode = false;
    if (tl.segActive(t.SEG_LVL_SKIP) or tl.segActive(t.SEG_LVL_REF_FRAME) or tl.segActive(t.SEG_LVL_GLOBALMV) or
        !h.skip_mode_present or blockW(tl.size) < 8 or blockH(tl.size) < 8) return;
    var ctx: usize = 0;
    if (tl.avail_u) ctx += @intFromBool(tl.mi(tl.row - 1, tl.col).skip_mode);
    if (tl.avail_l) ctx += @intFromBool(tl.mi(tl.row, tl.col - 1).skip_mode);
    tl.skip_mode = tl.sym(&tl.cdf.skip_mode[ctx]) == 1;
}

/// read_is_inter (§5.11.20).
fn readIsInter(tl: *Tile, n: Nb) void {
    const h = tl.h();
    if (tl.skip_mode) {
        tl.is_inter = true;
    } else if (tl.segActive(t.SEG_LVL_REF_FRAME)) {
        tl.is_inter = h.seg.feature_data[tl.seg][t.SEG_LVL_REF_FRAME] != t.INTRA_FRAME;
    } else if (tl.segActive(t.SEG_LVL_GLOBALMV)) {
        tl.is_inter = true;
    } else {
        const ctx: usize = if (n.avail_u and n.avail_l)
            (if (n.leftIntra() and n.aboveIntra()) 3 else @intFromBool(n.leftIntra() or n.aboveIntra()))
        else if (n.avail_u or n.avail_l)
            2 * @as(usize, @intFromBool(if (n.avail_u) n.aboveIntra() else n.leftIntra()))
        else
            0;
        tl.is_inter = tl.sym(&tl.cdf.is_inter[ctx]) == 1;
    }
}

/// intra_block_mode_info (§5.11.22).
fn intraBlockModeInfo(tl: *Tile) void {
    tl.ref_frame = .{ t.INTRA_FRAME, NONE };
    tl.y_mode = @intCast(tl.sym(&tl.cdf.y_mode[t.Size_Group[tl.size]]));
    tl.intraInfo();
}

/// inter_block_mode_info (§5.11.23).
fn blockModeInfo(tl: *Tile, n: Nb) void {
    const h = tl.h();
    tl.pal_y = 0;
    tl.pal_uv = 0;
    readRefFrames(tl, n);
    const compound = tl.ref_frame[1] > t.INTRA_FRAME;
    mvpred.findMvStack(tl, compound);
    if (tl.skip_mode) {
        tl.y_mode = t.NEAREST_NEARESTMV;
    } else if (tl.segActive(t.SEG_LVL_SKIP) or tl.segActive(t.SEG_LVL_GLOBALMV)) {
        tl.y_mode = t.GLOBALMV;
    } else if (compound) {
        const ctx = t.Compound_Mode_Ctx_Map[tl.ref_mv_ctx >> 1][@min(tl.new_mv_ctx, t.COMP_NEWMV_CTXS - 1)];
        tl.y_mode = @intCast(t.NEAREST_NEARESTMV + tl.sym(&tl.cdf.compound_mode[ctx]));
    } else {
        if (tl.sym(&tl.cdf.new_mv[tl.new_mv_ctx]) == 0) {
            tl.y_mode = t.NEWMV;
        } else if (tl.sym(&tl.cdf.zero_mv[tl.zero_mv_ctx]) == 0) {
            tl.y_mode = t.GLOBALMV;
        } else {
            tl.y_mode = if (tl.sym(&tl.cdf.ref_mv[tl.ref_mv_ctx]) == 0) t.NEARESTMV else t.NEARMV;
        }
    }
    tl.ref_mv_idx = 0;
    if (tl.y_mode == t.NEWMV or tl.y_mode == t.NEW_NEWMV) {
        for (0..2) |idx| {
            if (tl.num_mv_found > idx + 1) {
                if (tl.sym(&tl.cdf.drl_mode[tl.drl_ctx[idx]]) == 0) {
                    tl.ref_mv_idx = idx;
                    break;
                }
                tl.ref_mv_idx = idx + 1;
            }
        }
    } else if (hasNearMv(tl.y_mode)) {
        tl.ref_mv_idx = 1;
        for (1..3) |idx| {
            if (tl.num_mv_found > idx + 1) {
                if (tl.sym(&tl.cdf.drl_mode[tl.drl_ctx[idx]]) == 0) {
                    tl.ref_mv_idx = idx;
                    break;
                }
                tl.ref_mv_idx = idx + 1;
            }
        }
    }
    assignMv(tl, compound);
    readInterIntra(tl, compound);
    readMotionMode(tl, compound);
    readCompoundType(tl, compound);
    if (h.interpolation_filter == t.SWITCHABLE) {
        const dual = tl.f.seq.enable_dual_filter;
        for (0..@as(usize, if (dual) 2 else 1)) |dir| {
            tl.interp[dir] = if (needsInterpFilter(tl)) @intCast(tl.sym(&tl.cdf.interp_filter[interpCtx(tl, dir)])) else t.EIGHTTAP;
        }
        if (!dual) tl.interp[1] = tl.interp[0];
    } else {
        tl.interp = .{ h.interpolation_filter, h.interpolation_filter };
    }
}

fn hasNearMv(mode: u8) bool {
    return mode == t.NEARMV or mode == t.NEAR_NEARMV or mode == t.NEAR_NEWMV or mode == t.NEW_NEARMV;
}

fn needsInterpFilter(tl: *const Tile) bool {
    const large = @min(blockW(tl.size), blockH(tl.size)) >= 8;
    const h = tl.h();
    if (tl.skip_mode or tl.motion_mode == t.LOCALWARP) return false;
    if (large and tl.y_mode == t.GLOBALMV) return h.gm_type[@intCast(tl.ref_frame[0])] == t.TRANSLATION;
    if (large and tl.y_mode == t.GLOBAL_GLOBALMV)
        return h.gm_type[@intCast(tl.ref_frame[0])] == t.TRANSLATION or h.gm_type[@intCast(tl.ref_frame[1])] == t.TRANSLATION;
    return true;
}

fn interpCtx(tl: *const Tile, dir: usize) usize {
    var ctx: usize = ((dir & 1) * 2 + @as(usize, @intFromBool(tl.ref_frame[1] > t.INTRA_FRAME))) * 4;
    var left: usize = 3;
    var above: usize = 3;
    if (tl.avail_l) {
        const m = tl.mi(tl.row, tl.col - 1);
        if (m.ref_frame[0] == tl.ref_frame[0] or m.ref_frame[1] == tl.ref_frame[0]) left = m.interp[dir];
    }
    if (tl.avail_u) {
        const m = tl.mi(tl.row - 1, tl.col);
        if (m.ref_frame[0] == tl.ref_frame[0] or m.ref_frame[1] == tl.ref_frame[0]) above = m.interp[dir];
    }
    if (left == above) ctx += left else if (left == 3) ctx += above else if (above == 3) ctx += left else ctx += 3;
    return @min(ctx, 15);
}

/// read_ref_frames (§5.11.25).
fn readRefFrames(tl: *Tile, n: Nb) void {
    const h = tl.h();
    if (tl.skip_mode) {
        tl.ref_frame = .{ @intCast(h.skip_mode_frame[0]), @intCast(h.skip_mode_frame[1]) };
        return;
    }
    if (tl.segActive(t.SEG_LVL_REF_FRAME)) {
        tl.ref_frame = .{ @intCast(std.math.clamp(h.seg.feature_data[tl.seg][t.SEG_LVL_REF_FRAME], 0, t.ALTREF_FRAME)), NONE };
        return;
    }
    if (tl.segActive(t.SEG_LVL_SKIP) or tl.segActive(t.SEG_LVL_GLOBALMV)) {
        tl.ref_frame = .{ t.LAST_FRAME, NONE };
        return;
    }
    const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
    var comp = false;
    if (h.reference_select and @min(bw4, bh4) >= 2) comp = tl.sym(&tl.cdf.comp_mode[compModeCtx(n)]) == 1;
    const c = struct {
        fn last12(x: Nb) usize {
            return refCountCtx(x.count(t.LAST_FRAME) + x.count(t.LAST2_FRAME), x.count(t.LAST3_FRAME) + x.count(t.GOLDEN_FRAME));
        }
        fn last1(x: Nb) usize {
            return refCountCtx(x.count(t.LAST_FRAME), x.count(t.LAST2_FRAME));
        }
        fn last3(x: Nb) usize {
            return refCountCtx(x.count(t.LAST3_FRAME), x.count(t.GOLDEN_FRAME));
        }
        fn bwd(x: Nb) usize {
            return refCountCtx(x.count(t.BWDREF_FRAME) + x.count(t.ALTREF2_FRAME), x.count(t.ALTREF_FRAME));
        }
        fn bwd1(x: Nb) usize {
            return refCountCtx(x.count(t.BWDREF_FRAME), x.count(t.ALTREF2_FRAME));
        }
        fn fwdBwd(x: Nb) usize {
            const fwd = x.count(t.LAST_FRAME) + x.count(t.LAST2_FRAME) + x.count(t.LAST3_FRAME) + x.count(t.GOLDEN_FRAME);
            const bk = x.count(t.BWDREF_FRAME) + x.count(t.ALTREF2_FRAME) + x.count(t.ALTREF_FRAME);
            return refCountCtx(fwd, bk);
        }
        fn uni1(x: Nb) usize {
            return refCountCtx(x.count(t.LAST2_FRAME), x.count(t.LAST3_FRAME) + x.count(t.GOLDEN_FRAME));
        }
    };
    if (comp) {
        const uni = tl.sym(&tl.cdf.comp_ref_type[compRefTypeCtx(n)]) == t.UNIDIR_COMP_REFERENCE;
        if (uni) {
            if (tl.sym(&tl.cdf.uni_comp_ref[c.fwdBwd(n)][0]) == 1) {
                tl.ref_frame = .{ t.BWDREF_FRAME, t.ALTREF_FRAME };
            } else if (tl.sym(&tl.cdf.uni_comp_ref[c.uni1(n)][1]) == 1) {
                tl.ref_frame = if (tl.sym(&tl.cdf.uni_comp_ref[c.last3(n)][2]) == 1) .{ t.LAST_FRAME, t.GOLDEN_FRAME } else .{ t.LAST_FRAME, t.LAST3_FRAME };
            } else {
                tl.ref_frame = .{ t.LAST_FRAME, t.LAST2_FRAME };
            }
        } else {
            if (tl.sym(&tl.cdf.comp_ref[c.last12(n)][0]) == 0) {
                tl.ref_frame[0] = if (tl.sym(&tl.cdf.comp_ref[c.last1(n)][1]) == 1) t.LAST2_FRAME else t.LAST_FRAME;
            } else {
                tl.ref_frame[0] = if (tl.sym(&tl.cdf.comp_ref[c.last3(n)][2]) == 1) t.GOLDEN_FRAME else t.LAST3_FRAME;
            }
            if (tl.sym(&tl.cdf.comp_bwd_ref[c.bwd(n)][0]) == 0) {
                tl.ref_frame[1] = if (tl.sym(&tl.cdf.comp_bwd_ref[c.bwd1(n)][1]) == 1) t.ALTREF2_FRAME else t.BWDREF_FRAME;
            } else {
                tl.ref_frame[1] = t.ALTREF_FRAME;
            }
        }
    } else {
        if (tl.sym(&tl.cdf.single_ref[c.fwdBwd(n)][0]) == 1) {
            if (tl.sym(&tl.cdf.single_ref[c.bwd(n)][1]) == 0) {
                tl.ref_frame[0] = if (tl.sym(&tl.cdf.single_ref[c.bwd1(n)][5]) == 1) t.ALTREF2_FRAME else t.BWDREF_FRAME;
            } else {
                tl.ref_frame[0] = t.ALTREF_FRAME;
            }
        } else {
            if (tl.sym(&tl.cdf.single_ref[c.last12(n)][2]) == 1) {
                tl.ref_frame[0] = if (tl.sym(&tl.cdf.single_ref[c.last3(n)][4]) == 1) t.GOLDEN_FRAME else t.LAST3_FRAME;
            } else {
                tl.ref_frame[0] = if (tl.sym(&tl.cdf.single_ref[c.last1(n)][3]) == 1) t.LAST2_FRAME else t.LAST_FRAME;
            }
        }
        tl.ref_frame[1] = NONE;
    }
}

fn compModeCtx(n: Nb) usize {
    if (n.avail_u and n.avail_l) {
        if (n.aboveSingle() and n.leftSingle()) return @intFromBool(backward(n.above[0]) != backward(n.left[0]));
        if (n.aboveSingle()) return 2 + @as(usize, @intFromBool(backward(n.above[0]) or n.aboveIntra()));
        if (n.leftSingle()) return 2 + @as(usize, @intFromBool(backward(n.left[0]) or n.leftIntra()));
        return 4;
    }
    if (n.avail_u) return if (n.aboveSingle()) @intFromBool(backward(n.above[0])) else 3;
    if (n.avail_l) return if (n.leftSingle()) @intFromBool(backward(n.left[0])) else 3;
    return 1;
}

fn sameDir(a: i8, b: i8) bool {
    return (a >= t.BWDREF_FRAME) == (b >= t.BWDREF_FRAME);
}

fn compRefTypeCtx(n: Nb) usize {
    const above_comp = n.avail_u and !n.aboveIntra() and !n.aboveSingle();
    const left_comp = n.avail_l and !n.leftIntra() and !n.leftSingle();
    const above_uni = above_comp and sameDir(n.above[0], n.above[1]);
    const left_uni = left_comp and sameDir(n.left[0], n.left[1]);
    if (n.avail_u and !n.aboveIntra() and n.avail_l and !n.leftIntra()) {
        const same: usize = @intFromBool(sameDir(n.above[0], n.left[0]));
        if (!above_comp and !left_comp) return 1 + 2 * same;
        if (!above_comp) return if (!left_uni) 1 else 3 + same;
        if (!left_comp) return if (!above_uni) 1 else 3 + same;
        if (!above_uni and !left_uni) return 0;
        if (!above_uni or !left_uni) return 2;
        return 3 + @as(usize, @intFromBool((n.above[0] == t.BWDREF_FRAME) == (n.left[0] == t.BWDREF_FRAME)));
    }
    if (n.avail_u and n.avail_l) {
        if (above_comp) return 1 + 2 * @as(usize, @intFromBool(above_uni));
        if (left_comp) return 1 + 2 * @as(usize, @intFromBool(left_uni));
        return 2;
    }
    if (above_comp) return 4 * @as(usize, @intFromBool(above_uni));
    if (left_comp) return 4 * @as(usize, @intFromBool(left_uni));
    return 2;
}

/// get_mode( refList ).
fn modeOf(y_mode: u8, list: usize) u8 {
    if (list == 0) {
        if (y_mode < t.NEAREST_NEARESTMV) return y_mode;
        return switch (y_mode) {
            t.NEW_NEWMV, t.NEW_NEARESTMV, t.NEW_NEARMV => t.NEWMV,
            t.NEAREST_NEARESTMV, t.NEAREST_NEWMV => t.NEARESTMV,
            t.NEAR_NEARMV, t.NEAR_NEWMV => t.NEARMV,
            else => t.GLOBALMV,
        };
    }
    return switch (y_mode) {
        t.NEW_NEWMV, t.NEAREST_NEWMV, t.NEAR_NEWMV => t.NEWMV,
        t.NEAREST_NEARESTMV, t.NEW_NEARESTMV => t.NEARESTMV,
        t.NEAR_NEARMV, t.NEW_NEARMV => t.NEARMV,
        else => t.GLOBALMV,
    };
}

/// assign_mv (§5.11.26).
fn assignMv(tl: *Tile, compound: bool) void {
    for (0..@as(usize, if (compound) 2 else 1)) |i| {
        const mode = modeOf(tl.y_mode, i);
        var pred: Mv = undefined;
        if (mode == t.GLOBALMV) {
            pred = tl.global_mvs[i];
        } else {
            var pos: usize = if (mode == t.NEARESTMV) 0 else tl.ref_mv_idx;
            if (mode == t.NEWMV and tl.num_mv_found <= 1) pos = 0;
            pred = tl.stack[@min(pos, t.MAX_REF_MV_STACK_SIZE - 1)][i];
        }
        tl.mv[i] = if (mode == t.NEWMV) readMv(tl, pred, 0) else pred;
    }
}

/// read_mv (§5.11.32): the difference from `pred`.
fn readMv(tl: *Tile, pred: Mv, ctx: usize) Mv {
    var diff: Mv = .{ 0, 0 };
    const joint = tl.sym(&tl.cdf.mv_joint[ctx]);
    if (joint == t.MV_JOINT_HZVNZ or joint == t.MV_JOINT_HNZVNZ) diff[0] = readMvComponent(tl, ctx, 0);
    if (joint == t.MV_JOINT_HNZVZ or joint == t.MV_JOINT_HNZVNZ) diff[1] = readMvComponent(tl, ctx, 1);
    return .{ pred[0] + diff[0], pred[1] + diff[1] };
}

fn readMvComponent(tl: *Tile, ctx: usize, comp: usize) i32 {
    const h = tl.h();
    const sign = tl.sym(&tl.cdf.mv_sign[ctx][comp]) == 1;
    const class = tl.sym(&tl.cdf.mv_class[ctx][comp]);
    var mag: i32 = undefined;
    if (class == t.MV_CLASS_0) {
        const bit = tl.sym(&tl.cdf.mv_class0_bit[ctx][comp]);
        const fr: u32 = if (h.force_integer_mv) 3 else tl.sym(&tl.cdf.mv_class0_fr[ctx][comp][bit]);
        const hp: u32 = if (h.allow_high_precision_mv) tl.sym(&tl.cdf.mv_class0_hp[ctx][comp]) else 1;
        mag = @intCast(((bit << 3) | (fr << 1) | hp) + 1);
    } else {
        var d: u32 = 0;
        for (0..class) |i| d |= tl.sym(&tl.cdf.mv_bit[ctx][comp][i]) << @intCast(i);
        mag = @as(i32, t.CLASS0_SIZE) << @intCast(class + 2);
        const fr: u32 = if (h.force_integer_mv) 3 else tl.sym(&tl.cdf.mv_fr[ctx][comp]);
        const hp: u32 = if (h.allow_high_precision_mv) tl.sym(&tl.cdf.mv_hp[ctx][comp]) else 1;
        mag += @intCast(((d << 3) | (fr << 1) | hp) + 1);
    }
    return if (sign) -mag else mag;
}

/// An intra frame's intra block copy (§5.11.7): its vector against the
/// candidates, else one a superblock up or back.
pub fn intraBlockCopy(tl: *Tile) void {
    tl.ref_frame = .{ t.INTRA_FRAME, NONE };
    mvpred.findMvStack(tl, false);
    var pred = tl.stack[0][0];
    if (pred[0] == 0 and pred[1] == 0) pred = tl.stack[1][0];
    if (pred[0] == 0 and pred[1] == 0) {
        const sb4: i32 = if (tl.f.seq.use_128x128_superblock) 32 else 16;
        if (@as(i64, @intCast(tl.row)) - sb4 < @as(i64, @intCast(tl.row_start))) {
            pred = .{ 0, -(sb4 * 4 + 256) * 8 };
        } else {
            pred = .{ -(sb4 * 4 * 8), 0 };
        }
    }
    tl.mv[0] = readMv(tl, pred, t.MV_INTRABC_CONTEXT);
}

/// read_interintra_mode (§5.11.28).
fn readInterIntra(tl: *Tile, compound: bool) void {
    tl.interintra = false;
    if (!tl.skip_mode and tl.f.seq.enable_interintra_compound and !compound and tl.size >= t.BLOCK_8X8 and tl.size <= t.BLOCK_32X32) {
        const ctx: usize = t.Size_Group[tl.size] - 1;
        tl.interintra = tl.sym(&tl.cdf.inter_intra[ctx]) == 1;
        if (tl.interintra) {
            tl.interintra_mode = @intCast(tl.sym(&tl.cdf.inter_intra_mode[ctx]));
            tl.ref_frame[1] = t.INTRA_FRAME;
            tl.angle_y = 0;
            tl.angle_uv = 0;
            tl.filter_mode = null;
            tl.wedge_interintra = tl.sym(&tl.cdf.wedge_inter_intra[tl.size]) == 1;
            if (tl.wedge_interintra) {
                tl.wedge_index = @intCast(tl.sym(&tl.cdf.wedge_index[tl.size]));
                tl.wedge_sign = 0;
            }
        }
    }
}

/// read_motion_mode (§5.11.27).
fn readMotionMode(tl: *Tile, compound: bool) void {
    const h = tl.h();
    tl.motion_mode = t.SIMPLE;
    if (tl.skip_mode or !h.is_motion_mode_switchable) return;
    if (@min(blockW(tl.size), blockH(tl.size)) < 8) return;
    if (!h.force_integer_mv and (tl.y_mode == t.GLOBALMV or tl.y_mode == t.GLOBAL_GLOBALMV)) {
        if (h.gm_type[@intCast(tl.ref_frame[0])] > t.TRANSLATION) return;
    }
    if (compound or tl.ref_frame[1] == t.INTRA_FRAME or !mvpred.hasOverlappableCandidates(tl)) return;
    mvpred.findWarpSamples(tl);
    if (h.force_integer_mv or tl.num_samples == 0 or !h.allow_warped_motion or isScaled(tl, tl.ref_frame[0])) {
        tl.motion_mode = if (tl.sym(&tl.cdf.use_obmc[tl.size]) == 1) t.OBMC else t.SIMPLE;
    } else {
        tl.motion_mode = @intCast(tl.sym(&tl.cdf.motion_mode[tl.size]));
    }
}

/// is_scaled( refFrame ).
pub fn isScaled(tl: *const Tile, ref: i8) bool {
    const f = tl.f;
    const c = f.ctx orelse return false;
    const r = c.refs[@intCast(ref - t.LAST_FRAME)];
    const fw: u64 = f.h.frame_width;
    const fh: u64 = f.h.frame_height;
    const xs = ((@as(u64, r.upscaled_width) << t.REF_SCALE_SHIFT) + fw / 2) / fw;
    const ys = ((@as(u64, r.frame_height) << t.REF_SCALE_SHIFT) + fh / 2) / fh;
    return xs != 1 << t.REF_SCALE_SHIFT or ys != 1 << t.REF_SCALE_SHIFT;
}

/// read_compound_type (§5.11.29).
fn readCompoundType(tl: *Tile, compound: bool) void {
    const seq = tl.f.seq;
    tl.comp_group = 0;
    tl.compound_idx = 1;
    if (tl.skip_mode) {
        tl.compound_type = t.COMPOUND_AVERAGE;
        return;
    }
    if (compound) {
        const n = t.Wedge_Bits[tl.size];
        if (seq.enable_masked_compound) tl.comp_group = @intCast(tl.sym(&tl.cdf.comp_group_idx[compGroupCtx(tl)]));
        if (tl.comp_group == 0) {
            if (seq.enable_jnt_comp) {
                tl.compound_idx = @intCast(tl.sym(&tl.cdf.compound_idx[compoundIdxCtx(tl)]));
                tl.compound_type = if (tl.compound_idx == 1) t.COMPOUND_AVERAGE else t.COMPOUND_DISTANCE;
            } else {
                tl.compound_type = t.COMPOUND_AVERAGE;
            }
        } else {
            tl.compound_type = if (n == 0) t.COMPOUND_DIFFWTD else @intCast(tl.sym(&tl.cdf.compound_type[tl.size]));
        }
        if (tl.compound_type == t.COMPOUND_WEDGE) {
            tl.wedge_index = @intCast(tl.sym(&tl.cdf.wedge_index[tl.size]));
            tl.wedge_sign = @intCast(tl.lit(1));
        } else if (tl.compound_type == t.COMPOUND_DIFFWTD) {
            tl.mask_type = @intCast(tl.lit(1));
        }
    } else {
        tl.compound_type = if (tl.interintra) (if (tl.wedge_interintra) t.COMPOUND_WEDGE else t.COMPOUND_INTRA) else t.COMPOUND_AVERAGE;
    }
}

fn compGroupCtx(tl: *const Tile) usize {
    var ctx: usize = 0;
    if (tl.avail_u) {
        const m = tl.mi(tl.row - 1, tl.col);
        if (m.ref_frame[1] > t.INTRA_FRAME) ctx += m.comp_group else if (m.ref_frame[0] == t.ALTREF_FRAME) ctx += 3;
    }
    if (tl.avail_l) {
        const m = tl.mi(tl.row, tl.col - 1);
        if (m.ref_frame[1] > t.INTRA_FRAME) ctx += m.comp_group else if (m.ref_frame[0] == t.ALTREF_FRAME) ctx += 3;
    }
    return @min(5, ctx);
}

fn compoundIdxCtx(tl: *const Tile) usize {
    const h = tl.h();
    const hint = h.order_hints;
    const fwd = @abs(relDist(tl, hint[@intCast(tl.ref_frame[0])], h.order_hint));
    const bck = @abs(relDist(tl, hint[@intCast(tl.ref_frame[1])], h.order_hint));
    var ctx: usize = if (fwd == bck) 3 else 0;
    if (tl.avail_u) {
        const m = tl.mi(tl.row - 1, tl.col);
        if (m.ref_frame[1] > t.INTRA_FRAME) ctx += m.compound_idx else if (m.ref_frame[0] == t.ALTREF_FRAME) ctx += 1;
    }
    if (tl.avail_l) {
        const m = tl.mi(tl.row, tl.col - 1);
        if (m.ref_frame[1] > t.INTRA_FRAME) ctx += m.compound_idx else if (m.ref_frame[0] == t.ALTREF_FRAME) ctx += 1;
    }
    return @min(ctx, t.COMPOUND_IDX_CONTEXTS - 1);
}

/// get_relative_dist.
pub fn relDist(tl: *const Tile, a: u32, b: u32) i32 {
    return @import("obu.zig").relDist(tl.f.seq, a, b);
}
