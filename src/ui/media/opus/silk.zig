// SPDX-License-Identifier: MIT

//! Opus's SILK layer (RFC 6716 §4.2): speech decoded at 8, 12 or 16 kHz from linear prediction. Its arithmetic
//! is fixed point and normative, so this follows the RFC's reference decoder (`silk/dec_API.c`,
//! `decode_frame.c` and what they call) operation for operation, with RFC 8251's errata (§3 the stereo state
//! cleared at a reset, §6 and §7 integer wrap-arounds): the samples are libopus's, bit for bit. Every
//! arithmetic step wraps rather than traps, as the C relies on two's complement, so a hostile frame gives
//! noise, never a panic.
//!
//! Specification: RFC 6716, https://www.rfc-editor.org/rfc/rfc6716 §4.2, Appendix A (`silk/`); RFC 8251.

const std = @import("std");
const range = @import("range.zig");
const t = @import("silk_tables.zig");

const max_lpc_order = 16;
const min_lpc_order = 10;
const max_fs_khz = 16;
const max_nb_subfr = 4;
const sub_frame_ms = 5;
const max_sub_frame_length = sub_frame_ms * max_fs_khz;
const max_frame_length = max_sub_frame_length * max_nb_subfr;
const ltp_mem_ms = 20;
const ltp_order = 5;
const max_frames_per_packet = 3;
const shell_frame = 16;
const max_shell_blocks = max_frame_length / shell_frame;
const nlsf_quant_max_amplitude = 4;
const n_levels_qgain = 64;
const min_delta_gain_quant = -4;
const max_delta_gain_quant = 36;
const inv_scale_q16: i32 = (65536 * (((88 - 2) * 128) / 6)) / (n_levels_qgain - 1);
const gain_offset: i32 = (2 * 128) / 6 + 16 * 128;
const quant_level_adjust_q10 = 80;
const stereo_interp_ms = 8;
const rand_buf_size = 128;
const cng_buf_mask_max = 255;

pub const SignalType = enum(u2) { inactive = 0, unvoiced = 1, voiced = 2 };
const Cond = enum { independently, independently_no_ltp_scaling, conditionally };

// --- The reference's fixed-point macros, as functions; every one wraps as the C does. ---

fn i16of(x: i32) i32 {
    return @as(i16, @truncate(x));
}
fn smulbb(a: i32, b: i32) i32 {
    return i16of(a) *% i16of(b);
}
fn smlabb(a: i32, b: i32, c: i32) i32 {
    return a +% smulbb(b, c);
}
fn smulwb(a: i32, b: i32) i32 {
    const bb = i16of(b);
    return (a >> 16) *% bb +% (((a & 0xffff) *% bb) >> 16);
}
fn smlawb(a: i32, b: i32, c: i32) i32 {
    return a +% smulwb(b, c);
}
fn rshiftRound(a: i32, s: u5) i32 {
    if (s == 1) return (a >> 1) +% (a & 1);
    return ((a >> (s - 1)) +% 1) >> 1;
}
fn rshiftRound64(a: i64, s: u6) i64 {
    if (s == 1) return (a >> 1) +% (a & 1);
    return ((a >> (s - 1)) +% 1) >> 1;
}
fn smulww(a: i32, b: i32) i32 {
    return smulwb(a, b) +% a *% rshiftRound(b, 16);
}
fn smlaww(a: i32, b: i32, c: i32) i32 {
    return smlawb(a, b, c) +% b *% rshiftRound(c, 16);
}
fn smmul(a: i32, b: i32) i32 {
    return @truncate((@as(i64, a) * b) >> 32);
}
fn lshift(a: i32, s: u5) i32 {
    return @bitCast(@as(u32, @bitCast(a)) << s);
}
fn sat16(a: i32) i32 {
    return std.math.clamp(a, std.math.minInt(i16), std.math.maxInt(i16));
}
fn clz32(a: i32) i32 {
    return @clz(@as(u32, @bitCast(a)));
}
fn abs32(a: i32) i32 {
    return if (a > 0) a else 0 -% a;
}
fn limit(a: i32, l1: i32, l2: i32) i32 {
    return if (l1 > l2) std.math.clamp(a, l2, l1) else std.math.clamp(a, l1, l2);
}
fn lshiftSat32(a: i32, s: u5) i32 {
    const lo = @as(i32, std.math.minInt(i32)) >> s;
    const hi = @as(i32, std.math.maxInt(i32)) >> s;
    return lshift(limit(a, lo, hi), s);
}
fn ror32(a: i32, rot: i32) i32 {
    const x: u32 = @bitCast(a);
    if (rot == 0) return a;
    if (rot < 0) {
        const m: u5 = @intCast(-rot);
        return @bitCast(std.math.rotl(u32, x, m));
    }
    return @bitCast(std.math.rotr(u32, x, @as(u5, @intCast(rot))));
}
fn rand(seed: i32) i32 {
    return @bitCast(@as(u32, 907633515) +% @as(u32, @bitCast(seed)) *% 196314165);
}
fn div32(a: i32, b: i32) i32 {
    if (b == 0) return 0;
    if (a == std.math.minInt(i32) and b == -1) return a;
    return @divTrunc(a, b);
}

fn inverse32VarQ(b32: i32, qres: i32) i32 {
    if (b32 == 0) return std.math.maxInt(i32);
    const b_headrm = clz32(abs32(b32)) - 1;
    const b32_nrm = lshift(b32, @intCast(b_headrm));
    const b32_inv = div32(std.math.maxInt(i32) >> 2, b32_nrm >> 16);
    var result = lshift(b32_inv, 16);
    const err_q32 = lshift((1 << 29) -% smulwb(b32_nrm, b32_inv), 3);
    result = smlaww(result, err_q32, b32_inv);
    const ls = 61 - b_headrm - qres;
    if (ls <= 0) return lshiftSat32(result, @intCast(@min(31, -ls)));
    if (ls < 32) return result >> @intCast(ls);
    return 0;
}

fn div32VarQ(a32: i32, b32: i32, qres: i32) i32 {
    if (b32 == 0) return 0;
    const a_headrm = clz32(abs32(a32)) - 1;
    var a32_nrm = lshift(a32, @intCast(@max(0, a_headrm)));
    const b_headrm = clz32(abs32(b32)) - 1;
    const b32_nrm = lshift(b32, @intCast(@max(0, b_headrm)));
    const b32_inv = div32(std.math.maxInt(i32) >> 2, b32_nrm >> 16);
    var result = smulwb(a32_nrm, b32_inv);
    a32_nrm = a32_nrm -% lshift(smmul(b32_nrm, result), 3);
    result = smlawb(result, a32_nrm, b32_inv);
    const ls = 29 + a_headrm - b_headrm - qres;
    if (ls < 0) return lshiftSat32(result, @intCast(@min(31, -ls)));
    if (ls < 32) return result >> @intCast(ls);
    return 0;
}

fn sqrtApprox(x: i32) i32 {
    if (x <= 0) return 0;
    const lz = clz32(x);
    const frac_q7 = ror32(x, 24 - lz) & 0x7f;
    var y: i32 = if (lz & 1 != 0) 32768 else 46214;
    y >>= @intCast(lz >> 1);
    return smlawb(y, y, smulbb(213, frac_q7));
}

fn log2lin(in_log_q7: i32) i32 {
    if (in_log_q7 < 0) return 0;
    // The decoder never passes more (`decodeParameters` holds gains there); past it the shift would leave 32 bits.
    if (in_log_q7 > 3967) return std.math.maxInt(i32);
    var out = lshift(1, @intCast(in_log_q7 >> 7));
    const frac_q7 = in_log_q7 & 0x7f;
    const poly = smlawb(frac_q7, smulbb(frac_q7, 128 - frac_q7), -174);
    if (in_log_q7 < 2048) {
        out = out +% ((out *% poly) >> 7);
    } else {
        out = out +% (out >> 7) *% poly;
    }
    return out;
}

/// `sum_sqr_shift`: the energy of `x` and the shift that keeps it in 31 bits.
fn sumSqrShift(x: []const i16) struct { energy: i32, shift: u5 } {
    var nrg: i32 = 0;
    var shft: u5 = 0;
    const len: usize = x.len -| 1;
    var i: usize = 0;
    while (i < len) : (i += 2) {
        nrg = smlabb(nrg, x[i], x[i]);
        nrg = smlabb(nrg, x[i + 1], x[i + 1]);
        if (nrg < 0) {
            // The C's `break` skips its `i += 2`: the pair that overflowed is added again, shifted.
            nrg = @bitCast(@as(u32, @bitCast(nrg)) >> 2);
            shft = 2;
            break;
        }
    }
    while (i < len) : (i += 2) {
        var tmp = smulbb(x[i], x[i]);
        tmp = smlabb(tmp, x[i + 1], x[i + 1]);
        nrg = @bitCast(@as(u32, @bitCast(nrg)) +% (@as(u32, @bitCast(tmp)) >> shft));
        if (nrg < 0) {
            nrg = @bitCast(@as(u32, @bitCast(nrg)) >> 2);
            shft +|= 2;
        }
    }
    if (x.len > 0 and i == len) {
        const tmp = smulbb(x[i], x[i]);
        nrg = @bitCast(@as(u32, @bitCast(nrg)) +% (@as(u32, @bitCast(tmp)) >> shft));
    }
    if (nrg & @as(i32, @bitCast(@as(u32, 0xC0000000))) != 0) {
        nrg = @bitCast(@as(u32, @bitCast(nrg)) >> 2);
        shft +|= 2;
    }
    return .{ .energy = nrg, .shift = shft };
}

// --- Filters and LPC (§4.2.7.5). ---

fn bwexpander(ar: []i16, chirp_in: i32) void {
    var chirp = chirp_in;
    const minus_one = chirp - 65536;
    for (ar[0 .. ar.len - 1]) |*a| {
        a.* = @truncate(rshiftRound(chirp *% a.*, 16));
        chirp +%= rshiftRound(chirp *% minus_one, 16);
    }
    ar[ar.len - 1] = @truncate(rshiftRound(chirp *% ar[ar.len - 1], 16));
}

fn bwexpander32(ar: []i32, chirp_in: i32) void {
    var chirp = chirp_in;
    const minus_one = chirp - 65536;
    for (ar[0 .. ar.len - 1]) |*a| {
        a.* = smulww(chirp, a.*);
        chirp +%= rshiftRound(chirp *% minus_one, 16);
    }
    ar[ar.len - 1] = smulww(chirp, ar[ar.len - 1]);
}

/// `LPC_analysis_filter`: out[d..len] the residual of `in` through `b`; out[0..d] zero.
fn lpcAnalysisFilter(out: []i16, in: []const i16, b: []const i16, len: usize) void {
    const d = b.len;
    var ix = d;
    while (ix < len) : (ix += 1) {
        var acc: i32 = smulbb(in[ix - 1], b[0]);
        for (1..d) |j| acc = smlabb(acc, in[ix - 1 - j], b[j]);
        acc = lshift(in[ix], 12) -% acc;
        out[ix] = @truncate(sat16(rshiftRound(acc, 12)));
    }
    @memset(out[0..d], 0);
}

const qa_inv = 24;
const a_limit: i32 = @intFromFloat(0.99975 * @as(f64, 1 << qa_inv) + 0.5);

fn invPredGainQa(a_qa: *[2][max_lpc_order]i32, order: usize) i32 {
    var anew: *[max_lpc_order]i32 = &a_qa[order & 1];
    var inv_gain_q30: i32 = 1 << 30;
    var k = order - 1;
    while (k > 0) : (k -= 1) {
        if (anew[k] > a_limit or anew[k] < -a_limit) return 0;
        const rc_q31 = 0 -% lshift(anew[k], 31 - qa_inv);
        const rc_mult1_q30 = (@as(i32, 1) << 30) -% smmul(rc_q31, rc_q31);
        const mult2q = 32 - clz32(abs32(rc_mult1_q30));
        const rc_mult2 = inverse32VarQ(rc_mult1_q30, mult2q + 30);
        inv_gain_q30 = lshift(smmul(inv_gain_q30, rc_mult1_q30), 2);
        const aold = anew;
        anew = &a_qa[k & 1];
        for (0..k) |n| {
            // RFC 8251 §6: a step that leaves 32 bits makes the filter unstable.
            const prod: i32 = @truncate(rshiftRound64(@as(i64, aold[k - n - 1]) * rc_q31, 31));
            const tmp_qa: i32 = @intCast(std.math.clamp(@as(i64, aold[n]) - prod, std.math.minInt(i32), std.math.maxInt(i32)));
            const tmp64 = rshiftRound64(@as(i64, tmp_qa) * rc_mult2, @intCast(@max(1, mult2q)));
            if (tmp64 > std.math.maxInt(i32) or tmp64 < std.math.minInt(i32)) return 0;
            anew[n] = @intCast(tmp64);
        }
    }
    if (anew[0] > a_limit or anew[0] < -a_limit) return 0;
    const rc_q31 = 0 -% lshift(anew[0], 31 - qa_inv);
    const rc_mult1_q30 = (@as(i32, 1) << 30) -% smmul(rc_q31, rc_q31);
    inv_gain_q30 = lshift(smmul(inv_gain_q30, rc_mult1_q30), 2);
    return inv_gain_q30;
}

fn lpcInversePredGain(a_q12: []const i16) i32 {
    var a_qa: [2][max_lpc_order]i32 = undefined;
    const anew = &a_qa[a_q12.len & 1];
    var dc_resp: i32 = 0;
    for (a_q12, 0..) |a, k| {
        dc_resp += a;
        anew[k] = lshift(a, qa_inv - 12);
    }
    if (dc_resp >= 4096) return 0;
    return invPredGainQa(&a_qa, a_q12.len);
}

const qa_nlsf = 16;
const ordering16 = [16]u8{ 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1 };
const ordering10 = [10]u8{ 0, 9, 6, 3, 4, 5, 8, 1, 2, 7 };

fn nlsf2aFindPoly(out: []i32, c_lsf: []const i32, dd: usize) void {
    out[0] = lshift(1, qa_nlsf);
    out[1] = 0 -% c_lsf[0];
    for (1..dd) |k| {
        const ftmp = c_lsf[2 * k];
        out[k + 1] = lshift(out[k - 1], 1) -% @as(i32, @truncate(rshiftRound64(@as(i64, ftmp) * out[k], qa_nlsf)));
        var n = k;
        while (n > 1) : (n -= 1) {
            out[n] +%= out[n - 2] -% @as(i32, @truncate(rshiftRound64(@as(i64, ftmp) * out[n - 1], qa_nlsf)));
        }
        out[1] -%= ftmp;
    }
}

/// `NLSF2A`: normalized line spectral frequencies to LPC coefficients, stable (§4.2.7.5.6, §4.2.7.5.8).
fn nlsf2a(a_q12: []i16, nlsf: []const i16) void {
    const d = nlsf.len;
    const ordering: []const u8 = if (d == 16) &ordering16 else &ordering10;
    var cos_lsf: [max_lpc_order]i32 = undefined;
    for (nlsf, 0..) |f, k| {
        const fi: usize = @intCast(@as(i32, f) >> 8);
        const f_frac = @as(i32, f) - lshift(@intCast(fi), 8);
        const cos_val: i32 = t.LSFCosTab_FIX_Q12[fi];
        const delta = @as(i32, t.LSFCosTab_FIX_Q12[fi + 1]) - cos_val;
        cos_lsf[ordering[k]] = rshiftRound(lshift(cos_val, 8) +% delta *% f_frac, 20 - qa_nlsf);
    }
    const dd = d >> 1;
    var p: [max_lpc_order / 2 + 1]i32 = undefined;
    var q: [max_lpc_order / 2 + 1]i32 = undefined;
    var odd: [max_lpc_order]i32 = undefined;
    nlsf2aFindPoly(&p, cos_lsf[0..d], dd);
    for (0..d - 1) |i| odd[i] = cos_lsf[i + 1];
    odd[d - 1] = 0;
    nlsf2aFindPoly(&q, odd[0..d], dd);
    var a32: [max_lpc_order]i32 = undefined;
    for (0..dd) |k| {
        const ptmp = p[k + 1] +% p[k];
        const qtmp = q[k + 1] -% q[k];
        a32[k] = 0 -% qtmp -% ptmp;
        a32[d - k - 1] = qtmp -% ptmp;
    }
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var maxabs: i32 = 0;
        var idx: usize = 0;
        for (a32[0..d], 0..) |a, k| {
            const v = abs32(a);
            if (v > maxabs) {
                maxabs = v;
                idx = k;
            }
        }
        maxabs = rshiftRound(maxabs, qa_nlsf + 1 - 12);
        if (maxabs <= std.math.maxInt(i16)) break;
        maxabs = @min(maxabs, 163838);
        const sc_q16 = @as(i32, 65470) -% div32(lshift(maxabs -% std.math.maxInt(i16), 14), (maxabs *% @as(i32, @intCast(idx + 1))) >> 2);
        bwexpander32(a32[0..d], sc_q16);
    }
    if (i == 10) {
        for (0..d) |k| {
            a_q12[k] = @intCast(sat16(rshiftRound(a32[k], qa_nlsf + 1 - 12)));
            a32[k] = lshift(a_q12[k], qa_nlsf + 1 - 12);
        }
    } else {
        for (0..d) |k| a_q12[k] = @truncate(rshiftRound(a32[k], qa_nlsf + 1 - 12));
    }
    // 1 / 1e4 in Q30.
    const min_inv_gain: i32 = @intFromFloat(1.0 / 1e4 * @as(f64, 1 << 30) + 0.5);
    for (0..16) |j| {
        if (lpcInversePredGain(a_q12[0..d]) >= min_inv_gain) break;
        bwexpander32(a32[0..d], 65536 - lshift(2, @intCast(j)));
        for (0..d) |k| a_q12[k] = @truncate(rshiftRound(a32[k], qa_nlsf + 1 - 12));
    }
}

const Codebook = struct {
    n_vectors: usize,
    order: usize,
    quant_step_q16: i32,
    cb1_nlsf_q8: []const u8,
    cb1_icdf: []const u8,
    pred_q8: []const u8,
    ec_sel: []const u8,
    ec_icdf: []const u8,
    delta_min_q15: []const i16,
};

fn fixConst(c: f64, q: u5) i32 {
    return @intFromFloat(c * @as(f64, @floatFromInt(@as(i64, 1) << q)) + 0.5);
}

const cb_nb_mb: Codebook = .{
    .n_vectors = 32,
    .order = 10,
    .quant_step_q16 = fixConst(0.18, 16),
    .cb1_nlsf_q8 = &t.NLSF_CB1_NB_MB_Q8,
    .cb1_icdf = &t.NLSF_CB1_iCDF_NB_MB,
    .pred_q8 = &t.NLSF_PRED_NB_MB_Q8,
    .ec_sel = &t.NLSF_CB2_SELECT_NB_MB,
    .ec_icdf = &t.NLSF_CB2_iCDF_NB_MB,
    .delta_min_q15 = &t.NLSF_DELTA_MIN_NB_MB_Q15,
};
const cb_wb: Codebook = .{
    .n_vectors = 32,
    .order = 16,
    .quant_step_q16 = fixConst(0.15, 16),
    .cb1_nlsf_q8 = &t.NLSF_CB1_WB_Q8,
    .cb1_icdf = &t.NLSF_CB1_iCDF_WB,
    .pred_q8 = &t.NLSF_PRED_WB_Q8,
    .ec_sel = &t.NLSF_CB2_SELECT_WB,
    .ec_icdf = &t.NLSF_CB2_iCDF_WB,
    .delta_min_q15 = &t.NLSF_DELTA_MIN_WB_Q15,
};

fn nlsfUnpack(ec_ix: []i16, pred_q8: []u8, cb: *const Codebook, cb1_index: usize) void {
    const sel = cb.ec_sel[cb1_index * cb.order / 2 ..];
    var i: usize = 0;
    while (i < cb.order) : (i += 2) {
        const entry = sel[i / 2];
        ec_ix[i] = @intCast(smulbb((entry >> 1) & 7, 2 * nlsf_quant_max_amplitude + 1));
        pred_q8[i] = cb.pred_q8[i + (entry & 1) * (cb.order - 1)];
        ec_ix[i + 1] = @intCast(smulbb((entry >> 5) & 7, 2 * nlsf_quant_max_amplitude + 1));
        pred_q8[i + 1] = cb.pred_q8[i + ((entry >> 4) & 1) * (cb.order - 1) + 1];
    }
}

fn nlsfStabilize(nlsf: []i16, delta_min: []const i16) void {
    const l = nlsf.len;
    var loops: usize = 0;
    while (loops < 20) : (loops += 1) {
        var min_diff: i32 = @as(i32, nlsf[0]) - delta_min[0];
        var big_i: usize = 0;
        for (1..l) |i| {
            const diff = @as(i32, nlsf[i]) - (@as(i32, nlsf[i - 1]) + delta_min[i]);
            if (diff < min_diff) {
                min_diff = diff;
                big_i = i;
            }
        }
        const last = (@as(i32, 1) << 15) - (@as(i32, nlsf[l - 1]) + delta_min[l]);
        if (last < min_diff) {
            min_diff = last;
            big_i = l;
        }
        if (min_diff >= 0) return;
        if (big_i == 0) {
            nlsf[0] = delta_min[0];
        } else if (big_i == l) {
            nlsf[l - 1] = @intCast((@as(i32, 1) << 15) - delta_min[l]);
        } else {
            var min_center: i32 = 0;
            for (0..big_i) |k| min_center += delta_min[k];
            min_center += delta_min[big_i] >> 1;
            var max_center: i32 = 1 << 15;
            var k = l;
            while (k > big_i) : (k -= 1) max_center -= delta_min[k];
            max_center -= delta_min[big_i] >> 1;
            const center: i32 = limit(rshiftRound(@as(i32, nlsf[big_i - 1]) + nlsf[big_i], 1), min_center, max_center);
            nlsf[big_i - 1] = @truncate(center - (delta_min[big_i] >> 1));
            nlsf[big_i] = @truncate(@as(i32, nlsf[big_i - 1]) + delta_min[big_i]);
        }
    }
    // Fall back: sort, then push apart.
    std.sort.insertion(i16, nlsf, {}, std.sort.asc(i16));
    nlsf[0] = @max(nlsf[0], delta_min[0]);
    for (1..l) |i| nlsf[i] = @max(nlsf[i], @as(i16, @intCast(sat16(@as(i32, nlsf[i - 1]) + delta_min[i])))); // RFC 8251 §7
    nlsf[l - 1] = @intCast(@min(@as(i32, nlsf[l - 1]), (@as(i32, 1) << 15) - delta_min[l]));
    var i = l - 1;
    while (i > 0) : (i -= 1) nlsf[i - 1] = @intCast(@min(@as(i32, nlsf[i - 1]), @as(i32, nlsf[i]) - delta_min[i]));
}

fn nlsfDecode(out: []i16, indices: []const i8, cb: *const Codebook) void {
    const order = cb.order;
    const base = cb.cb1_nlsf_q8[@as(usize, @intCast(indices[0])) * order ..];
    for (0..order) |i| out[i] = @intCast(lshift(base[i], 7));
    var ec_ix: [max_lpc_order]i16 = undefined;
    var pred_q8: [max_lpc_order]u8 = undefined;
    nlsfUnpack(&ec_ix, &pred_q8, cb, @intCast(indices[0]));
    // Residual dequantization (§4.2.7.5.3).
    var res_q10: [max_lpc_order]i16 = undefined;
    var out_q10: i32 = 0;
    var i = order;
    while (i > 0) {
        i -= 1;
        const pred_q10 = smulbb(out_q10, pred_q8[i]) >> 8;
        out_q10 = lshift(indices[i + 1], 10);
        if (out_q10 > 0) {
            out_q10 -= 102;
        } else if (out_q10 < 0) {
            out_q10 += 102;
        }
        out_q10 = smlawb(pred_q10, out_q10, cb.quant_step_q16);
        res_q10[i] = @truncate(out_q10);
    }
    // Laroia weights (§4.2.7.5.4), then the residual added.
    var w: [max_lpc_order]i16 = undefined;
    const one: i32 = 1 << (15 + 2);
    var tmp1 = div32(one, @max(@as(i32, out[0]), 1));
    var tmp2 = div32(one, @max(@as(i32, out[1]) - out[0], 1));
    w[0] = @intCast(@min(tmp1 +% tmp2, std.math.maxInt(i16)));
    var k: usize = 1;
    while (k < order - 1) : (k += 2) {
        tmp1 = div32(one, @max(@as(i32, out[k + 1]) - out[k], 1));
        w[k] = @intCast(@min(tmp1 +% tmp2, std.math.maxInt(i16)));
        tmp2 = div32(one, @max(@as(i32, out[k + 2]) - out[k + 1], 1));
        w[k + 1] = @intCast(@min(tmp1 +% tmp2, std.math.maxInt(i16)));
    }
    tmp1 = div32(one, @max((@as(i32, 1) << 15) - out[order - 1], 1));
    w[order - 1] = @intCast(@min(tmp1 +% tmp2, std.math.maxInt(i16)));
    for (0..order) |j| {
        const w_q9 = sqrtApprox(lshift(w[j], 18 - 2));
        const v = @as(i32, out[j]) +% div32(lshift(res_q10[j], 14), w_q9);
        out[j] = @intCast(limit(v, 0, 32767));
    }
    nlsfStabilize(out[0..order], cb.delta_min_q15);
}

// --- The decoder (§4.2). ---

const Indices = struct {
    gains: [max_nb_subfr]i8 = @splat(0),
    ltp: [max_nb_subfr]i8 = @splat(0),
    nlsf: [max_lpc_order + 1]i8 = @splat(0),
    lag: i16 = 0,
    contour: i8 = 0,
    signal_type: SignalType = .inactive,
    quant_offset: u1 = 0,
    nlsf_interp_q2: i8 = 0,
    per: i8 = 0,
    ltp_scale: i8 = 0,
    seed: i8 = 0,
};

const Params = struct {
    pitch_l: [max_nb_subfr]i32 = @splat(0),
    gains_q16: [max_nb_subfr]i32 = @splat(0),
    pred_coef_q12: [2][max_lpc_order]i16 = @splat(@splat(0)),
    ltp_coef_q14: [ltp_order * max_nb_subfr]i16 = @splat(0),
    ltp_scale_q14: i32 = 0,
};

const Plc = struct {
    pitch_l_q8: i32 = 0,
    ltp_coef_q14: [ltp_order]i16 = @splat(0),
    prev_lpc_q12: [max_lpc_order]i16 = @splat(0),
    last_frame_lost: bool = false,
    rand_seed: i32 = 0,
    rand_scale_q14: i16 = 0,
    conc_energy: i32 = 0,
    conc_energy_shift: u5 = 0,
    prev_ltp_scale_q14: i32 = 0,
    prev_gain_q16: [2]i32 = @splat(0),
    fs_khz: u32 = 0,
    nb_subfr: usize = 0,
    subfr_length: usize = 0,
};

const Cng = struct {
    exc_buf_q14: [max_frame_length]i32 = @splat(0),
    smth_nlsf_q15: [max_lpc_order]i16 = @splat(0),
    synth_state: [max_lpc_order]i32 = @splat(0),
    smth_gain_q16: i32 = 0,
    rand_seed: i32 = 0,
    fs_khz: u32 = 0,
};

/// One channel's state (`silk_decoder_state`).
const Channel = struct {
    prev_gain_q16: i32 = 65536,
    exc_q14: [max_frame_length]i32 = @splat(0),
    s_lpc_q14_buf: [max_lpc_order]i32 = @splat(0),
    out_buf: [max_frame_length + 2 * max_sub_frame_length]i16 = @splat(0),
    lag_prev: i32 = 0,
    last_gain_index: i8 = 0,
    fs_khz: u32 = 0,
    nb_subfr: usize = 0,
    frame_length: usize = 0,
    subfr_length: usize = 0,
    ltp_mem_length: usize = 0,
    lpc_order: usize = 0,
    prev_nlsf_q15: [max_lpc_order]i16 = @splat(0),
    first_frame_after_reset: bool = true,
    pitch_lag_low_bits_icdf: []const u8 = &t.uniform4_iCDF,
    pitch_contour_icdf: []const u8 = &t.pitch_contour_NB_iCDF,
    frames_decoded: usize = 0,
    frames_per_packet: usize = 0,
    ec_prev_signal_type: SignalType = .inactive,
    ec_prev_lag_index: i16 = 0,
    vad_flags: [max_frames_per_packet]bool = @splat(false),
    lbrr_flag: bool = false,
    lbrr_flags: [max_frames_per_packet]bool = @splat(false),
    cb: *const Codebook = &cb_nb_mb,
    indices: Indices = .{},
    cng: Cng = .{},
    loss_cnt: u32 = 0,
    prev_signal_type: SignalType = .inactive,
    plc: Plc = .{},
    api_hz: u32 = 0,
    resampler: Resampler = .{},

    fn init() Channel {
        var c: Channel = .{};
        c.cngReset();
        c.plcReset();
        return c;
    }

    fn setFs(c: *Channel, fs_khz: u32, api_hz: u32) void {
        c.subfr_length = sub_frame_ms * fs_khz;
        const frame_length = c.nb_subfr * c.subfr_length;
        if (c.fs_khz != fs_khz or c.api_hz != api_hz) {
            c.resampler = Resampler.init(fs_khz, api_hz);
            c.api_hz = api_hz;
        }
        if (c.fs_khz != fs_khz or frame_length != c.frame_length) {
            c.pitch_contour_icdf = if (fs_khz == 8)
                (if (c.nb_subfr == max_nb_subfr) &t.pitch_contour_NB_iCDF else &t.pitch_contour_10_ms_NB_iCDF)
            else
                (if (c.nb_subfr == max_nb_subfr) &t.pitch_contour_iCDF else &t.pitch_contour_10_ms_iCDF);
            if (c.fs_khz != fs_khz) {
                c.ltp_mem_length = ltp_mem_ms * fs_khz;
                if (fs_khz == 16) {
                    c.lpc_order = max_lpc_order;
                    c.cb = &cb_wb;
                    c.pitch_lag_low_bits_icdf = &t.uniform8_iCDF;
                } else {
                    c.lpc_order = min_lpc_order;
                    c.cb = &cb_nb_mb;
                    c.pitch_lag_low_bits_icdf = if (fs_khz == 12) &t.uniform6_iCDF else &t.uniform4_iCDF;
                }
                c.first_frame_after_reset = true;
                c.lag_prev = 100;
                c.last_gain_index = 10;
                c.prev_signal_type = .inactive;
                @memset(&c.out_buf, 0);
                @memset(&c.s_lpc_q14_buf, 0);
            }
            c.fs_khz = fs_khz;
            c.frame_length = frame_length;
        }
    }

    fn decodeIndices(c: *Channel, rd: *range.Decoder, frame_index: usize, lbrr: bool, cond: Cond) void {
        const ix: usize = if (lbrr or c.vad_flags[frame_index])
            rd.icdf(&t.type_offset_VAD_iCDF, 8) + 2
        else
            rd.icdf(&t.type_offset_no_VAD_iCDF, 8);
        var ind = &c.indices;
        ind.signal_type = @fromBackingInt(@intCast(ix >> 1));
        ind.quant_offset = @intCast(ix & 1);
        if (cond == .conditionally) {
            ind.gains[0] = @intCast(rd.icdf(&t.delta_gain_iCDF, 8));
        } else {
            ind.gains[0] = @intCast(rd.icdf(&t.gain_iCDF[@backingInt(ind.signal_type)], 8) << 3);
            ind.gains[0] += @intCast(rd.icdf(&t.uniform8_iCDF, 8));
        }
        for (1..c.nb_subfr) |i| ind.gains[i] = @intCast(rd.icdf(&t.delta_gain_iCDF, 8));
        const cb = c.cb;
        const cb1_icdf = cb.cb1_icdf[(@backingInt(ind.signal_type) >> 1) * cb.n_vectors ..];
        ind.nlsf[0] = @intCast(rd.icdf(cb1_icdf, 8));
        var ec_ix: [max_lpc_order]i16 = undefined;
        var pred_q8: [max_lpc_order]u8 = undefined;
        nlsfUnpack(&ec_ix, &pred_q8, cb, @intCast(ind.nlsf[0]));
        for (0..cb.order) |i| {
            var v: i32 = @intCast(rd.icdf(cb.ec_icdf[@intCast(ec_ix[i])..], 8));
            if (v == 0) {
                v -= @intCast(rd.icdf(&t.NLSF_EXT_iCDF, 8));
            } else if (v == 2 * nlsf_quant_max_amplitude) {
                v += @intCast(rd.icdf(&t.NLSF_EXT_iCDF, 8));
            }
            ind.nlsf[i + 1] = @intCast(v - nlsf_quant_max_amplitude);
        }
        ind.nlsf_interp_q2 = if (c.nb_subfr == max_nb_subfr) @intCast(rd.icdf(&t.NLSF_interpolation_factor_iCDF, 8)) else 4;
        if (ind.signal_type == .voiced) {
            var absolute = true;
            if (cond == .conditionally and c.ec_prev_signal_type == .voiced) {
                const delta: i32 = @intCast(rd.icdf(&t.pitch_delta_iCDF, 8));
                if (delta > 0) {
                    ind.lag = @truncate(@as(i32, c.ec_prev_lag_index) + delta - 9);
                    absolute = false;
                }
            }
            if (absolute) {
                ind.lag = @intCast(rd.icdf(&t.pitch_lag_iCDF, 8) * (c.fs_khz >> 1));
                ind.lag += @intCast(rd.icdf(c.pitch_lag_low_bits_icdf, 8));
            }
            c.ec_prev_lag_index = ind.lag;
            ind.contour = @intCast(rd.icdf(c.pitch_contour_icdf, 8));
            ind.per = @intCast(rd.icdf(&t.LTP_per_index_iCDF, 8));
            const gain_icdf: []const u8 = switch (ind.per) {
                0 => &t.LTP_gain_iCDF_0,
                1 => &t.LTP_gain_iCDF_1,
                else => &t.LTP_gain_iCDF_2,
            };
            for (0..c.nb_subfr) |k| ind.ltp[k] = @intCast(rd.icdf(gain_icdf, 8));
            ind.ltp_scale = if (cond == .independently) @intCast(rd.icdf(&t.LTPscale_iCDF, 8)) else 0;
        }
        c.ec_prev_signal_type = ind.signal_type;
        ind.seed = @intCast(rd.icdf(&t.uniform4_iCDF, 8));
    }

    fn decodeParameters(c: *Channel, ctrl: *Params, cond: Cond) void {
        // Gains (§4.2.7.4).
        var prev = c.last_gain_index;
        for (0..c.nb_subfr) |k| {
            const ind = c.indices.gains[k];
            if (k == 0 and cond != .conditionally) {
                prev = @max(ind, prev -| 16);
            } else {
                const ind_tmp: i32 = @as(i32, ind) + min_delta_gain_quant;
                const threshold: i32 = 2 * max_delta_gain_quant - n_levels_qgain + @as(i32, prev);
                const next: i32 = if (ind_tmp > threshold) @as(i32, prev) + lshift(ind_tmp, 1) - threshold else @as(i32, prev) + ind_tmp;
                prev = @intCast(limit(next, 0, n_levels_qgain - 1));
            }
            prev = @intCast(limit(prev, 0, n_levels_qgain - 1));
            ctrl.gains_q16[k] = log2lin(@min(smulwb(inv_scale_q16, prev) + gain_offset, 3967));
        }
        c.last_gain_index = prev;
        // LPC (§4.2.7.5).
        var nlsf: [max_lpc_order]i16 = undefined;
        nlsfDecode(&nlsf, &c.indices.nlsf, c.cb);
        const order = c.lpc_order;
        nlsf2a(ctrl.pred_coef_q12[1][0..order], nlsf[0..order]);
        if (c.first_frame_after_reset) c.indices.nlsf_interp_q2 = 4;
        if (c.indices.nlsf_interp_q2 < 4) {
            var nlsf0: [max_lpc_order]i16 = undefined;
            for (0..order) |i| {
                nlsf0[i] = @truncate(@as(i32, c.prev_nlsf_q15[i]) + ((@as(i32, c.indices.nlsf_interp_q2) * (@as(i32, nlsf[i]) - c.prev_nlsf_q15[i])) >> 2));
            }
            nlsf2a(ctrl.pred_coef_q12[0][0..order], nlsf0[0..order]);
        } else {
            ctrl.pred_coef_q12[0] = ctrl.pred_coef_q12[1];
        }
        @memcpy(c.prev_nlsf_q15[0..order], nlsf[0..order]);
        if (c.loss_cnt != 0) {
            bwexpander(ctrl.pred_coef_q12[0][0..order], 63570);
            bwexpander(ctrl.pred_coef_q12[1][0..order], 63570);
        }
        if (c.indices.signal_type == .voiced) {
            // Pitch (§4.2.7.6.1).
            const fs: i32 = @intCast(c.fs_khz);
            const min_lag = 2 * fs;
            const max_lag = 18 * fs;
            const lag = min_lag + c.indices.lag;
            const contour: usize = @intCast(c.indices.contour);
            for (0..c.nb_subfr) |k| {
                const cb: i32 = if (c.fs_khz == 8)
                    (if (c.nb_subfr == max_nb_subfr) t.CB_lags_stage2[k][contour] else t.CB_lags_stage2_10_ms[k][contour])
                else
                    (if (c.nb_subfr == max_nb_subfr) t.CB_lags_stage3[k][contour] else t.CB_lags_stage3_10_ms[k][contour]);
                ctrl.pitch_l[k] = limit(lag + cb, min_lag, max_lag);
            }
            // LTP filters (§4.2.7.6.2).
            for (0..c.nb_subfr) |k| {
                const ix: usize = @intCast(c.indices.ltp[k]);
                const row: [5]i8 = switch (c.indices.per) {
                    0 => t.LTP_gain_vq_0[ix],
                    1 => t.LTP_gain_vq_1[ix],
                    else => t.LTP_gain_vq_2[ix],
                };
                for (0..ltp_order) |i| ctrl.ltp_coef_q14[k * ltp_order + i] = @intCast(lshift(row[i], 7));
            }
            ctrl.ltp_scale_q14 = t.LTPScales_table_Q14[@intCast(c.indices.ltp_scale)];
        } else {
            @memset(ctrl.pitch_l[0..c.nb_subfr], 0);
            @memset(ctrl.ltp_coef_q14[0 .. ltp_order * c.nb_subfr], 0);
            c.indices.per = 0;
            ctrl.ltp_scale_q14 = 0;
        }
    }

    /// §4.2.7.8: the excitation, long- and short-term synthesis, into `xq`.
    fn decodeCore(c: *Channel, ctrl: *Params, xq: []i16, pulses: []const i32) void {
        const offset_q10: i32 = t.Quantization_Offsets_Q10[@backingInt(c.indices.signal_type) >> 1][c.indices.quant_offset];
        const nlsf_interpolation = c.indices.nlsf_interp_q2 < 4;
        var seed: i32 = c.indices.seed;
        for (0..c.frame_length) |i| {
            seed = rand(seed);
            var e = lshift(pulses[i], 14);
            if (e > 0) {
                e -%= quant_level_adjust_q10 << 4;
            } else if (e < 0) {
                e +%= quant_level_adjust_q10 << 4;
            }
            e +%= offset_q10 << 4;
            if (seed < 0) e = 0 -% e;
            c.exc_q14[i] = e;
            seed +%= pulses[i];
        }
        var s_lpc: [max_sub_frame_length + max_lpc_order]i32 = undefined;
        @memcpy(s_lpc[0..max_lpc_order], &c.s_lpc_q14_buf);
        var s_ltp: [max_frame_length]i16 = undefined;
        var s_ltp_q15: [2 * max_frame_length]i32 = undefined;
        var res_q14: [max_sub_frame_length]i32 = undefined;
        var buf_idx = c.ltp_mem_length;
        var lag: i32 = 0;
        const order = c.lpc_order;
        for (0..c.nb_subfr) |k| {
            const a_q12 = ctrl.pred_coef_q12[k >> 1];
            const b_q14 = ctrl.ltp_coef_q14[k * ltp_order ..][0..ltp_order];
            var signal_type = c.indices.signal_type;
            const gain_q10 = ctrl.gains_q16[k] >> 6;
            var inv_gain_q31 = inverse32VarQ(ctrl.gains_q16[k], 47);
            var gain_adj_q16: i32 = 1 << 16;
            if (ctrl.gains_q16[k] != c.prev_gain_q16) {
                gain_adj_q16 = div32VarQ(c.prev_gain_q16, ctrl.gains_q16[k], 16);
                for (s_lpc[0..max_lpc_order]) |*s| s.* = smulww(gain_adj_q16, s.*);
            }
            c.prev_gain_q16 = ctrl.gains_q16[k];
            if (c.loss_cnt != 0 and c.prev_signal_type == .voiced and c.indices.signal_type != .voiced and k < max_nb_subfr / 2) {
                @memset(b_q14, 0);
                b_q14[ltp_order / 2] = 4096; // 0.25 in Q14
                signal_type = .voiced;
                ctrl.pitch_l[k] = c.lag_prev;
            }
            const sub = c.subfr_length;
            const exc = c.exc_q14[k * sub ..][0..sub];
            const res: []const i32 = if (signal_type == .voiced) blk: {
                lag = ctrl.pitch_l[k];
                const ulag: usize = @intCast(lag);
                if (k == 0 or (k == 2 and nlsf_interpolation)) {
                    const start_idx = c.ltp_mem_length - ulag - order - ltp_order / 2;
                    if (k == 2) @memcpy(c.out_buf[c.ltp_mem_length..][0 .. 2 * sub], xq[0 .. 2 * sub]);
                    lpcAnalysisFilter(s_ltp[start_idx..], c.out_buf[start_idx + k * sub ..], a_q12[0..order], c.ltp_mem_length - start_idx);
                    if (k == 0) inv_gain_q31 = lshift(smulwb(inv_gain_q31, ctrl.ltp_scale_q14), 2);
                    for (0..ulag + ltp_order / 2) |i| {
                        s_ltp_q15[buf_idx - i - 1] = smulwb(inv_gain_q31, s_ltp[c.ltp_mem_length - i - 1]);
                    }
                } else if (gain_adj_q16 != 1 << 16) {
                    for (0..ulag + ltp_order / 2) |i| {
                        s_ltp_q15[buf_idx - i - 1] = smulww(gain_adj_q16, s_ltp_q15[buf_idx - i - 1]);
                    }
                }
                var pred = buf_idx - ulag + ltp_order / 2;
                for (0..sub) |i| {
                    var p: i32 = 2;
                    for (0..ltp_order) |j| p = smlawb(p, s_ltp_q15[pred - j], b_q14[j]);
                    pred += 1;
                    res_q14[i] = exc[i] +% lshift(p, 1);
                    s_ltp_q15[buf_idx] = lshift(res_q14[i], 1);
                    buf_idx += 1;
                }
                break :blk res_q14[0..sub];
            } else exc;
            for (0..sub) |i| {
                var p: i32 = @intCast(order >> 1);
                for (0..order) |j| p = smlawb(p, s_lpc[max_lpc_order + i - j - 1], a_q12[j]);
                s_lpc[max_lpc_order + i] = res[i] +% lshift(p, 4);
                xq[k * sub + i] = @intCast(sat16(rshiftRound(smulww(s_lpc[max_lpc_order + i], gain_q10), 8)));
            }
            std.mem.copyForwards(i32, s_lpc[0..max_lpc_order], s_lpc[sub..][0..max_lpc_order]);
        }
        @memcpy(&c.s_lpc_q14_buf, s_lpc[0..max_lpc_order]);
    }

    fn plcReset(c: *Channel) void {
        c.plc.pitch_l_q8 = lshift(@intCast(c.frame_length), 8 - 1);
        c.plc.prev_gain_q16 = .{ 1 << 16, 1 << 16 };
        c.plc.subfr_length = 20;
        c.plc.nb_subfr = 2;
    }

    fn plcUpdate(c: *Channel, ctrl: *const Params) void {
        var plc = &c.plc;
        c.prev_signal_type = c.indices.signal_type;
        var ltp_gain_q14: i32 = 0;
        if (c.indices.signal_type == .voiced) {
            var j: usize = 0;
            while (j * c.subfr_length < ctrl.pitch_l[c.nb_subfr - 1]) : (j += 1) {
                if (j == c.nb_subfr) break;
                var g: i32 = 0;
                for (0..ltp_order) |i| g += ctrl.ltp_coef_q14[(c.nb_subfr - 1 - j) * ltp_order + i];
                if (g > ltp_gain_q14) {
                    ltp_gain_q14 = g;
                    @memcpy(&plc.ltp_coef_q14, ctrl.ltp_coef_q14[(c.nb_subfr - 1 - j) * ltp_order ..][0..ltp_order]);
                    plc.pitch_l_q8 = lshift(ctrl.pitch_l[c.nb_subfr - 1 - j], 8);
                }
            }
            @memset(&plc.ltp_coef_q14, 0);
            plc.ltp_coef_q14[ltp_order / 2] = @truncate(ltp_gain_q14);
            if (ltp_gain_q14 < 11469) {
                const scale_q10 = div32(lshift(11469, 10), @max(ltp_gain_q14, 1));
                for (&plc.ltp_coef_q14) |*b| b.* = @truncate(smulbb(b.*, scale_q10) >> 10);
            } else if (ltp_gain_q14 > 15565) {
                const scale_q14 = div32(lshift(15565, 14), @max(ltp_gain_q14, 1));
                for (&plc.ltp_coef_q14) |*b| b.* = @truncate(smulbb(b.*, scale_q14) >> 14);
            }
        } else {
            plc.pitch_l_q8 = lshift(smulbb(@intCast(c.fs_khz), 18), 8);
            @memset(&plc.ltp_coef_q14, 0);
        }
        @memcpy(plc.prev_lpc_q12[0..c.lpc_order], ctrl.pred_coef_q12[1][0..c.lpc_order]);
        plc.prev_ltp_scale_q14 = ctrl.ltp_scale_q14;
        plc.prev_gain_q16 = .{ ctrl.gains_q16[c.nb_subfr - 2], ctrl.gains_q16[c.nb_subfr - 1] };
        plc.subfr_length = c.subfr_length;
        plc.nb_subfr = c.nb_subfr;
    }

    /// §4.4: a lost frame, from what came before.
    fn plcConceal(c: *Channel, ctrl: *Params, frame: []i16) void {
        var plc = &c.plc;
        const prev_gain_q10 = [2]i32{ plc.prev_gain_q16[0] >> 6, plc.prev_gain_q16[1] >> 6 };
        if (c.first_frame_after_reset) @memset(&plc.prev_lpc_q12, 0);
        var exc_buf: [2 * max_sub_frame_length]i16 = undefined;
        const sub = plc.subfr_length;
        for (0..2) |k| for (0..sub) |i| {
            exc_buf[k * sub + i] = @intCast(sat16(smulww(c.exc_q14[i + (k + plc.nb_subfr - 2) * sub], prev_gain_q10[k]) >> 8));
        };
        const e1 = sumSqrShift(exc_buf[0..sub]);
        const e2 = sumSqrShift(exc_buf[sub .. 2 * sub]);
        const rand_off: usize = if ((e1.energy >> e2.shift) < (e2.energy >> e1.shift))
            (plc.nb_subfr - 1) * sub -| rand_buf_size
        else
            plc.nb_subfr * sub -| rand_buf_size;
        const rand_buf = c.exc_q14[rand_off..];
        const b_q14 = &plc.ltp_coef_q14;
        var rand_scale_q14: i32 = plc.rand_scale_q14;
        const att = @min(1, c.loss_cnt);
        const harm_gain_q15: i32 = ([2]i32{ 32440, 31130 })[att];
        var rand_gain_q15: i32 = if (c.prev_signal_type == .voiced) ([2]i32{ 31130, 26214 })[att] else ([2]i32{ 32440, 29491 })[att];
        const order = c.lpc_order;
        bwexpander(plc.prev_lpc_q12[0..order], fixConst(0.99, 16));
        var a_q12: [max_lpc_order]i16 = undefined;
        @memcpy(a_q12[0..order], plc.prev_lpc_q12[0..order]);
        if (c.loss_cnt == 0) {
            rand_scale_q14 = 1 << 14;
            if (c.prev_signal_type == .voiced) {
                for (b_q14) |b| rand_scale_q14 -= b;
                rand_scale_q14 = @max(3277, rand_scale_q14);
                rand_scale_q14 = smulbb(rand_scale_q14, plc.prev_ltp_scale_q14) >> 14;
            } else {
                const inv_gain_q30 = lpcInversePredGain(plc.prev_lpc_q12[0..order]);
                var down = @min((@as(i32, 1) << 30) >> 3, inv_gain_q30);
                down = @max((@as(i32, 1) << 30) >> 8, down);
                down = lshift(down, 3);
                rand_gain_q15 = smulwb(down, rand_gain_q15) >> 14;
            }
        }
        var seed = plc.rand_seed;
        var lag: usize = @intCast(rshiftRound(plc.pitch_l_q8, 8));
        var buf_idx = c.ltp_mem_length;
        const idx0 = c.ltp_mem_length - lag - order - ltp_order / 2;
        var s_ltp: [max_frame_length]i16 = undefined;
        var s_ltp_q14: [2 * max_frame_length]i32 = undefined;
        lpcAnalysisFilter(s_ltp[idx0..], c.out_buf[idx0..], a_q12[0..order], c.ltp_mem_length - idx0);
        var inv_gain_q30 = inverse32VarQ(plc.prev_gain_q16[1], 46);
        inv_gain_q30 = @min(inv_gain_q30, std.math.maxInt(i32) >> 1);
        for (idx0 + order..c.ltp_mem_length) |i| s_ltp_q14[i] = smulwb(inv_gain_q30, s_ltp[i]);
        for (0..c.nb_subfr) |_| {
            var pred = buf_idx - lag + ltp_order / 2;
            for (0..c.subfr_length) |_| {
                var p: i32 = 2;
                for (0..ltp_order) |j| p = smlawb(p, s_ltp_q14[pred - j], b_q14[j]);
                pred += 1;
                seed = rand(seed);
                const ri: usize = @intCast((seed >> 25) & (rand_buf_size - 1));
                s_ltp_q14[buf_idx] = lshift(smlawb(p, rand_buf[ri], rand_scale_q14), 2);
                buf_idx += 1;
            }
            for (b_q14) |*b| b.* = @truncate(smulbb(harm_gain_q15, b.*) >> 15);
            rand_scale_q14 = smulbb(rand_scale_q14, rand_gain_q15) >> 15;
            plc.pitch_l_q8 = smlawb(plc.pitch_l_q8, plc.pitch_l_q8, 655);
            plc.pitch_l_q8 = @min(plc.pitch_l_q8, lshift(smulbb(18, @intCast(c.fs_khz)), 8));
            lag = @intCast(rshiftRound(plc.pitch_l_q8, 8));
        }
        const s_lpc = s_ltp_q14[c.ltp_mem_length - max_lpc_order ..];
        @memcpy(s_lpc[0..max_lpc_order], &c.s_lpc_q14_buf);
        for (0..c.frame_length) |i| {
            var p: i32 = @intCast(order >> 1);
            for (0..order) |j| p = smlawb(p, s_lpc[max_lpc_order + i - j - 1], a_q12[j]);
            s_lpc[max_lpc_order + i] = s_lpc[max_lpc_order + i] +% lshift(p, 4);
            frame[i] = @intCast(sat16(rshiftRound(smulww(s_lpc[max_lpc_order + i], prev_gain_q10[1]), 8)));
        }
        @memcpy(&c.s_lpc_q14_buf, s_lpc[c.frame_length..][0..max_lpc_order]);
        plc.rand_seed = seed;
        plc.rand_scale_q14 = @truncate(rand_scale_q14);
        for (&ctrl.pitch_l) |*p| p.* = @intCast(lag);
    }

    fn plcGlue(c: *Channel, frame: []i16) void {
        var plc = &c.plc;
        if (c.loss_cnt != 0) {
            const e = sumSqrShift(frame);
            plc.conc_energy = e.energy;
            plc.conc_energy_shift = e.shift;
            plc.last_frame_lost = true;
            return;
        }
        if (plc.last_frame_lost) {
            const e = sumSqrShift(frame);
            var energy = e.energy;
            if (e.shift > plc.conc_energy_shift) {
                plc.conc_energy >>= e.shift - plc.conc_energy_shift;
            } else if (e.shift < plc.conc_energy_shift) {
                energy >>= plc.conc_energy_shift - e.shift;
            }
            if (energy > plc.conc_energy) {
                const lz = clz32(plc.conc_energy) - 1;
                plc.conc_energy = lshift(plc.conc_energy, @intCast(@max(0, lz)));
                energy >>= @intCast(@max(24 - lz, 0));
                const frac_q24 = div32(plc.conc_energy, @max(energy, 1));
                var gain_q16 = lshift(sqrtApprox(frac_q24), 4);
                var slope_q16 = div32((1 << 16) - gain_q16, @intCast(frame.len));
                slope_q16 = lshift(slope_q16, 2);
                for (frame) |*s| {
                    s.* = @truncate(smulwb(gain_q16, s.*));
                    gain_q16 +%= slope_q16;
                    if (gain_q16 > 1 << 16) break;
                }
            }
        }
        plc.last_frame_lost = false;
    }

    fn cngReset(c: *Channel) void {
        const step = div32(std.math.maxInt(i16), @intCast(c.lpc_order + 1));
        var acc: i32 = 0;
        for (0..c.lpc_order) |i| {
            acc += step;
            c.cng.smth_nlsf_q15[i] = @intCast(acc);
        }
        c.cng.smth_gain_q16 = 0;
        c.cng.rand_seed = 3176576;
    }

    /// §4.2.7.9's comfort noise: kept up to date on inactive frames, added on lost ones.
    fn comfortNoise(c: *Channel, ctrl: *const Params, frame: []i16) void {
        var s = &c.cng;
        if (c.fs_khz != s.fs_khz) {
            c.cngReset();
            s.fs_khz = c.fs_khz;
        }
        const order = c.lpc_order;
        if (c.loss_cnt == 0 and c.prev_signal_type == .inactive) {
            for (0..order) |i| s.smth_nlsf_q15[i] +%= @truncate(smulwb(@as(i32, c.prev_nlsf_q15[i]) - s.smth_nlsf_q15[i], 16348));
            var max_gain: i32 = 0;
            var subfr: usize = 0;
            for (0..c.nb_subfr) |i| if (ctrl.gains_q16[i] > max_gain) {
                max_gain = ctrl.gains_q16[i];
                subfr = i;
            };
            const sub = c.subfr_length;
            std.mem.copyBackwards(i32, s.exc_buf_q14[sub..][0 .. (c.nb_subfr - 1) * sub], s.exc_buf_q14[0 .. (c.nb_subfr - 1) * sub]);
            @memcpy(s.exc_buf_q14[0..sub], c.exc_q14[subfr * sub ..][0..sub]);
            for (0..c.nb_subfr) |i| s.smth_gain_q16 +%= smulwb(ctrl.gains_q16[i] -% s.smth_gain_q16, 4634);
        }
        if (c.loss_cnt != 0) {
            var sig: [max_frame_length + max_lpc_order]i32 = undefined;
            var mask: usize = cng_buf_mask_max;
            while (mask > frame.len) mask >>= 1;
            var seed = s.rand_seed;
            for (0..frame.len) |i| {
                seed = rand(seed);
                const idx: usize = @intCast((seed >> 24) & @as(i32, @intCast(mask)));
                sig[max_lpc_order + i] = @as(i16, @truncate(sat16(smulww(s.exc_buf_q14[idx], s.smth_gain_q16 >> 4))));
            }
            s.rand_seed = seed;
            var a_q12: [max_lpc_order]i16 = undefined;
            nlsf2a(a_q12[0..order], s.smth_nlsf_q15[0..order]);
            @memcpy(sig[0..max_lpc_order], &s.synth_state);
            for (0..frame.len) |i| {
                var sum: i32 = @intCast(order >> 1);
                for (0..order) |j| sum = smlawb(sum, sig[max_lpc_order + i - j - 1], a_q12[j]);
                sig[max_lpc_order + i] = sig[max_lpc_order + i] +% lshift(sum, 4);
                frame[i] = @intCast(sat16(@as(i32, frame[i]) + rshiftRound(sum, 6)));
            }
            @memcpy(&s.synth_state, sig[frame.len..][0..max_lpc_order]);
        } else {
            @memset(s.synth_state[0..order], 0);
        }
    }

    /// `silk_decode_frame`: one 10 or 20 ms frame into `out`, its length returned.
    fn decodeFrame(c: *Channel, rd: *range.Decoder, out: []i16, lost: bool, cond: Cond) usize {
        var ctrl: Params = .{};
        var l = c.frame_length;
        if (!lost) {
            c.decodeIndices(rd, c.frames_decoded, false, cond);
            var pulses: [max_frame_length + shell_frame]i32 = undefined;
            decodePulses(rd, &pulses, c.indices.signal_type, c.indices.quant_offset, c.frame_length);
            c.decodeParameters(&ctrl, cond);
            l = c.frame_length;
            c.decodeCore(&ctrl, out[0..l], &pulses);
            if (c.fs_khz != c.plc.fs_khz) {
                c.plcReset();
                c.plc.fs_khz = c.fs_khz;
            }
            c.plcUpdate(&ctrl);
            c.loss_cnt = 0;
            c.prev_signal_type = c.indices.signal_type;
            c.first_frame_after_reset = false;
        } else {
            if (c.fs_khz != c.plc.fs_khz) {
                c.plcReset();
                c.plc.fs_khz = c.fs_khz;
            }
            c.plcConceal(&ctrl, out[0..l]);
            c.loss_cnt += 1;
        }
        const mv = c.ltp_mem_length - c.frame_length;
        std.mem.copyForwards(i16, c.out_buf[0..mv], c.out_buf[c.frame_length..][0..mv]);
        @memcpy(c.out_buf[mv..][0..c.frame_length], out[0..c.frame_length]);
        c.plcGlue(out[0..l]);
        c.comfortNoise(&ctrl, out[0..l]);
        c.lag_prev = ctrl.pitch_l[c.nb_subfr - 1];
        return l;
    }
};

/// §4.2.7.8's pulses: rate level, shell-coded counts, LSBs and signs.
fn decodePulses(rd: *range.Decoder, pulses: []i32, signal_type: SignalType, quant_offset: u1, frame_length: usize) void {
    const rate_level = rd.icdf(&t.rate_levels_iCDF[@backingInt(signal_type) >> 1], 8);
    var iter = frame_length >> 4;
    if (iter * shell_frame < frame_length) iter += 1;
    var sum: [max_shell_blocks + 1]i32 = undefined;
    var lshifts: [max_shell_blocks + 1]u5 = undefined;
    for (0..iter) |i| {
        lshifts[i] = 0;
        sum[i] = @intCast(rd.icdf(&t.pulses_per_block_iCDF[rate_level], 8));
        while (sum[i] == 16 + 1) {
            lshifts[i] += 1;
            const table: []const u8 = if (lshifts[i] == 10) t.pulses_per_block_iCDF[9][1..] else &t.pulses_per_block_iCDF[9];
            sum[i] = @intCast(rd.icdf(table, 8));
        }
    }
    for (0..iter) |i| {
        const blk = pulses[i * shell_frame ..][0..shell_frame];
        if (sum[i] > 0) shellDecoder(blk, rd, sum[i]) else @memset(blk, 0);
    }
    for (0..iter) |i| {
        if (lshifts[i] == 0) continue;
        for (pulses[i * shell_frame ..][0..shell_frame]) |*p| {
            var q = p.*;
            for (0..lshifts[i]) |_| q = lshift(q, 1) +% @as(i32, @intCast(rd.icdf(&t.lsb_iCDF, 8)));
            p.* = q;
        }
        sum[i] |= @as(i32, lshifts[i]) << 5;
    }
    // Signs (§4.2.7.8.5).
    var icdf = [2]u8{ 0, 0 };
    const sign_table = t.sign_iCDF[@as(usize, 7) * (quant_offset + (@as(usize, @backingInt(signal_type)) << 1)) ..];
    const blocks = (frame_length + shell_frame / 2) >> 4;
    for (0..blocks) |i| {
        const p = sum[i];
        if (p <= 0) continue;
        icdf[0] = sign_table[@intCast(@min(p & 0x1f, 6))];
        for (pulses[i * shell_frame ..][0..shell_frame]) |*q| {
            if (q.* > 0) {
                const s: i32 = @intCast(rd.icdf(&icdf, 8));
                q.* *%= (s << 1) - 1;
            }
        }
    }
}

fn decodeSplit(rd: *range.Decoder, p: i32, table: []const u8) [2]i32 {
    if (p <= 0) return .{ 0, 0 };
    const a: i32 = @intCast(rd.icdf(table[t.shell_code_table_offsets[@intCast(p)]..], 8));
    return .{ a, p - a };
}

fn shellDecoder(out: []i32, rd: *range.Decoder, pulses4: i32) void {
    var p3: [2]i32 = undefined;
    var p2: [4]i32 = undefined;
    var p1: [8]i32 = undefined;
    p3 = decodeSplit(rd, pulses4, &t.shell_code_table3);
    p2[0..2].* = decodeSplit(rd, p3[0], &t.shell_code_table2);
    p1[0..2].* = decodeSplit(rd, p2[0], &t.shell_code_table1);
    out[0..2].* = decodeSplit(rd, p1[0], &t.shell_code_table0);
    out[2..4].* = decodeSplit(rd, p1[1], &t.shell_code_table0);
    p1[2..4].* = decodeSplit(rd, p2[1], &t.shell_code_table1);
    out[4..6].* = decodeSplit(rd, p1[2], &t.shell_code_table0);
    out[6..8].* = decodeSplit(rd, p1[3], &t.shell_code_table0);
    p2[2..4].* = decodeSplit(rd, p3[1], &t.shell_code_table2);
    p1[4..6].* = decodeSplit(rd, p2[2], &t.shell_code_table1);
    out[8..10].* = decodeSplit(rd, p1[4], &t.shell_code_table0);
    out[10..12].* = decodeSplit(rd, p1[5], &t.shell_code_table0);
    p1[6..8].* = decodeSplit(rd, p2[3], &t.shell_code_table1);
    out[12..14].* = decodeSplit(rd, p1[6], &t.shell_code_table0);
    out[14..16].* = decodeSplit(rd, p1[7], &t.shell_code_table0);
}

const Stereo = struct {
    pred_prev_q13: [2]i32 = @splat(0),
    s_mid: [2]i16 = @splat(0),
    s_side: [2]i16 = @splat(0),
};

fn stereoDecodePred(rd: *range.Decoder) [2]i32 {
    const n0 = rd.icdf(&t.stereo_pred_joint_iCDF, 8);
    var ix: [2][3]usize = undefined;
    ix[0][2] = n0 / 5;
    ix[1][2] = n0 - 5 * ix[0][2];
    for (0..2) |n| {
        ix[n][0] = rd.icdf(&t.uniform3_iCDF, 8);
        ix[n][1] = rd.icdf(&t.uniform5_iCDF, 8);
    }
    var pred: [2]i32 = undefined;
    for (0..2) |n| {
        ix[n][0] += 3 * ix[n][2];
        const low: i32 = t.stereo_pred_quant_Q13[ix[n][0]];
        const step = smulwb(@as(i32, t.stereo_pred_quant_Q13[ix[n][0] + 1]) - low, fixConst(0.5 / 5.0, 16));
        pred[n] = smlabb(low, step, @intCast(2 * ix[n][1] + 1));
    }
    pred[0] -%= pred[1];
    return pred;
}

fn stereoMsToLr(st: *Stereo, x1: []i16, x2: []i16, pred: [2]i32, fs_khz: u32, frame_length: usize) void {
    @memcpy(x1[0..2], &st.s_mid);
    @memcpy(x2[0..2], &st.s_side);
    @memcpy(&st.s_mid, x1[frame_length..][0..2]);
    @memcpy(&st.s_side, x2[frame_length..][0..2]);
    var pred0 = st.pred_prev_q13[0];
    var pred1 = st.pred_prev_q13[1];
    const interp = stereo_interp_ms * fs_khz;
    const denom_q16 = div32(1 << 16, @intCast(interp));
    const delta0 = rshiftRound(smulbb(pred[0] -% st.pred_prev_q13[0], denom_q16), 16);
    const delta1 = rshiftRound(smulbb(pred[1] -% st.pred_prev_q13[1], denom_q16), 16);
    for (0..frame_length) |n| {
        if (n < interp) {
            pred0 +%= delta0;
            pred1 +%= delta1;
        } else if (n == interp) {
            pred0 = pred[0];
            pred1 = pred[1];
        }
        var sum = lshift((@as(i32, x1[n]) + x1[n + 2]) +% lshift(x1[n + 1], 1), 9);
        sum = smlawb(lshift(x2[n + 1], 8), sum, pred0);
        sum = smlawb(sum, lshift(x1[n + 1], 11), pred1);
        x2[n + 1] = @intCast(sat16(rshiftRound(sum, 8)));
    }
    st.pred_prev_q13 = pred;
    for (0..frame_length) |n| {
        const sum = @as(i32, x1[n + 1]) + x2[n + 1];
        const diff = @as(i32, x1[n + 1]) - x2[n + 1];
        x1[n + 1] = @intCast(sat16(sum));
        x2[n + 1] = @intCast(sat16(diff));
    }
}

/// A packet's SILK frame lengths (§4.2.2): the duration of an Opus frame in milliseconds.
pub const FrameMs = enum(u8) { ms10 = 10, ms20 = 20, ms40 = 40, ms60 = 60 };

/// What an Opus frame says of its SILK frames, and what the caller wants out (`silk_DecControlStruct`).
pub const Control = struct {
    ms: FrameMs,
    /// The rate SILK codes at: 8, 12 or 16 kHz.
    fs_khz: u32,
    /// Channels coded (1, 2) and channels out (1, 2).
    channels: usize,
    api_channels: usize,
    /// The rate out: SILK's own (no resampling, the reference's copy, a few samples late) or 24 or 48 kHz.
    api_hz: u32,
};

/// The most samples a channel `decode` writes: 20 ms at 48 kHz.
pub const max_out = 960;

/// The SILK decoder (`silk_decoder`): up to two channels coded as mid and side.
pub const Decoder = struct {
    channels: [2]Channel = .{ Channel.init(), Channel.init() },
    stereo: Stereo = .{},
    n_channels: usize = 1,
    n_api_channels: usize = 1,
    prev_decode_only_middle: bool = false,

    pub fn init() Decoder {
        return .{};
    }

    /// One internal frame (10 or 20 ms) of an Opus frame (`silk_Decode`); `first` for the first in its Opus
    /// frame. Writes `ctl.api_channels` × its samples at `ctl.api_hz`, interleaved, into `out` and returns the
    /// samples a channel.
    pub fn decode(d: *Decoder, rd: *range.Decoder, ctl: Control, first: bool, lost: bool, out: []i16) usize {
        const ms = ctl.ms;
        const fs_khz = ctl.fs_khz;
        const channels = ctl.channels;
        var cs = &d.channels;
        if (first) for (cs[0..channels]) |*c| {
            c.frames_decoded = 0;
        };
        if (channels > d.n_channels) cs[1] = Channel.init();
        // The side channel's resampler for one frame more, as the reference; only if it was made for this rate out
        // (an output rate is a decoder's for good in libopus; here a caller could change it).
        const stereo_to_mono = channels == 1 and d.n_channels == 2 and fs_khz == cs[0].fs_khz and cs[1].api_hz == ctl.api_hz;
        if (cs[0].frames_decoded == 0) for (cs[0..channels]) |*c| {
            c.frames_per_packet = switch (ms) {
                .ms10, .ms20 => 1,
                .ms40 => 2,
                .ms60 => 3,
            };
            c.nb_subfr = if (ms == .ms10) 2 else 4;
            c.setFs(fs_khz, ctl.api_hz);
        };
        if (ctl.api_channels == 2 and channels == 2 and (d.n_api_channels == 1 or d.n_channels == 1)) {
            d.stereo.pred_prev_q13 = @splat(0);
            d.stereo.s_side = @splat(0);
            cs[1].resampler = cs[0].resampler;
        }
        d.n_channels = channels;
        d.n_api_channels = ctl.api_channels;
        var decode_only_middle = false;
        if (!lost and cs[0].frames_decoded == 0) {
            for (cs[0..channels]) |*c| {
                for (0..c.frames_per_packet) |i| c.vad_flags[i] = rd.bitLogp(1);
                c.lbrr_flag = rd.bitLogp(1);
            }
            for (cs[0..channels]) |*c| {
                c.lbrr_flags = @splat(false);
                if (!c.lbrr_flag) continue;
                if (c.frames_per_packet == 1) {
                    c.lbrr_flags[0] = true;
                } else {
                    const table: []const u8 = if (c.frames_per_packet == 2) &t.LBRR_flags_2_iCDF else &t.LBRR_flags_3_iCDF;
                    const sym = rd.icdf(table, 8) + 1;
                    for (0..c.frames_per_packet) |i| c.lbrr_flags[i] = (sym >> @intCast(i)) & 1 != 0;
                }
            }
            // Low-bitrate redundancy: read past, as forward error correction isn't used.
            // ponytail: LBRR frames are skipped; decoding them for a lost packet's FEC needs the next packet.
            for (0..cs[0].frames_per_packet) |i| {
                for (cs[0..channels], 0..) |*c, n| {
                    if (!c.lbrr_flags[i]) continue;
                    if (channels == 2 and n == 0) {
                        _ = stereoDecodePred(rd);
                        if (!cs[1].lbrr_flags[i]) _ = rd.icdf(&t.stereo_only_code_mid_iCDF, 8);
                    }
                    const cond: Cond = if (i > 0 and c.lbrr_flags[i - 1]) .conditionally else .independently;
                    c.decodeIndices(rd, i, true, cond);
                    var pulses: [max_frame_length + shell_frame]i32 = undefined;
                    decodePulses(rd, &pulses, c.indices.signal_type, c.indices.quant_offset, c.frame_length);
                }
            }
        }
        var ms_pred: [2]i32 = @splat(0);
        if (channels == 2) {
            if (!lost) {
                ms_pred = stereoDecodePred(rd);
                decode_only_middle = !cs[1].vad_flags[cs[0].frames_decoded] and rd.icdf(&t.stereo_only_code_mid_iCDF, 8) != 0;
            } else {
                ms_pred = d.stereo.pred_prev_q13;
            }
        }
        if (channels == 2 and !decode_only_middle and d.prev_decode_only_middle) {
            var side = &cs[1];
            @memset(&side.out_buf, 0);
            @memset(&side.s_lpc_q14_buf, 0);
            side.lag_prev = 100;
            side.last_gain_index = 10;
            side.prev_signal_type = .inactive;
            side.first_frame_after_reset = true;
        }
        const has_side = if (!lost) !decode_only_middle else !d.prev_decode_only_middle;
        var tmp: [2][max_frame_length + 2]i16 = undefined;
        var n_out: usize = cs[0].frame_length;
        for (0..channels) |n| {
            var c = &cs[n];
            if (n == 0 or has_side) {
                const frame_index = @as(isize, @intCast(cs[0].frames_decoded)) - @as(isize, @intCast(n));
                const cond: Cond = if (frame_index <= 0)
                    .independently
                else if (n > 0 and d.prev_decode_only_middle)
                    .independently_no_ltp_scaling
                else
                    .conditionally;
                n_out = c.decodeFrame(rd, tmp[n][2..], lost, cond);
            } else {
                @memset(tmp[n][2..][0..n_out], 0);
            }
            c.frames_decoded += 1;
        }
        // Stereo-coded to one output channel: the mid (`silk_Decode`'s condition on both counts).
        if (channels == 2 and ctl.api_channels == 2) {
            stereoMsToLr(&d.stereo, &tmp[0], &tmp[1], ms_pred, cs[0].fs_khz, n_out);
        } else {
            @memcpy(tmp[0][0..2], &d.stereo.s_mid);
            @memcpy(&d.stereo.s_mid, tmp[0][n_out..][0..2]);
        }
        const api = ctl.api_channels;
        const n_api = n_out * ctl.api_hz / (cs[0].fs_khz * 1000);
        var res: [max_out]i16 = undefined;
        for (0..@min(api, channels)) |n| {
            cs[n].resampler.run(res[0..n_api], tmp[n][1..][0..n_out]);
            for (0..n_api) |i| out[i * api + n] = res[i];
        }
        if (api == 2 and channels == 1) {
            if (stereo_to_mono) {
                cs[1].resampler.run(res[0..n_api], tmp[0][1..][0..n_out]);
                for (0..n_api) |i| out[i * 2 + 1] = res[i];
            } else {
                for (0..n_api) |i| out[i * 2 + 1] = out[i * 2];
            }
        }
        if (lost) {
            for (cs[0..d.n_channels]) |*c| c.last_gain_index = 10;
        } else {
            d.prev_decode_only_middle = decode_only_middle;
        }
        return n_api;
    }
};

/// SILK's resampler to the rate out (`silk/resampler.c`), as the decoder uses it: a copy at the same rate,
/// twice the rate by `up2_HQ`, else `up2_HQ` then a 12-phase FIR (`IIR_FIR`). Each holds back the input
/// delay the decoder's table gives, so every rate's output lines up.
const Resampler = struct {
    kind: enum { copy, up2, iir_fir } = .copy,
    fs_in_khz: u32 = 8,
    fs_out_khz: u32 = 8,
    input_delay: usize = 0,
    batch: usize = 80,
    inv_ratio_q16: i32 = 0,
    iir: [6]i32 = @splat(0),
    fir: [8]i16 = @splat(0),
    delay_buf: [48]i16 = @splat(0),

    const delay_dec = [3][5]u8{ .{ 4, 0, 2, 0, 0 }, .{ 0, 9, 4, 7, 4 }, .{ 0, 3, 12, 7, 7 } };

    fn rateId(khz: u32) usize {
        return switch (khz) {
            8 => 0,
            12 => 1,
            16 => 2,
            24 => 3,
            else => 4,
        };
    }

    /// From SILK's rate (8, 12, 16 kHz) to `out_hz`, at least it (the decoder never resamples down).
    fn init(fs_in_khz: u32, out_hz: u32) Resampler {
        const out_khz = out_hz / 1000;
        var r: Resampler = .{ .fs_in_khz = fs_in_khz, .fs_out_khz = out_khz, .batch = fs_in_khz * 10 };
        r.input_delay = delay_dec[rateId(fs_in_khz)][rateId(out_khz)];
        var up2x: u5 = 0;
        if (out_khz > fs_in_khz) {
            if (out_khz == 2 * fs_in_khz) {
                r.kind = .up2;
            } else {
                r.kind = .iir_fir;
                up2x = 1;
            }
        }
        const in_hz: i32 = @intCast(fs_in_khz * 1000);
        const o_hz: i32 = @intCast(out_hz);
        r.inv_ratio_q16 = lshift(@divTrunc(lshift(in_hz, 14 + up2x), o_hz), 2);
        while (smulww(r.inv_ratio_q16, o_hz) < lshift(in_hz, up2x)) r.inv_ratio_q16 += 1;
        return r;
    }

    /// `silk_resampler`: `in` (at least a millisecond) into `out`, `in.len` × out/in samples.
    fn run(r: *Resampler, out: []i16, in: []const i16) void {
        const n_samples = r.fs_in_khz - r.input_delay;
        @memcpy(r.delay_buf[r.input_delay..][0..n_samples], in[0..n_samples]);
        r.apply(out[0..r.fs_out_khz], r.delay_buf[0..r.fs_in_khz]);
        r.apply(out[r.fs_out_khz..], in[n_samples..][0 .. in.len - r.fs_in_khz]);
        @memcpy(r.delay_buf[0..r.input_delay], in[in.len - r.input_delay ..]);
    }

    fn apply(r: *Resampler, out: []i16, in: []const i16) void {
        switch (r.kind) {
            .copy => @memcpy(out[0..in.len], in),
            .up2 => up2Hq(&r.iir, out, in),
            .iir_fir => {
                var buf: [2 * 160 + 8]i16 = undefined;
                @memcpy(buf[0..8], &r.fir);
                var rest = in;
                var o: usize = 0;
                var n: usize = 0;
                while (true) {
                    n = @min(rest.len, r.batch);
                    up2Hq(&r.iir, buf[8..][0 .. 2 * n], rest[0..n]);
                    const max_index_q16: i32 = @intCast(n << 17);
                    var index_q16: i32 = 0;
                    while (index_q16 < max_index_q16) : (index_q16 += r.inv_ratio_q16) {
                        const ti: usize = @intCast(smulwb(index_q16 & 0xffff, 12));
                        const b = buf[@intCast(index_q16 >> 16)..];
                        const fir = &t.resampler_frac_FIR_12;
                        var acc = smulbb(b[0], fir[ti][0]);
                        acc = smlabb(acc, b[1], fir[ti][1]);
                        acc = smlabb(acc, b[2], fir[ti][2]);
                        acc = smlabb(acc, b[3], fir[ti][3]);
                        acc = smlabb(acc, b[4], fir[11 - ti][3]);
                        acc = smlabb(acc, b[5], fir[11 - ti][2]);
                        acc = smlabb(acc, b[6], fir[11 - ti][1]);
                        acc = smlabb(acc, b[7], fir[11 - ti][0]);
                        out[o] = @intCast(sat16(rshiftRound(acc, 15)));
                        o += 1;
                    }
                    rest = rest[n..];
                    if (rest.len == 0) break;
                    std.mem.copyForwards(i16, buf[0..8], buf[2 * n ..][0..8]);
                }
                @memcpy(&r.fir, buf[2 * n ..][0..8]);
            },
        }
    }
};

/// `silk_resampler_private_up2_HQ`: twice the rate through two allpass chains, three sections each.
fn up2Hq(s: *[6]i32, out: []i16, in: []const i16) void {
    const h0 = &t.resampler_up2_hq_0;
    const h1 = &t.resampler_up2_hq_1;
    for (in, 0..) |v, k| {
        const in32 = lshift(v, 10);
        inline for (.{ .{ 0, h0 }, .{ 3, h1 } }, 0..) |phase, ph| {
            const o = phase[0];
            const h = phase[1];
            var y = in32 -% s[o];
            var x = smulwb(y, h[0]);
            var out1 = s[o] +% x;
            s[o] = in32 +% x;
            y = out1 -% s[o + 1];
            x = smulwb(y, h[1]);
            const out2 = s[o + 1] +% x;
            s[o + 1] = out1 +% x;
            y = out2 -% s[o + 2];
            x = smlawb(y, y, h[2]);
            out1 = s[o + 2] +% x;
            s[o + 2] = out2 +% x;
            out[2 * k + ph] = @intCast(sat16(rshiftRound(out1, 10)));
        }
    }
}

const testing = std.testing;

test "#990: fixed-point helpers as the reference's macros: rounding shifts, inverses, square roots, log2lin" {
    try testing.expectEqual(@as(i32, 3), rshiftRound(5, 1));
    try testing.expectEqual(@as(i32, -2), rshiftRound(-5, 1));
    try testing.expectEqual(@as(i32, 2), rshiftRound(6, 2));
    // 2^30 / 2^16 in Q16 is 2^30, to the reference's approximation.
    try testing.expect(@abs(div32VarQ(1 << 30, 1 << 16, 16) - (1 << 30)) <= 4);
    // The inverse of 1.0 (Q16) in Q47 is 2^31, held to the largest i32.
    try testing.expect(inverse32VarQ(1 << 16, 46) > (1 << 29));
    try testing.expectEqual(@as(i32, 0), sqrtApprox(0));
    try testing.expect(@abs(sqrtApprox(1 << 20) - (1 << 10)) < 8);
    try testing.expectEqual(@as(i32, 1 << 10), log2lin(10 << 7));
    try testing.expectEqual(@as(i32, 0), log2lin(-1));
    // Past the largest gain, log2lin holds at the largest i32 rather than wrapping.
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), log2lin(4000));
    // At the ceiling itself, the reference's polynomial: 2^30 + (2^30 >> 7) * (127 + (127 * -174 >> 16)).
    try testing.expectEqual(@as(i32, (1 << 30) + (1 << 23) * 126), log2lin(3967));
}

const packet = @import("packet.zig");
const ogg = @import("../ogg.zig");

/// Decodes an Ogg Opus file of SILK packets out at `api_hz`, as libopus's `opus_decode` does: at SILK's own
/// rate its resampler copies, a few samples late (`delay_matrix_dec`), at 48 kHz it resamples.
/// With `lose`, every `lose`th packet is taken as lost, as `reference.py --lose` does.
fn expectFixture(comptime name: []const u8, comptime rate: u32, channels: usize, comptime lose: usize, comptime api_hz: u32) !void {
    return expectFrom(name, rate, channels, lose, api_hz, false);
}

/// `expectFixture` against libopus's decode, or with `rfc` RFC 6716's own reference decoder's (its Appendix A
/// source: `reference.py --lib`), whose concealment this is: then every sample, losses and all.
fn expectFrom(comptime name: []const u8, comptime rate: u32, channels: usize, comptime lose: usize, comptime api_hz: u32, comptime rfc: bool) !void {
    const gpa = testing.allocator;
    const bytes = @embedFile("../testdata/opus/" ++ name ++ ".opus");
    const suffix = (if (lose == 0) "" else std.fmt.comptimePrint(".lose{d}", .{lose})) ++ (if (rfc) ".rfc" else "");
    const want_bytes = @embedFile(std.fmt.comptimePrint("../testdata/opus/{s}{s}.{d}.s16", .{ name, suffix, api_hz }));
    var demuxed = try ogg.parse(gpa, bytes, .{});
    defer demuxed.deinit();
    var got: std.ArrayList(i16) = .empty;
    defer got.deinit(gpa);
    var d = Decoder.init();
    var first_lost: ?usize = null;
    for (demuxed.packets, 1..) |p, index| {
        const pk = try packet.parse(p.data);
        const lost = lose != 0 and index % lose == 0;
        if (lost and first_lost == null) first_lost = got.items.len;
        try testing.expectEqual(packet.Mode.silk, pk.toc.mode());
        try testing.expectEqual(rate, pk.toc.bandwidth().silkRate());
        const ms: FrameMs = @fromBackingInt(@intCast(pk.toc.frameSamples() / 48));
        const internal: usize = switch (ms) {
            .ms10, .ms20 => 1,
            .ms40 => 2,
            .ms60 => 3,
        };
        for (pk.slice()) |frame| {
            var rd = range.Decoder.init(if (lost) &.{} else frame);
            for (0..internal) |i| {
                var out: [2 * max_out]i16 = undefined;
                const ctl: Control = .{ .ms = ms, .fs_khz = rate / 1000, .channels = channels, .api_channels = channels, .api_hz = api_hz };
                const n = d.decode(&rd, ctl, i == 0, lost, &out);
                try got.appendSlice(gpa, out[0 .. n * channels]);
            }
        }
    }
    const want = std.mem.bytesAsSlice(i16, want_bytes);
    try testing.expectEqual(want.len, got.items.len);
    // Concealment is the decoder's own (RFC 6716 §4.4: non-normative), and this is the RFC's; libopus's
    // has moved on (its comfort noise during loss). So with loss, the samples are libopus's up to the
    // first lost packet, and close to them from there.
    const exact = if (rfc) want.len else @min(want.len, first_lost orelse want.len);
    if (lose != 0 and !rfc) {
        var signal: f64 = 0;
        var noise: f64 = 0;
        for (want, got.items[0..want.len]) |w, g| {
            const wf: f64 = @floatFromInt(w);
            const e: f64 = @floatFromInt(@as(i32, w) - g);
            signal += wf * wf;
            noise += e * e;
        }
        // 25.6 to 34.5 dB on these fixtures.
        try testing.expect(10 * std.math.log10(signal / @max(noise, 1)) > 20);
    }
    for (want[0..exact], got.items[0..exact], 0..) |w, g, i| {
        if (w != g) {
            std.debug.print("{s}: sample {d} (frame {d}): want {d}, got {d}\n", .{ name, i, i / channels / (api_hz / 50), w, g });
            return error.TestExpectedEqual;
        }
    }
}

test "#990: SILK narrowband is libopus's, sample for sample" {
    try expectFixture("silk_nb", 8000, 1, 0, 8000);
}
test "#990: SILK mediumband is libopus's, sample for sample" {
    try expectFixture("silk_mb", 12000, 1, 0, 12000);
}
test "#990: SILK wideband in 20, 10 and 60 ms frames is libopus's, sample for sample" {
    try expectFixture("silk_wb", 16000, 1, 0, 16000);
    try expectFixture("silk_wb10", 16000, 1, 0, 16000);
    try expectFixture("silk_wb60", 16000, 1, 0, 16000);
}
test "#990: SILK stereo is libopus's, sample for sample" {
    try expectFixture("silk_st", 16000, 2, 0, 16000);
}
test "#990: SILK resampled to 48 kHz is libopus's, sample for sample: every rate, mono and stereo" {
    try expectFixture("silk_nb", 8000, 1, 0, 48000);
    try expectFixture("silk_mb", 12000, 1, 0, 48000);
    try expectFixture("silk_wb", 16000, 1, 0, 48000);
    try expectFixture("silk_wb60", 16000, 1, 0, 48000);
    try expectFixture("silk_st", 16000, 2, 0, 48000);
}
test "#990: SILK's concealment of lost packets is libopus's, sample for sample" {
    try expectFixture("silk_wb", 16000, 1, 7, 16000);
    try expectFixture("silk_wb60", 16000, 1, 3, 16000);
    try expectFixture("silk_st", 16000, 2, 5, 16000);
}

test "#990: SILK's concealment is RFC 6716's reference decoder's, sample for sample, losses and all" {
    try expectFrom("silk_wb", 16000, 1, 7, 16000, true);
    try expectFrom("silk_wb60", 16000, 1, 3, 16000, true);
    try expectFrom("silk_st", 16000, 2, 5, 16000, true);
}

test "#990: sumSqrShift as the RFC's silk_sum_sqr_shift: full-scale samples overflow and shift" {
    // Worked out by a Python port of the RFC's C, whose break leaves the pair that overflowed to be added again.
    const cases = .{
        .{ @as([8]i16, @splat(32767)), 671047680, 4 },
        .{ @as([9]i16, @splat(32767)), 738152448, 4 },
        .{ [_]i16{ -32768, 32767, -32768, 32767, -32768, 32767, -32768, 32767, -32768, 32767 }, 805281792, 4 },
        .{ [_]i16{ 1000, -2000, 3000 }, 14000000, 0 },
        .{ [_]i16{ 0, 0, 1000, -2000, 3000, 7 }, 14000049, 0 },
    };
    inline for (cases) |c| {
        const x = c[0];
        const r = sumSqrShift(&x);
        try testing.expectEqual(@as(i32, c[1]), r.energy);
        try testing.expectEqual(@as(u5, c[2]), r.shift);
    }
}

test "#990: SILK never panics on hostile frames: random bytes and flipped fixtures, rates, lengths and channels switching" {
    var prng: std.Random.DefaultPrng = .init(990);
    const r = prng.random();
    var d = Decoder.init();
    var out: [2 * max_out]i16 = undefined;
    var buf: [packet.max_frame_bytes]u8 = undefined;
    const fixture = @embedFile("../testdata/opus/silk_st.opus");
    for (0..20_000) |_| {
        const len = r.uintLessThan(usize, if (r.boolean()) 64 else packet.max_frame_bytes);
        if (r.boolean()) {
            r.bytes(buf[0..len]);
        } else {
            // A slice of a real file with a few bytes flipped: valid-looking state, then nonsense.
            const at = r.uintLessThan(usize, fixture.len - len);
            @memcpy(buf[0..len], fixture[at..][0..len]);
            for (0..r.uintLessThan(usize, 4)) |_| if (len > 0) {
                buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
            };
        }
        const ms = r.enumValue(FrameMs);
        const rate: u32 = ([3]u32{ 8, 12, 16 })[r.uintLessThan(usize, 3)];
        const channels: usize = if (r.uintLessThan(u8, 4) == 0) 2 else 1;
        const api_channels: usize = if (r.uintLessThan(u8, 8) == 0) 3 - channels else channels;
        const api_hz: u32 = if (r.boolean()) 48000 else rate * 1000;
        const internal: usize = switch (ms) {
            .ms10, .ms20 => 1,
            .ms40 => 2,
            .ms60 => 3,
        };
        const lost = r.uintLessThan(u8, 8) == 0;
        var rd = range.Decoder.init(buf[0..len]);
        for (0..internal) |i| {
            const ctl: Control = .{ .ms = ms, .fs_khz = rate, .channels = channels, .api_channels = api_channels, .api_hz = api_hz };
            const n = d.decode(&rd, ctl, i == 0, lost, &out);
            try testing.expect(n == api_hz / 1000 * if (ms == .ms10) @as(usize, 10) else 20);
        }
    }
}
