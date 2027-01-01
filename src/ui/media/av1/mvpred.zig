// SPDX-License-Identifier: MIT

//! AV1's motion vector prediction (§7.9, §7.10, §7.19): the candidate
//! stack a block's motion vectors are read against (find_mv_stack, from
//! the blocks around it, the motion field and global motion), the
//! contexts its inter syntax reads with, the samples a local warp is
//! fitted to, and the motion field: projected from the references'
//! saved vectors when a frame starts, saved from its own when it ends.

const std = @import("std");
const t = @import("tables.zig");
const obu = @import("obu.zig");
const decode = @import("decode.zig");

const Tile = decode.Tile;
const Mv = decode.Mv;
const NONE = decode.NONE;

/// The motion field's "no vector" (-1 << 15).
pub const invalid: i32 = -(1 << 15);

fn blockW(b: usize) i32 {
    return @as(i32, t.Num_4x4_Blocks_Wide[b]) * 4;
}

fn blockH(b: usize) i32 {
    return @as(i32, t.Num_4x4_Blocks_High[b]) * 4;
}

fn round2Signed(x: i64, n: u6) i64 {
    if (n == 0) return x;
    const r = @as(i64, 1) << (n - 1);
    return if (x >= 0) (x + r) >> n else -((-x + r) >> n);
}

fn inside(tl: *const Tile, r: isize, c: isize) bool {
    return tl.inside(r, c);
}

fn at(tl: *const Tile, r: isize, c: isize) *decode.Mi {
    return tl.mi(@intCast(r), @intCast(c));
}

/// The lower precision process (§7.10.2.10).
pub fn lowerPrecision(tl: *const Tile, mv: *Mv) void {
    const h = tl.h();
    if (h.allow_high_precision_mv) return;
    for (mv) |*v| {
        if (h.force_integer_mv) {
            const a: i32 = @intCast(@min(@abs(v.*), 1 << 20));
            const a_int = (a + 3) >> 3;
            v.* = if (v.* > 0) a_int << 3 else -(a_int << 3);
        } else if (v.* & 1 != 0) {
            v.* += if (v.* > 0) -1 else 1;
        }
    }
}

/// The setup global mv process (§7.10.2.1).
fn globalMv(tl: *const Tile, list: usize) Mv {
    const h = tl.h();
    const ref = tl.ref_frame[list];
    var mv: Mv = .{ 0, 0 };
    if (ref > t.INTRA_FRAME) {
        const r: usize = @intCast(ref);
        const typ = h.gm_type[r];
        const gm = h.gm_params[r];
        if (typ == t.TRANSLATION) {
            mv = .{ gm[0] >> (t.WARPEDMODEL_PREC_BITS - 3), gm[1] >> (t.WARPEDMODEL_PREC_BITS - 3) };
        } else if (typ != t.IDENTITY) {
            const x: i64 = @as(i64, @intCast(tl.col)) * 4 + @divTrunc(blockW(tl.size), 2) - 1;
            const y: i64 = @as(i64, @intCast(tl.row)) * 4 + @divTrunc(blockH(tl.size), 2) - 1;
            const xc = (@as(i64, gm[2]) - (1 << t.WARPEDMODEL_PREC_BITS)) * x + @as(i64, gm[3]) * y + gm[0];
            const yc = @as(i64, gm[4]) * x + (@as(i64, gm[5]) - (1 << t.WARPEDMODEL_PREC_BITS)) * y + gm[1];
            if (h.allow_high_precision_mv) {
                mv = .{ clampMv(round2Signed(yc, t.WARPEDMODEL_PREC_BITS - 3)), clampMv(round2Signed(xc, t.WARPEDMODEL_PREC_BITS - 3)) };
            } else {
                mv = .{ clampMv(round2Signed(yc, t.WARPEDMODEL_PREC_BITS - 2) * 2), clampMv(round2Signed(xc, t.WARPEDMODEL_PREC_BITS - 2) * 2) };
            }
        }
    }
    lowerPrecision(tl, &mv);
    return mv;
}

/// Holds a hostile value inside an i32 (no conformant stream reaches it).
fn clampMv(v: i64) i32 {
    return @intCast(std.math.clamp(v, -(1 << 30), 1 << 30));
}

/// find_mv_stack (§7.10.2).
pub fn findMvStack(tl: *Tile, compound: bool) void {
    const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
    tl.num_mv_found = 0;
    tl.new_mv_count = 0;
    tl.global_mvs[0] = globalMv(tl, 0);
    tl.global_mvs[1] = if (compound) globalMv(tl, 1) else .{ 0, 0 };
    tl.found_match = false;
    scanRow(tl, -1, compound);
    var above = tl.found_match;
    tl.found_match = false;
    scanCol(tl, -1, compound);
    var left = tl.found_match;
    tl.found_match = false;
    if (@max(bw4, bh4) <= 16) scanPoint(tl, -1, @intCast(bw4), compound);
    if (tl.found_match) above = true;
    tl.close_matches = @as(usize, @intFromBool(above)) + @intFromBool(left);
    const num_nearest = tl.num_mv_found;
    const num_new = tl.new_mv_count;
    for (0..num_nearest) |i| tl.weights[i] += t.REF_CAT_LEVEL;
    tl.zero_mv_ctx = 0;
    if (tl.h().use_ref_frame_mvs) temporalScan(tl, compound);
    scanPoint(tl, -1, -1, compound);
    if (tl.found_match) above = true;
    tl.found_match = false;
    scanRow(tl, -3, compound);
    if (tl.found_match) above = true;
    tl.found_match = false;
    scanCol(tl, -3, compound);
    if (tl.found_match) left = true;
    tl.found_match = false;
    if (bh4 > 1) scanRow(tl, -5, compound);
    if (tl.found_match) above = true;
    tl.found_match = false;
    if (bw4 > 1) scanCol(tl, -5, compound);
    if (tl.found_match) left = true;
    tl.total_matches = @as(usize, @intFromBool(above)) + @intFromBool(left);
    sortStack(tl, 0, num_nearest);
    sortStack(tl, num_nearest, tl.num_mv_found);
    if (tl.num_mv_found < 2) extraSearch(tl, compound);
    contextAndClamping(tl, compound, num_new);
}

fn scanRow(tl: *Tile, delta_row_in: isize, compound: bool) void {
    const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const end4 = @min(@min(bw4, tl.f.h.mi_cols - tl.col), 16);
    var delta_row = delta_row_in;
    var delta_col: isize = 0;
    const step16 = bw4 >= 16;
    const row: isize = @intCast(tl.row);
    const col: isize = @intCast(tl.col);
    if (@abs(delta_row) > 1) {
        delta_row += row & 1;
        delta_col = 1 - (col & 1);
    }
    var i: usize = 0;
    while (i < end4) {
        const r = row + delta_row;
        const c = col + delta_col + @as(isize, @intCast(i));
        if (!inside(tl, r, c)) break;
        var len = @min(bw4, t.Num_4x4_Blocks_Wide[at(tl, r, c).size]);
        if (@abs(delta_row) > 1) len = @max(2, len);
        if (step16) len = @max(4, len);
        addCandidate(tl, r, c, compound, @intCast(len * 2));
        i += len;
    }
}

fn scanCol(tl: *Tile, delta_col_in: isize, compound: bool) void {
    const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
    const end4 = @min(@min(bh4, tl.f.h.mi_rows - tl.row), 16);
    var delta_row: isize = 0;
    var delta_col = delta_col_in;
    const step16 = bh4 >= 16;
    const row: isize = @intCast(tl.row);
    const col: isize = @intCast(tl.col);
    if (@abs(delta_col) > 1) {
        delta_row = 1 - (row & 1);
        delta_col += col & 1;
    }
    var i: usize = 0;
    while (i < end4) {
        const r = row + delta_row + @as(isize, @intCast(i));
        const c = col + delta_col;
        if (!inside(tl, r, c)) break;
        var len = @min(bh4, t.Num_4x4_Blocks_High[at(tl, r, c).size]);
        if (@abs(delta_col) > 1) len = @max(2, len);
        if (step16) len = @max(4, len);
        addCandidate(tl, r, c, compound, @intCast(len * 2));
        i += len;
    }
}

fn scanPoint(tl: *Tile, delta_row: isize, delta_col: isize, compound: bool) void {
    const r = @as(isize, @intCast(tl.row)) + delta_row;
    const c = @as(isize, @intCast(tl.col)) + delta_col;
    if (inside(tl, r, c) and at(tl, r, c).written) addCandidate(tl, r, c, compound, 4);
}

fn temporalScan(tl: *Tile, compound: bool) void {
    const bw4: isize = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: isize = t.Num_4x4_Blocks_High[tl.size];
    const step_w: isize = if (bw4 >= 16) 4 else 2;
    const step_h: isize = if (bh4 >= 16) 4 else 2;
    var dr: isize = 0;
    while (dr < @min(bh4, 16)) : (dr += step_h) {
        var dc: isize = 0;
        while (dc < @min(bw4, 16)) : (dc += step_w) temporalSample(tl, dr, dc, compound);
    }
    const allow = bh4 >= 2 and bh4 < 16 and bw4 >= 2 and bw4 < 16;
    if (allow) {
        const pos = [3][2]isize{ .{ bh4, -2 }, .{ bh4, bw4 }, .{ bh4 - 2, bw4 } };
        for (pos) |p| {
            const r = @as(isize, @intCast(tl.row & 15)) + p[0];
            const c = @as(isize, @intCast(tl.col & 15)) + p[1];
            if (r >= 0 and r < 16 and c >= 0 and c < 16) temporalSample(tl, p[0], p[1], compound);
        }
    }
}

fn fieldAt(tl: *const Tile, ref: i8, y8: usize, x8: usize) Mv {
    const c = tl.f.ctx orelse return .{ invalid, invalid };
    const mf = c.motion_field[@intCast(ref - t.LAST_FRAME)];
    const w8: usize = tl.f.h.mi_cols >> 1;
    const i = y8 * w8 + x8;
    if (i >= mf.len) return .{ invalid, invalid };
    return mf[i];
}

fn temporalSample(tl: *Tile, dr: isize, dc: isize, compound: bool) void {
    const r = (@as(isize, @intCast(tl.row)) + dr) | 1;
    const c = (@as(isize, @intCast(tl.col)) + dc) | 1;
    if (!inside(tl, r, c)) return;
    const x8: usize = @intCast(c >> 1);
    const y8: usize = @intCast(r >> 1);
    const zero = dr == 0 and dc == 0;
    if (zero) tl.zero_mv_ctx = 1;
    if (!compound) {
        var cand = fieldAt(tl, tl.ref_frame[0], y8, x8);
        if (cand[0] == invalid) return;
        lowerPrecision(tl, &cand);
        if (zero) tl.zero_mv_ctx = @intFromBool(@abs(cand[0] - tl.global_mvs[0][0]) >= 16 or @abs(cand[1] - tl.global_mvs[0][1]) >= 16);
        var idx: usize = 0;
        while (idx < tl.num_mv_found) : (idx += 1) if (eql(cand, tl.stack[idx][0])) break;
        if (idx < tl.num_mv_found) {
            tl.weights[idx] += 2;
        } else if (tl.num_mv_found < t.MAX_REF_MV_STACK_SIZE) {
            tl.stack[tl.num_mv_found][0] = cand;
            tl.weights[tl.num_mv_found] = 2;
            tl.num_mv_found += 1;
        }
    } else {
        var c0 = fieldAt(tl, tl.ref_frame[0], y8, x8);
        if (c0[0] == invalid) return;
        var c1 = fieldAt(tl, tl.ref_frame[1], y8, x8);
        if (c1[0] == invalid) return;
        lowerPrecision(tl, &c0);
        lowerPrecision(tl, &c1);
        if (zero) tl.zero_mv_ctx = @intFromBool(@abs(c0[0] - tl.global_mvs[0][0]) >= 16 or @abs(c0[1] - tl.global_mvs[0][1]) >= 16 or
            @abs(c1[0] - tl.global_mvs[1][0]) >= 16 or @abs(c1[1] - tl.global_mvs[1][1]) >= 16);
        var idx: usize = 0;
        while (idx < tl.num_mv_found) : (idx += 1) if (eql(c0, tl.stack[idx][0]) and eql(c1, tl.stack[idx][1])) break;
        if (idx < tl.num_mv_found) {
            tl.weights[idx] += 2;
        } else if (tl.num_mv_found < t.MAX_REF_MV_STACK_SIZE) {
            tl.stack[tl.num_mv_found] = .{ c0, c1 };
            tl.weights[tl.num_mv_found] = 2;
            tl.num_mv_found += 1;
        }
    }
}

fn eql(a: Mv, b: Mv) bool {
    return a[0] == b[0] and a[1] == b[1];
}

fn hasNewMv(mode: u8) bool {
    return mode == t.NEWMV or mode == t.NEW_NEWMV or mode == t.NEAR_NEWMV or mode == t.NEW_NEARMV or mode == t.NEAREST_NEWMV or mode == t.NEW_NEARESTMV;
}

fn addCandidate(tl: *Tile, r: isize, c: isize, compound: bool, weight: u32) void {
    const m = at(tl, r, c);
    if (!m.is_inter) return;
    if (!compound) {
        for (0..2) |list| if (m.ref_frame[list] == tl.ref_frame[0]) searchStack(tl, m, list, weight);
    } else if (m.ref_frame[0] == tl.ref_frame[0] and m.ref_frame[1] == tl.ref_frame[1]) {
        compoundSearchStack(tl, m, weight);
    }
}

fn searchStack(tl: *Tile, m: *const decode.Mi, list: usize, weight: u32) void {
    const h = tl.h();
    const mode = m.y_mode;
    const large = @min(blockW(m.size), blockH(m.size)) >= 8;
    var cand = m.mv[list];
    if ((mode == t.GLOBALMV or mode == t.GLOBAL_GLOBALMV) and h.gm_type[@intCast(tl.ref_frame[0])] > t.TRANSLATION and large) cand = tl.global_mvs[0];
    lowerPrecision(tl, &cand);
    if (hasNewMv(mode)) tl.new_mv_count += 1;
    tl.found_match = true;
    var idx: usize = 0;
    while (idx < tl.num_mv_found) : (idx += 1) if (eql(cand, tl.stack[idx][0])) break;
    if (idx < tl.num_mv_found) {
        tl.weights[idx] += weight;
    } else if (tl.num_mv_found < t.MAX_REF_MV_STACK_SIZE) {
        tl.stack[tl.num_mv_found][0] = cand;
        tl.weights[tl.num_mv_found] = weight;
        tl.num_mv_found += 1;
    }
}

fn compoundSearchStack(tl: *Tile, m: *const decode.Mi, weight: u32) void {
    const h = tl.h();
    var cands = m.mv;
    if (m.y_mode == t.GLOBAL_GLOBALMV) {
        for (0..2) |list| if (h.gm_type[@intCast(tl.ref_frame[list])] > t.TRANSLATION) {
            cands[list] = tl.global_mvs[list];
        };
    }
    for (&cands) |*cm| lowerPrecision(tl, cm);
    tl.found_match = true;
    var idx: usize = 0;
    while (idx < tl.num_mv_found) : (idx += 1) if (eql(cands[0], tl.stack[idx][0]) and eql(cands[1], tl.stack[idx][1])) break;
    if (idx < tl.num_mv_found) {
        tl.weights[idx] += weight;
    } else if (tl.num_mv_found < t.MAX_REF_MV_STACK_SIZE) {
        tl.stack[tl.num_mv_found] = cands;
        tl.weights[tl.num_mv_found] = weight;
        tl.num_mv_found += 1;
    }
    if (hasNewMv(m.y_mode)) tl.new_mv_count += 1;
}

fn sortStack(tl: *Tile, start: usize, end_in: usize) void {
    var end = end_in;
    while (end > start) {
        var new_end = start;
        var idx = start + 1;
        while (idx < end) : (idx += 1) {
            if (tl.weights[idx - 1] < tl.weights[idx]) {
                std.mem.swap(u32, &tl.weights[idx - 1], &tl.weights[idx]);
                std.mem.swap([2]Mv, &tl.stack[idx - 1], &tl.stack[idx]);
                new_end = idx;
            }
        }
        end = new_end;
    }
}

fn extraSearch(tl: *Tile, compound: bool) void {
    const f = tl.f;
    var id_mvs: [2][2]Mv = undefined;
    var diff_mvs: [2][2]Mv = undefined;
    var id_count: [2]usize = .{ 0, 0 };
    var diff_count: [2]usize = .{ 0, 0 };
    var w4: usize = @min(16, t.Num_4x4_Blocks_Wide[tl.size]);
    var h4: usize = @min(16, t.Num_4x4_Blocks_High[tl.size]);
    w4 = @min(w4, f.h.mi_cols - tl.col);
    h4 = @min(h4, f.h.mi_rows - tl.row);
    const num4 = @min(w4, h4);
    const row: isize = @intCast(tl.row);
    const col: isize = @intCast(tl.col);
    for (0..2) |pass| {
        var idx: usize = 0;
        while (idx < num4 and tl.num_mv_found < 2) {
            const r: isize = if (pass == 0) row - 1 else row + @as(isize, @intCast(idx));
            const c: isize = if (pass == 0) col + @as(isize, @intCast(idx)) else col - 1;
            if (!inside(tl, r, c)) break;
            const m = at(tl, r, c);
            addExtra(tl, m, compound, &id_mvs, &id_count, &diff_mvs, &diff_count);
            idx += if (pass == 0) t.Num_4x4_Blocks_Wide[m.size] else t.Num_4x4_Blocks_High[m.size];
        }
    }
    if (compound) {
        var combined: [2][2]Mv = undefined;
        for (0..2) |list| {
            var n: usize = 0;
            for (0..id_count[list]) |i| {
                combined[n][list] = id_mvs[list][i];
                n += 1;
            }
            var i: usize = 0;
            while (i < diff_count[list] and n < 2) : (i += 1) {
                combined[n][list] = diff_mvs[list][i];
                n += 1;
            }
            while (n < 2) : (n += 1) combined[n][list] = tl.global_mvs[list];
        }
        if (tl.num_mv_found == 1) {
            if (eql(combined[0][0], tl.stack[0][0]) and eql(combined[0][1], tl.stack[0][1])) {
                tl.stack[1] = combined[1];
            } else {
                tl.stack[1] = combined[0];
            }
            tl.weights[1] = 2;
            tl.num_mv_found += 1;
        } else {
            for (0..2) |idx| {
                tl.stack[tl.num_mv_found] = combined[idx];
                tl.weights[tl.num_mv_found] = 2;
                tl.num_mv_found += 1;
            }
        }
    } else {
        var idx = tl.num_mv_found;
        while (idx < 2) : (idx += 1) tl.stack[idx][0] = tl.global_mvs[0];
    }
}

fn addExtra(tl: *Tile, m: *const decode.Mi, compound: bool, id_mvs: *[2][2]Mv, id_count: *[2]usize, diff_mvs: *[2][2]Mv, diff_count: *[2]usize) void {
    const bias = tl.h().ref_frame_sign_bias;
    if (compound) {
        for (0..2) |cl| {
            const cr = m.ref_frame[cl];
            if (cr <= t.INTRA_FRAME) continue;
            for (0..2) |list| {
                var cand = m.mv[cl];
                if (cr == tl.ref_frame[list] and id_count[list] < 2) {
                    id_mvs[list][id_count[list]] = cand;
                    id_count[list] += 1;
                } else if (diff_count[list] < 2) {
                    if (bias[@intCast(cr)] != bias[@intCast(tl.ref_frame[list])]) cand = .{ -cand[0], -cand[1] };
                    diff_mvs[list][diff_count[list]] = cand;
                    diff_count[list] += 1;
                }
            }
        }
    } else {
        for (0..2) |cl| {
            const cr = m.ref_frame[cl];
            if (cr <= t.INTRA_FRAME) continue;
            var cand = m.mv[cl];
            if (bias[@intCast(cr)] != bias[@intCast(tl.ref_frame[0])]) cand = .{ -cand[0], -cand[1] };
            var idx: usize = 0;
            while (idx < tl.num_mv_found) : (idx += 1) if (eql(cand, tl.stack[idx][0])) break;
            if (idx == tl.num_mv_found) {
                tl.stack[idx][0] = cand;
                tl.weights[idx] = 2;
                tl.num_mv_found += 1;
            }
        }
    }
}

fn contextAndClamping(tl: *Tile, compound: bool, num_new: usize) void {
    const f = tl.f;
    const bw = blockW(tl.size);
    const bh = blockH(tl.size);
    for (0..tl.num_mv_found) |idx| {
        var z: u8 = 0;
        if (idx + 1 < tl.num_mv_found) {
            const w0 = tl.weights[idx];
            const w1 = tl.weights[idx + 1];
            if (w0 >= t.REF_CAT_LEVEL) {
                if (w1 < t.REF_CAT_LEVEL) z = 1;
            } else {
                z = 2;
            }
        }
        tl.drl_ctx[idx] = z;
    }
    const bw4: i64 = t.Num_4x4_Blocks_Wide[tl.size];
    const bh4: i64 = t.Num_4x4_Blocks_High[tl.size];
    const row: i64 = @intCast(tl.row);
    const col: i64 = @intCast(tl.col);
    const top = -(row * 4 * 8);
    const bottom = (@as(i64, f.h.mi_rows) - bh4 - row) * 4 * 8;
    const left = -(col * 4 * 8);
    const right = (@as(i64, f.h.mi_cols) - bw4 - col) * 4 * 8;
    for (0..@as(usize, if (compound) 2 else 1)) |list| {
        for (0..tl.num_mv_found) |idx| {
            const mv = &tl.stack[idx][list];
            mv[0] = @intCast(std.math.clamp(mv[0], top - t.MV_BORDER - bh * 8, bottom + t.MV_BORDER + bh * 8));
            mv[1] = @intCast(std.math.clamp(mv[1], left - t.MV_BORDER - bw * 8, right + t.MV_BORDER + bw * 8));
        }
    }
    if (tl.close_matches == 0) {
        tl.new_mv_ctx = @min(tl.total_matches, @as(usize, 1));
        tl.ref_mv_ctx = tl.total_matches;
    } else if (tl.close_matches == 1) {
        tl.new_mv_ctx = @as(usize, 3) - @min(num_new, 1);
        tl.ref_mv_ctx = 2 + tl.total_matches;
    } else {
        tl.new_mv_ctx = @as(usize, 5) - @min(num_new, 1);
        tl.ref_mv_ctx = 5;
    }
}

/// has_overlappable_candidates (§7.10.3).
pub fn hasOverlappableCandidates(tl: *const Tile) bool {
    const f = tl.f;
    if (tl.avail_u) {
        const w4: usize = t.Num_4x4_Blocks_Wide[tl.size];
        var x4 = tl.col;
        while (x4 < @min(f.h.mi_cols, tl.col + w4)) : (x4 += 2) {
            if (tl.mi(tl.row - 1, @min(x4 | 1, f.h.mi_cols - 1)).ref_frame[0] > t.INTRA_FRAME) return true;
        }
    }
    if (tl.avail_l) {
        const h4: usize = t.Num_4x4_Blocks_High[tl.size];
        var y4 = tl.row;
        while (y4 < @min(f.h.mi_rows, tl.row + h4)) : (y4 += 2) {
            if (tl.mi(@min(y4 | 1, f.h.mi_rows - 1), tl.col - 1).ref_frame[0] > t.INTRA_FRAME) return true;
        }
    }
    return false;
}

/// find_warp_samples (§7.10.4).
pub fn findWarpSamples(tl: *Tile) void {
    const f = tl.f;
    tl.num_samples = 0;
    tl.num_samples_scanned = 0;
    const w4: usize = t.Num_4x4_Blocks_Wide[tl.size];
    const h4: usize = t.Num_4x4_Blocks_High[tl.size];
    var top_left = true;
    var top_right = true;
    if (tl.avail_u) {
        const src_w: usize = t.Num_4x4_Blocks_Wide[tl.mi(tl.row - 1, tl.col).size];
        if (w4 <= src_w) {
            const off = -@as(isize, @intCast(tl.col & (src_w - 1)));
            if (off < 0) top_left = false;
            if (off + @as(isize, @intCast(src_w)) > @as(isize, @intCast(w4))) top_right = false;
            addSample(tl, -1, 0);
        } else {
            var i: usize = 0;
            while (i < @min(w4, f.h.mi_cols - tl.col)) {
                const sw: usize = t.Num_4x4_Blocks_Wide[tl.mi(tl.row - 1, tl.col + i).size];
                addSample(tl, -1, @intCast(i));
                i += @min(w4, sw);
            }
        }
    }
    if (tl.avail_l) {
        const src_h: usize = t.Num_4x4_Blocks_High[tl.mi(tl.row, tl.col - 1).size];
        if (h4 <= src_h) {
            const off = -@as(isize, @intCast(tl.row & (src_h - 1)));
            if (off < 0) top_left = false;
            addSample(tl, 0, -1);
        } else {
            var i: usize = 0;
            while (i < @min(h4, f.h.mi_rows - tl.row)) {
                const sh: usize = t.Num_4x4_Blocks_High[tl.mi(tl.row + i, tl.col - 1).size];
                addSample(tl, @intCast(i), -1);
                i += @min(h4, sh);
            }
        }
    }
    if (top_left) addSample(tl, -1, -1);
    if (top_right and @max(w4, h4) <= 16) addSample(tl, -1, @intCast(w4));
    if (tl.num_samples == 0 and tl.num_samples_scanned > 0) tl.num_samples = 1;
}

fn addSample(tl: *Tile, dr: isize, dc: isize) void {
    if (tl.num_samples_scanned >= t.LEAST_SQUARES_SAMPLES_MAX) return;
    const r = @as(isize, @intCast(tl.row)) + dr;
    const c = @as(isize, @intCast(tl.col)) + dc;
    if (!inside(tl, r, c)) return;
    const m = at(tl, r, c);
    if (!m.written) return;
    if (m.ref_frame[0] != tl.ref_frame[0] or m.ref_frame[1] != NONE) return;
    const cw: isize = t.Num_4x4_Blocks_Wide[m.size];
    const ch: isize = t.Num_4x4_Blocks_High[m.size];
    const cand_row = r & ~(ch - 1);
    const cand_col = c & ~(cw - 1);
    const mid_y: i32 = @intCast(cand_row * 4 + ch * 2 - 1);
    const mid_x: i32 = @intCast(cand_col * 4 + cw * 2 - 1);
    const threshold = std.math.clamp(@max(blockW(tl.size), blockH(tl.size)), 16, 112);
    const cm = at(tl, cand_row, cand_col).mv[0];
    const diff_r = @abs(@as(i64, cm[0]) - tl.mv[0][0]);
    const diff_c = @abs(@as(i64, cm[1]) - tl.mv[0][1]);
    const valid = diff_r + diff_c <= threshold;
    tl.num_samples_scanned += 1;
    if (!valid and tl.num_samples_scanned > 1) return;
    tl.cand_list[tl.num_samples] = .{ mid_y * 8, mid_x * 8, mid_y * 8 + cm[0], mid_x * 8 + cm[1] };
    if (valid) tl.num_samples += 1;
}

// --- The motion field (§7.9, §7.19) ---

/// What a reference slot kept of its frame's motion (§7.20): its size,
/// type, the order hints it referred to, and the vectors and references
/// of its odd 4×4s, (mi_rows >> 1) × (mi_cols >> 1) of them.
pub const Saved = struct {
    mi_rows: u32,
    mi_cols: u32,
    frame_type: u2,
    /// SavedOrderHints, by reference frame (INTRA_FRAME..ALTREF_FRAME).
    order_hints: [t.TOTAL_REFS_PER_FRAME]u32,
    refs: []const i8,
    mvs: []const Mv,
};

/// The motion field estimation process (§7.9): `out[ref - LAST_FRAME]`,
/// each (mi_rows >> 1) × (mi_cols >> 1), from the slots' saved fields.
pub fn estimate(seq: *const obu.Sequence, h: *const obu.Frame, slots: *const [t.NUM_REF_FRAMES]?*const Saved, out: *const [t.REFS_PER_FRAME][]Mv) void {
    for (out) |o| @memset(o, .{ invalid, invalid });
    const last = slots[h.ref_frame_idx[0]] orelse return;
    const rel = struct {
        fn d(s: *const obu.Sequence, a: u32, b: u32) i32 {
            return obu.relDist(s, a, b);
        }
    };
    if (last.order_hints[t.ALTREF_FRAME] != h.order_hints[t.GOLDEN_FRAME]) _ = project(seq, h, slots, out, t.LAST_FRAME, -1);
    var stamp: i32 = t.MFMV_STACK_SIZE - 2;
    if (rel.d(seq, h.order_hints[t.BWDREF_FRAME], h.order_hint) > 0) {
        if (project(seq, h, slots, out, t.BWDREF_FRAME, 1)) stamp -= 1;
    }
    if (rel.d(seq, h.order_hints[t.ALTREF2_FRAME], h.order_hint) > 0) {
        if (project(seq, h, slots, out, t.ALTREF2_FRAME, 1)) stamp -= 1;
    }
    if (rel.d(seq, h.order_hints[t.ALTREF_FRAME], h.order_hint) > 0 and stamp >= 0) {
        if (project(seq, h, slots, out, t.ALTREF_FRAME, 1)) stamp -= 1;
    }
    if (stamp >= 0) _ = project(seq, h, slots, out, t.LAST2_FRAME, -1);
}

fn mvProjection(mv: Mv, num: i32, den: i32) Mv {
    const cd: usize = @intCast(std.math.clamp(den, 0, t.MAX_FRAME_DISTANCE));
    const cn: i64 = std.math.clamp(num, -t.MAX_FRAME_DISTANCE, t.MAX_FRAME_DISTANCE);
    var out: Mv = undefined;
    for (0..2) |i| {
        const scaled = round2Signed(@as(i64, mv[i]) * cn * t.Div_Mult[cd], 14);
        out[i] = @intCast(std.math.clamp(scaled, -(1 << 14) + 1, (1 << 14) - 1));
    }
    return out;
}

fn projectPos(v8: i64, delta: i32, sign: i32, max8: i64, max_off8: i64, valid: *bool) i64 {
    const base8 = (v8 >> 3) << 3;
    const off8: i64 = if (delta >= 0) delta >> (3 + 1 + 2) else -((-@as(i64, delta)) >> (3 + 1 + 2));
    const v = v8 + sign * off8;
    if (v < 0 or v >= max8 or v < base8 - max_off8 or v >= base8 + 8 + max_off8) valid.* = false;
    return v;
}

fn project(seq: *const obu.Sequence, h: *const obu.Frame, slots: *const [t.NUM_REF_FRAMES]?*const Saved, out: *const [t.REFS_PER_FRAME][]Mv, src: u8, sign: i32) bool {
    const s = slots[h.ref_frame_idx[src - t.LAST_FRAME]] orelse return false;
    const w8: usize = h.mi_cols >> 1;
    const h8: usize = h.mi_rows >> 1;
    if (s.mi_rows != h.mi_rows or s.mi_cols != h.mi_cols or s.frame_type == t.INTRA_ONLY_FRAME or s.frame_type == t.KEY_FRAME) return false;
    if (s.refs.len < w8 * h8 or s.mvs.len < w8 * h8) return false;
    for (0..h8) |y8| for (0..w8) |x8| {
        const src_ref = s.refs[y8 * w8 + x8];
        if (src_ref <= t.INTRA_FRAME) continue;
        const ref_to_cur = obu.relDist(seq, h.order_hints[src], h.order_hint);
        const ref_off = obu.relDist(seq, h.order_hints[src], s.order_hints[@intCast(src_ref)]);
        if (!(@abs(ref_to_cur) <= t.MAX_FRAME_DISTANCE and @abs(ref_off) <= t.MAX_FRAME_DISTANCE and ref_off > 0)) continue;
        const mv = s.mvs[y8 * w8 + x8];
        const proj = mvProjection(mv, ref_to_cur * sign, ref_off);
        var valid = true;
        const py = projectPos(@intCast(y8), proj[0], sign, @intCast(h8), t.MAX_OFFSET_HEIGHT, &valid);
        const px = projectPos(@intCast(x8), proj[1], sign, @intCast(w8), t.MAX_OFFSET_WIDTH, &valid);
        if (!valid) continue;
        for (t.LAST_FRAME..t.ALTREF_FRAME + 1) |dst| {
            const ref_to_dst = obu.relDist(seq, h.order_hint, h.order_hints[dst]);
            out[dst - t.LAST_FRAME][@as(usize, @intCast(py)) * w8 + @as(usize, @intCast(px))] = mvProjection(mv, ref_to_dst, ref_off);
        }
    };
    return true;
}

/// The motion field motion vector storage process (§7.19), for the odd
/// 4×4s only: `refs` and `mvs` (mi_rows >> 1) × (mi_cols >> 1).
pub fn store(f: *const decode.Frame, refs: []i8, mvs: []Mv) void {
    const h = f.h;
    const w8: usize = h.mi_cols >> 1;
    const h8: usize = h.mi_rows >> 1;
    for (0..h8) |y8| for (0..w8) |x8| {
        const m = f.miAt(y8 * 2 + 1, x8 * 2 + 1);
        var ref: i8 = NONE;
        var mv: Mv = .{ 0, 0 };
        for (0..2) |list| {
            const r = m.ref_frame[list];
            if (r > t.INTRA_FRAME) {
                const dist = obu.relDist(f.seq, h.order_hints[@intCast(r)], h.order_hint);
                if (dist < 0) {
                    const v = m.mv[list];
                    if (@abs(v[0]) <= t.REFMVS_LIMIT and @abs(v[1]) <= t.REFMVS_LIMIT) {
                        ref = r;
                        mv = v;
                    }
                }
            }
        }
        refs[y8 * w8 + x8] = ref;
        mvs[y8 * w8 + x8] = mv;
    };
}
