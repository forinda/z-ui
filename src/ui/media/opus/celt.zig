// SPDX-License-Identifier: MIT

//! Opus's CELT layer (RFC 6716 §4.3): music and wideband audio from an MDCT at 48 kHz, its bands' energies and
//! their shapes as pulse vectors. Ported from the RFC's reference decoder (`celt/celt.c`'s
//! `celt_decode_with_ec`, `bands.c`, `quant_bands.c`, `rate.c`, `vq.c`, `cwrs.c`, `mdct.c`) in floating point,
//! with RFC 8251's errata (§8 the band energy capped, §9 hybrid folding). The bit allocation and every symbol
//! read are integer arithmetic, so the bitstream is read exactly as the reference reads it; the samples are
//! libopus's float build's to within rounding. A lost frame is concealed by noise shaped as the last bands
//! (the reference's noise branch: ponytail: its pitch-based periodic concealment, for the first few losses, is
//! not ported).
//!
//! Specification: RFC 6716, https://www.rfc-editor.org/rfc/rfc6716 §4.3, Appendix A (`celt/`); RFC 8251.

const std = @import("std");
const range = @import("range.zig");
const t = @import("celt_tables.zig");

const nb_ebands = 21;
const overlap = 120;
const short_mdct = 120;
const max_lm = 3;
/// The largest frame: 20 ms at 48 kHz.
pub const max_frame = short_mdct << max_lm;
const decode_buffer = 2048;
const max_period = 1024;
const comb_min_period = 15;
const bitres = 3;
const max_fine_bits = 8;
const fine_offset = 21;
const qtheta_offset = 4;
const qtheta_offset_twophase = 16;
const alloc_steps = 6;
const nb_alloc_vectors = 11;
const epsilon: f32 = 1e-15;
const preemph: f32 = 0.85000610;

const Spread = enum(u2) { none = 0, light = 1, normal = 2, aggressive = 3 };

const eb = t.eband5ms;

// --- Integer helpers of the reference, exact. ---

fn ilog(x: u32) i32 {
    return if (x == 0) 0 else 32 - @as(i32, @clz(x));
}

fn fracMul16(a: i32, b: i32) i32 {
    return (16384 + @as(i32, @as(i16, @truncate(a))) * @as(i16, @truncate(b))) >> 15;
}

fn bitexactCos(x: i32) i32 {
    const tmp = (4096 + x * x) >> 13;
    var x2: i32 = tmp;
    x2 = (32767 - x2) + fracMul16(x2, -7651 + fracMul16(x2, 8277 + fracMul16(-626, x2)));
    return 1 + x2;
}

fn bitexactLog2tan(isin_in: i32, icos_in: i32) i32 {
    const lc = ilog(@intCast(icos_in));
    const ls = ilog(@intCast(isin_in));
    const icos = icos_in << @intCast(15 - lc);
    const isin = isin_in << @intCast(15 - ls);
    return (ls - lc) * (1 << 11) + fracMul16(isin, fracMul16(isin, -2597) + 7932) - fracMul16(icos, fracMul16(icos, -2597) + 7932);
}

fn isqrt32(val_in: u32) u32 {
    var val = val_in;
    var g: u32 = 0;
    var bshift: i32 = (ilog(val) - 1) >> 1;
    if (bshift < 0) return 0;
    var b: u32 = @as(u32, 1) << @intCast(bshift);
    while (bshift >= 0) : (bshift -= 1) {
        const tt = ((g << 1) + b) << @intCast(bshift);
        if (tt <= val) {
            g += b;
            val -= tt;
        }
        b >>= 1;
    }
    return g;
}

fn lcgRand(seed: u32) u32 {
    return 1664525 *% seed +% 1013904223;
}

fn exp2(x: f32) f32 {
    return @floatCast(@exp(0.6931471805599453094 * @as(f64, x)));
}

// --- Energy (§4.3.2). ---

const pred_coef = [4]f32{ 29440.0 / 32768.0, 26112.0 / 32768.0, 21248.0 / 32768.0, 16384.0 / 32768.0 };
const beta_coef = [4]f32{ 30147.0 / 32768.0, 22282.0 / 32768.0, 12124.0 / 32768.0, 6554.0 / 32768.0 };
const beta_intra: f32 = 4915.0 / 32768.0;

fn laplaceDecode(rd: *range.Decoder, fs_in: u32, decay: u32) i32 {
    var fs = fs_in;
    var val: i32 = 0;
    const fm = rd.decodeBin(15);
    var fl: u32 = 0;
    if (fm >= fs) {
        val += 1;
        fl = fs;
        fs = ((32768 - 2 * 16 - fs) * (16384 - decay) >> 15) + 1;
        while (fs > 1 and fm >= fl + 2 * fs) {
            fs *= 2;
            fl += fs;
            fs = ((fs - 2) * decay) >> 15;
            fs += 1;
            val += 1;
        }
        if (fs <= 1) {
            const di = (fm - fl) >> 1;
            val += @intCast(di);
            fl += 2 * di;
        }
        if (fm < fl + fs) {
            val = -val;
        } else {
            fl += fs;
        }
    }
    // A damaged frame can point past the table's end; held there as the reference's asserts expect.
    fl = @min(fl, 32767);
    rd.update(fl, @min(fl + fs, 32768), 32768);
    return val;
}

fn unquantCoarse(rd: *range.Decoder, old: *[2 * nb_ebands]f32, start: usize, end: usize, intra: bool, c_count: usize, lm: usize) void {
    const prob = &t.e_prob_model[lm][@intFromBool(intra)];
    var prev = [2]f32{ 0, 0 };
    const coef: f32 = if (intra) 0 else pred_coef[lm];
    const beta: f32 = if (intra) beta_intra else beta_coef[lm];
    const budget: i32 = @intCast(rd.buf.len * 8);
    for (start..end) |i| {
        for (0..c_count) |c| {
            const tell = rd.tell();
            const qi: i32 = if (budget - tell >= 15) blk: {
                const band: usize = @min(i, 20);
                const pi = 2 * band;
                break :blk laplaceDecode(rd, @as(u32, prob[pi]) << 7, @as(u32, prob[pi + 1]) << 6);
            } else if (budget - tell >= 2) blk: {
                const q: i32 = @intCast(rd.icdf(&t.small_energy_icdf, 2));
                break :blk (q >> 1) ^ -(q & 1);
            } else if (budget - tell >= 1)
                -@as(i32, @intFromBool(rd.bitLogp(1)))
            else
                -1;
            const q: f32 = @floatFromInt(qi);
            const e = &old[i + c * nb_ebands];
            e.* = @max(-9.0, e.*);
            e.* = coef * e.* + prev[c] + q;
            prev[c] = prev[c] + q - beta * q;
        }
    }
}

fn unquantFine(rd: *range.Decoder, old: *[2 * nb_ebands]f32, start: usize, end: usize, fine: []const i32, c_count: usize) void {
    for (start..end) |i| {
        if (fine[i] <= 0) continue;
        for (0..c_count) |c| {
            const q2: f32 = @floatFromInt(rd.bits(@intCast(fine[i])));
            old[i + c * nb_ebands] += (q2 + 0.5) * @as(f32, @floatFromInt(@as(i32, 1) << @intCast(14 - fine[i]))) * (1.0 / 16384.0) - 0.5;
        }
    }
}

fn unquantFinalise(rd: *range.Decoder, old: *[2 * nb_ebands]f32, start: usize, end: usize, fine: []const i32, priority: []const i32, bits_left_in: i32, c_count: usize) void {
    var bits_left = bits_left_in;
    for (0..2) |prio| {
        var i = start;
        while (i < end and bits_left >= c_count) : (i += 1) {
            if (fine[i] >= max_fine_bits or priority[i] != prio) continue;
            for (0..c_count) |c| {
                const q2: f32 = @floatFromInt(rd.bits(1));
                old[i + c * nb_ebands] += (q2 - 0.5) * @as(f32, @floatFromInt(@as(i32, 1) << @intCast(14 - fine[i] - 1))) * (1.0 / 16384.0);
                bits_left -= 1;
            }
        }
    }
}

fn log2Amp(band_e: *[2 * nb_ebands]f32, old: *const [2 * nb_ebands]f32, start: usize, end: usize, c_count: usize) void {
    for (0..c_count) |c| {
        for (0..nb_ebands) |i| {
            band_e[i + c * nb_ebands] = if (i < start or i >= end) 0 else blk: {
                // RFC 8251 §8: capped, so the energy stays a float.
                const lg = @min(32.0, old[i + c * nb_ebands] + t.eMeans[i]);
                break :blk exp2(lg);
            };
        }
    }
}

// --- Bit allocation (§4.3.3). ---

fn getPulses(i: i32) i32 {
    return if (i < 8) i else (8 + (i & 7)) << @intCast((i >> 3) - 1);
}

fn cacheOf(band: usize, lm: i32) []const u8 {
    const idx = t.cache_index50[@as(usize, @intCast(lm + 1)) * nb_ebands + band];
    return t.cache_bits50[@intCast(idx)..];
}

fn bits2pulses(band: usize, lm: i32, bits_in: i32) i32 {
    const cache = cacheOf(band, lm);
    var lo: i32 = 0;
    var hi: i32 = cache[0];
    const bits = bits_in - 1;
    for (0..6) |_| {
        const mid = (lo + hi + 1) >> 1;
        if (cache[@intCast(mid)] >= bits) hi = mid else lo = mid;
    }
    const lo_bits: i32 = if (lo == 0) -1 else cache[@intCast(lo)];
    return if (bits - lo_bits <= @as(i32, cache[@intCast(hi)]) - bits) lo else hi;
}

fn pulses2bits(band: usize, lm: i32, pulses: i32) i32 {
    const cache = cacheOf(band, lm);
    return if (pulses == 0) 0 else @as(i32, cache[@intCast(pulses)]) + 1;
}

const Allocation = struct {
    pulses: [nb_ebands]i32 = @splat(0),
    fine: [nb_ebands]i32 = @splat(0),
    priority: [nb_ebands]i32 = @splat(0),
    coded_bands: usize = 0,
    balance: i32 = 0,
    intensity: usize = 0,
    dual_stereo: bool = false,
};

fn computeAllocation(rd: *range.Decoder, start: usize, end: usize, offsets: []const i32, cap: []const i32, alloc_trim: i32, total_in: i32, c_count: usize, lm: usize) Allocation {
    var a: Allocation = .{};
    const c: i32 = @intCast(c_count);
    const lmi: i32 = @intCast(lm);
    var total: i32 = @max(total_in, 0);
    var skip_start = start;
    const skip_rsv: i32 = if (total >= 1 << bitres) 1 << bitres else 0;
    total -= skip_rsv;
    var intensity_rsv: i32 = 0;
    var dual_stereo_rsv: i32 = 0;
    if (c_count == 2) {
        intensity_rsv = t.LOG2_FRAC_TABLE[end - start];
        if (intensity_rsv > total) {
            intensity_rsv = 0;
        } else {
            total -= intensity_rsv;
            dual_stereo_rsv = if (total >= 1 << bitres) 1 << bitres else 0;
            total -= dual_stereo_rsv;
        }
    }
    var bits1: [nb_ebands]i32 = @splat(0);
    var bits2: [nb_ebands]i32 = @splat(0);
    var thresh: [nb_ebands]i32 = @splat(0);
    var trim_offset: [nb_ebands]i32 = @splat(0);
    for (start..end) |j| {
        const w: i32 = eb[j + 1] - eb[j];
        thresh[j] = @max(c << bitres, (3 * w << @intCast(lm + bitres)) >> 4);
        trim_offset[j] = (c * w * (alloc_trim - 5 - lmi) * @as(i32, @intCast(end - j - 1)) * (@as(i32, 1) << @intCast(lm + bitres))) >> 6;
        if (w << @intCast(lm) == 1) trim_offset[j] -= c << bitres;
    }
    var lo: i32 = 1;
    var hi: i32 = nb_alloc_vectors - 1;
    while (lo <= hi) {
        var done = false;
        var psum: i32 = 0;
        const mid = (lo + hi) >> 1;
        var j = end;
        while (j > start) {
            j -= 1;
            const n: i32 = eb[j + 1] - eb[j];
            var bitsj = (c * n * @as(i32, t.band_allocation[@as(usize, @intCast(mid)) * nb_ebands + j]) << @intCast(lm)) >> 2;
            if (bitsj > 0) bitsj = @max(0, bitsj + trim_offset[j]);
            bitsj += offsets[j];
            if (bitsj >= thresh[j] or done) {
                done = true;
                psum += @min(bitsj, cap[j]);
            } else if (bitsj >= c << bitres) {
                psum += c << bitres;
            }
        }
        if (psum > total) hi = mid - 1 else lo = mid + 1;
    }
    hi = lo;
    lo -= 1;
    for (start..end) |j| {
        const n: i32 = eb[j + 1] - eb[j];
        var b1 = (c * n * @as(i32, t.band_allocation[@as(usize, @intCast(lo)) * nb_ebands + j]) << @intCast(lm)) >> 2;
        var b2 = if (hi >= nb_alloc_vectors) cap[j] else (c * n * @as(i32, t.band_allocation[@as(usize, @intCast(hi)) * nb_ebands + j]) << @intCast(lm)) >> 2;
        if (b1 > 0) b1 = @max(0, b1 + trim_offset[j]);
        if (b2 > 0) b2 = @max(0, b2 + trim_offset[j]);
        if (lo > 0) b1 += offsets[j];
        b2 += offsets[j];
        if (offsets[j] > 0) skip_start = j;
        b2 = @max(0, b2 - b1);
        bits1[j] = b1;
        bits2[j] = b2;
    }
    interpBits2Pulses(rd, &a, start, end, skip_start, &bits1, &bits2, &thresh, cap, total, skip_rsv, intensity_rsv, dual_stereo_rsv, c_count, lm);
    return a;
}

fn interpBits2Pulses(rd: *range.Decoder, a: *Allocation, start: usize, end: usize, skip_start: usize, bits1: []const i32, bits2: []const i32, thresh: []const i32, cap: []const i32, total_in: i32, skip_rsv: i32, intensity_rsv_in: i32, dual_stereo_rsv_in: i32, c_count: usize, lm: usize) void {
    var total = total_in;
    var intensity_rsv = intensity_rsv_in;
    var dual_stereo_rsv = dual_stereo_rsv_in;
    const c: i32 = @intCast(c_count);
    const alloc_floor = c << bitres;
    const stereo: u5 = @intFromBool(c_count > 1);
    const log_m: i32 = @as(i32, @intCast(lm)) << bitres;
    var lo: i32 = 0;
    var hi: i32 = 1 << alloc_steps;
    for (0..alloc_steps) |_| {
        const mid = (lo + hi) >> 1;
        var psum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            const tmp = bits1[j] + ((mid * bits2[j]) >> alloc_steps);
            if (tmp >= thresh[j] or done) {
                done = true;
                psum += @min(tmp, cap[j]);
            } else if (tmp >= alloc_floor) {
                psum += alloc_floor;
            }
        }
        if (psum > total) hi = mid else lo = mid;
    }
    var psum: i32 = 0;
    var done = false;
    const bits = &a.pulses;
    var j = end;
    while (j > start) {
        j -= 1;
        var tmp = bits1[j] + ((lo * bits2[j]) >> alloc_steps);
        if (tmp < thresh[j] and !done) {
            tmp = if (tmp >= alloc_floor) alloc_floor else 0;
        } else done = true;
        tmp = @min(tmp, cap[j]);
        bits[j] = tmp;
        psum += tmp;
    }
    var coded = end;
    while (true) : (coded -= 1) {
        j = coded - 1;
        if (j <= skip_start) {
            total += skip_rsv;
            break;
        }
        const span: i32 = eb[coded] - eb[start];
        var left = total - psum;
        const percoeff = @divTrunc(left, span);
        left -= span * percoeff;
        const rem = @max(left - (eb[j] - eb[start]), 0);
        const band_width: i32 = eb[coded] - eb[j];
        var band_bits = bits[j] + percoeff * band_width + rem;
        if (band_bits >= @max(thresh[j], alloc_floor + (1 << bitres))) {
            if (rd.bitLogp(1)) break;
            psum += 1 << bitres;
            band_bits -= 1 << bitres;
        }
        psum -= bits[j] + intensity_rsv;
        if (intensity_rsv > 0) intensity_rsv = t.LOG2_FRAC_TABLE[j - start];
        psum += intensity_rsv;
        if (band_bits >= alloc_floor) {
            psum += alloc_floor;
            bits[j] = alloc_floor;
        } else bits[j] = 0;
    }
    if (intensity_rsv > 0) {
        a.intensity = start + rd.uint(@intCast(coded + 1 - start));
    } else a.intensity = 0;
    if (a.intensity <= start) {
        total += dual_stereo_rsv;
        dual_stereo_rsv = 0;
    }
    a.dual_stereo = if (dual_stereo_rsv > 0) rd.bitLogp(1) else false;
    const span: i32 = eb[coded] - eb[start];
    var left = total - psum;
    const percoeff = @divTrunc(left, span);
    left -= span * percoeff;
    for (start..coded) |k| bits[k] += percoeff * (eb[k + 1] - eb[k]);
    for (start..coded) |k| {
        const tmp = @min(left, eb[k + 1] - eb[k]);
        bits[k] += tmp;
        left -= tmp;
    }
    var balance: i32 = 0;
    const ebits = &a.fine;
    const prio = &a.priority;
    var k = start;
    while (k < coded) : (k += 1) {
        const n0: i32 = eb[k + 1] - eb[k];
        const n = n0 << @intCast(lm);
        bits[k] += balance;
        var excess: i32 = undefined;
        if (n > 1) {
            excess = @max(bits[k] - cap[k], 0);
            bits[k] -= excess;
            const den = c * n + @as(i32, @intFromBool(c_count == 2 and n > 2 and !a.dual_stereo and k < a.intensity));
            const nclogn = den * (t.logN400[k] + log_m);
            var offset = (nclogn >> 1) - den * fine_offset;
            if (n == 2) offset += (den << bitres) >> 2;
            if (bits[k] + offset < den * 2 << bitres) {
                offset += nclogn >> 2;
            } else if (bits[k] + offset < den * 3 << bitres) {
                offset += nclogn >> 3;
            }
            ebits[k] = @max(0, @divTrunc(bits[k] + offset + (den << (bitres - 1)), den << bitres));
            if (c * ebits[k] > (bits[k] >> bitres)) ebits[k] = bits[k] >> stereo >> bitres;
            ebits[k] = @min(ebits[k], max_fine_bits);
            prio[k] = @intFromBool(ebits[k] * (den << bitres) >= bits[k] + offset);
            bits[k] -= c * ebits[k] << bitres;
        } else {
            excess = @max(0, bits[k] - (c << bitres));
            bits[k] -= excess;
            ebits[k] = 0;
            prio[k] = 1;
        }
        if (excess > 0) {
            const extra_fine = @min(excess >> (stereo + bitres), max_fine_bits - ebits[k]);
            ebits[k] += extra_fine;
            const extra_bits = extra_fine * c << bitres;
            prio[k] = @intFromBool(extra_bits >= excess - balance);
            excess -= extra_bits;
        }
        balance = excess;
    }
    a.balance = balance;
    while (k < end) : (k += 1) {
        ebits[k] = bits[k] >> stereo >> bitres;
        bits[k] = 0;
        prio[k] = @intFromBool(ebits[k] < 1);
    }
    a.coded_bands = coded;
}

fn tfDecode(rd: *range.Decoder, tf_res: *[nb_ebands]i32, start: usize, end: usize, transient: bool, lm: usize) void {
    var budget: u32 = @intCast(rd.buf.len * 8);
    var tell: u32 = @intCast(rd.tell());
    var logp: u5 = if (transient) 2 else 4;
    const select_rsv = lm > 0 and tell + logp + 1 <= budget;
    budget -= @intFromBool(select_rsv);
    var changed: i32 = 0;
    var curr: i32 = 0;
    for (start..end) |i| {
        if (tell + logp <= budget) {
            curr ^= @intFromBool(rd.bitLogp(logp));
            tell = @intCast(rd.tell());
            changed |= curr;
        }
        tf_res[i] = curr;
        logp = if (transient) 4 else 5;
    }
    const ti: usize = 4 * @as(usize, @intFromBool(transient));
    const chg: usize = @intCast(changed);
    var select: usize = 0;
    if (select_rsv and t.tf_select_table[lm][ti + chg] != t.tf_select_table[lm][ti + 2 + chg]) {
        select = @intFromBool(rd.bitLogp(1));
    }
    for (start..end) |i| tf_res[i] = t.tf_select_table[lm][ti + 2 * select + @as(usize, @intCast(tf_res[i]))];
}

// --- Band shapes (§4.3.4). ---

fn decodePulses(rd: *range.Decoder, y: []i32, k_in: usize) void {
    // The generic recursion of `cwrs.c`, `ncwrs_urow` and `cwrsi`: U(N, K) row by row.
    const n = y.len;
    var u: [max_k + 2]u32 = undefined;
    var k = k_in;
    const len = k + 2;
    u[0] = 0;
    u[1] = 1;
    var j: usize = 2;
    while (j < len) : (j += 1) u[j] = @intCast((j << 1) - 1);
    j = 2;
    while (j < n) : (j += 1) unext(u[1..], k + 1, 1);
    var i = rd.uint(u[k] +% u[k + 1]);
    for (y) |*yj| {
        var p = u[k + 1];
        const s: i32 = -@as(i32, @intFromBool(i >= p));
        if (s != 0) i -%= p;
        const k0 = k;
        p = u[k];
        while (p > i) {
            k -= 1;
            p = u[k];
        }
        i -%= p;
        const v: i32 = @intCast(k0 - k);
        yj.* = (v + s) ^ s;
        uprev(&u, k + 2, 0);
    }
}

/// The most pulses a band takes (`get_pulses` of the cache's largest index, 40).
const max_k = 128;

fn unext(ui: []u32, len: usize, ui0_in: u32) void {
    var ui0 = ui0_in;
    var j: usize = 1;
    while (j < len) : (j += 1) {
        const ui1 = ui[j] +% ui[j - 1] +% ui0;
        ui[j - 1] = ui0;
        ui0 = ui1;
    }
    ui[j - 1] = ui0;
}

fn uprev(ui: []u32, n: usize, ui0_in: u32) void {
    var ui0 = ui0_in;
    var j: usize = 1;
    while (j < n) : (j += 1) {
        const ui1 = ui[j] -% ui[j - 1] -% ui0;
        ui[j - 1] = ui0;
        ui0 = ui1;
    }
    ui[j - 1] = ui0;
}

fn expRotation1(x: []f32, len: usize, stride: usize, c: f32, s: f32) void {
    var i: usize = 0;
    while (i + stride < len) : (i += 1) {
        const x1 = x[i];
        const x2 = x[i + stride];
        x[i + stride] = c * x2 + s * x1;
        x[i] = c * x1 - s * x2;
    }
    if (len < 2 * stride + 1) return;
    var k: isize = @as(isize, @intCast(len)) - @as(isize, @intCast(2 * stride)) - 1;
    while (k >= 0) : (k -= 1) {
        const ii: usize = @intCast(k);
        const x1 = x[ii];
        const x2 = x[ii + stride];
        x[ii + stride] = c * x2 + s * x1;
        x[ii] = c * x1 - s * x2;
    }
}

fn expRotation(x: []f32, len_in: usize, stride: usize, k: usize, spread: Spread) void {
    const factors = [3]f32{ 15, 10, 5 };
    if (2 * k >= len_in or spread == .none) return;
    const factor = factors[@backingInt(spread) - 1];
    const lenf: f32 = @floatFromInt(len_in);
    const gain = lenf / (lenf + factor * @as(f32, @floatFromInt(k)));
    const theta = 0.5 * gain * gain;
    const pi: f32 = 3.141592653;
    const c: f32 = @cos(0.5 * pi * theta);
    const s: f32 = @cos(0.5 * pi * (1.0 - theta));
    var stride2: usize = 0;
    if (len_in >= 8 * stride) {
        stride2 = 1;
        while ((stride2 * stride2 + stride2) * stride + (stride >> 2) < len_in) stride2 += 1;
    }
    const len = len_in / stride;
    for (0..stride) |i| {
        const xs = x[i * len ..][0..len];
        if (stride2 != 0) expRotation1(xs, len, stride2, s, c);
        expRotation1(xs, len, 1, c, s);
    }
}

fn renormalise(x: []f32, gain: f32) void {
    var e: f32 = epsilon;
    for (x) |v| e += v * v;
    const g = gain / @sqrt(e);
    for (x) |*v| v.* *= g;
}

fn algUnquant(rd: *range.Decoder, x: []f32, k: usize, spread: Spread, b: usize, gain: f32) u32 {
    var iy: [max_frame]i32 = undefined;
    const n = x.len;
    decodePulses(rd, iy[0..n], k);
    var ryy: f32 = 0;
    for (iy[0..n]) |v| ryy += @floatFromInt(v * v);
    const g = gain / @sqrt(ryy);
    for (x, iy[0..n]) |*xv, v| xv.* = g * @as(f32, @floatFromInt(v));
    expRotation(x, n, b, k, spread);
    if (b <= 1) return 1;
    const n0 = n / b;
    var mask: u32 = 0;
    for (0..b) |i| {
        for (iy[i * n0 ..][0..n0]) |v| {
            if (v != 0) mask |= @as(u32, 1) << @intCast(i);
        }
    }
    return mask;
}

fn haar1(x: []f32, n0_in: usize, stride: usize) void {
    const n0 = n0_in >> 1;
    const s: f32 = 0.70710678;
    for (0..stride) |i| for (0..n0) |j| {
        const a = s * x[stride * 2 * j + i];
        const b = s * x[stride * (2 * j + 1) + i];
        x[stride * 2 * j + i] = a + b;
        x[stride * (2 * j + 1) + i] = a - b;
    };
}

fn deinterleaveHadamard(x: []f32, n0: usize, stride: usize, hadamard: bool) void {
    var tmp: [max_frame]f32 = undefined;
    const n = n0 * stride;
    for (0..stride) |i| for (0..n0) |j| {
        const row: usize = if (hadamard) @intCast(t.ordery_table[stride - 2 + i]) else i;
        tmp[row * n0 + j] = x[j * stride + i];
    };
    @memcpy(x[0..n], tmp[0..n]);
}

fn interleaveHadamard(x: []f32, n0: usize, stride: usize, hadamard: bool) void {
    var tmp: [max_frame]f32 = undefined;
    const n = n0 * stride;
    for (0..stride) |i| for (0..n0) |j| {
        const row: usize = if (hadamard) @intCast(t.ordery_table[stride - 2 + i]) else i;
        tmp[j * stride + i] = x[row * n0 + j];
    };
    @memcpy(x[0..n], tmp[0..n]);
}

fn computeQn(n: i32, b: i32, offset: i32, pulse_cap: i32, stereo: bool) i32 {
    const exp2_table8 = [8]i32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
    var n2 = 2 * n - 1;
    if (stereo and n == 2) n2 -= 1;
    var qb = @min(b - pulse_cap - (4 << bitres), @divTrunc(b + n2 * offset, n2));
    qb = @min(8 << bitres, qb);
    if (qb < (1 << bitres >> 1)) return 1;
    const qn = exp2_table8[@intCast(qb & 7)] >> @intCast(14 - (qb >> bitres));
    return (qn + 1) >> 1 << 1;
}

fn stereoMerge(x: []f32, y: []f32, mid: f32) void {
    var xp: f32 = 0;
    var side: f32 = 0;
    for (x, y) |a, b| {
        xp += a * b;
        side += b * b;
    }
    xp *= mid;
    // `SHR32(mid, 1)`: the float build's shifts are the identity.
    const mid2 = mid;
    const el = mid2 * mid2 + side - 2 * xp;
    const er = mid2 * mid2 + side + 2 * xp;
    if (er < 6e-4 or el < 6e-4) {
        @memcpy(y, x);
        return;
    }
    const lgain = 1.0 / @sqrt(el);
    const rgain = 1.0 / @sqrt(er);
    for (x, y) |*a, *b| {
        const l = mid * a.*;
        const r = b.*;
        a.* = lgain * (l - r);
        b.* = rgain * (l + r);
    }
}

/// One band's state while its shape is decoded (`quant_band`'s parameters that don't change).
const BandCtx = struct {
    rd: *range.Decoder,
    i: usize,
    spread: Spread,
    intensity: usize,
    remaining: *i32,
    seed: *u32,
};

fn quantBand(ctx: BandCtx, x: []f32, y_in: ?[]f32, n_in: usize, b_in: i32, b_blocks_in: usize, tf_change_in: i32, lowband_in: ?[]f32, lm_in: i32, lowband_out: ?[]f32, level: u32, gain: f32, scratch: ?[]f32, fill_in: u32) u32 {
    var n = n_in;
    var b = b_in;
    var bb = b_blocks_in;
    var tf_change = tf_change_in;
    var lowband = lowband_in;
    var lm = lm_in;
    var fill = fill_in;
    var y = y_in;
    const n0 = n;
    var n_b = n / bb;
    var n_b0 = n_b;
    var b0 = bb;
    var time_divide: usize = 0;
    var recombine: usize = 0;
    var inv = false;
    var mid: f32 = 0;
    var side: f32 = 0;
    const long_blocks = b0 == 1;
    var cm: u32 = 0;
    const stereo = y != null;
    var split = stereo;
    const rd = ctx.rd;
    if (n == 1) {
        var xs = x;
        for (0..1 + @as(usize, @intFromBool(stereo))) |_| {
            var sign: u32 = 0;
            if (ctx.remaining.* >= 1 << bitres) {
                sign = rd.bits(1);
                ctx.remaining.* -= 1 << bitres;
                b -= 1 << bitres;
            }
            xs[0] = if (sign != 0) -1.0 else 1.0;
            if (y) |yy| xs = yy;
        }
        if (lowband_out) |lo| lo[0] = x[0];
        return 1;
    }
    if (!stereo and level == 0) {
        if (tf_change > 0) recombine = @intCast(tf_change);
        if (lowband) |lb| if (recombine != 0 or ((n_b & 1) == 0 and tf_change < 0) or b0 > 1) {
            const s = scratch.?;
            @memcpy(s[0..n], lb[0..n]);
            lowband = s[0..n];
        };
        const bit_interleave = [16]u8{ 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3 };
        for (0..recombine) |k| {
            if (lowband) |lb| haar1(lb, n >> @intCast(k), @as(usize, 1) << @intCast(k));
            fill = bit_interleave[fill & 0xf] | @as(u32, bit_interleave[(fill >> 4) & 0xf]) << 2;
        }
        bb >>= @intCast(recombine);
        n_b <<= @intCast(recombine);
        while ((n_b & 1) == 0 and tf_change < 0) {
            if (lowband) |lb| haar1(lb, n_b, bb);
            fill |= fill << @intCast(bb);
            bb <<= 1;
            n_b >>= 1;
            time_divide += 1;
            tf_change += 1;
        }
        b0 = bb;
        n_b0 = n_b;
        if (b0 > 1) if (lowband) |lb| deinterleaveHadamard(lb, n_b >> @intCast(recombine), b0 << @intCast(recombine), long_blocks);
    }
    var xh = x;
    if (!stereo and lm != -1 and n > 2) {
        const cache = cacheOf(ctx.i, lm);
        if (b > @as(i32, cache[cache[0]]) + 12) {
            n >>= 1;
            y = x[n..][0..n];
            xh = x[0..n];
            split = true;
            lm -= 1;
            if (bb == 1) fill = (fill & 1) | (fill << 1);
            bb = (bb + 1) >> 1;
        }
    }
    if (split) {
        const yy = y.?;
        const ni: i32 = @intCast(n);
        const pulse_cap: i32 = t.logN400[ctx.i] + lm * (1 << bitres);
        const offset = (pulse_cap >> 1) - (if (stereo and n == 2) @as(i32, qtheta_offset_twophase) else qtheta_offset);
        var qn = computeQn(ni, b, offset, pulse_cap, stereo);
        if (stereo and ctx.i >= ctx.intensity) qn = 1;
        const tell: i32 = @intCast(rd.tellFrac());
        var itheta: i32 = 0;
        if (qn != 1) {
            if (stereo and n > 2) {
                const p0: u32 = 3;
                const x0: u32 = @intCast(@divTrunc(qn, 2));
                const ft = p0 * (x0 + 1) + x0;
                const fs = rd.decode(ft);
                const xv: u32 = if (fs < (x0 + 1) * p0) fs / p0 else x0 + 1 + (fs - (x0 + 1) * p0);
                const fl = if (xv <= x0) p0 * xv else (xv - 1 - x0) + (x0 + 1) * p0;
                const fh = if (xv <= x0) p0 * (xv + 1) else (xv - x0) + (x0 + 1) * p0;
                rd.update(fl, fh, ft);
                itheta = @intCast(xv);
            } else if (b0 > 1 or stereo) {
                itheta = @intCast(rd.uint(@intCast(qn + 1)));
            } else {
                const half: u32 = @intCast(qn >> 1);
                const qnu: u32 = @intCast(qn);
                const ft = (half + 1) * (half + 1);
                const fm = rd.decode(ft);
                var fs: u32 = undefined;
                var fl: u32 = undefined;
                var it: u32 = undefined;
                if (fm < (half * (half + 1)) >> 1) {
                    it = (isqrt32(8 * fm + 1) - 1) >> 1;
                    fs = it + 1;
                    fl = it * (it + 1) >> 1;
                } else {
                    it = (2 * (qnu + 1) - isqrt32(8 * (ft - fm - 1) + 1)) >> 1;
                    fs = qnu + 1 - it;
                    fl = ft - ((qnu + 1 - it) * (qnu + 2 - it) >> 1);
                }
                rd.update(fl, fl + fs, ft);
                itheta = @intCast(it);
            }
            itheta = @divTrunc(itheta * 16384, qn);
        } else if (stereo) {
            inv = if (b > 2 << bitres and ctx.remaining.* > 2 << bitres) rd.bitLogp(2) else false;
            itheta = 0;
        }
        const qalloc = @as(i32, @intCast(rd.tellFrac())) - tell;
        b -= qalloc;
        const orig_fill = fill;
        var imid: i32 = undefined;
        var iside: i32 = undefined;
        var delta: i32 = undefined;
        const blocks_mask: u32 = (@as(u32, 1) << @intCast(bb)) - 1;
        if (itheta == 0) {
            imid = 32767;
            iside = 0;
            fill &= blocks_mask;
            delta = -16384;
        } else if (itheta == 16384) {
            imid = 0;
            iside = 32767;
            fill &= blocks_mask << @intCast(bb);
            delta = 16384;
        } else {
            imid = bitexactCos(itheta);
            iside = bitexactCos(16384 - itheta);
            delta = fracMul16((ni - 1) << 7, bitexactLog2tan(iside, imid));
        }
        mid = (1.0 / 32768.0) * @as(f32, @floatFromInt(imid));
        side = (1.0 / 32768.0) * @as(f32, @floatFromInt(iside));
        if (n == 2 and stereo) {
            var mbits = b;
            var sbits: i32 = 0;
            if (itheta != 0 and itheta != 16384) sbits = 1 << bitres;
            mbits -= sbits;
            const swap = itheta > 8192;
            ctx.remaining.* -= qalloc + sbits;
            const x2 = if (swap) yy else xh;
            const y2 = if (swap) xh else yy;
            var sign: i32 = 0;
            if (sbits != 0) sign = @intCast(rd.bits(1));
            sign = 1 - 2 * sign;
            cm = quantBand(ctx, x2, null, n, mbits, bb, tf_change, lowband, lm, lowband_out, level, gain, scratch, orig_fill);
            const sf: f32 = @floatFromInt(sign);
            y2[0] = -sf * x2[1];
            y2[1] = sf * x2[0];
            xh[0] *= mid;
            xh[1] *= mid;
            yy[0] *= side;
            yy[1] *= side;
            var tmp = xh[0];
            xh[0] = tmp - yy[0];
            yy[0] = tmp + yy[0];
            tmp = xh[1];
            xh[1] = tmp - yy[1];
            yy[1] = tmp + yy[1];
        } else {
            if (b0 > 1 and !stereo and (itheta & 0x3fff) != 0) {
                if (itheta > 8192) {
                    delta -= delta >> @intCast(4 - lm);
                } else {
                    delta = @min(0, delta + ((ni << bitres) >> @intCast(5 - lm)));
                }
            }
            var mbits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
            var sbits = b - mbits;
            ctx.remaining.* -= qalloc;
            var next_lowband2: ?[]f32 = null;
            if (!stereo) if (lowband) |lb| {
                next_lowband2 = lb[n..];
            };
            const next_lowband_out1: ?[]f32 = if (stereo) lowband_out else null;
            const next_level = if (stereo) 0 else level + 1;
            var rebalance = ctx.remaining.*;
            const shift: u5 = @intCast((b0 >> 1) & (if (stereo) @as(usize, 0) else ~@as(usize, 0)));
            const mid_gain = if (stereo) 1.0 else gain * mid;
            if (mbits >= sbits) {
                cm = quantBand(ctx, xh, null, n, mbits, bb, tf_change, lowband, lm, next_lowband_out1, next_level, mid_gain, scratch, fill);
                rebalance = mbits - (rebalance - ctx.remaining.*);
                if (rebalance > 3 << bitres and itheta != 0) sbits += rebalance - (3 << bitres);
                cm |= quantBand(ctx, yy, null, n, sbits, bb, tf_change, next_lowband2, lm, null, next_level, gain * side, null, fill >> @intCast(bb)) << shift;
            } else {
                cm = quantBand(ctx, yy, null, n, sbits, bb, tf_change, next_lowband2, lm, null, next_level, gain * side, null, fill >> @intCast(bb)) << shift;
                rebalance = sbits - (rebalance - ctx.remaining.*);
                if (rebalance > 3 << bitres and itheta != 16384) mbits += rebalance - (3 << bitres);
                cm |= quantBand(ctx, xh, null, n, mbits, bb, tf_change, lowband, lm, next_lowband_out1, next_level, mid_gain, scratch, fill);
            }
        }
    } else {
        var q = bits2pulses(ctx.i, lm, b);
        var curr_bits = pulses2bits(ctx.i, lm, q);
        ctx.remaining.* -= curr_bits;
        while (ctx.remaining.* < 0 and q > 0) {
            ctx.remaining.* += curr_bits;
            q -= 1;
            curr_bits = pulses2bits(ctx.i, lm, q);
            ctx.remaining.* -= curr_bits;
        }
        if (q != 0) {
            cm = algUnquant(rd, x[0..n], @intCast(getPulses(q)), ctx.spread, bb, gain);
        } else {
            const cm_mask: u32 = @truncate((@as(u64, 1) << @intCast(bb)) - 1);
            fill &= cm_mask;
            if (fill == 0) {
                @memset(x[0..n], 0);
            } else {
                if (lowband) |lb| {
                    for (x[0..n], lb[0..n]) |*v, l| {
                        ctx.seed.* = lcgRand(ctx.seed.*);
                        const tmp: f32 = 1.0 / 256.0;
                        v.* = l + (if (ctx.seed.* & 0x8000 != 0) tmp else -tmp);
                    }
                    cm = fill;
                } else {
                    for (x[0..n]) |*v| {
                        ctx.seed.* = lcgRand(ctx.seed.*);
                        v.* = @floatFromInt(@as(i32, @bitCast(ctx.seed.*)) >> 20);
                    }
                    cm = cm_mask;
                }
                renormalise(x[0..n], gain);
            }
        }
    }
    if (stereo) {
        const yy = y.?;
        if (n != 2) stereoMerge(x[0..n], yy[0..n], mid);
        if (inv) for (yy[0..n]) |*v| {
            v.* = -v.*;
        };
    } else if (level == 0) {
        if (b0 > 1) interleaveHadamard(x, n_b >> @intCast(recombine), b0 << @intCast(recombine), long_blocks);
        n_b = n_b0;
        bb = b0;
        for (0..time_divide) |_| {
            bb >>= 1;
            n_b <<= 1;
            cm |= cm >> @intCast(bb);
            haar1(x, n_b, bb);
        }
        const bit_deinterleave = [16]u8{ 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF };
        for (0..recombine) |k| {
            cm = bit_deinterleave[cm & 0xf];
            haar1(x, n0 >> @intCast(k), @as(usize, 1) << @intCast(k));
        }
        bb <<= @intCast(recombine);
        if (lowband_out) |lo| {
            const s: f32 = @sqrt(@as(f32, @floatFromInt(n0)));
            for (lo[0..n0], x[0..n0]) |*o, v| o.* = s * v;
        }
        cm &= @truncate((@as(u64, 1) << @intCast(bb)) - 1);
    }
    return cm;
}

fn quantAllBands(rd: *range.Decoder, start: usize, end: usize, x_all: []f32, y_all: ?[]f32, collapse: *[2 * nb_ebands]u8, pulses: []const i32, short_blocks: bool, spread: Spread, dual_in: bool, intensity: usize, tf_res: []const i32, total_bits: i32, balance_in: i32, lm: usize, coded_bands: usize, seed: *u32) void {
    const m: usize = @as(usize, 1) << @intCast(lm);
    const bb: usize = if (short_blocks) m else 1;
    const c_count: usize = if (y_all != null) 2 else 1;
    var norm_buf: [2 * 8 * 100]f32 = undefined;
    const norm = norm_buf[0 .. m * 100];
    const norm2 = norm_buf[m * 100 .. 2 * m * 100];
    var scratch: [8 * 22]f32 = undefined;
    var lowband_offset: usize = 0;
    var update_lowband = true;
    var balance = balance_in;
    var dual = dual_in;
    var remaining: i32 = 0;
    for (start..end) |i| {
        const xoff = m * @as(usize, @intCast(eb[i]));
        const n = m * @as(usize, @intCast(eb[i + 1] - eb[i]));
        const x = x_all[xoff..][0..n];
        const y: ?[]f32 = if (y_all) |ya| ya[xoff..][0..n] else null;
        const tell: i32 = @intCast(rd.tellFrac());
        if (i != start) balance -= tell;
        remaining = total_bits - tell - 1;
        var b: i32 = 0;
        if (i + 1 <= coded_bands) {
            const curr_balance = @divTrunc(balance, @as(i32, @intCast(@min(3, coded_bands - i))));
            b = @max(0, @min(16383, @min(remaining + 1, pulses[i] + curr_balance)));
        }
        // RFC 8251 §9: the band after the first folds from it however narrow it is.
        if ((xoff >= n + m * @as(usize, @intCast(eb[start])) or i == start + 1) and (update_lowband or lowband_offset == 0))
            lowband_offset = i;
        if (i == start + 1 and start + 2 <= nb_ebands) {
            const n1 = m * @as(usize, @intCast(eb[start + 1] - eb[start]));
            const n2 = m * @as(usize, @intCast(eb[start + 2] - eb[start + 1]));
            const off = m * @as(usize, @intCast(eb[start]));
            if (n2 > n1) {
                std.mem.copyForwards(f32, norm[off + n1 ..][0 .. n2 - n1], norm[off + 2 * n1 - n2 ..][0 .. n2 - n1]);
                if (c_count == 2) std.mem.copyForwards(f32, norm2[off + n1 ..][0 .. n2 - n1], norm2[off + 2 * n1 - n2 ..][0 .. n2 - n1]);
            }
        }
        const tf_change = tf_res[i];
        var effective_lowband: ?usize = null;
        var x_cm: u32 = undefined;
        var y_cm: u32 = undefined;
        if (lowband_offset != 0 and (spread != .aggressive or bb > 1 or tf_change < 0)) {
            const lowband_start = m * @as(usize, @intCast(eb[lowband_offset]));
            const eff = @max(m * @as(usize, @intCast(eb[start])), lowband_start -| n);
            effective_lowband = eff;
            var fold_start = lowband_offset;
            while (true) {
                fold_start -= 1;
                if (m * @as(usize, @intCast(eb[fold_start])) <= eff) break;
            }
            var fold_end = lowband_offset - 1;
            while (true) {
                fold_end += 1;
                if (!(fold_end < i and m * @as(usize, @intCast(eb[fold_end])) < eff + n)) break;
            }
            x_cm = 0;
            y_cm = 0;
            var fi = fold_start;
            while (true) {
                x_cm |= collapse[fi * c_count];
                y_cm |= collapse[fi * c_count + c_count - 1];
                fi += 1;
                if (fi >= fold_end) break;
            }
        } else {
            x_cm = (@as(u32, 1) << @intCast(bb)) - 1;
            y_cm = x_cm;
        }
        if (dual and i == intensity) {
            dual = false;
            for (m * @as(usize, @intCast(eb[start]))..xoff) |j| norm[j] = 0.5 * (norm[j] + norm2[j]);
        }
        const ctx: BandCtx = .{ .rd = rd, .i = i, .spread = spread, .intensity = intensity, .remaining = &remaining, .seed = seed };
        const lm_i: i32 = @intCast(lm);
        if (dual) {
            x_cm = quantBand(ctx, x, null, n, @divTrunc(b, 2), bb, tf_change, if (effective_lowband) |e| norm[e..] else null, lm_i, norm[xoff..], 0, 1.0, &scratch, x_cm);
            y_cm = quantBand(ctx, y.?, null, n, @divTrunc(b, 2), bb, tf_change, if (effective_lowband) |e| norm2[e..] else null, lm_i, norm2[xoff..], 0, 1.0, &scratch, y_cm);
        } else {
            x_cm = quantBand(ctx, x, y, n, b, bb, tf_change, if (effective_lowband) |e| norm[e..] else null, lm_i, norm[xoff..], 0, 1.0, &scratch, x_cm | y_cm);
            y_cm = x_cm;
        }
        collapse[i * c_count] = @truncate(x_cm);
        collapse[i * c_count + c_count - 1] = @truncate(y_cm);
        balance += pulses[i] + tell;
        update_lowband = b > @as(i32, @intCast(n << bitres));
    }
}

fn antiCollapse(x_all: []f32, collapse: *const [2 * nb_ebands]u8, lm: usize, c_count: usize, size: usize, start: usize, end: usize, log_e: *const [2 * nb_ebands]f32, prev1: *const [2 * nb_ebands]f32, prev2: *const [2 * nb_ebands]f32, pulses: []const i32, seed_in: u32) void {
    var seed = seed_in;
    for (start..end) |i| {
        const n0: usize = @intCast(eb[i + 1] - eb[i]);
        const depth = @divTrunc(1 + pulses[i], @as(i32, @intCast(n0 << @intCast(lm))));
        const thresh = 0.5 * exp2(-0.125 * @as(f32, @floatFromInt(depth)));
        const sqrt_1 = 1.0 / @sqrt(@as(f32, @floatFromInt(n0 << @intCast(lm))));
        for (0..c_count) |c| {
            var p1 = prev1[c * nb_ebands + i];
            var p2 = prev2[c * nb_ebands + i];
            if (c_count == 1) {
                p1 = @max(p1, prev1[nb_ebands + i]);
                p2 = @max(p2, prev2[nb_ebands + i]);
            }
            const ediff = @max(0, log_e[c * nb_ebands + i] - @min(p1, p2));
            var r = 2.0 * exp2(-ediff);
            if (lm == 3) r *= 1.41421356;
            r = @min(thresh, r);
            r *= sqrt_1;
            const x = x_all[c * size + (@as(usize, @intCast(eb[i])) << @intCast(lm)) ..];
            var renorm = false;
            for (0..@as(usize, 1) << @intCast(lm)) |k| {
                if (collapse[i * c_count + c] & (@as(u32, 1) << @intCast(k)) == 0) {
                    for (0..n0) |j| {
                        seed = lcgRand(seed);
                        x[(j << @intCast(lm)) + k] = if (seed & 0x8000 != 0) r else -r;
                    }
                    renorm = true;
                }
            }
            if (renorm) renormalise(x[0 .. n0 << @intCast(lm)], 1.0);
        }
    }
}

fn denormalise(x: []const f32, freq: []f32, band_e: []const f32, end: usize, m: usize) void {
    @memset(freq, 0);
    for (0..end) |i| {
        const g = band_e[i];
        const lo = m * @as(usize, @intCast(eb[i]));
        const hi = m * @as(usize, @intCast(eb[i + 1]));
        for (lo..hi) |j| freq[j] = x[j] * g;
    }
}

// --- The inverse MDCT (`mdct.c`'s `clt_mdct_backward`) and its FFT. ---

const Cpx = struct { r: f32, i: f32 };

const fft_n = 480;
/// e^(i 2π k / 480): the inverse FFT's twiddles for every size it takes (480, 240, 120, 60).
const twiddles: [fft_n]Cpx = blk: {
    @setEvalBranchQuota(100_000);
    var tw: [fft_n]Cpx = undefined;
    for (0..fft_n) |k| {
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / fft_n;
        tw[k] = .{ .r = @floatCast(@cos(a)), .i = @floatCast(@sin(a)) };
    }
    break :blk tw;
};
/// cos(2π i / 1920) for i in 0..480: the MDCT's rotations, as `clt_mdct_init` makes them.
const trig: [481]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var tr: [481]f32 = undefined;
    for (0..481) |i| tr[i] = @floatCast(@cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 1920.0));
    break :blk tr;
};

/// An inverse DFT without scaling, out[k] = Σ in[j]·e^(i2πjk/n), by mixed-radix decimation in time.
fn ifft(out: []Cpx, in: []const Cpx, n: usize, stride: usize) void {
    if (n == 1) {
        out[0] = in[0];
        return;
    }
    const p: usize = if (n % 4 == 0) 4 else if (n % 2 == 0) 2 else if (n % 3 == 0) 3 else 5;
    const m = n / p;
    for (0..p) |q| ifft(out[q * m ..][0..m], in[q * stride ..], m, stride * p);
    const step = fft_n / n;
    var tmp: [5]Cpx = undefined;
    for (0..m) |k| {
        for (0..p) |q| {
            const w = twiddles[(q * k * step) % fft_n];
            const v = out[q * m + k];
            tmp[q] = .{ .r = v.r * w.r - v.i * w.i, .i = v.r * w.i + v.i * w.r };
        }
        for (0..p) |r| {
            var acc: Cpx = .{ .r = 0, .i = 0 };
            for (0..p) |q| {
                const w = twiddles[(q * r * (fft_n / p)) % fft_n];
                acc.r += tmp[q].r * w.r - tmp[q].i * w.i;
                acc.i += tmp[q].r * w.i + tmp[q].i * w.r;
            }
            out[k + r * m] = acc;
        }
    }
}

/// `clt_mdct_backward`: `in` read every `stride`th value, the result added (overlap) and written into `out`
/// from `base`, which may start before the output's first sample by (N/2 - overlap)/2.
fn mdctBackward(in: []const f32, out: []f32, base: usize, shift: u2, stride: usize) void {
    const n: usize = @as(usize, 1920) >> shift;
    const n2 = n >> 1;
    const n4 = n >> 2;
    const sine: f32 = 2.0 * 3.141592653 * 0.125 / @as(f32, @floatFromInt(n));
    var f2: [max_frame]Cpx = undefined;
    var f: [max_frame]Cpx = undefined;
    const sh: u5 = shift;
    for (0..n4) |i| {
        const xp1 = in[2 * i * stride];
        const xp2 = in[stride * (n2 - 1) - 2 * i * stride];
        const ta = trig[i << sh];
        const tb = trig[(n4 - i) << sh];
        const yr = -xp2 * ta + xp1 * tb;
        const yi = -xp2 * tb - xp1 * ta;
        f2[i] = .{ .r = yr - yi * sine, .i = yi + yr * sine };
    }
    ifft(f[0..n4], f2[0..n4], n4, 1);
    for (0..n4) |i| {
        const re = f[i].r;
        const im = f[i].i;
        const ta = trig[i << sh];
        const tb = trig[(n4 - i) << sh];
        const yr = re * ta - im * tb;
        const yi = im * ta + re * tb;
        f[i] = .{ .r = yr - yi * sine, .i = yi + yr * sine };
    }
    // Reordered as the reference's real array: f2[2i] = -f[2i], f2[2i+1] = f[N2-1-2i] over f's reals.
    const fr: [*]const f32 = @ptrCast(&f);
    var y: [max_frame]f32 = undefined;
    for (0..n4) |i| {
        y[2 * i] = -fr[2 * i];
        y[2 * i + 1] = fr[n2 - 1 - 2 * i];
    }
    // The reference's `out -= (N2 - overlap) >> 1`: for a long block the first writes land before `base`
    // (never before the buffer's start, as compute_inv_mdcts lays it out).
    const o: isize = @as(isize, @intCast(base)) - @as(isize, @intCast((n2 - overlap) >> 1));
    const win = &t.window120;
    const h = overlap / 2;
    for (0..n4 - h) |i| out[outAt(o, n2 - 1 - i)] = y[n4 - 1 - i];
    for (n4 - h..n4) |i| {
        const x1 = y[n4 - 1 - i];
        const k = i - (n4 - h);
        out[outAt(o, n4 - h + k)] += -win[k] * x1;
        out[outAt(o, n2 - 1 - i)] += win[overlap - 1 - k] * x1;
    }
    for (0..n4 - h) |i| out[outAt(o, n2 + i)] = y[n4 + i];
    for (n4 - h..n4) |i| {
        const x2 = y[n4 + i];
        const k = i - (n4 - h);
        out[outAt(o, n - 1 - (n4 - h) - k)] = win[k] * x2;
        out[outAt(o, n2 + i)] = win[overlap - 1 - k] * x2;
    }
}

fn outAt(o: isize, k: usize) usize {
    return @intCast(o + @as(isize, @intCast(k)));
}

fn combFilter(buf: []f32, at: usize, t0: usize, t1: usize, n: usize, g0: f32, g1: f32, tap0: usize, tap1: usize, ov: usize) void {
    const gains = [3][3]f32{
        .{ 0.3066406250, 0.2170410156, 0.1296386719 },
        .{ 0.4638671875, 0.2680664062, 0 },
        .{ 0.7998046875, 0.1000976562, 0 },
    };
    const g00 = g0 * gains[tap0][0];
    const g01 = g0 * gains[tap0][1];
    const g02 = g0 * gains[tap0][2];
    const g10 = g1 * gains[tap1][0];
    const g11 = g1 * gains[tap1][1];
    const g12 = g1 * gains[tap1][2];
    for (0..n) |i| {
        const k = at + i;
        const x = buf;
        var v = x[k];
        if (i < ov) {
            const f = t.window120[i] * t.window120[i];
            const a = 1 - f;
            v += a * g00 * x[k - t0] + a * g01 * x[k - t0 - 1] + a * g01 * x[k - t0 + 1] + a * g02 * x[k - t0 - 2] + a * g02 * x[k - t0 + 2];
            v += f * g10 * x[k - t1] + f * g11 * x[k - t1 - 1] + f * g11 * x[k - t1 + 1] + f * g12 * x[k - t1 - 2] + f * g12 * x[k - t1 + 2];
        } else {
            v += g10 * x[k - t1] + g11 * x[k - t1 - 1] + g11 * x[k - t1 + 1] + g12 * x[k - t1 - 2] + g12 * x[k - t1 + 2];
        }
        buf[k] = v;
    }
}

/// The CELT decoder (`CELTDecoder`) at 48 kHz, one or two output channels.
pub const Decoder = struct {
    channels: usize,
    stream_channels: usize,
    /// The bands decoded, `start` < `end`: 0 (17 in a hybrid frame) up to the bandwidth's last (13, 17, 19, 21).
    start: usize = 0,
    end: usize = nb_ebands,
    rng: u32 = 0,
    loss_count: u32 = 0,
    postfilter_period: usize = 0,
    postfilter_period_old: usize = 0,
    postfilter_gain: f32 = 0,
    postfilter_gain_old: f32 = 0,
    postfilter_tapset: usize = 0,
    postfilter_tapset_old: usize = 0,
    preemph_mem: [2]f32 = @splat(0),
    decode_mem: [2][decode_buffer + overlap]f32 = @splat(@splat(0)),
    old_band_e: [2 * nb_ebands]f32 = @splat(0),
    old_log_e: [2 * nb_ebands]f32 = @splat(-28),
    old_log_e2: [2 * nb_ebands]f32 = @splat(-28),
    background_log_e: [2 * nb_ebands]f32 = @splat(0),

    pub fn init(channels: usize) Decoder {
        return .{ .channels = channels, .stream_channels = channels };
    }

    /// `OPUS_RESET_STATE`: everything but the channels and bands back to how `init` left it.
    pub fn reset(d: *Decoder) void {
        const keep = .{ d.channels, d.stream_channels, d.start, d.end };
        d.* = .{ .channels = keep[0], .stream_channels = keep[1], .start = keep[2], .end = keep[3] };
    }

    fn inverseMdcts(d: *Decoder, freq: []const f32, short_blocks: usize, n: usize, lm: usize) void {
        var x: [max_frame + overlap]f32 = undefined;
        for (0..d.channels) |c| {
            const nb = if (short_blocks != 0) short_mdct else n;
            const blocks = if (short_blocks != 0) short_blocks else 1;
            @memset(x[0 .. n + overlap], 0);
            const shift: u2 = @intCast(if (short_blocks != 0) max_lm else max_lm - lm);
            for (0..blocks) |b| mdctBackward(freq[c * n + b ..], &x, nb * b, shift, blocks);
            const mem = &d.decode_mem[c];
            const syn = decode_buffer - n;
            for (0..overlap) |j| mem[syn + j] = x[j] + mem[decode_buffer + j];
            for (overlap..n) |j| mem[syn + j] = x[j];
            for (0..overlap) |j| mem[decode_buffer + j] = x[n + j];
        }
    }

    fn postfilterAndEmphasis(d: *Decoder, out: []f32, n: usize, lm: usize, pitch: usize, gain: f32, tapset: usize) void {
        for (0..d.channels) |c| {
            const mem = &d.decode_mem[c];
            const syn = decode_buffer - n;
            d.postfilter_period = @max(d.postfilter_period, comb_min_period);
            d.postfilter_period_old = @max(d.postfilter_period_old, comb_min_period);
            combFilter(mem, syn, d.postfilter_period_old, d.postfilter_period, short_mdct, d.postfilter_gain_old, d.postfilter_gain, d.postfilter_tapset_old, d.postfilter_tapset, overlap);
            if (lm != 0) combFilter(mem, syn + short_mdct, d.postfilter_period, @max(pitch, comb_min_period), n - short_mdct, d.postfilter_gain, gain, d.postfilter_tapset, tapset, overlap);
        }
        d.postfilter_period_old = d.postfilter_period;
        d.postfilter_gain_old = d.postfilter_gain;
        d.postfilter_tapset_old = d.postfilter_tapset;
        d.postfilter_period = pitch;
        d.postfilter_gain = gain;
        d.postfilter_tapset = tapset;
        if (lm != 0) {
            d.postfilter_period_old = d.postfilter_period;
            d.postfilter_gain_old = d.postfilter_gain;
            d.postfilter_tapset_old = d.postfilter_tapset;
        }
        d.deemphasis(out, n);
    }

    fn deemphasis(d: *Decoder, out: []f32, n: usize) void {
        for (0..d.channels) |c| {
            var m = d.preemph_mem[c];
            const mem = &d.decode_mem[c];
            for (0..n) |j| {
                const tmp = mem[decode_buffer - n + j] + m;
                m = preemph * tmp;
                out[j * d.channels + c] = tmp * (1.0 / 32768.0);
            }
            d.preemph_mem[c] = m;
        }
    }

    fn shiftMemory(d: *Decoder, n: usize) void {
        for (0..d.channels) |c| std.mem.copyForwards(f32, d.decode_mem[c][0 .. decode_buffer - n], d.decode_mem[c][n..decode_buffer]);
    }

    /// `celt_decode_with_ec`: a frame of `n` samples (120, 240, 480 or 960; another is silence) a channel into `out`,
    /// interleaved, from `rd` over the frame's `len` bytes; `rd` null conceals a lost frame.
    pub fn decode(d: *Decoder, rd_in: ?*range.Decoder, n: usize, out: []f32) void {
        const lm: usize = switch (n) {
            120 => 0,
            240 => 1,
            480 => 2,
            960 => 3,
            // Not a CELT frame's length: silence, nothing read.
            else => return @memset(out[0..@min(out.len, n * d.channels)], 0),
        };
        const m: usize = @as(usize, 1) << @intCast(lm);
        const c_count = d.stream_channels;
        const eff_end = @min(d.end, nb_ebands);
        const rd = rd_in orelse return d.decodeLost(n, lm, out);
        // No bands to read: the Opus decoder never asks it (hybrid is super-wide or full band); concealed.
        if (d.end <= d.start) return d.decodeLost(n, lm, out);
        const len: i32 = @intCast(rd.buf.len);
        if (c_count == 1) for (0..nb_ebands) |i| {
            d.old_band_e[i] = @max(d.old_band_e[i], d.old_band_e[nb_ebands + i]);
        };
        var total_bits: i32 = len * 8;
        var tell = rd.tell();
        const silence = if (tell >= total_bits) true else if (tell == 1) rd.bitLogp(15) else false;
        if (silence) {
            tell = len * 8;
            rd.nbits_total += tell - rd.tell();
        }
        var pf_gain: f32 = 0;
        var pf_pitch: usize = 0;
        var pf_tapset: usize = 0;
        if (d.start == 0 and tell + 16 <= total_bits) {
            if (rd.bitLogp(1)) {
                const octave = rd.uint(6);
                pf_pitch = (@as(usize, 16) << @intCast(octave)) + rd.bits(@intCast(4 + octave)) - 1;
                const qg = rd.bits(3);
                if (rd.tell() + 2 <= total_bits) pf_tapset = rd.icdf(&t.tapset_icdf, 2);
                pf_gain = 0.09375 * @as(f32, @floatFromInt(qg + 1));
            }
            tell = rd.tell();
        }
        var transient = false;
        if (lm > 0 and tell + 3 <= total_bits) {
            transient = rd.bitLogp(3);
            tell = rd.tell();
        }
        const short_blocks: usize = if (transient) m else 0;
        const intra = if (tell + 3 <= total_bits) rd.bitLogp(3) else false;
        unquantCoarse(rd, &d.old_band_e, d.start, d.end, intra, c_count, lm);
        var tf_res: [nb_ebands]i32 = @splat(0);
        tfDecode(rd, &tf_res, d.start, d.end, transient, lm);
        tell = rd.tell();
        var spread: Spread = .normal;
        if (tell + 4 <= total_bits) spread = @fromBackingInt(@intCast(rd.icdf(&t.spread_icdf, 5)));
        var cap: [nb_ebands]i32 = undefined;
        for (0..nb_ebands) |i| {
            const nn: i32 = (eb[i + 1] - eb[i]) << @intCast(lm);
            cap[i] = ((@as(i32, t.cache_caps50[nb_ebands * (2 * lm + c_count - 1) + i]) + 64) * @as(i32, @intCast(c_count)) * nn) >> 2;
        }
        var offsets: [nb_ebands]i32 = @splat(0);
        var dynalloc_logp: u5 = 6;
        total_bits <<= bitres;
        var tellf: i32 = @intCast(rd.tellFrac());
        for (d.start..d.end) |i| {
            const width: i32 = @as(i32, @intCast(c_count)) * (eb[i + 1] - eb[i]) << @intCast(lm);
            const quanta = @min(width << bitres, @max(6 << bitres, width));
            var loop_logp = dynalloc_logp;
            var boost: i32 = 0;
            while (tellf + (@as(i32, loop_logp) << bitres) < total_bits and boost < cap[i]) {
                const flag = rd.bitLogp(loop_logp);
                tellf = @intCast(rd.tellFrac());
                if (!flag) break;
                boost += quanta;
                total_bits -= quanta;
                loop_logp = 1;
            }
            offsets[i] = boost;
            if (boost > 0) dynalloc_logp = @max(2, dynalloc_logp - 1);
        }
        const alloc_trim: i32 = if (tellf + (6 << bitres) <= total_bits) @intCast(rd.icdf(&t.trim_icdf, 7)) else 5;
        var bits: i32 = ((len * 8) << bitres) - @as(i32, @intCast(rd.tellFrac())) - 1;
        const anti_collapse_rsv: i32 = if (transient and lm >= 2 and bits >= (@as(i32, @intCast(lm)) + 2) << bitres) 1 << bitres else 0;
        bits -= anti_collapse_rsv;
        const a = computeAllocation(rd, d.start, d.end, &offsets, &cap, alloc_trim, bits, c_count, lm);
        unquantFine(rd, &d.old_band_e, d.start, d.end, &a.fine, c_count);
        var x: [2 * max_frame]f32 = @splat(0);
        var collapse: [2 * nb_ebands]u8 = @splat(0);
        quantAllBands(rd, d.start, d.end, x[0..n], if (c_count == 2) x[n .. 2 * n] else null, &collapse, &a.pulses, transient, spread, a.dual_stereo, a.intensity, &tf_res, len * (8 << bitres) - anti_collapse_rsv, a.balance, lm, a.coded_bands, &d.rng);
        const anti_collapse_on = anti_collapse_rsv > 0 and rd.bits(1) != 0;
        unquantFinalise(rd, &d.old_band_e, d.start, d.end, &a.fine, &a.priority, len * 8 - rd.tell(), c_count);
        if (anti_collapse_on) antiCollapse(&x, &collapse, lm, c_count, n, d.start, d.end, &d.old_band_e, &d.old_log_e, &d.old_log_e2, &a.pulses, d.rng);
        var band_e: [2 * nb_ebands]f32 = undefined;
        log2Amp(&band_e, &d.old_band_e, d.start, d.end, c_count);
        if (silence) {
            @memset(&band_e, 0);
            @memset(&d.old_band_e, -28);
        }
        var freq: [2 * max_frame]f32 = @splat(0);
        for (0..c_count) |c| denormalise(x[c * n ..][0..n], freq[c * n ..][0..n], band_e[c * nb_ebands ..], eff_end, m);
        for (0..c_count) |c| @memset(freq[c * n ..][0 .. m * @as(usize, @intCast(eb[d.start]))], 0);
        d.shiftMemory(n);
        if (d.channels == 2 and c_count == 1) @memcpy(freq[n .. 2 * n], freq[0..n]);
        if (d.channels == 1 and c_count == 2) for (0..n) |i| {
            freq[i] = 0.5 * (freq[i] + freq[n + i]);
        };
        d.inverseMdcts(&freq, short_blocks, n, lm);
        d.postfilterAndEmphasis(out, n, lm, pf_pitch, pf_gain, pf_tapset);
        if (c_count == 1) @memcpy(d.old_band_e[nb_ebands..], d.old_band_e[0..nb_ebands]);
        if (!transient) {
            d.old_log_e2 = d.old_log_e;
            d.old_log_e = d.old_band_e;
            for (&d.background_log_e, d.old_band_e) |*bg, e| bg.* = @min(bg.* + @as(f32, @floatFromInt(m)) * 0.001, e);
        } else {
            for (&d.old_log_e, d.old_band_e) |*l, e| l.* = @min(l.*, e);
        }
        for (0..2) |c| {
            for (0..nb_ebands) |i| if (i < d.start or i >= d.end) {
                d.old_band_e[c * nb_ebands + i] = 0;
                d.old_log_e[c * nb_ebands + i] = -28;
                d.old_log_e2[c * nb_ebands + i] = -28;
            };
        }
        d.rng = rd.rng;
        d.loss_count = 0;
    }

    /// `celt_decode_lost`'s noise: each band's last energy a little lower, filled with noise.
    fn decodeLost(d: *Decoder, n: usize, lm: usize, out: []f32) void {
        const c_count = d.channels;
        // A transition conceals in the old mode with the new packet's bandwidth: a hybrid start (17) past a
        // narrowband end (13). The reference's loops then run none; held so.
        const end = @max(d.end, d.start);
        const eff_end = @min(end, nb_ebands);
        var band_e: [2 * nb_ebands]f32 = undefined;
        if (d.loss_count >= 5) {
            log2Amp(&band_e, &d.background_log_e, d.start, end, c_count);
        } else {
            const decay: f32 = if (d.loss_count == 0) 1.5 else 0.5;
            for (0..c_count) |c| for (d.start..end) |i| {
                d.old_band_e[c * nb_ebands + i] -= decay;
            };
            log2Amp(&band_e, &d.old_band_e, d.start, end, c_count);
        }
        var x: [2 * max_frame]f32 = @splat(0);
        var seed = d.rng;
        for (0..c_count) |c| for (d.start..nb_ebands) |i| {
            const off = c * n + (@as(usize, @intCast(eb[i])) << @intCast(lm));
            const blen = @as(usize, @intCast(eb[i + 1] - eb[i])) << @intCast(lm);
            for (x[off..][0..blen]) |*v| {
                seed = lcgRand(seed);
                v.* = @floatFromInt(@as(i32, @bitCast(seed)) >> 20);
            }
            renormalise(x[off..][0..blen], 1.0);
        };
        d.rng = seed;
        const m: usize = @as(usize, 1) << @intCast(lm);
        var freq: [2 * max_frame]f32 = @splat(0);
        for (0..c_count) |c| {
            denormalise(x[c * n ..][0..n], freq[c * n ..][0..n], band_e[c * nb_ebands ..], eff_end, m);
            @memset(freq[c * n ..][0 .. m * @as(usize, @intCast(eb[d.start]))], 0);
        }
        d.shiftMemory(n);
        d.inverseMdcts(&freq, 0, n, lm);
        d.deemphasis(out, n);
        d.loss_count += 1;
    }
};

const testing = std.testing;

test "#990: CELT's exact integer helpers: bit-exact cos and log2tan, isqrt32" {
    // At π/4 (its domain is 1 to 16383: 0 and 16384 the caller takes apart), 32768 cos(π/4) = 23170.5.
    try testing.expectEqual(@as(i32, 23171), bitexactCos(8192));
    try testing.expectEqual(@as(u32, 0), isqrt32(0));
    for ([_]u32{ 1, 2, 3, 4, 15, 16, 17, 99, 100, 65535, 1 << 30, std.math.maxInt(u32) }) |v| {
        const g = isqrt32(v);
        try testing.expect(@as(u64, g) * g <= v and (@as(u64, g) + 1) * (g + 1) > v);
    }
    try testing.expectEqual(@as(i32, 0), bitexactLog2tan(16384, 16384));
}

test "#990: CELT's inverse FFT is the inverse DFT, unscaled, at every size it takes" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for ([_]usize{ 60, 120, 240, 480 }) |n| {
        var in: [fft_n]Cpx = undefined;
        for (in[0..n]) |*v| v.* = .{ .r = r.float(f32) - 0.5, .i = r.float(f32) - 0.5 };
        var out: [fft_n]Cpx = undefined;
        ifft(out[0..n], in[0..n], n, 1);
        for (0..n) |k| {
            var acc_r: f64 = 0;
            var acc_i: f64 = 0;
            for (0..n) |j| {
                const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(j * k)) / @as(f64, @floatFromInt(n));
                acc_r += in[j].r * @cos(a) - in[j].i * @sin(a);
                acc_i += in[j].r * @sin(a) + in[j].i * @cos(a);
            }
            try testing.expectApproxEqAbs(acc_r, out[k].r, 1e-3);
            try testing.expectApproxEqAbs(acc_i, out[k].i, 1e-3);
        }
    }
}

const packet = @import("packet.zig");
const ogg = @import("../ogg.zig");

/// The band CELT stops at for a packet's bandwidth (`opus_decoder.c`'s end bands).
fn endBand(bw: packet.Bandwidth) usize {
    return switch (bw) {
        .narrow => 13,
        .medium, .wide => 17,
        .super_wide => 19,
        .full => 21,
    };
}

/// Decodes an Ogg Opus file of CELT packets and compares it with libopus's float decode at 48 kHz: its error
/// against the signal, in dB, and the largest sample error.
fn celtFixture(comptime name: []const u8, channels: usize) !struct { snr: f64, max: f32 } {
    const gpa = testing.allocator;
    var demuxed = try ogg.parse(gpa, @embedFile("../testdata/opus/" ++ name ++ ".opus"), .{});
    defer demuxed.deinit();
    const want = std.mem.bytesAsSlice(f32, @embedFile("../testdata/opus/" ++ name ++ ".48000.f32"));
    var got: std.ArrayList(f32) = .empty;
    defer got.deinit(gpa);
    var d = Decoder.init(channels);
    for (demuxed.packets) |p| {
        const pk = try packet.parse(p.data);
        try testing.expectEqual(packet.Mode.celt, pk.toc.mode());
        d.stream_channels = if (pk.toc.stereo) 2 else 1;
        d.end = endBand(pk.toc.bandwidth());
        const n = pk.toc.frameSamples();
        for (pk.slice()) |frame| {
            var rd = range.Decoder.init(frame);
            var out: [2 * max_frame]f32 = undefined;
            d.decode(&rd, n, out[0 .. n * channels]);
            try got.appendSlice(gpa, out[0 .. n * channels]);
        }
    }
    try testing.expectEqual(want.len, got.items.len);
    var signal: f64 = 0;
    var noise: f64 = 0;
    var max: f32 = 0;
    for (want, got.items) |w, g| {
        signal += @as(f64, w) * w;
        noise += @as(f64, w - g) * (w - g);
        max = @max(max, @abs(w - g));
    }
    return .{ .snr = 10 * std.math.log10(signal / @max(noise, 1e-30)), .max = max };
}

test "#990: CELT is libopus's float decode to within rounding, every frame length, bandwidth and channel count" {
    inline for (.{ .{ "celt_fb20", 1 }, .{ "celt_st10", 2 }, .{ "celt_fb5", 1 }, .{ "celt_st2_5", 2 }, .{ "celt_wb20", 1 }, .{ "celt_swb20", 2 } }) |f| {
        const r = try celtFixture(f[0], f[1]);
        // 99 to 110 dB, at most 2.7e-6 a sample: float rounding.
        try testing.expect(r.snr > 90);
        try testing.expect(r.max < 1e-4);
    }
}

test "#990: CELT never panics on hostile frames: random bytes and flipped fixtures, lengths, bands, channels, losses" {
    var prng: std.Random.DefaultPrng = .init(990);
    const r = prng.random();
    const fixture = @embedFile("../testdata/opus/celt_st10.opus");
    var out: [2 * max_frame]f32 = undefined;
    var buf: [packet.max_frame_bytes]u8 = undefined;
    for ([_]usize{ 1, 2 }) |channels| {
        var d = Decoder.init(channels);
        for (0..10_000) |_| {
            const len = r.uintLessThan(usize, if (r.boolean()) 64 else packet.max_frame_bytes);
            if (r.boolean()) {
                r.bytes(buf[0..len]);
            } else {
                const at = r.uintLessThan(usize, fixture.len - len);
                @memcpy(buf[0..len], fixture[at..][0..len]);
                for (0..r.uintLessThan(usize, 4)) |_| if (len > 0) {
                    buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
                };
            }
            const n: usize = @as(usize, 120) << r.int(u2);
            d.stream_channels = if (r.boolean()) 2 else 1;
            d.end = ([4]usize{ 13, 17, 19, 21 })[r.int(u2)];
            // Hybrid frames start at band 17 and are super-wide or full band: never past their end.
            d.start = if (d.end > 17 and r.uintLessThan(u8, 4) == 0) 17 else 0;
            var rd = range.Decoder.init(buf[0..len]);
            d.decode(if (r.uintLessThan(u8, 8) == 0) null else &rd, n, out[0 .. n * channels]);
            for (out[0 .. n * channels]) |v| try testing.expect(std.math.isFinite(v));
        }
    }
}
