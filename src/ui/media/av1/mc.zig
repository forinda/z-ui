// SPDX-License-Identifier: MIT

//! AV1's inter prediction (§7.11.3): a block's samples from its
//! references through the eight-tap sub-pixel filters (scaled when a
//! reference's size differs), local and global warps, the compound
//! blends (average, distance weights, wedges, difference weights),
//! inter-intra, and overlapped blocks from the neighbours' vectors. The
//! result goes into the frame where the block is; its residual is added
//! after (decode.zig).

const std = @import("std");
const t = @import("tables.zig");
const decode = @import("decode.zig");
const predict = @import("predict.zig");
const inter = @import("inter.zig");
const obu = @import("obu.zig");

const Tile = decode.Tile;
const Mv = decode.Mv;

/// The prediction arrays' stride.
const S = 128;

fn round2(x: i64, n: u6) i64 {
    if (n == 0) return x;
    return (x + (@as(i64, 1) << (n - 1))) >> n;
}

fn round2Signed(x: i64, n: u6) i64 {
    return if (x >= 0) round2(x, n) else -round2(-x, n);
}

fn round2Signed128(x: i128, n: u7) i128 {
    if (n == 0) return x;
    const r = @as(i128, 1) << (n - 1);
    return if (x >= 0) (x + r) >> n else -((-x + r) >> n);
}

fn blockW(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_Wide[b]) * 4;
}

fn blockH(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_High[b]) * 4;
}

const Rounding = struct { r0: u6, r1: u6, post: u6 };

fn rounding(bd: u5, compound: bool) Rounding {
    var r0: u6 = 3;
    var r1: u6 = if (compound) 7 else 11;
    if (bd == 12) r0 += 2;
    if (bd == 12 and !compound) r1 -= 2;
    return .{ .r0 = r0, .r1 = r1, .post = 2 * t.FILTER_BITS - (r0 + r1) };
}

/// compute_prediction (§5.11.33): an inter block's (and an inter-intra
/// block's intra) prediction of each plane.
pub fn computePrediction(tl: *Tile) void {
    const f = tl.f;
    const mask: usize = if (f.seq.use_128x128_superblock) 31 else 15;
    const sb_row = tl.row & mask;
    const sb_col = tl.col & mask;
    const planes: usize = if (tl.has_chroma) 3 else 1;
    for (0..planes) |plane| {
        const s = f.sub(plane);
        const psz = decode.planeSize(tl.size, s[0], s[1]);
        const n4w: usize = t.Num_4x4_Blocks_Wide[psz];
        const n4h: usize = t.Num_4x4_Blocks_High[psz];
        const log2w: u3 = @intCast(2 + t.Mi_Width_Log2[psz]);
        const log2h: u3 = @intCast(2 + t.Mi_Height_Log2[psz]);
        const base_x = (tl.col >> s[0]) * 4;
        const base_y = (tl.row >> s[1]) * 4;
        var cand_row = (tl.row >> s[1]) << s[1];
        var cand_col = (tl.col >> s[0]) << s[0];
        const ii = tl.is_inter and tl.ref_frame[1] == t.INTRA_FRAME;
        if (ii) {
            const mode: u8 = switch (tl.interintra_mode) {
                t.II_DC_PRED => t.DC_PRED,
                t.II_V_PRED => t.V_PRED,
                t.II_H_PRED => t.H_PRED,
                else => t.SMOOTH_PRED,
            };
            const ry: isize = @intCast(sb_row >> s[1]);
            const rx: isize = @intCast(sb_col >> s[0]);
            predict.intra(.{
                .plane = f.planes[plane],
                .max_x = ((f.h.mi_cols * 4) >> s[0]) - 1,
                .max_y = ((f.h.mi_rows * 4) >> s[1]) - 1,
                .bit_depth = tl.bd(),
                .have_left = if (plane == 0) tl.avail_l else tl.avail_lc,
                .have_above = if (plane == 0) tl.avail_u else tl.avail_uc,
                .have_above_right = tl.isDecoded(plane, ry - 1, rx + @as(isize, @intCast(n4w))),
                .have_below_left = tl.isDecoded(plane, ry + @as(isize, @intCast(n4h)), rx - 1),
                .edge_filter = f.seq.enable_intra_edge_filter,
                .smooth_near = if (f.seq.enable_intra_edge_filter) tl.filterType(plane) else false,
            }, base_x, base_y, mode, log2w, log2h);
        }
        var pred_w = blockW(tl.size) >> s[0];
        var pred_h = blockH(tl.size) >> s[1];
        var some_intra = false;
        for (0..(n4h << s[1])) |r| for (0..(n4w << s[0])) |c| {
            const rr = @min(cand_row + r, f.h.mi_rows - 1);
            const cc = @min(cand_col + c, f.h.mi_cols - 1);
            if (tl.mi(rr, cc).ref_frame[0] == t.INTRA_FRAME) some_intra = true;
        };
        if (some_intra) {
            pred_w = n4w * 4;
            pred_h = n4h * 4;
            cand_row = tl.row;
            cand_col = tl.col;
        }
        var r: usize = 0;
        var y: usize = 0;
        while (y < n4h * 4) : (y += pred_h) {
            var c: usize = 0;
            var x: usize = 0;
            while (x < n4w * 4) : (x += pred_w) {
                predictInter(tl, plane, base_x + x, base_y + y, pred_w, pred_h, @min(cand_row + r, f.h.mi_rows - 1), @min(cand_col + c, f.h.mi_cols - 1));
                c += 1;
            }
            r += 1;
        }
    }
}

/// The motion vector scaling process (§7.11.3.3).
const Scaled = struct { x: i64, y: i64, step_x: i64, step_y: i64 };

fn scale(tl: *const Tile, plane: usize, ref: decode.Ref, x: usize, y: usize, mv: Mv) Scaled {
    const f = tl.f;
    const s = f.sub(plane);
    const fw: i64 = f.h.frame_width;
    const fh: i64 = f.h.frame_height;
    const xs = @divTrunc(((@as(i64, ref.upscaled_width)) << t.REF_SCALE_SHIFT) + @divTrunc(fw, 2), fw);
    const ys = @divTrunc(((@as(i64, ref.frame_height)) << t.REF_SCALE_SHIFT) + @divTrunc(fh, 2), fh);
    const half: i64 = 1 << (t.SUBPEL_BITS - 1);
    const ox = (@as(i64, @intCast(x)) << t.SUBPEL_BITS) + ((2 * @as(i64, mv[1])) >> s[0]) + half;
    const oy = (@as(i64, @intCast(y)) << t.SUBPEL_BITS) + ((2 * @as(i64, mv[0])) >> s[1]) + half;
    const bx = ox * xs - (half << t.REF_SCALE_SHIFT);
    const by = oy * ys - (half << t.REF_SCALE_SHIFT);
    const off: i64 = (1 << (t.SCALE_SUBPEL_BITS - t.SUBPEL_BITS)) / 2;
    const sh = t.REF_SCALE_SHIFT + t.SUBPEL_BITS - t.SCALE_SUBPEL_BITS;
    return .{
        .x = round2Signed(bx, sh) + off,
        .y = round2Signed(by, sh) + off,
        .step_x = round2Signed(xs, t.REF_SCALE_SHIFT - t.SCALE_SUBPEL_BITS),
        .step_y = round2Signed(ys, t.REF_SCALE_SHIFT - t.SCALE_SUBPEL_BITS),
    };
}

fn refOf(tl: *const Tile, ref_frame: i8) decode.Ref {
    return tl.f.ctx.?.refs[@intCast(ref_frame - t.LAST_FRAME)];
}

fn refSample(ref: decode.Ref, plane: usize, sx: u1, sy: u1, x: i64, y: i64) i32 {
    const last_x: i64 = ((@as(i64, ref.upscaled_width) + sx) >> sx) - 1;
    const last_y: i64 = ((@as(i64, ref.frame_height) + sy) >> sy) - 1;
    const cx: usize = @intCast(std.math.clamp(x, 0, last_x));
    const cy: usize = @intCast(std.math.clamp(y, 0, last_y));
    return ref.planes[plane][cy * ref.stride[plane] + cx];
}

/// Intra block copy's reference: the frame being decoded, read as far as
/// its mode info reaches (§7.11.3.1 step 11).
fn currentRef(tl: *const Tile) decode.Ref {
    const f = tl.f;
    var r: decode.Ref = .{ .planes = undefined, .stride = undefined, .upscaled_width = f.h.mi_cols * 4, .frame_width = f.h.mi_cols * 4, .frame_height = f.h.mi_rows * 4 };
    for (0..3) |p| {
        r.planes[p] = f.planes[p].data;
        r.stride[p] = f.planes[p].stride;
    }
    return r;
}

/// The block inter prediction process (§7.11.3.4) into `out` (stride S).
fn blockInter(tl: *Tile, plane: usize, ref: decode.Ref, sc: Scaled, w: usize, h: usize, interp: [2]u8, rnd: Rounding, out: []i32) void {
    const s = tl.f.sub(plane);
    const inter_h: usize = @intCast((((@as(i64, @intCast(h)) - 1) * sc.step_y + (1 << t.SCALE_SUBPEL_BITS) - 1) >> t.SCALE_SUBPEL_BITS) + 8);
    const tmp = &tl.mc_tmp;
    var fh: usize = interp[1];
    if (w <= 4) fh = if (fh == t.EIGHTTAP or fh == t.EIGHTTAP_SHARP) 4 else if (fh == t.EIGHTTAP_SMOOTH) 5 else fh;
    for (0..@min(inter_h, mc_rows)) |r| for (0..w) |c| {
        var sum: i64 = 0;
        const p = sc.x + sc.step_x * @as(i64, @intCast(c));
        const taps = &t.Subpel_Filters[@min(fh, 5)][@intCast((p >> 6) & t.SUBPEL_MASK)];
        for (0..8) |k| {
            sum += @as(i64, taps[k]) * refSample(ref, plane, s[0], s[1], (p >> 10) + @as(i64, @intCast(k)) - 3, (sc.y >> 10) + @as(i64, @intCast(r)) - 3);
        }
        tmp[r * S + c] = @intCast(round2(sum, rnd.r0));
    };
    var fv: usize = interp[0];
    if (h <= 4) fv = if (fv == t.EIGHTTAP or fv == t.EIGHTTAP_SHARP) 4 else if (fv == t.EIGHTTAP_SMOOTH) 5 else fv;
    for (0..h) |r| for (0..w) |c| {
        var sum: i64 = 0;
        const p = (sc.y & 1023) + sc.step_y * @as(i64, @intCast(r));
        const taps = &t.Subpel_Filters[@min(fv, 5)][@intCast((p >> 6) & t.SUBPEL_MASK)];
        const base: usize = @intCast(p >> 10);
        for (0..8) |k| sum += @as(i64, taps[k]) * tmp[@as(usize, @min(base + k, mc_rows - 1)) * S + c];
        out[r * S + c] = @intCast(round2(sum, rnd.r1));
    };
}

/// The rows the horizontal filter's output holds: a block 128 high read
/// at twice its size (the most a conformant reference scales by), and
/// the filter's taps.
pub const mc_rows = 2 * 128 + 16;

const Shear = struct { valid: bool, alpha: i32, beta: i32, gamma: i32, delta: i32 };

fn resolveDivisor(d: i64) struct { shift: u7, factor: i64 } {
    const a: u64 = @abs(d);
    const n: u6 = std.math.log2_int(u64, a);
    const e = a - (@as(u64, 1) << n);
    const fi: u64 = if (n > t.DIV_LUT_BITS) @intCast(round2(@intCast(e), n - t.DIV_LUT_BITS)) else e << @intCast(t.DIV_LUT_BITS - n);
    const lut: i64 = t.Div_Lut[@min(fi, t.DIV_LUT_NUM - 1)];
    return .{ .shift = @as(u7, n) + t.DIV_LUT_PREC_BITS, .factor = if (d < 0) -lut else lut };
}

/// The setup shear process (§7.11.3.6).
fn setupShear(wp: [6]i32) Shear {
    if (wp[2] == 0) return .{ .valid = false, .alpha = 0, .beta = 0, .gamma = 0, .delta = 0 };
    const c16 = struct {
        fn f(v: i128) i32 {
            return @intCast(std.math.clamp(v, -32768, 32767));
        }
    };
    const alpha0 = c16.f(@as(i128, wp[2]) - (1 << t.WARPEDMODEL_PREC_BITS));
    const beta0 = c16.f(wp[3]);
    const dv = resolveDivisor(wp[2]);
    const v = @as(i128, wp[4]) << t.WARPEDMODEL_PREC_BITS;
    const gamma0 = c16.f(round2Signed128(v * dv.factor, dv.shift));
    const w = @as(i128, wp[3]) * wp[4];
    const delta0 = c16.f(@as(i128, wp[5]) - round2Signed128(w * dv.factor, dv.shift) - (1 << t.WARPEDMODEL_PREC_BITS));
    const red = struct {
        fn f(x: i32) i32 {
            return @intCast(round2Signed(x, t.WARP_PARAM_REDUCE_BITS) << t.WARP_PARAM_REDUCE_BITS);
        }
    };
    const a = red.f(alpha0);
    const b = red.f(beta0);
    const g = red.f(gamma0);
    const d = red.f(delta0);
    const one: i64 = 1 << t.WARPEDMODEL_PREC_BITS;
    const valid = !(4 * @as(i64, @abs(a)) + 7 * @as(i64, @abs(b)) >= one) and !(4 * @as(i64, @abs(g)) + 4 * @as(i64, @abs(d)) >= one);
    return .{ .valid = valid, .alpha = a, .beta = b, .gamma = g, .delta = d };
}

/// The warp estimation process (§7.11.3.8): the local warp of a block's
/// samples, by least squares.
fn warpEstimation(tl: *Tile) void {
    var a: [2][2]i128 = .{ .{ 0, 0 }, .{ 0, 0 } };
    var bx: [2]i128 = .{ 0, 0 };
    var by: [2]i128 = .{ 0, 0 };
    const w4: i64 = t.Num_4x4_Blocks_Wide[tl.size];
    const h4: i64 = t.Num_4x4_Blocks_High[tl.size];
    const mid_y: i64 = @as(i64, @intCast(tl.row)) * 4 + h4 * 2 - 1;
    const mid_x: i64 = @as(i64, @intCast(tl.col)) * 4 + w4 * 2 - 1;
    const suy = mid_y * 8;
    const sux = mid_x * 8;
    const duy = suy + tl.mv[0][0];
    const dux = sux + tl.mv[0][1];
    const ls = struct {
        fn p(x: i128, y: i128) i128 {
            return ((x * y) >> 2) + (x + y);
        }
    };
    for (0..tl.num_samples) |i| {
        const cl = tl.cand_list[i];
        const sy: i128 = cl[0] - suy;
        const sx: i128 = cl[1] - sux;
        const dy: i128 = cl[2] - duy;
        const dx: i128 = cl[3] - dux;
        if (@abs(sx - dx) < t.LS_MV_MAX and @abs(sy - dy) < t.LS_MV_MAX) {
            a[0][0] += ls.p(sx, sx) + 8;
            a[0][1] += ls.p(sx, sy) + 4;
            a[1][1] += ls.p(sy, sy) + 8;
            bx[0] += ls.p(sx, dx) + 8;
            bx[1] += ls.p(sy, dx) + 4;
            by[0] += ls.p(sx, dy) + 4;
            by[1] += ls.p(sy, dy) + 8;
        }
    }
    const det = a[0][0] * a[1][1] - a[0][1] * a[0][1];
    tl.local_valid = det != 0;
    if (det == 0) return;
    // A determinant past an i64 is past any sample set's: no warp.
    if (det > std.math.maxInt(i64) or det < std.math.minInt(i64)) {
        tl.local_valid = false;
        return;
    }
    const dv = resolveDivisor(@intCast(det));
    var shift: i32 = @as(i32, dv.shift) - t.WARPEDMODEL_PREC_BITS;
    var factor: i128 = dv.factor;
    if (shift < 0) {
        factor <<= @intCast(-shift);
        shift = 0;
    }
    const sh: u7 = @intCast(shift);
    const one: i128 = 1 << t.WARPEDMODEL_PREC_BITS;
    const nondiag = struct {
        fn f(v: i128, fac: i128, s: u7) i32 {
            return @intCast(std.math.clamp(round2Signed128(v * fac, s), -t.WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1, t.WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1));
        }
    };
    const diag = struct {
        fn f(v: i128, fac: i128, s: u7) i32 {
            const o: i128 = 1 << t.WARPEDMODEL_PREC_BITS;
            return @intCast(std.math.clamp(round2Signed128(v * fac, s), o - t.WARPEDMODEL_NONDIAGAFFINE_CLAMP + 1, o + t.WARPEDMODEL_NONDIAGAFFINE_CLAMP - 1));
        }
    };
    const lw = &tl.local_warp;
    lw[2] = diag.f(a[1][1] * bx[0] - a[0][1] * bx[1], factor, sh);
    lw[3] = nondiag.f(-a[0][1] * bx[0] + a[0][0] * bx[1], factor, sh);
    lw[4] = nondiag.f(a[1][1] * by[0] - a[0][1] * by[1], factor, sh);
    lw[5] = diag.f(-a[0][1] * by[0] + a[0][0] * by[1], factor, sh);
    const mvx: i128 = tl.mv[0][1];
    const mvy: i128 = tl.mv[0][0];
    const vx = mvx * (1 << (t.WARPEDMODEL_PREC_BITS - 3)) - (mid_x * (lw[2] - one) + mid_y * @as(i128, lw[3]));
    const vy = mvy * (1 << (t.WARPEDMODEL_PREC_BITS - 3)) - (mid_x * @as(i128, lw[4]) + mid_y * (lw[5] - one));
    lw[0] = @intCast(std.math.clamp(vx, -t.WARPEDMODEL_TRANS_CLAMP, t.WARPEDMODEL_TRANS_CLAMP - 1));
    lw[1] = @intCast(std.math.clamp(vy, -t.WARPEDMODEL_TRANS_CLAMP, t.WARPEDMODEL_TRANS_CLAMP - 1));
}

/// The block warp process (§7.11.3.5): one 8×8 of `out`.
fn blockWarp(tl: *Tile, wp: [6]i32, plane: usize, ref: decode.Ref, x: usize, y: usize, i8_: usize, j8: usize, w: usize, h: usize, rnd: Rounding, out: []i32) void {
    const s = tl.f.sub(plane);
    const src_x: i64 = @as(i64, @intCast(x + j8 * 8 + 4)) << s[0];
    const src_y: i64 = @as(i64, @intCast(y + i8_ * 8 + 4)) << s[1];
    const dst_x = @as(i64, wp[2]) * src_x + @as(i64, wp[3]) * src_y + wp[0];
    const dst_y = @as(i64, wp[4]) * src_x + @as(i64, wp[5]) * src_y + wp[1];
    const sh = setupShear(wp);
    const x4 = dst_x >> s[0];
    const y4 = dst_y >> s[1];
    const ix4 = x4 >> t.WARPEDMODEL_PREC_BITS;
    const sx4 = x4 & ((1 << t.WARPEDMODEL_PREC_BITS) - 1);
    const iy4 = y4 >> t.WARPEDMODEL_PREC_BITS;
    const sy4 = y4 & ((1 << t.WARPEDMODEL_PREC_BITS) - 1);
    var mid: [15][8]i32 = undefined;
    var ia: i64 = -7;
    while (ia < 8) : (ia += 1) {
        var ib: i64 = -4;
        while (ib < 4) : (ib += 1) {
            const sx = sx4 + sh.alpha * ib + sh.beta * ia;
            const offs: usize = @intCast(std.math.clamp(round2(sx, t.WARPEDDIFF_PREC_BITS) + t.WARPEDPIXEL_PREC_SHIFTS, 0, 3 * t.WARPEDPIXEL_PREC_SHIFTS));
            var sum: i64 = 0;
            for (0..8) |k| sum += @as(i64, t.Warped_Filters[offs][k]) * refSample(ref, plane, s[0], s[1], ix4 + ib - 3 + @as(i64, @intCast(k)), iy4 + ia);
            mid[@intCast(ia + 7)][@intCast(ib + 4)] = @intCast(round2(sum, rnd.r0));
        }
    }
    const lim_r: i64 = @min(4, @as(i64, @intCast(h)) - @as(i64, @intCast(i8_ * 8)) - 4);
    const lim_c: i64 = @min(4, @as(i64, @intCast(w)) - @as(i64, @intCast(j8 * 8)) - 4);
    ia = -4;
    while (ia < lim_r) : (ia += 1) {
        var ib: i64 = -4;
        while (ib < lim_c) : (ib += 1) {
            const sy = sy4 + sh.gamma * ib + sh.delta * ia;
            const offs: usize = @intCast(std.math.clamp(round2(sy, t.WARPEDDIFF_PREC_BITS) + t.WARPEDPIXEL_PREC_SHIFTS, 0, 3 * t.WARPEDPIXEL_PREC_SHIFTS));
            var sum: i64 = 0;
            for (0..8) |k| sum += @as(i64, t.Warped_Filters[offs][k]) * mid[@intCast(ia + @as(i64, @intCast(k)) + 4)][@intCast(ib + 4)];
            const oy: usize = @intCast(@as(i64, @intCast(i8_ * 8)) + ia + 4);
            const ox: usize = @intCast(@as(i64, @intCast(j8 * 8)) + ib + 4);
            out[oy * S + ox] = @intCast(round2(sum, rnd.r1));
        }
    }
}

/// The inter prediction process (§7.11.3.1) of a `w` × `h` region at
/// (`x`, `y`) of a plane, with the vectors of the block at `cand_row`,
/// `cand_col`.
fn predictInter(tl: *Tile, plane: usize, x: usize, y: usize, w: usize, h: usize, cand_row: usize, cand_col: usize) void {
    const f = tl.f;
    const hd = f.h;
    const m = tl.mi(cand_row, cand_col).*;
    const compound = m.ref_frame[1] > t.INTRA_FRAME;
    const rnd = rounding(tl.bd(), compound);
    if (plane == 0 and tl.motion_mode == t.LOCALWARP) {
        warpEstimation(tl);
        if (tl.local_valid) tl.local_valid = setupShear(tl.local_warp).valid;
    }
    const global = tl.y_mode == t.GLOBALMV or tl.y_mode == t.GLOBAL_GLOBALMV;
    if (tl.use_intrabc) {
        // No scaling: the current frame's own size (step 9).
        const own: decode.Ref = .{ .planes = undefined, .stride = undefined, .upscaled_width = hd.upscaled_width, .frame_width = hd.frame_width, .frame_height = hd.frame_height };
        blockInter(tl, plane, currentRef(tl), scale(tl, plane, own, x, y, m.mv[0]), w, h, m.interp, rnd, tl.preds[0][0..]);
    }
    for (0..@as(usize, if (compound) 2 else 1)) |list| {
        const rf = m.ref_frame[list];
        if (rf < t.LAST_FRAME) continue;
        const ref = refOf(tl, rf);
        const gm_valid = global and hd.gm_type[@intCast(rf)] > t.TRANSLATION and setupShear(hd.gm_params[@intCast(rf)]).valid;
        const use_warp: u2 = if (w < 8 or h < 8 or hd.force_integer_mv)
            0
        else if (tl.motion_mode == t.LOCALWARP and tl.local_valid)
            1
        else if (gm_valid and !inter.isScaled(tl, rf))
            2
        else
            0;
        const out = tl.preds[list][0..];
        if (use_warp != 0) {
            const wp = if (use_warp == 1) tl.local_warp else hd.gm_params[@intCast(rf)];
            for (0..((h - 1) >> 3) + 1) |i8_| for (0..((w - 1) >> 3) + 1) |j8| {
                blockWarp(tl, wp, plane, ref, x, y, i8_, j8, w, h, rnd, out);
            };
        } else {
            blockInter(tl, plane, ref, scale(tl, plane, ref, x, y, m.mv[list]), w, h, m.interp, rnd, out);
        }
    }
    const ii = tl.is_inter and tl.ref_frame[1] == t.INTRA_FRAME;
    if (tl.compound_type == t.COMPOUND_WEDGE and plane == 0) {
        wedgeMask(tl, w, h);
    } else if (tl.compound_type == t.COMPOUND_INTRA) {
        intraMask(tl, w, h);
    } else if (tl.compound_type == t.COMPOUND_DIFFWTD and plane == 0) {
        diffMask(tl, w, h, rnd);
    }
    var fwd: i64 = 0;
    var bck: i64 = 0;
    if (tl.compound_type == t.COMPOUND_DISTANCE) distanceWeights(tl, m, &fwd, &bck);
    const pl = f.planes[plane];
    const bd = tl.bd();
    if (!compound and !ii) {
        for (0..h) |i| for (0..w) |j| pl.put(x + j, y + i, clip1(tl.preds[0][i * S + j], bd));
    } else if (tl.compound_type == t.COMPOUND_AVERAGE) {
        for (0..h) |i| for (0..w) |j| pl.put(x + j, y + i, clip1(round2(@as(i64, tl.preds[0][i * S + j]) + tl.preds[1][i * S + j], 1 + rnd.post), bd));
    } else if (tl.compound_type == t.COMPOUND_DISTANCE) {
        for (0..h) |i| for (0..w) |j| pl.put(x + j, y + i, clip1(round2(fwd * tl.preds[0][i * S + j] + bck * tl.preds[1][i * S + j], 4 + rnd.post), bd));
    } else {
        maskBlend(tl, plane, x, y, w, h, rnd);
    }
    if (tl.motion_mode == t.OBMC) overlapped(tl, plane, w, h);
}

fn clip1(v: i64, bd: u5) u16 {
    return @intCast(std.math.clamp(v, 0, (@as(i64, 1) << bd) - 1));
}

/// The distance weights process (§7.11.3.15).
fn distanceWeights(tl: *const Tile, m: decode.Mi, fwd: *i64, bck: *i64) void {
    const h = tl.h();
    var dist: [2]i64 = undefined;
    for (0..2) |list| {
        const hint = h.order_hints[@intCast(@max(m.ref_frame[list], 0))];
        dist[list] = std.math.clamp(@abs(inter.relDist(tl, hint, h.order_hint)), 0, t.MAX_FRAME_DISTANCE);
    }
    const d0 = dist[1];
    const d1 = dist[0];
    const order: usize = @intFromBool(d0 <= d1);
    if (d0 == 0 or d1 == 0) {
        fwd.* = t.Quant_Dist_Lookup[3][order];
        bck.* = t.Quant_Dist_Lookup[3][1 - order];
        return;
    }
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const c0: i64 = t.Quant_Dist_Weight[i][order];
        const c1: i64 = t.Quant_Dist_Weight[i][1 - order];
        if (order == 1) {
            if (d0 * c0 > d1 * c1) break;
        } else {
            if (d0 * c0 < d1 * c1) break;
        }
    }
    fwd.* = t.Quant_Dist_Lookup[i][order];
    bck.* = t.Quant_Dist_Lookup[i][1 - order];
}

const master = makeMaster();

fn makeMaster() [6][64][64]u8 {
    @setEvalBranchQuota(1 << 20);
    var mm: [6][64][64]u8 = undefined;
    const n = t.MASK_MASTER_SIZE;
    for (0..n) |j| {
        var shift: isize = n / 4;
        var i: usize = 0;
        while (i < n) : (i += 2) {
            mm[3][i][j] = t.Wedge_Master_Oblique_Even[@intCast(std.math.clamp(@as(isize, @intCast(j)) - shift, 0, n - 1))];
            shift -= 1;
            mm[3][i + 1][j] = t.Wedge_Master_Oblique_Odd[@intCast(std.math.clamp(@as(isize, @intCast(j)) - shift, 0, n - 1))];
            mm[1][i][j] = t.Wedge_Master_Vertical[j];
            mm[1][i + 1][j] = t.Wedge_Master_Vertical[j];
        }
    }
    for (0..n) |i| for (0..n) |j| {
        const msk = mm[3][i][j];
        mm[2][j][i] = msk;
        mm[4][i][n - 1 - j] = 64 - msk;
        mm[5][n - 1 - j][i] = 64 - msk;
        mm[0][j][i] = mm[1][i][j];
    };
    return mm;
}

fn shapeOf(bsize: usize) usize {
    const w4 = t.Num_4x4_Blocks_Wide[bsize];
    const h4 = t.Num_4x4_Blocks_High[bsize];
    return if (h4 > w4) 0 else if (h4 < w4) 1 else 2;
}

/// The wedge mask process (§7.11.3.11), WedgeMasks' entry made as asked.
fn wedgeMask(tl: *Tile, w: usize, h: usize) void {
    const bsize = tl.size;
    const bw = blockW(bsize);
    const bh = blockH(bsize);
    const cb = t.Wedge_Codebook[shapeOf(bsize)][tl.wedge_index & 15];
    const dir: usize = cb[0];
    const xoff: usize = t.MASK_MASTER_SIZE / 2 - ((@as(usize, cb[1]) * bw) >> 3);
    const yoff: usize = t.MASK_MASTER_SIZE / 2 - ((@as(usize, cb[2]) * bh) >> 3);
    var sum: usize = 0;
    for (0..bw) |i| sum += master[dir][yoff][xoff + i];
    for (1..bh) |i| sum += master[dir][yoff + i][xoff];
    const avg = (sum + (bw + bh - 1) / 2) / (bw + bh - 1);
    const flip: u1 = @intFromBool(avg < 32);
    for (0..@min(h, bh)) |i| for (0..@min(w, bw)) |j| {
        const v = master[dir][yoff + i][xoff + j];
        tl.mask[i * S + j] = if (tl.wedge_sign == flip) v else 64 - v;
    };
}

/// The intra mode variant mask process (§7.11.3.13).
fn intraMask(tl: *Tile, w: usize, h: usize) void {
    const size_scale = 128 / @max(h, w);
    for (0..h) |i| for (0..w) |j| {
        tl.mask[i * S + j] = switch (tl.interintra_mode) {
            t.II_V_PRED => t.Ii_Weights_1d[i * size_scale],
            t.II_H_PRED => t.Ii_Weights_1d[j * size_scale],
            t.II_SMOOTH_PRED => t.Ii_Weights_1d[@min(i, j) * size_scale],
            else => 32,
        };
    };
}

/// The difference weight mask process (§7.11.3.12).
fn diffMask(tl: *Tile, w: usize, h: usize, rnd: Rounding) void {
    const sh: u6 = @intCast(@as(u6, tl.bd() - 8) + rnd.post);
    for (0..h) |i| for (0..w) |j| {
        const d: i64 = @intCast(@abs(@as(i64, tl.preds[0][i * S + j]) - tl.preds[1][i * S + j]));
        const m: i64 = std.math.clamp(38 + @divTrunc(round2(d, sh), 16), 0, 64);
        tl.mask[i * S + j] = @intCast(if (tl.mask_type == 1) 64 - m else m);
    };
}

/// The mask blend process (§7.11.3.14).
fn maskBlend(tl: *Tile, plane: usize, x: usize, y: usize, w: usize, h: usize, rnd: Rounding) void {
    const s = tl.f.sub(plane);
    const pl = tl.f.planes[plane];
    const bd = tl.bd();
    for (0..h) |i| for (0..w) |j| {
        const mk = &tl.mask;
        const m: i64 = if ((s[0] == 0 and s[1] == 0) or (tl.interintra and !tl.wedge_interintra))
            mk[i * S + j]
        else if (s[0] == 1 and s[1] == 0)
            round2(@as(i64, mk[i * S + 2 * j]) + mk[i * S + 2 * j + 1], 1)
        else
            round2(@as(i64, mk[2 * i * S + 2 * j]) + mk[2 * i * S + 2 * j + 1] + mk[(2 * i + 1) * S + 2 * j] + mk[(2 * i + 1) * S + 2 * j + 1], 2);
        if (tl.interintra) {
            const p0: i64 = clip1(round2(tl.preds[0][i * S + j], rnd.post), bd);
            const p1: i64 = pl.at(x + j, y + i);
            pl.put(x + j, y + i, @intCast(round2(m * p1 + (64 - m) * p0, 6)));
        } else {
            const p0: i64 = tl.preds[0][i * S + j];
            const p1: i64 = tl.preds[1][i * S + j];
            pl.put(x + j, y + i, clip1(round2(m * p0 + (64 - m) * p1, 6 + rnd.post), bd));
        }
    };
}

fn obmcMask(len: usize) []const u8 {
    return switch (len) {
        2 => &t.Obmc_Mask_2,
        4 => &t.Obmc_Mask_4,
        8 => &t.Obmc_Mask_8,
        16 => &t.Obmc_Mask_16,
        else => &t.Obmc_Mask_32,
    };
}

/// The overlapped motion compensation process (§7.11.3.9).
fn overlapped(tl: *Tile, plane: usize, w: usize, h: usize) void {
    const f = tl.f;
    const s = f.sub(plane);
    const rnd = rounding(tl.bd(), false);
    if (tl.avail_u and decode.planeSize(tl.size, s[0], s[1]) >= t.BLOCK_8X8) {
        const w4: usize = t.Num_4x4_Blocks_Wide[tl.size];
        var x4 = tl.col;
        const y4 = tl.row;
        var count: usize = 0;
        const limit = @min(4, t.Mi_Width_Log2[tl.size]);
        while (count < limit and x4 < @min(f.h.mi_cols, tl.col + w4)) {
            const cr = tl.row - 1;
            const cc = @min(x4 | 1, f.h.mi_cols - 1);
            const cand = tl.mi(cr, cc).*;
            const step4: usize = std.math.clamp(t.Num_4x4_Blocks_Wide[cand.size], 2, 16);
            if (cand.ref_frame[0] > t.INTRA_FRAME) {
                count += 1;
                const pw = @min(w, (step4 * 4) >> s[0]);
                const ph = @min(h >> 1, @as(usize, 32) >> s[1]);
                overlap(tl, plane, cand, (x4 * 4) >> s[0], (y4 * 4) >> s[1], pw, ph, 0, obmcMask(ph), rnd);
            }
            x4 += step4;
        }
    }
    if (tl.avail_l) {
        const h4: usize = t.Num_4x4_Blocks_High[tl.size];
        const x4 = tl.col;
        var y4 = tl.row;
        var count: usize = 0;
        const limit = @min(4, t.Mi_Height_Log2[tl.size]);
        while (count < limit and y4 < @min(f.h.mi_rows, tl.row + h4)) {
            const cc = tl.col - 1;
            const cr = @min(y4 | 1, f.h.mi_rows - 1);
            const cand = tl.mi(cr, cc).*;
            const step4: usize = std.math.clamp(t.Num_4x4_Blocks_High[cand.size], 2, 16);
            if (cand.ref_frame[0] > t.INTRA_FRAME) {
                count += 1;
                const pw = @min(w >> 1, @as(usize, 32) >> s[0]);
                const ph = @min(h, (step4 * 4) >> s[1]);
                overlap(tl, plane, cand, (x4 * 4) >> s[0], (y4 * 4) >> s[1], pw, ph, 1, obmcMask(pw), rnd);
            }
            y4 += step4;
        }
    }
}

fn overlap(tl: *Tile, plane: usize, cand: decode.Mi, px: usize, py: usize, pw: usize, ph: usize, pass: u1, mask: []const u8, rnd: Rounding) void {
    if (pw == 0 or ph == 0) return;
    const ref = refOf(tl, cand.ref_frame[0]);
    const out = tl.preds[1][0..];
    blockInter(tl, plane, ref, scale(tl, plane, ref, px, py, cand.mv[0]), pw, ph, cand.interp, rnd, out);
    const pl = tl.f.planes[plane];
    const bd = tl.bd();
    for (0..ph) |i| for (0..pw) |j| {
        const o: i64 = clip1(out[i * S + j], bd);
        const m: i64 = if (pass == 0) mask[@min(i, mask.len - 1)] else mask[@min(j, mask.len - 1)];
        const cur: i64 = pl.at(px + j, py + i);
        pl.put(px + j, py + i, @intCast(round2(m * cur + (64 - m) * o, 6)));
    };
}

test "the wedge masks hold what the specification's construction makes" {
    // Vertical: a column's value is Wedge_Master_Vertical's.
    try std.testing.expectEqual(t.Wedge_Master_Vertical[31], master[1][7][31]);
    // Horizontal is vertical turned.
    try std.testing.expectEqual(master[1][3][40], master[0][40][3]);
    // 117 mirrors 63 and inverts it.
    try std.testing.expectEqual(64 - master[3][10][20], master[4][10][63 - 20]);
}

test "a shear's limits (7.11.3.6): identity is valid, a large skew isn't" {
    const id: [6]i32 = .{ 0, 0, 1 << 16, 0, 0, 1 << 16 };
    try std.testing.expect(setupShear(id).valid);
    const skew: [6]i32 = .{ 0, 0, 1 << 16, 1 << 14, 0, 1 << 16 };
    try std.testing.expect(!setupShear(skew).valid);
}

test "the divisor of 2^k is exact (7.11.3.7)" {
    const d = resolveDivisor(1 << 16);
    try std.testing.expectEqual(@as(u7, 16 + 14), d.shift);
    try std.testing.expectEqual(@as(i64, 16384), d.factor);
    try std.testing.expectEqual(@as(i64, -16384), resolveDivisor(-(1 << 16)).factor);
}

comptime {
    _ = obu;
}
