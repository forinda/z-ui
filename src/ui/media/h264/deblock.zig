// SPDX-License-Identifier: MIT

//! H.264's deblocking filter (Rec. ITU-T H.264 §8.7) of a decoded frame:
//! each macroblock's vertical edges, then its horizontal ones, luma's on
//! 4×4 (or 8×8) transform edges and chroma's on 4-sample ones, their
//! boundary strengths (§8.7.2.1) from intra coding, coefficients,
//! references and motion vectors, the thresholds of Tables 8-16 and 8-17
//! from the averaged quantizers and the slice's offsets, and the filters
//! for bS below 4 and equal to 4 (§8.7.2.3, §8.7.2.4).

const std = @import("std");
const pic = @import("pic.zig");

const alpha_tab = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 17, 20, 22, 25, 28, 32, 36, 40, 45, 50, 56, 63, 71, 80, 90, 101, 113, 127, 144, 162, 182, 203, 226, 255, 255 };
const beta_tab = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18 };
const tc0_tab = [3][52]u8{
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 5, 5, 6, 7, 8, 8, 10, 11, 12, 13, 15, 17 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13, 14, 16, 18, 20, 23, 25 },
};

/// What deblocking takes from a slice: disable_deblocking_filter_idc and the offsets (FilterOffsetA, B).
pub const SliceParams = struct { disable: u2 = 0, alpha: i8 = 0, beta: i8 = 0 };

fn clip1(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Filters one line of samples across an edge: `s[i * step]` for i −4..3 around the edge at `s[0]` (q0).
fn filterLine(s: []u8, at: usize, step: usize, bs: u8, chroma: bool, alpha: i32, beta: i32, tc0: i32) void {
    const p0: i32 = s[at - step];
    const q0: i32 = s[at];
    const p1: i32 = s[at - 2 * step];
    const q1: i32 = s[at + step];
    if (!(@abs(p0 - q0) < alpha and @abs(p1 - p0) < beta and @abs(q1 - q0) < beta)) return;
    if (chroma) {
        if (bs < 4) {
            const tc = tc0 + 1;
            const d = std.math.clamp((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3, -tc, tc);
            s[at - step] = clip1(p0 + d);
            s[at] = clip1(q0 - d);
        } else {
            s[at - step] = @intCast((2 * p1 + p0 + q1 + 2) >> 2);
            s[at] = @intCast((2 * q1 + q0 + p1 + 2) >> 2);
        }
        return;
    }
    const p2: i32 = s[at - 3 * step];
    const q2: i32 = s[at + 2 * step];
    const ap = @abs(p2 - p0);
    const aq = @abs(q2 - q0);
    if (bs < 4) {
        const tc = tc0 + @as(i32, @intFromBool(ap < beta)) + @intFromBool(aq < beta);
        const d = std.math.clamp((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3, -tc, tc);
        s[at - step] = clip1(p0 + d);
        s[at] = clip1(q0 - d);
        if (ap < beta) s[at - 2 * step] = @intCast(p1 + std.math.clamp((p2 + ((p0 + q0 + 1) >> 1) - (p1 << 1)) >> 1, -tc0, tc0));
        if (aq < beta) s[at + step] = @intCast(q1 + std.math.clamp((q2 + ((p0 + q0 + 1) >> 1) - (q1 << 1)) >> 1, -tc0, tc0));
        return;
    }
    const strong = @abs(p0 - q0) < ((alpha >> 2) + 2);
    if (ap < beta and strong) {
        const p3: i32 = s[at - 4 * step];
        s[at - step] = @intCast((p2 + 2 * p1 + 2 * p0 + 2 * q0 + q1 + 4) >> 3);
        s[at - 2 * step] = @intCast((p2 + p1 + p0 + q0 + 2) >> 2);
        s[at - 3 * step] = @intCast((2 * p3 + 3 * p2 + p1 + p0 + q0 + 4) >> 3);
    } else s[at - step] = @intCast((2 * p1 + p0 + q1 + 2) >> 2);
    if (aq < beta and strong) {
        const q3: i32 = s[at + 3 * step];
        s[at] = @intCast((p1 + 2 * p0 + 2 * q0 + 2 * q1 + q2 + 4) >> 3);
        s[at + step] = @intCast((p0 + q0 + q1 + q2 + 2) >> 2);
        s[at + 2 * step] = @intCast((2 * q3 + 3 * q2 + q1 + q0 + p0 + 4) >> 3);
    } else s[at] = @intCast((2 * q1 + q0 + p1 + 2) >> 2);
}

fn mvFar(a: pic.Mv, b: pic.Mv) bool {
    return @abs(@as(i32, a[0]) - b[0]) >= 4 or @abs(@as(i32, a[1]) - b[1]) >= 4;
}

/// bS of the edge between 4×4 blocks `bp` of `p` and `bq` of `q` (raster indexes) (§8.7.2.1, frames).
fn strength(p: *const pic.Mb, bp: usize, q: *const pic.Mb, bq: usize, mb_edge: bool) u8 {
    if (p.intra() or q.intra()) return if (mb_edge) 4 else 3;
    if ((p.coded >> @intCast(bp)) & 1 != 0 or (q.coded >> @intCast(bq)) & 1 != 0) return 2;
    const qp_ = pic.quad(bp);
    const qq = pic.quad(bq);
    const pa = p.ref_pic[0][qp_];
    const pb = p.ref_pic[1][qp_];
    const qa = q.ref_pic[0][qq];
    const qb = q.ref_pic[1][qq];
    const pn = @as(u8, @intFromBool(pa >= 0)) + @intFromBool(pb >= 0);
    const qn = @as(u8, @intFromBool(qa >= 0)) + @intFromBool(qb >= 0);
    if (pn != qn) return 1;
    const pm0 = p.mv[0][bp];
    const pm1 = p.mv[1][bp];
    const qm0 = q.mv[0][bq];
    const qm1 = q.mv[1][bq];
    if (pn == 1) {
        const pr = if (pa >= 0) pa else pb;
        const qr = if (qa >= 0) qa else qb;
        if (pr != qr) return 1;
        return @intFromBool(mvFar(if (pa >= 0) pm0 else pm1, if (qa >= 0) qm0 else qm1));
    }
    // Two motion vectors each: the same two pictures, in either order.
    if (!((pa == qa and pb == qb) or (pa == qb and pb == qa))) return 1;
    if (pa != pb) {
        if (pa == qa) return @intFromBool(mvFar(pm0, qm0) or mvFar(pm1, qm1));
        return @intFromBool(mvFar(pm0, qm1) or mvFar(pm1, qm0));
    }
    // Both references the same picture: either pairing close enough.
    return @intFromBool((mvFar(pm0, qm0) or mvFar(pm1, qm1)) and (mvFar(pm0, qm1) or mvFar(pm1, qm0)));
}

const chroma_qp = [52]i8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37, 37, 38, 38, 38, 39, 39, 39, 39 };

/// QPc from QPY and the PPS's offset (Table 8-15).
pub fn chromaQp(qp: i32, offset: i32) i8 {
    return chroma_qp[@intCast(std.math.clamp(qp + offset, 0, 51))];
}

/// The whole frame deblocked in place: `mbs` its macroblocks (width × height in macroblocks), `slices` their
/// slices' parameters by `Mb.slice`.
pub fn frame(p: *pic.Picture, mbs: []const pic.Mb, slices: []const SliceParams) void {
    const wm = p.width / 16;
    const hm = p.height / 16;
    for (0..hm) |my| for (0..wm) |mx| {
        const q = &mbs[my * wm + mx];
        if (q.slice == pic.Mb.none) continue;
        const sp = slices[q.slice];
        if (sp.disable == 1) continue;
        for (0..2) |dir| { // 0: vertical edges, 1: horizontal
            const has_nb = if (dir == 0) mx > 0 else my > 0;
            const nb_i = if (!has_nb) 0 else if (dir == 0) my * wm + mx - 1 else (my - 1) * wm + mx;
            var nb_ok = has_nb;
            if (has_nb) {
                const n = &mbs[nb_i];
                if (n.slice == pic.Mb.none or (sp.disable == 2 and n.slice != q.slice)) nb_ok = false;
            }
            for (0..4) |e| {
                if (e == 0 and !nb_ok) continue;
                if (e != 0 and q.t8x8 and e & 1 == 1) continue;
                const pm = if (e == 0) &mbs[nb_i] else q;
                var bs: [4]u8 = undefined;
                var any = false;
                for (0..4) |k| {
                    const bq = if (dir == 0) k * 4 + e else e * 4 + k;
                    const bp = if (e != 0) (if (dir == 0) bq - 1 else bq - 4) else (if (dir == 0) k * 4 + 3 else 12 + k);
                    bs[k] = strength(pm, bp, q, bq, e == 0);
                    any = any or bs[k] != 0;
                }
                if (!any) continue;
                edge(p, 0, mx * 16, my * 16, dir, e * 4, bs, pm.qp, q.qp, sp);
                if (e & 1 == 0) for (1..3) |c| edge(p, c, mx * 8, my * 8, dir, e * 2, bs, pm.qpc[c - 1], q.qpc[c - 1], sp);
            }
        }
    };
}

/// One edge of a macroblock: plane `c`, the macroblock's top left `x0`, `y0`, `off` samples in; 16 lines of
/// luma (bS per 4) or 8 of chroma (bS per 2).
fn edge(p: *pic.Picture, c: usize, x0: usize, y0: usize, dir: usize, off: usize, bs: [4]u8, qpp: i8, qpq: i8, sp: SliceParams) void {
    const s = p.plane(c);
    const stride = p.stride(c);
    const qav = (@as(i32, qpp) + qpq + 1) >> 1;
    const ia: usize = @intCast(std.math.clamp(qav + sp.alpha, 0, 51));
    const ib: usize = @intCast(std.math.clamp(qav + sp.beta, 0, 51));
    const alpha: i32 = alpha_tab[ia];
    const beta: i32 = beta_tab[ib];
    const n: usize = if (c == 0) 16 else 8;
    for (0..n) |k| {
        const b = bs[if (c == 0) k / 4 else k / 2];
        if (b == 0) continue;
        const tc0: i32 = if (b < 4) tc0_tab[b - 1][ia] else 0;
        const at = if (dir == 0) (y0 + k) * stride + x0 + off else (y0 + off) * stride + x0 + k;
        filterLine(s, at, if (dir == 0) 1 else stride, b, c != 0, alpha, beta, tc0);
    }
}

test "#988: a strong edge between intra macroblocks smooths a step" {
    var line = [8]u8{ 60, 60, 60, 60, 70, 70, 70, 70 };
    filterLine(&line, 4, 1, 4, false, 40, 10, 0);
    try std.testing.expect(line[3] > 60 and line[4] < 70);
    try std.testing.expect(line[0] == 60 and line[7] == 70);
}
