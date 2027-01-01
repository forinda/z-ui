// SPDX-License-Identifier: MIT

//! HEVC's inter prediction (Rec. ITU-T H.265 §7.3.8.6, §8.5.3): a
//! prediction unit's syntax (merge flag and index, inter_pred_idc,
//! reference indices, motion vector differences 7.3.8.9, the predictor
//! flag), its motion: merge candidates (8.5.3.2.2 to 8.5.3.2.5: spatial,
//! temporal, combined bi-predictive, zero; the parallel merge level), AMVP
//! (8.5.3.2.6, 8.5.3.2.7: spatial with scaling, temporal), temporal
//! candidates from the collocated picture (8.5.3.2.8, 8.5.3.2.9); and its
//! samples: luma's 8-tap and chroma's 4-tap fractional interpolation
//! (8.5.3.3.3), the default and explicit weighted sample prediction
//! (8.5.3.3.4). Each 4×4 block keeps its motion for later candidates, the
//! next pictures' temporal ones and the deblocking filter.

const std = @import("std");
const ctu = @import("ctu.zig");
const pic_ = @import("pic.zig");
const slice = @import("slice.zig");
const cabac = @import("cabac.zig");

const Error = ctu.Error;
const Picture = pic_.Picture;
const Blk = pic_.Blk;
const Mv = pic_.Mv;
/// A prediction's 14-bit samples, with the interpolation's headroom.
const Pred = i32;

/// One candidate's motion: per list a vector and reference index (−1 none).
const Motion = struct {
    mv: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } },
    ref: [2]i8 = .{ -1, -1 },

    /// The same motion: reference indices, and the vectors of the lists in use (review of #1110: a list
    /// `restrict` turned off keeps a vector that says nothing).
    fn eql(a: Motion, b: Motion) bool {
        for (0..2) |l| {
            if (a.ref[l] != b.ref[l]) return false;
            if (a.ref[l] >= 0 and !std.meta.eql(a.mv[l], b.mv[l])) return false;
        }
        return true;
    }
};

/// What inter prediction reads of the decoder for a slice.
pub const State = struct {
    refs: *const [2][slice.max_refs]?*Picture = undefined,
    long: *const [2][slice.max_refs]bool = undefined,
    h: *const slice.Header = undefined,
    poc: i32 = 0,
    /// Every reference precedes the picture in output order (8.5.3.2.9's NoBackwardPredFlag).
    no_backward: bool = false,
    col: ?*const Picture = null,
    // Per list the prediction's 14-bit samples, luma then chroma (64 × 64 and two 32 × 32).
    pred: [2][64 * 64 + 2 * 32 * 32]Pred = undefined,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        _ = s;
        _ = gpa;
    }

    /// The slice's lists and collocated picture, from the decoder `d`.
    pub fn prepare(s: *State, d: anytype, h: *const slice.Header) void {
        s.refs = &d.refs;
        s.long = &d.ref_long;
        s.h = h;
        s.poc = d.cur.?.poc;
        s.no_backward = true;
        for (0..2) |l| for (0..h.num_ref_idx[l]) |i| {
            if (s.refs[l][i]) |r| if (r.poc > s.poc) {
                s.no_backward = false;
            };
        };
        s.col = null;
        if (h.temporal_mvp) {
            const l: usize = if (h.type == .b and !h.collocated_from_l0) 1 else 0;
            if (h.collocated_ref_idx < h.num_ref_idx[l]) s.col = s.refs[l][h.collocated_ref_idx];
        }
    }

    fn refPoc(s: *const State, l: usize, i: i8) i32 {
        return s.refs[l][@intCast(i)].?.poc;
    }
};

pub fn hooks(s: *State) ctu.InterHooks {
    return .{ .ctx = s, .prediction_unit = predictionUnit };
}

/// 8.7.2.4's motion test: whether two inter blocks' motion makes bS 1.
pub fn motionDiffers(p: *const Picture, a: *const Blk, b: *const Blk) bool {
    _ = p;
    const na = @as(u2, @intFromBool(a.ref[0] >= 0)) + @intFromBool(a.ref[1] >= 0);
    const nb = @as(u2, @intFromBool(b.ref[0] >= 0)) + @intFromBool(b.ref[1] >= 0);
    if (na != nb) return true;
    const far = struct {
        fn f(x: Mv, y: Mv) bool {
            return @abs(@as(i32, x[0]) - y[0]) >= 4 or @abs(@as(i32, x[1]) - y[1]) >= 4;
        }
    }.f;
    if (na == 1) {
        const la: usize = if (a.ref[0] >= 0) 0 else 1;
        const lb: usize = if (b.ref[0] >= 0) 0 else 1;
        if (a.ref_poc[la] != b.ref_poc[lb]) return true;
        return far(a.mv[la], b.mv[lb]);
    }
    const a0 = a.ref_poc[0];
    const a1 = a.ref_poc[1];
    const b0 = b.ref_poc[0];
    const b1 = b.ref_poc[1];
    if (!((a0 == b0 and a1 == b1) or (a0 == b1 and a1 == b0))) return true;
    if (a0 != a1) {
        // Two different pictures: each vector against the one to the same picture.
        if (a0 == b0) return far(a.mv[0], b.mv[0]) or far(a.mv[1], b.mv[1]);
        return far(a.mv[0], b.mv[1]) or far(a.mv[1], b.mv[0]);
    }
    // Both to one picture: filtered unless one pairing is close in both.
    return (far(a.mv[0], b.mv[0]) or far(a.mv[1], b.mv[1])) and (far(a.mv[0], b.mv[1]) or far(a.mv[1], b.mv[0]));
}

fn predictionUnit(ctx: *anyopaque, c: *ctu.Slice, x0: u32, y0: u32, w: u32, h: u32, part_idx: u2, skip: bool) Error!bool {
    const s: *State = @ptrCast(@alignCast(ctx));
    const e = &c.eng;
    const hd = s.h;
    var m: Motion = .{};
    var merged = skip;
    if (!skip) merged = e.dec(.merge_flag, 0) == 1;
    if (merged) {
        var idx: usize = 0;
        if (hd.max_merge > 1) {
            if (e.dec(.merge_idx, 0) == 1) {
                idx = 1;
                while (idx < hd.max_merge - 1 and e.bypass() == 1) idx += 1;
            }
        }
        m = mergeMotion(s, c, x0, y0, w, h, part_idx, idx);
    } else {
        var idc: u2 = 0; // 0 L0, 1 L1, 2 BI
        if (hd.type == .b) {
            if (w + h != 12 and e.dec(.inter_pred_idc, ctDepth(c)) == 1) {
                idc = 2;
            } else idc = e.dec(.inter_pred_idc, 4);
        }
        var mvd: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } };
        var mvp: [2]u1 = .{ 0, 0 };
        for (0..2) |l| {
            if (!((l == 0 and idc != 1) or (l == 1 and idc != 0))) continue;
            m.ref[l] = 0;
            if (hd.num_ref_idx[l] > 1) m.ref[l] = @intCast(refIdx(e, hd.num_ref_idx[l] - 1));
            if (l == 1 and hd.mvd_l1_zero and idc == 2) {
                mvd[1] = .{ 0, 0 };
            } else mvd[l] = try mvdCoding(e);
            mvp[l] = @intCast(e.dec(.mvp_flag, 0));
        }
        for (0..2) |l| if (m.ref[l] >= 0) {
            const p = amvp(s, c, x0, y0, w, h, part_idx, l, m.ref[l], mvp[l]);
            m.mv[l] = .{ p[0] +% mvd[l][0], p[1] +% mvd[l][1] };
        };
    }
    store(s, c, x0, y0, w, h, m, skip);
    predict(s, c, x0, y0, w, h, m);
    return merged;
}

/// ctDepth for inter_pred_idc's first bin (Table 9-41): the CU's coding tree depth.
fn ctDepth(c: *const ctu.Slice) usize {
    return c.f.sps.log2_ctb - c.cu.log2;
}

/// ref_idx_lX: TR of `cmax`, its first two bins contexts, the rest bypass.
fn refIdx(e: *cabac.Engine, cmax: usize) usize {
    var v: usize = 0;
    while (v < cmax) {
        const b = if (v < 2) e.dec(.ref_idx, v) else e.bypass();
        if (b == 0) break;
        v += 1;
    }
    return v;
}

/// mvd_coding (§7.3.8.9).
fn mvdCoding(e: *cabac.Engine) Error!Mv {
    var gt0: [2]bool = undefined;
    var gt1: [2]bool = .{ false, false };
    gt0[0] = e.dec(.abs_mvd_gt0, 0) == 1;
    gt0[1] = e.dec(.abs_mvd_gt0, 0) == 1;
    for (0..2) |i| {
        if (gt0[i]) gt1[i] = e.dec(.abs_mvd_gt1, 0) == 1;
    }
    var out: Mv = .{ 0, 0 };
    for (0..2) |i| {
        if (!gt0[i]) continue;
        var v: u32 = 1;
        if (gt1[i]) {
            // abs_mvd_minus2: EG1 bypass.
            var k: u5 = 1;
            var extra: u32 = 0;
            while (e.bypass() == 1) {
                extra += @as(u32, 1) << k;
                k += 1;
                if (k > 16) return error.Malformed;
            }
            extra += e.bypassBits(k);
            v = extra + 2;
        }
        if (v > 32768) return error.Malformed;
        const neg = e.bypass() == 1;
        if (!neg and v > 32767) return error.Malformed;
        out[i] = @intCast(if (neg) -@as(i32, @intCast(v)) else @as(i32, @intCast(v)));
    }
    return out;
}

fn store(s: *const State, c: *ctu.Slice, x0: u32, y0: u32, w: u32, h: u32, m: Motion, skip: bool) void {
    const p = c.f.pic;
    var j: u32 = 0;
    while (j < h) : (j += 4) {
        var i: u32 = 0;
        while (i < w) : (i += 4) {
            const b = p.blk(x0 + i, y0 + j);
            b.mode = if (skip) .skip else .inter;
            b.mv = m.mv;
            b.ref = m.ref;
            for (0..2) |l| if (m.ref[l] >= 0) {
                b.ref_poc[l] = s.refPoc(l, m.ref[l]);
                b.ref_long[l] = s.long[l][@intCast(m.ref[l])];
            };
            if (i == 0) b.pu_left = true;
            if (j == 0) b.pu_top = true;
        }
    }
}

/// A prediction unit: its place, size and index in its CU.
const Pu = struct { x: u32, y: u32, w: u32, h: u32, idx: u2 };

/// A neighbouring prediction block's motion (6.4.2): none outside the picture, not yet decoded, in another
/// slice or tile, or intra. One in the same CU is there, but an N×N CU's third part for its second.
fn neighbour(c: *const ctu.Slice, pu: Pu, xn: i64, yn: i64) ?*const Blk {
    const cb_x: i64 = c.cu.x;
    const cb_y: i64 = c.cu.y;
    const n: i64 = @as(i64, 1) << c.cu.log2;
    const same_cb = cb_x <= xn and cb_y <= yn and cb_x + n > xn and cb_y + n > yn;
    if (same_cb) {
        if (@as(i64, pu.w) * 2 == n and @as(i64, pu.h) * 2 == n and pu.idx == 1 and cb_y + pu.h <= yn and cb_x + pu.w > xn) return null;
    } else if (!ctu.available(c, pu.x, pu.y, xn, yn)) return null;
    const b = c.f.pic.blk(@intCast(xn), @intCast(yn));
    if (b.mode == .intra or b.mode == .none) return null;
    return b;
}

fn motionOf(b: *const Blk) Motion {
    return .{ .mv = b.mv, .ref = b.ref };
}

fn mergeMotion(s: *State, c: *ctu.Slice, x_pb: u32, y_pb: u32, w_pb: u32, h_pb: u32, part_idx_in: u2, idx: usize) Motion {
    const hd = s.h;
    const par: u5 = c.f.pps.log2_parallel_merge;
    var xp = x_pb;
    var yp = y_pb;
    var w = w_pb;
    var h = h_pb;
    var part_idx = part_idx_in;
    // singleMCLFlag: every PU of an 8×8 CU shares its 2N×2N list.
    if (par > 2 and c.cu.log2 == 3) {
        xp = c.cu.x;
        yp = c.cu.y;
        w = 8;
        h = 8;
        part_idx = 0;
    }
    const part = c.cu.part;
    var list: [5]Motion = undefined;
    var n: usize = 0;
    const Cand = struct {
        fn at(cc: *const ctu.Slice, pu: Pu, xn: i64, yn: i64, pl: u5) ?Motion {
            if (xn >= 0 and yn >= 0 and (pu.x >> pl) == (@as(u64, @intCast(xn)) >> pl) and (pu.y >> pl) == (@as(u64, @intCast(yn)) >> pl)) return null;
            const b = neighbour(cc, pu, xn, yn) orelse return null;
            return motionOf(b);
        }
    };
    const xi: i64 = xp;
    const yi: i64 = yp;
    const wi: i64 = w;
    const hi: i64 = h;
    const pu: Pu = .{ .x = xp, .y = yp, .w = w, .h = h, .idx = part_idx };
    var a1 = Cand.at(c, pu, xi - 1, yi + hi - 1, par);
    if (part_idx == 1 and (part == .pNx2N or part == .pnLx2N or part == .pnRx2N)) a1 = null;
    var b1 = Cand.at(c, pu, xi + wi - 1, yi - 1, par);
    if (part_idx == 1 and (part == .p2NxN or part == .p2NxnU or part == .p2NxnD)) b1 = null;
    // Review of #1110: B0 and B2 are compared with B1 where B1 is available (8.5.3.2.3), whether or not B1
    // itself went into the list for being A1's.
    const b1_at = b1;
    if (b1 != null and a1 != null and b1.?.eql(a1.?)) b1 = null;
    var b0 = Cand.at(c, pu, xi + wi, yi - 1, par);
    if (b0 != null and b1_at != null and b0.?.eql(b1_at.?)) b0 = null;
    var a0 = Cand.at(c, pu, xi - 1, yi + hi, par);
    if (a0 != null and a1 != null and a0.?.eql(a1.?)) a0 = null;
    var b2 = Cand.at(c, pu, xi - 1, yi - 1, par);
    if (b2 != null and ((a1 != null and b2.?.eql(a1.?)) or (b1_at != null and b2.?.eql(b1_at.?)))) b2 = null;
    for ([_]?Motion{ a1, b1, b0, a0 }) |cand| if (cand) |m| {
        list[n] = m;
        n += 1;
    };
    if (n < 4) if (b2) |m| {
        list[n] = m;
        n += 1;
    };
    const max: usize = hd.max_merge;
    if (n > idx) return restrict(list[idx], w_pb, h_pb);
    // Temporal (refIdx 0 in both lists).
    if (s.col != null and n < max) {
        var m: Motion = .{};
        // The shared 8×8 geometry when every PU of the CU shares a list (review of #1110).
        if (temporal(s, c, xp, yp, w, h, 0, 0)) |mv| {
            m.mv[0] = mv;
            m.ref[0] = 0;
        }
        if (hd.type == .b) if (temporal(s, c, xp, yp, w, h, 1, 0)) |mv| {
            m.mv[1] = mv;
            m.ref[1] = 0;
        };
        if (m.ref[0] >= 0 or m.ref[1] >= 0) {
            list[n] = m;
            n += 1;
        }
    }
    if (n > idx) return restrict(list[idx], w_pb, h_pb);
    var all: [5]Motion = undefined;
    @memcpy(all[0..n], list[0..n]);
    // Combined bi-predictive candidates (8.5.3.2.4).
    if (hd.type == .b and n > 1 and n < max) {
        const l0 = [12]u8{ 0, 1, 0, 2, 1, 2, 0, 3, 1, 3, 2, 3 };
        const l1 = [12]u8{ 1, 0, 2, 0, 2, 1, 3, 0, 3, 1, 3, 2 };
        const orig = n;
        var k: usize = 0;
        while (k < orig * (orig - 1) and n < max) : (k += 1) {
            const p0 = all[l0[k]];
            const p1 = all[l1[k]];
            if (p0.ref[0] >= 0 and p1.ref[1] >= 0 and (s.refs[0][@intCast(p0.ref[0])] != s.refs[1][@intCast(p1.ref[1])] or !std.meta.eql(p0.mv[0], p1.mv[1]))) {
                all[n] = .{ .mv = .{ p0.mv[0], p1.mv[1] }, .ref = .{ p0.ref[0], p1.ref[1] } };
                n += 1;
            }
        }
    }
    if (n > idx) return restrict(all[idx], w_pb, h_pb);
    // Zero candidates.
    const num_ref: usize = if (hd.type == .p) hd.num_ref_idx[0] else @min(hd.num_ref_idx[0], hd.num_ref_idx[1]);
    const zero = idx - n;
    const r: i8 = @intCast(if (zero < num_ref) zero else 0);
    var m: Motion = .{ .ref = .{ r, if (hd.type == .b) r else -1 } };
    m.mv = .{ .{ 0, 0 }, .{ 0, 0 } };
    return restrict(m, w_pb, h_pb);
}

/// 8×4 and 4×8 prediction units predict from one list (8.5.3.2.2).
fn restrict(m: Motion, w: u32, h: u32) Motion {
    var out = m;
    if (out.ref[0] >= 0 and out.ref[1] >= 0 and w + h == 12) out.ref[1] = -1;
    return out;
}

fn sign(v: i64) i64 {
    return if (v > 0) 1 else if (v < 0) -1 else 0;
}

/// A vector scaled by the order-count distances (8-179 to 8-183).
fn scale(mv: Mv, td_in: i32, tb_in: i32) Mv {
    const td: i64 = std.math.clamp(td_in, -128, 127);
    const tb: i64 = std.math.clamp(tb_in, -128, 127);
    if (td == 0) return mv;
    const tx = @divTrunc(16384 + (@as(i64, @intCast(@abs(td))) >> 1), td);
    const dsf = std.math.clamp((tb * tx + 32) >> 6, -4096, 4095);
    var out: Mv = undefined;
    for (0..2) |i| {
        const p = dsf * mv[i];
        out[i] = @intCast(std.math.clamp(sign(p) * ((@as(i64, @intCast(@abs(p))) + 127) >> 8), -32768, 32767));
    }
    return out;
}

/// The temporal candidate for list `l` and reference `ref` (8.5.3.2.8).
fn temporal(s: *const State, c: *const ctu.Slice, xp: u32, yp: u32, w: u32, h: u32, l: usize, ref: i8) ?Mv {
    const col = s.col orelse return null;
    const sps = c.f.sps;
    const xb = xp + w;
    const yb = yp + h;
    if ((yp >> sps.log2_ctb) == (yb >> sps.log2_ctb) and yb < sps.height and xb < sps.width) {
        if (colMv(s, col, (xb >> 4) << 4, (yb >> 4) << 4, l, ref)) |mv| return mv;
    }
    return colMv(s, col, ((xp + w / 2) >> 4) << 4, ((yp + h / 2) >> 4) << 4, l, ref);
}

fn colMv(s: *const State, col: *const Picture, x: u32, y: u32, l: usize, ref: i8) ?Mv {
    if (x >= col.width or y >= col.height) return null;
    const b = col.blk(x, y);
    if (b.mode == .intra or b.mode == .none) return null;
    var lc: usize = undefined;
    if (b.ref[0] < 0) {
        lc = 1;
    } else if (b.ref[1] < 0) {
        lc = 0;
    } else lc = if (s.no_backward) l else @intFromBool(s.h.collocated_from_l0);
    if (b.ref[lc] < 0) return null;
    const cur_long = s.long[l][@intCast(ref)];
    if (cur_long != b.ref_long[lc]) return null;
    const col_diff = col.poc -% b.ref_poc[lc];
    const cur_diff = s.poc -% s.refPoc(l, ref);
    if (cur_long or col_diff == cur_diff) return b.mv[lc];
    return scale(b.mv[lc], col_diff, cur_diff);
}

/// The motion vector predictor (8.5.3.2.6, 8.5.3.2.7) `flag` of list `l` for reference `ref`.
fn amvp(s: *const State, c: *const ctu.Slice, xp: u32, yp: u32, w: u32, h: u32, part_idx: u2, l: usize, ref: i8, flag: u1) Mv {
    const pu: Pu = .{ .x = xp, .y = yp, .w = w, .h = h, .idx = part_idx };
    const xi: i64 = xp;
    const yi: i64 = yp;
    const target = s.refPoc(l, ref);
    const target_long = s.long[l][@intCast(ref)];
    const other = 1 - l;
    // A first loop: the same picture, either list; a second: any of the same long-term kind, scaled.
    const sameRef = struct {
        fn f(b: *const Blk, ll: usize, oo: usize, t: i32) ?Mv {
            if (b.ref[ll] >= 0 and b.ref_poc[ll] == t) return b.mv[ll];
            if (b.ref[oo] >= 0 and b.ref_poc[oo] == t) return b.mv[oo];
            return null;
        }
    }.f;
    const anyRef = struct {
        fn f(st: *const State, b: *const Blk, ll: usize, oo: usize, tl: bool, t: i32) ?Mv {
            for ([_]usize{ ll, oo }) |k| {
                if (b.ref[k] >= 0 and b.ref_long[k] == tl) {
                    if (!tl and !b.ref_long[k]) return scale(b.mv[k], st.poc -% b.ref_poc[k], st.poc -% t);
                    return b.mv[k];
                }
            }
            return null;
        }
    }.f;
    const a_pos = [2][2]i64{ .{ xi - 1, yi + h }, .{ xi - 1, yi + h - 1 } };
    var a: [2]?*const Blk = undefined;
    for (0..2) |k| a[k] = neighbour(c, pu, a_pos[k][0], a_pos[k][1]);
    const is_scaled = a[0] != null or a[1] != null;
    var mva: ?Mv = null;
    for (a) |nb| if (nb) |b| if (mva == null) {
        mva = sameRef(b, l, other, target);
    };
    if (mva == null) for (a) |nb| if (nb) |b| if (mva == null) {
        mva = anyRef(s, b, l, other, target_long, target);
    };
    const b_pos = [3][2]i64{ .{ xi + w, yi - 1 }, .{ xi + w - 1, yi - 1 }, .{ xi - 1, yi - 1 } };
    var bb: [3]?*const Blk = undefined;
    for (0..3) |k| bb[k] = neighbour(c, pu, b_pos[k][0], b_pos[k][1]);
    var mvb: ?Mv = null;
    for (bb) |nb| if (nb) |b| if (mvb == null) {
        mvb = sameRef(b, l, other, target);
    };
    if (!is_scaled and mvb != null and mva == null) mva = mvb;
    if (!is_scaled) {
        mvb = null;
        for (bb) |nb| if (nb) |b| if (mvb == null) {
            mvb = anyRef(s, b, l, other, target_long, target);
        };
    }
    var list: [3]Mv = undefined;
    var n: usize = 0;
    if (mva) |v| {
        list[n] = v;
        n += 1;
    }
    if (mvb) |v| {
        if (!(mva != null and std.meta.eql(mva.?, v))) {
            list[n] = v;
            n += 1;
        }
    }
    if (n < 2 and s.h.temporal_mvp) {
        if (temporal(s, c, xp, yp, w, h, l, ref)) |v| {
            list[n] = v;
            n += 1;
        }
    }
    while (n < 2) : (n += 1) list[n] = .{ 0, 0 };
    return list[flag];
}

const luma_taps = [4][8]i32{
    .{ 0, 0, 0, 64, 0, 0, 0, 0 },
    .{ -1, 4, -10, 58, 17, -5, 1, 0 },
    .{ -1, 4, -11, 40, 40, -11, 4, -1 },
    .{ 0, 1, -5, 17, 58, -10, 4, -1 },
};
const chroma_taps = [8][4]i32{
    .{ 0, 64, 0, 0 },
    .{ -2, 58, 10, -2 },
    .{ -4, 54, 16, -2 },
    .{ -6, 46, 28, -4 },
    .{ -4, 36, 36, -4 },
    .{ -4, 28, 46, -6 },
    .{ -2, 16, 54, -4 },
    .{ -2, 10, 58, -2 },
};

/// One plane's fractional sample interpolation (8.5.3.3.3) into 14-bit `out` (`w` across): `taps` 8 for luma,
/// 4 for chroma; `x`, `y` the integer position, `fx`, `fy` the fraction's index.
fn interpolate(comptime taps: usize, ref: []const u16, pw: usize, ph: usize, x: i64, y: i64, fx: usize, fy: usize, w: usize, h: usize, bd: u4, out: []Pred) void {
    const coef: []const [taps]i32 = if (taps == 8) &luma_taps else &chroma_taps;
    const half: i64 = taps / 2 - 1;
    const shift1: u5 = @min(4, bd - 8);
    const shift3: u5 = @max(2, 14 - @as(u5, bd));
    const At = struct {
        fn f(r: []const u16, w_: usize, h_: usize, xx: i64, yy: i64) i32 {
            const cx: usize = @intCast(std.math.clamp(xx, 0, @as(i64, @intCast(w_)) - 1));
            const cy: usize = @intCast(std.math.clamp(yy, 0, @as(i64, @intCast(h_)) - 1));
            return r[cy * w_ + cx];
        }
    };
    if (fx == 0 and fy == 0) {
        for (0..h) |j| for (0..w) |i| {
            out[j * w + i] = @intCast(At.f(ref, pw, ph, x + @as(i64, @intCast(i)), y + @as(i64, @intCast(j))) << shift3);
        };
        return;
    }
    if (fy == 0) {
        for (0..h) |j| for (0..w) |i| {
            var sum: i32 = 0;
            for (0..taps) |t| sum += coef[fx][t] * At.f(ref, pw, ph, x + @as(i64, @intCast(i)) + @as(i64, @intCast(t)) - half, y + @as(i64, @intCast(j)));
            out[j * w + i] = @intCast(sum >> shift1);
        };
        return;
    }
    if (fx == 0) {
        for (0..h) |j| for (0..w) |i| {
            var sum: i32 = 0;
            for (0..taps) |t| sum += coef[fy][t] * At.f(ref, pw, ph, x + @as(i64, @intCast(i)), y + @as(i64, @intCast(j)) + @as(i64, @intCast(t)) - half);
            out[j * w + i] = @intCast(sum >> shift1);
        };
        return;
    }
    var tmp: [(64 + 7) * 64]i32 = undefined;
    const rows = h + taps - 1;
    for (0..rows) |j| for (0..w) |i| {
        var sum: i32 = 0;
        for (0..taps) |t| sum += coef[fx][t] * At.f(ref, pw, ph, x + @as(i64, @intCast(i)) + @as(i64, @intCast(t)) - half, y + @as(i64, @intCast(j)) - half);
        tmp[j * w + i] = sum >> shift1;
    };
    for (0..h) |j| for (0..w) |i| {
        var sum: i32 = 0;
        for (0..taps) |t| sum += coef[fy][t] * tmp[(j + t) * w + i];
        out[j * w + i] = @intCast(sum >> 6);
    };
}

/// The PU's samples (8.5.3.3): each list's interpolation, then the weighted sample prediction into the picture.
fn predict(s: *State, c: *ctu.Slice, x0: u32, y0: u32, w: u32, h: u32, m: Motion) void {
    const p = c.f.pic;
    const bd = c.f.sps.bit_depth;
    const hd = s.h;
    for (0..2) |l| if (m.ref[l] >= 0) {
        const r = s.refs[l][@intCast(m.ref[l])].?;
        const mv = m.mv[l];
        const buf = &s.pred[l];
        interpolate(8, r.y, r.width, r.height, @as(i64, x0) + (mv[0] >> 2), @as(i64, y0) + (mv[1] >> 2), @intCast(mv[0] & 3), @intCast(mv[1] & 3), w, h, bd, buf[0 .. w * h]);
        const cw = r.width / 2;
        const ch = r.height / 2;
        for (0..2) |ci| {
            const off = 64 * 64 + ci * 32 * 32;
            interpolate(4, r.plane(ci + 1), cw, ch, @as(i64, x0 / 2) + (mv[0] >> 3), @as(i64, y0 / 2) + (mv[1] >> 3), @intCast(mv[0] & 7), @intCast(mv[1] & 7), w / 2, h / 2, bd, buf[off .. off + (w / 2) * (h / 2)]);
        }
    };
    const max: i32 = (@as(i32, 1) << bd) - 1;
    const bi = m.ref[0] >= 0 and m.ref[1] >= 0;
    const lu: usize = if (m.ref[0] >= 0) 0 else 1;
    for (0..3) |ci| {
        const sh: u5 = if (ci == 0) 0 else 1;
        const pw = w >> sh;
        const ph = h >> sh;
        const off: usize = if (ci == 0) 0 else 64 * 64 + (ci - 1) * 32 * 32;
        const stride = p.stride(ci);
        const pl = p.plane(ci);
        const xo = x0 >> sh;
        const yo = y0 >> sh;
        const denom: u5 = if (ci == 0) hd.luma_log2_denom else hd.chroma_log2_denom;
        const shift: u5 = 14 - @as(u5, bd);
        for (0..ph) |j| for (0..pw) |i| {
            const k = off + j * pw + i;
            var v: i32 = undefined;
            if (!hd.weighted) {
                if (bi) {
                    v = (@as(i32, s.pred[0][k]) + s.pred[1][k] + (@as(i32, 1) << shift)) >> (shift + 1);
                } else v = (@as(i32, s.pred[lu][k]) + (@as(i32, 1) << (shift - 1))) >> shift;
            } else {
                const log2wd: u5 = denom + shift;
                if (bi) {
                    const w0 = hd.weights[0][@intCast(m.ref[0])];
                    const w1 = hd.weights[1][@intCast(m.ref[1])];
                    v = (@as(i32, s.pred[0][k]) * w0.w[ci] + @as(i32, s.pred[1][k]) * w1.w[ci] + ((w0.o[ci] + w1.o[ci] + 1) << log2wd)) >> (log2wd + 1);
                } else {
                    const wt = hd.weights[lu][@intCast(m.ref[lu])];
                    const pv: i32 = s.pred[lu][k];
                    v = if (log2wd >= 1) ((pv * wt.w[ci] + (@as(i32, 1) << (log2wd - 1))) >> log2wd) + wt.o[ci] else pv * wt.w[ci] + wt.o[ci];
                }
            }
            pl[(yo + j) * stride + xo + i] = @intCast(std.math.clamp(v, 0, max));
        };
    }
}

test "a vector scaled by order-count distances" {
    try std.testing.expectEqual(Mv{ 8, -8 }, scale(.{ 4, -4 }, 1, 2));
    try std.testing.expectEqual(Mv{ 4, -4 }, scale(.{ 8, -8 }, 2, 1));
    try std.testing.expectEqual(Mv{ 3, 0 }, scale(.{ 3, 0 }, 4, 4));
}

test "security review of #977: the 8-tap filter's worst case at half and half is kept whole" {
    // Every positive tap on 255, every negative one on 0, across and down: the largest sum there is.
    const pos = struct {
        fn f(k: usize) bool {
            return k == 1 or k == 3 or k == 4 or k == 6;
        }
    }.f;
    var ref: [64]u16 = undefined;
    for (0..8) |y| for (0..8) |x| {
        ref[y * 8 + x] = if (pos(x) == pos(y)) 255 else 0;
    };
    var out: [1]Pred = undefined;
    interpolate(8, &ref, 8, 8, 3, 3, 2, 2, 1, 1, 8, &out);
    try std.testing.expect(out[0] > std.math.maxInt(i16));
}
