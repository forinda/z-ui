// SPDX-License-Identifier: MIT

//! HEVC's parameter sets (Rec. ITU-T H.265 (01/2026) §7.3.2.2, §7.3.2.3,
//! semantics §7.4.3): the SPS (sizes, bit depths, coding and transform
//! block sizes, scaling lists, AMP, SAO, PCM, short-term reference picture
//! sets §7.3.7, long-term references, temporal MVP, strong intra
//! smoothing, the VUI's colour) and the PPS (slice options, QP offsets,
//! weighted prediction, tiles, wavefronts, deblocking, scaling lists,
//! parallel merge level). The profile, tier and level are skipped by their
//! size (§7.3.3), the VPS isn't read.
//!
//! Untrusted input: every value checked against its range; sizes past
//! `max_pixels`, a picture that isn't a whole number of minimum coding
//! blocks, ranges an implementation can't size, `Malformed` or `TooLarge`.
// ponytail: Main, Main 10 and Main Still Picture only: 4:2:0 at 8 to 10
// bits (the range extensions' profiles and chroma formats, SCC, multilayer
// and 3D are `Unsupported`).

const std = @import("std");
const bits = @import("../h264/bits.zig");
const scan = @import("scan.zig");

pub const Reader = bits.Reader;
pub const Error = bits.Error;

/// Table 7-5 and 7-6: the default 4×4 list (flat) and 8×8 lists (intra, inter), in up-right diagonal order.
const default8_intra = [64]u8{
    16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 17, 16, 17, 16, 17, 18,
    17, 18, 18, 17, 18, 21, 19, 20, 21, 20, 19, 21, 24, 22, 22, 24,
    24, 22, 22, 24, 25, 25, 27, 30, 27, 25, 25, 29, 31, 35, 35, 31,
    29, 36, 41, 44, 41, 36, 47, 54, 54, 47, 65, 70, 65, 88, 88, 115,
};
const default8_inter = [64]u8{
    16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 17, 17, 17, 17, 17, 18,
    18, 18, 18, 18, 18, 20, 20, 20, 20, 20, 20, 20, 24, 24, 24, 24,
    24, 24, 24, 24, 25, 25, 25, 25, 25, 25, 25, 28, 28, 28, 28, 28,
    28, 33, 33, 33, 33, 33, 41, 41, 41, 41, 54, 54, 54, 71, 71, 91,
};

/// ScalingFactor (7-44 to 7-48) by sizeId (4×4 to 32×32) and matrixId (0..2 intra Y, Cb, Cr; 3..5 inter),
/// raster order (x across), each the factor `m` of 8-310.
pub const Scaling = struct {
    f4: [6][16]u8,
    f8: [6][64]u8,
    f16: [6][256]u8,
    f32: [6][1024]u8,

    /// Every factor 16: scaling lists off.
    pub const flat: Scaling = .{ .f4 = @splat(@splat(16)), .f8 = @splat(@splat(16)), .f16 = @splat(@splat(16)), .f32 = @splat(@splat(16)) };

    /// The factor of position (x, y) of a block of log2 size `log2` for `matrix`.
    pub fn at(s: *const Scaling, log2: u3, matrix: usize, x: usize, y: usize) u8 {
        return switch (log2) {
            2 => s.f4[matrix][y * 4 + x],
            3 => s.f8[matrix][y * 8 + x],
            4 => s.f16[matrix][y * 16 + x],
            else => s.f32[matrix][y * 32 + x],
        };
    }
};

/// The lists as coded (ScalingList, diagonal order) and the DC values, before they're factors.
const Lists = struct {
    l: [4][6][64]u8,
    dc: [2][6]u8,

    fn defaults() Lists {
        var out: Lists = undefined;
        for (0..6) |m| {
            out.l[0][m] = @splat(16);
            for (1..4) |s| out.l[s][m] = if (m < 3) default8_intra else default8_inter;
            out.dc[0][m] = 16;
            out.dc[1][m] = 16;
        }
        return out;
    }

    fn factors(ls: *const Lists) Scaling {
        var s: Scaling = undefined;
        for (0..6) |m| {
            for (scan.s4[0], 0..) |p, i| s.f4[m][@as(usize, p.y) * 4 + p.x] = ls.l[0][m][i];
            for (scan.s8[0], 0..) |p, i| {
                s.f8[m][@as(usize, p.y) * 8 + p.x] = ls.l[1][m][i];
                for (0..2) |j| for (0..2) |k| {
                    s.f16[m][(@as(usize, p.y) * 2 + j) * 16 + @as(usize, p.x) * 2 + k] = ls.l[2][m][i];
                };
                for (0..4) |j| for (0..4) |k| {
                    s.f32[m][(@as(usize, p.y) * 4 + j) * 32 + @as(usize, p.x) * 4 + k] = ls.l[3][m][i];
                };
            }
            s.f16[m][0] = ls.dc[0][m];
            s.f32[m][0] = ls.dc[1][m];
        }
        return s;
    }
};

/// scaling_list_data (§7.3.4, semantics §7.4.5) into factors. 32×32's chroma lists (4:4:4 only) as 16×16's.
fn readScaling(r: *Reader) Error!Scaling {
    var ls = Lists.defaults();
    for (0..4) |size| {
        var m: usize = 0;
        while (m < 6) : (m += if (size == 3) 3 else 1) {
            const coefs: usize = @min(64, @as(usize, 1) << @intCast(4 + (size << 1)));
            if (!try r.flag()) {
                const delta = try r.ueMax(@intCast(if (size == 3) m / 3 else m));
                if (delta == 0) continue; // the default, already there
                const ref = m - delta * @as(usize, if (size == 3) 3 else 1);
                ls.l[size][m] = ls.l[size][ref];
                if (size > 1) ls.dc[size - 2][m] = ls.dc[size - 2][ref];
            } else {
                var next: i32 = 8;
                if (size > 1) {
                    next = try r.seRange(-7, 247) + 8;
                    ls.dc[size - 2][m] = @intCast(next);
                }
                for (0..coefs) |i| {
                    const d = try r.seRange(-128, 127);
                    next = @mod(next + d + 256, 256);
                    // 0 isn't a factor (7.4.5: greater than 0).
                    if (next == 0) return error.Malformed;
                    ls.l[size][m][i] = @intCast(next);
                }
            }
        }
    }
    // 32×32 chroma (matrixId 1, 2, 4, 5) from 16×16's, for ChromaArrayType 3 only: never read at 4:2:0.
    for ([_]usize{ 1, 2, 4, 5 }) |m| {
        ls.l[3][m] = ls.l[2][m];
        ls.dc[1][m] = ls.dc[0][m];
    }
    return ls.factors();
}

/// A short-term reference picture set (§7.4.8): delta POCs before (S0, decreasing) and after (S1,
/// increasing) the picture, and whether the picture itself uses each.
pub const Rps = struct {
    neg: u8 = 0,
    pos: u8 = 0,
    delta: [32]i32 = @splat(0),
    used: [32]bool = @splat(false),

    pub fn count(r: *const Rps) usize {
        return @as(usize, r.neg) + r.pos;
    }
};

pub const max_rps = 64;
/// sps_max_dec_pic_buffering: at most 16 pictures (A.4.2's MaxDpbSize).
pub const max_dpb = 16;

/// st_ref_pic_set( idx ) (§7.3.7): `sets` those before it (in the SPS), `in_slice` for the one a slice
/// header codes (its delta_idx_minus1 read).
pub fn readRps(r: *Reader, idx: usize, sets: []const Rps, in_slice: bool) Error!Rps {
    var out: Rps = .{};
    if (idx != 0 and try r.flag()) {
        // Predicted from another set (7-61, 7-62).
        var delta_idx: usize = 1;
        if (in_slice) delta_idx = try r.ueMax(@intCast(idx - 1)) + 1;
        const ref = &sets[idx - delta_idx];
        const sign = try r.bit();
        const abs: i32 = @intCast(try r.ueMax(1 << 15) + 1);
        const delta_rps: i32 = if (sign == 1) -abs else abs;
        var used: [33]bool = undefined;
        var use: [33]bool = undefined;
        const n = ref.count();
        for (0..n + 1) |j| {
            used[j] = try r.flag();
            use[j] = if (!used[j]) try r.flag() else true;
        }
        // Negative pictures: S1 of the ref in reverse, the delta itself, S0 of the ref.
        var k: usize = 0;
        var i: usize = ref.pos;
        while (i > 0) {
            i -= 1;
            const d = ref.delta[ref.neg + i] + delta_rps;
            if (d < 0 and use[ref.neg + i]) {
                if (k >= 16) return error.Malformed;
                out.delta[k] = d;
                out.used[k] = used[ref.neg + i];
                k += 1;
            }
        }
        if (delta_rps < 0 and use[n]) {
            if (k >= 16) return error.Malformed;
            out.delta[k] = delta_rps;
            out.used[k] = used[n];
            k += 1;
        }
        for (0..ref.neg) |j| {
            const d = ref.delta[j] + delta_rps;
            if (d < 0 and use[j]) {
                if (k >= 16) return error.Malformed;
                out.delta[k] = d;
                out.used[k] = used[j];
                k += 1;
            }
        }
        out.neg = @intCast(k);
        // Positive: S0 of the ref in reverse, the delta, S1 of the ref.
        var p: usize = 0;
        i = ref.neg;
        while (i > 0) {
            i -= 1;
            const d = ref.delta[i] + delta_rps;
            if (d > 0 and use[i]) {
                if (k + p >= 32 or p >= 16) return error.Malformed;
                out.delta[k + p] = d;
                out.used[k + p] = used[i];
                p += 1;
            }
        }
        if (delta_rps > 0 and use[n]) {
            if (k + p >= 32 or p >= 16) return error.Malformed;
            out.delta[k + p] = delta_rps;
            out.used[k + p] = used[n];
            p += 1;
        }
        for (0..ref.pos) |j| {
            const d = ref.delta[ref.neg + j] + delta_rps;
            if (d > 0 and use[ref.neg + j]) {
                if (k + p >= 32 or p >= 16) return error.Malformed;
                out.delta[k + p] = d;
                out.used[k + p] = used[ref.neg + j];
                p += 1;
            }
        }
        out.pos = @intCast(p);
        return out;
    }
    const neg = try r.ueMax(max_dpb);
    const pos = try r.ueMax(max_dpb);
    if (neg + pos > max_dpb) return error.Malformed;
    out.neg = @intCast(neg);
    out.pos = @intCast(pos);
    var poc: i32 = 0;
    for (0..neg) |i| {
        poc -= @intCast(try r.ueMax(1 << 15) + 1);
        out.delta[i] = poc;
        out.used[i] = try r.flag();
    }
    poc = 0;
    for (0..pos) |i| {
        poc += @intCast(try r.ueMax(1 << 15) + 1);
        out.delta[neg + i] = poc;
        out.used[neg + i] = try r.flag();
    }
    return out;
}

/// profile_tier_level (§7.3.3), skipped: its general part is 88 bits and a level byte, each sub-layer's as
/// its flags say. The general profile kept.
fn skipPtl(r: *Reader, sub_layers: u3) Error!u8 {
    try r.skip(3);
    const profile: u8 = @intCast(try r.u(5));
    const compat = try r.u(32);
    try r.skip(4); // progressive, interlaced, non-packed, frame only
    // The format range extensions' constraint flags (7.4.4): max 12, 10, 8 bits, 4:2:2, 4:2:0, mono…
    const constraints = try r.u(9);
    try r.skip(88 - 40 - 4 - 9);
    try r.skip(8);
    var present: [8][2]bool = undefined;
    for (0..sub_layers) |i| {
        present[i][0] = try r.flag();
        present[i][1] = try r.flag();
    }
    if (sub_layers > 0) try r.skip(2 * (8 - @as(usize, sub_layers)));
    for (0..sub_layers) |i| {
        if (present[i][0]) try r.skip(88);
        if (present[i][1]) try r.skip(8);
    }
    // Main (1), Main 10 (2), Main Still Picture (3), or those it says it conforms to.
    if (profile >= 1 and profile <= 3) return profile;
    if (compat & (1 << 30) != 0) return 1;
    if (compat & (1 << 29) != 0) return 2;
    if (compat & (1 << 28) != 0) return 3;
    // A format range extensions profile (4) held to 10 bits and 4:2:0: Main 10's, Main Intra's and Main 10
    // Intra's streams (A.3.5). ponytail: their tools' flags (sps_range_extension) aren't read, as the VUI
    // isn't whole; an encoder of those profiles at 4:2:0 leaves them off.
    if (profile == 4 or compat & (1 << 27) != 0) {
        const max_10bit = constraints & (1 << 7) != 0;
        const max_420 = constraints & (1 << 4) != 0;
        if (max_10bit and max_420) return 2;
    }
    return profile;
}

pub const Sps = struct {
    id: u8 = 0,
    profile: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// conf_win offsets in luma samples (left, right, top, bottom).
    crop: [4]u32 = .{ 0, 0, 0, 0 },
    bit_depth: u4 = 8,
    log2_max_poc_lsb: u5 = 4,
    max_dec_pic_buffering: u8 = 1,
    max_num_reorder: u8 = 0,
    max_latency_increase: u32 = 0,
    log2_min_cb: u3 = 3,
    log2_ctb: u3 = 4,
    log2_min_tb: u3 = 2,
    log2_max_tb: u3 = 5,
    max_th_depth_inter: u3 = 0,
    max_th_depth_intra: u3 = 0,
    scaling_enabled: bool = false,
    scaling: Scaling = .flat,
    amp: bool = false,
    sao: bool = false,
    pcm: bool = false,
    pcm_bits: [2]u4 = .{ 8, 8 },
    log2_min_pcm: u3 = 3,
    log2_max_pcm: u3 = 3,
    pcm_loop_filter_disabled: bool = false,
    rps_count: u8 = 0,
    rps: [max_rps]Rps = undefined,
    long_term_present: bool = false,
    lt_count: u8 = 0,
    lt_poc_lsb: [32]u32 = undefined,
    lt_used: [32]bool = undefined,
    temporal_mvp: bool = false,
    strong_intra_smoothing: bool = false,
    full_range: bool = false,
    matrix: u8 = 2,

    pub fn widthCtbs(s: *const Sps) u32 {
        return (s.width + (@as(u32, 1) << s.log2_ctb) - 1) >> s.log2_ctb;
    }
    pub fn heightCtbs(s: *const Sps) u32 {
        return (s.height + (@as(u32, 1) << s.log2_ctb) - 1) >> s.log2_ctb;
    }
};

/// seq_parameter_set_rbsp (§7.3.2.2.1). `max_pixels`: the largest picture taken.
pub fn parseSps(rbsp: []const u8, max_pixels: u64) Error!Sps {
    var r: Reader = .{ .b = rbsp };
    var s: Sps = .{};
    try r.skip(4); // VPS id
    const sub_layers: u3 = @intCast(try r.u(3));
    if (sub_layers > 6) return error.Malformed;
    try r.skip(1);
    s.profile = try skipPtl(&r, sub_layers);
    if (s.profile < 1 or s.profile > 3) return error.Unsupported;
    s.id = @intCast(try r.ueMax(15));
    if (try r.ueMax(3) != 1) return error.Unsupported; // 4:2:0 only
    s.width = try r.ueMax(1 << 16);
    s.height = try r.ueMax(1 << 16);
    if (s.width == 0 or s.height == 0) return error.Malformed;
    if (@as(u64, s.width) * s.height > max_pixels) return error.TooLarge;
    if (try r.flag()) {
        // Left and right by the width, top and bottom by the height (review of #1110); SubWidthC, SubHeightC 2.
        for (&s.crop, 0..) |*c, k| c.* = try r.ueMax(if (k < 2) s.width else s.height) * 2;
        if (@as(u64, s.crop[0]) + s.crop[1] >= s.width or @as(u64, s.crop[2]) + s.crop[3] >= s.height) return error.Malformed;
    }
    const luma_bits = try r.ueMax(8);
    const chroma_bits = try r.ueMax(8);
    if (luma_bits != chroma_bits or luma_bits > 2) return error.Unsupported;
    s.bit_depth = @intCast(luma_bits + 8);
    s.log2_max_poc_lsb = @intCast(try r.ueMax(12) + 4);
    const ordering_all = try r.flag();
    var i: usize = if (ordering_all) 0 else sub_layers;
    while (i <= sub_layers) : (i += 1) {
        // The highest sub-layer's (the last) are the stream's.
        s.max_dec_pic_buffering = @intCast(try r.ueMax(max_dpb - 1) + 1);
        s.max_num_reorder = @intCast(try r.ueMax(s.max_dec_pic_buffering - 1));
        s.max_latency_increase = try r.ue();
    }
    s.log2_min_cb = @intCast(try r.ueMax(3) + 3);
    const diff_cb = try r.ueMax(3);
    if (s.log2_min_cb + diff_cb > 6) return error.Malformed;
    s.log2_ctb = @intCast(s.log2_min_cb + diff_cb);
    if (s.log2_ctb < 4) return error.Malformed; // Main's CtbLog2SizeY is 4 to 6 (A.3.2)
    s.log2_min_tb = @intCast(try r.ueMax(3) + 2);
    const diff_tb = try r.ueMax(3);
    if (s.log2_min_tb >= s.log2_min_cb or s.log2_min_tb + diff_tb > 5 or s.log2_min_tb + diff_tb > s.log2_ctb) return error.Malformed;
    s.log2_max_tb = @intCast(s.log2_min_tb + diff_tb);
    s.max_th_depth_inter = @intCast(try r.ueMax(s.log2_ctb - s.log2_min_tb));
    s.max_th_depth_intra = @intCast(try r.ueMax(s.log2_ctb - s.log2_min_tb));
    if (s.width % (@as(u32, 1) << s.log2_min_cb) != 0 or s.height % (@as(u32, 1) << s.log2_min_cb) != 0) return error.Malformed;
    s.scaling_enabled = try r.flag();
    if (s.scaling_enabled) {
        s.scaling = if (try r.flag()) try readScaling(&r) else (Lists.defaults()).factors();
    }
    s.amp = try r.flag();
    s.sao = try r.flag();
    s.pcm = try r.flag();
    if (s.pcm) {
        s.pcm_bits = try pcmBits(&r, s.bit_depth);
        s.log2_min_pcm = @intCast(try r.ueMax(2) + 3);
        const d = try r.ueMax(2);
        if (s.log2_min_pcm + d > @min(5, s.log2_ctb) or s.log2_min_pcm < s.log2_min_cb) return error.Malformed;
        s.log2_max_pcm = @intCast(s.log2_min_pcm + d);
        s.pcm_loop_filter_disabled = try r.flag();
    }
    s.rps_count = @intCast(try r.ueMax(max_rps));
    for (0..s.rps_count) |k| s.rps[k] = try readRps(&r, k, s.rps[0..k], false);
    s.long_term_present = try r.flag();
    if (s.long_term_present) {
        s.lt_count = @intCast(try r.ueMax(32));
        for (0..s.lt_count) |k| {
            s.lt_poc_lsb[k] = try r.u(s.log2_max_poc_lsb);
            s.lt_used[k] = try r.flag();
        }
    }
    s.temporal_mvp = try r.flag();
    s.strong_intra_smoothing = try r.flag();
    if (try r.flag()) vui(&r, &s) catch |e| switch (e) {
        error.Malformed => {}, // a VUI cut short: nothing decoded depends on it
        else => return e,
    };
    // ponytail: the extension flags after the VUI unread: Main's are 0 (A.3.2), and reading them needs the
    // whole VUI and its HRD.
    return s;
}

/// pcm_sample_bit_depth_luma_minus1 and its chroma's (7.4.3.2.1): 1 to 16 each, never past the samples'.
fn pcmBits(r: *Reader, bit_depth: u4) Error![2]u4 {
    const l = try r.u(4) + 1;
    const c = try r.u(4) + 1;
    if (l > bit_depth or c > bit_depth) return error.Malformed;
    return .{ @intCast(l), @intCast(c) };
}

test "security review of #977: PCM's bit depths of 16, past the samples', refused before they're narrowed" {
    var r: Reader = .{ .b = &.{0xff} };
    try std.testing.expectError(error.Malformed, pcmBits(&r, 10));
    r = .{ .b = &.{0x77} };
    try std.testing.expectEqual([2]u4{ 8, 8 }, try pcmBits(&r, 8));
}

/// The VUI (Annex E.2.1) as far as the colour description: its range and matrix.
fn vui(r: *Reader, s: *Sps) Error!void {
    if (try r.flag()) {
        if (try r.u(8) == 255) try r.skip(32);
    }
    if (try r.flag()) try r.skip(1);
    if (try r.flag()) {
        try r.skip(3);
        s.full_range = try r.flag();
        if (try r.flag()) {
            try r.skip(16);
            s.matrix = @intCast(try r.u(8));
        }
    }
}

pub const Pps = struct {
    id: u8 = 0,
    sps_id: u8 = 0,
    dependent_slices: bool = false,
    output_flag_present: bool = false,
    extra_slice_header_bits: u3 = 0,
    sign_hiding: bool = false,
    cabac_init_present: bool = false,
    num_ref_idx_default: [2]u8 = .{ 1, 1 },
    init_qp: i8 = 26,
    constrained_intra_pred: bool = false,
    transform_skip: bool = false,
    cu_qp_delta: bool = false,
    diff_cu_qp_delta_depth: u3 = 0,
    cb_qp_offset: i8 = 0,
    cr_qp_offset: i8 = 0,
    slice_chroma_qp_offsets: bool = false,
    weighted_pred: bool = false,
    weighted_bipred: bool = false,
    transquant_bypass: bool = false,
    tiles: bool = false,
    wavefronts: bool = false,
    /// Tile column and row boundaries in CTBs: `cols + 1` and `rows + 1` entries, 0 first.
    tile_cols: u8 = 1,
    tile_rows: u8 = 1,
    col_bd: [max_tiles + 1]u16 = undefined,
    row_bd: [max_tiles + 1]u16 = undefined,
    loop_filter_across_tiles: bool = true,
    loop_filter_across_slices: bool = false,
    deblocking_override: bool = false,
    deblocking_disabled: bool = false,
    beta_offset: i8 = 0,
    tc_offset: i8 = 0,
    scaling: ?Scaling = null,
    lists_modification: bool = false,
    log2_parallel_merge: u3 = 2,
    slice_header_extension: bool = false,
};

pub const max_tiles = 20;

/// pic_parameter_set_rbsp (§7.3.2.3.1), with its SPS (already parsed) for the ranges and tiles.
pub fn parsePps(rbsp: []const u8, spss: *const [16]?Sps) Error!Pps {
    var r: Reader = .{ .b = rbsp };
    var p: Pps = .{};
    p.id = @intCast(try r.ueMax(63));
    p.sps_id = @intCast(try r.ueMax(15));
    if (spss[p.sps_id] == null) return error.Malformed;
    const sps = &spss[p.sps_id].?;
    p.dependent_slices = try r.flag();
    p.output_flag_present = try r.flag();
    p.extra_slice_header_bits = @intCast(try r.u(3));
    p.sign_hiding = try r.flag();
    p.cabac_init_present = try r.flag();
    p.num_ref_idx_default[0] = @intCast(try r.ueMax(14) + 1);
    p.num_ref_idx_default[1] = @intCast(try r.ueMax(14) + 1);
    const range: i32 = 26 + 6 * @as(i32, sps.bit_depth - 8);
    p.init_qp = @intCast(try r.seRange(-range, 25) + 26);
    p.constrained_intra_pred = try r.flag();
    p.transform_skip = try r.flag();
    p.cu_qp_delta = try r.flag();
    if (p.cu_qp_delta) p.diff_cu_qp_delta_depth = @intCast(try r.ueMax(sps.log2_ctb - sps.log2_min_cb));
    p.cb_qp_offset = @intCast(try r.seRange(-12, 12));
    p.cr_qp_offset = @intCast(try r.seRange(-12, 12));
    p.slice_chroma_qp_offsets = try r.flag();
    p.weighted_pred = try r.flag();
    p.weighted_bipred = try r.flag();
    p.transquant_bypass = try r.flag();
    p.tiles = try r.flag();
    p.wavefronts = try r.flag();
    const wc = sps.widthCtbs();
    const hc = sps.heightCtbs();
    if (p.tiles) {
        const cols = try r.ueMax(max_tiles - 1) + 1;
        const rows = try r.ueMax(max_tiles - 1) + 1;
        if (cols > wc or rows > hc) return error.Malformed;
        p.tile_cols = @intCast(cols);
        p.tile_rows = @intCast(rows);
        if (try r.flag()) {
            // 6-3, 6-4: uniform spacing.
            for (0..cols + 1) |k| p.col_bd[k] = @intCast((k * wc) / cols);
            for (0..rows + 1) |k| p.row_bd[k] = @intCast((k * hc) / rows);
        } else {
            p.col_bd[0] = 0;
            for (0..cols - 1) |k| {
                const w = try r.ueMax(wc) + 1;
                if (p.col_bd[k] + w >= wc) return error.Malformed;
                p.col_bd[k + 1] = @intCast(p.col_bd[k] + w);
            }
            p.col_bd[cols] = @intCast(wc);
            p.row_bd[0] = 0;
            for (0..rows - 1) |k| {
                const h = try r.ueMax(hc) + 1;
                if (p.row_bd[k] + h >= hc) return error.Malformed;
                p.row_bd[k + 1] = @intCast(p.row_bd[k] + h);
            }
            p.row_bd[rows] = @intCast(hc);
        }
        p.loop_filter_across_tiles = try r.flag();
    } else {
        p.col_bd[0] = 0;
        p.col_bd[1] = @intCast(wc);
        p.row_bd[0] = 0;
        p.row_bd[1] = @intCast(hc);
    }
    p.loop_filter_across_slices = try r.flag();
    if (try r.flag()) {
        p.deblocking_override = try r.flag();
        p.deblocking_disabled = try r.flag();
        if (!p.deblocking_disabled) {
            p.beta_offset = @intCast(try r.seRange(-6, 6) * 2);
            p.tc_offset = @intCast(try r.seRange(-6, 6) * 2);
        }
    }
    if (try r.flag()) p.scaling = try readScaling(&r);
    p.lists_modification = try r.flag();
    p.log2_parallel_merge = @intCast(try r.ueMax(sps.log2_ctb - 2) + 2);
    p.slice_header_extension = try r.flag();
    if (try r.flag()) {
        // Any extension set: the range extensions' or another profile's tools.
        if (try r.u(8) != 0) return error.Unsupported;
    }
    return p;
}

test "#977: an RPS predicted from another: the one before shifted by a delta, the pictures it drops left out" {
    // Set 0: two before (-1, -3), one after (+2), all used. Set 1 predicted from it with delta_rps -1, every
    // entry used: -2, -4, +1, and the delta itself -1.
    const s0: Rps = .{ .neg = 2, .pos = 1, .delta = .{ -1, -3, 2 } ++ @as([29]i32, @splat(0)), .used = .{ true, true, true } ++ @as([29]bool, @splat(false)) };
    // inter_ref_pic_set_prediction_flag 1, delta_rps_sign 1, abs_delta_rps_minus1 0 ("1"), then four
    // used_by_curr_pic_flag 1: bits 1 1 1 1111 then the stop bit.
    var r: Reader = .{ .b = &.{ 0b1111_1110, 0 } };
    const s1 = try readRps(&r, 1, &.{s0}, false);
    try std.testing.expectEqual(@as(u8, 3), s1.neg);
    try std.testing.expectEqual(@as(u8, 1), s1.pos);
    try std.testing.expectEqualSlices(i32, &.{ -1, -2, -4, 1 }, s1.delta[0..4]);
}
