// SPDX-License-Identifier: MIT

//! HEVC's NAL unit types (Rec. ITU-T H.265 Table 7-1) and slice segment
//! headers (§7.3.6.1, semantics §7.4.7.1): the slice type, the picture
//! order count's LSBs, the short-term reference picture set (the SPS's or
//! the header's own) and long-term pictures, SAO and deblocking switches,
//! reference counts, list modifications, the weight tables (§7.3.6.3,
//! 7-56), merge candidates, QP and its chroma offsets, entry points.
//!
//! Untrusted input: every value checked against its range; a header whose
//! sets aren't there or whose fields don't fit them `Malformed`.

const std = @import("std");
const params = @import("params.zig");

const Reader = params.Reader;
const Error = params.Error;

pub const Nal = enum(u6) {
    trail_n = 0,
    trail_r = 1,
    tsa_n = 2,
    tsa_r = 3,
    stsa_n = 4,
    stsa_r = 5,
    radl_n = 6,
    radl_r = 7,
    rasl_n = 8,
    rasl_r = 9,
    bla_w_lp = 16,
    bla_w_radl = 17,
    bla_n_lp = 18,
    idr_w_radl = 19,
    idr_n_lp = 20,
    cra = 21,
    vps = 32,
    sps = 33,
    pps = 34,
    aud = 35,
    eos = 36,
    eob = 37,
    _,

    pub fn isIrap(n: Nal) bool {
        const v = @backingInt(n);
        return v >= 16 and v <= 23;
    }
    pub fn isIdr(n: Nal) bool {
        return n == .idr_w_radl or n == .idr_n_lp;
    }
    pub fn isBla(n: Nal) bool {
        return n == .bla_w_lp or n == .bla_w_radl or n == .bla_n_lp;
    }
    pub fn isRasl(n: Nal) bool {
        return n == .rasl_n or n == .rasl_r;
    }
    /// A sub-layer non-reference picture (Table 7-1's _N types below 16).
    pub fn isSubLayerNonRef(n: Nal) bool {
        const v = @backingInt(n);
        return v <= 14 and v % 2 == 0;
    }
};

pub const Type = enum(u2) { b = 0, p = 1, i = 2 };

/// A list's weights for one reference (7-56 and the chroma ones after it): `w` and `o`, luma then Cb, Cr;
/// offsets already shifted to the bit depth (WpOffsetBdShift).
pub const Weight = struct {
    w: [3]i32 = .{ 0, 0, 0 },
    o: [3]i32 = .{ 0, 0, 0 },
    /// luma_weight_flag, chroma_weight_flag: weighted at all.
    on: [2]bool = .{ false, false },
};

pub const max_refs = 16;

pub const Header = struct {
    first_in_pic: bool,
    no_output_of_prior_pics: bool = false,
    pps_id: u8,
    dependent: bool = false,
    address: u32 = 0,
    type: Type = .i,
    pic_output: bool = true,
    poc_lsb: u32 = 0,
    /// The short-term set used: the SPS's or the header's own.
    rps: params.Rps = .{},
    /// Bits the header's own set took (st_rps bits, for nothing but parsing).
    lt_count: u8 = 0,
    lt_poc: [32]u32 = undefined,
    lt_used: [32]bool = undefined,
    lt_msb_present: [32]bool = undefined,
    lt_msb_cycle: [32]u32 = undefined,
    temporal_mvp: bool = false,
    sao_luma: bool = false,
    sao_chroma: bool = false,
    num_ref_idx: [2]u8 = .{ 0, 0 },
    list_entry: [2][max_refs]u8 = @splat(@splat(0)),
    list_modified: [2]bool = .{ false, false },
    mvd_l1_zero: bool = false,
    cabac_init: bool = false,
    collocated_from_l0: bool = true,
    collocated_ref_idx: u8 = 0,
    luma_log2_denom: u3 = 0,
    chroma_log2_denom: u3 = 0,
    weights: [2][max_refs]Weight = @splat(@splat(.{})),
    weighted: bool = false,
    max_merge: u3 = 5,
    qp: i8 = 26,
    cb_qp_offset: i8 = 0,
    cr_qp_offset: i8 = 0,
    deblocking_disabled: bool = false,
    beta_offset: i8 = 0,
    tc_offset: i8 = 0,
    loop_filter_across_slices: bool = false,
    entry_points: u32 = 0,
    /// Where the slice data starts, in bits of the RBSP.
    data_at: usize = 0,

    /// NumPicTotalCurr (7-55): the pictures the slice may reference.
    pub fn picsTotalCurr(h: *const Header) usize {
        var n: usize = 0;
        for (0..h.rps.count()) |i| n += @intFromBool(h.rps.used[i]);
        for (0..h.lt_count) |i| n += @intFromBool(h.lt_used[i]);
        return n;
    }
};

fn ceilLog2(v: usize) u6 {
    if (v <= 1) return 0;
    return @intCast(std.math.log2_int_ceil(usize, v));
}

/// The PPS a slice names: its first ue(v) after the flags.
pub fn ppsId(rbsp: []const u8, nal: Nal) Error!u8 {
    var r: Reader = .{ .b = rbsp };
    _ = try r.flag();
    if (nal.isIrap()) _ = try r.flag();
    return @intCast(try r.ueMax(63));
}

/// slice_segment_header (§7.3.6.1). `prev`: the slice segment before it in the picture (a dependent one
/// takes its fields).
pub fn parse(rbsp: []const u8, nal: Nal, sps: *const params.Sps, pps: *const params.Pps, prev: ?*const Header) Error!Header {
    var r: Reader = .{ .b = rbsp };
    var h: Header = .{ .first_in_pic = try r.flag(), .pps_id = 0 };
    if (nal.isIrap()) h.no_output_of_prior_pics = try r.flag();
    h.pps_id = @intCast(try r.ueMax(63));
    const ctbs = @as(usize, sps.widthCtbs()) * sps.heightCtbs();
    if (!h.first_in_pic) {
        if (pps.dependent_slices) h.dependent = try r.flag();
        h.address = try r.u(ceilLog2(ctbs));
        if (h.address >= ctbs) return error.Malformed;
    }
    if (h.dependent) {
        const p = prev orelse return error.Malformed;
        const address = h.address;
        const first = h.first_in_pic;
        h = p.*;
        h.dependent = true;
        h.address = address;
        h.first_in_pic = first;
    } else {
        try r.skip(pps.extra_slice_header_bits);
        h.type = switch (try r.ueMax(2)) {
            0 => .b,
            1 => .p,
            else => .i,
        };
        if (pps.output_flag_present) h.pic_output = try r.flag();
        if (!nal.isIdr()) {
            h.poc_lsb = try r.u(sps.log2_max_poc_lsb);
            if (!try r.flag()) {
                h.rps = try params.readRps(&r, sps.rps_count, sps.rps[0..sps.rps_count], true);
            } else {
                if (sps.rps_count == 0) return error.Malformed;
                const idx = if (sps.rps_count > 1) try r.u(ceilLog2(sps.rps_count)) else 0;
                if (idx >= sps.rps_count) return error.Malformed;
                h.rps = sps.rps[idx];
            }
            if (sps.long_term_present) {
                var from_sps: u32 = 0;
                if (sps.lt_count > 0) from_sps = try r.ueMax(sps.lt_count);
                const pics = try r.ueMax(32);
                if (from_sps + pics > 32 or h.rps.count() + from_sps + pics > params.max_dpb) return error.Malformed;
                h.lt_count = @intCast(from_sps + pics);
                for (0..h.lt_count) |i| {
                    if (i < from_sps) {
                        const k = if (sps.lt_count > 1) try r.u(ceilLog2(sps.lt_count)) else 0;
                        if (k >= sps.lt_count) return error.Malformed;
                        h.lt_poc[i] = sps.lt_poc_lsb[k];
                        h.lt_used[i] = sps.lt_used[k];
                    } else {
                        h.lt_poc[i] = try r.u(sps.log2_max_poc_lsb);
                        h.lt_used[i] = try r.flag();
                    }
                    h.lt_msb_present[i] = try r.flag();
                    h.lt_msb_cycle[i] = if (h.lt_msb_present[i]) try r.ueMax(1 << 24) else 0;
                    // 7-52: DeltaPocMsbCycleLt accumulates within each group.
                    if (i != 0 and i != from_sps) h.lt_msb_cycle[i] += h.lt_msb_cycle[i - 1];
                }
            }
            if (sps.temporal_mvp) h.temporal_mvp = try r.flag();
        }
        if (sps.sao) {
            h.sao_luma = try r.flag();
            h.sao_chroma = try r.flag();
        }
        if (h.type != .i) {
            h.num_ref_idx = pps.num_ref_idx_default;
            if (h.type == .p) h.num_ref_idx[1] = 0;
            if (try r.flag()) {
                h.num_ref_idx[0] = @intCast(try r.ueMax(max_refs - 1) + 1);
                if (h.type == .b) h.num_ref_idx[1] = @intCast(try r.ueMax(max_refs - 1) + 1);
            }
            const total = h.picsTotalCurr();
            if (total == 0) return error.Malformed;
            if (pps.lists_modification and total > 1) {
                const n_bits = ceilLog2(total);
                for (0..@as(usize, if (h.type == .b) 2 else 1)) |l| {
                    h.list_modified[l] = try r.flag();
                    if (h.list_modified[l]) for (0..h.num_ref_idx[l]) |i| {
                        const e = try r.u(n_bits);
                        if (e >= total) return error.Malformed;
                        h.list_entry[l][i] = @intCast(e);
                    };
                }
            }
            if (h.type == .b) h.mvd_l1_zero = try r.flag();
            if (pps.cabac_init_present) h.cabac_init = try r.flag();
            if (h.temporal_mvp) {
                if (h.type == .b) h.collocated_from_l0 = try r.flag();
                const list: usize = if (h.collocated_from_l0) 0 else 1;
                if (h.num_ref_idx[list] > 1) h.collocated_ref_idx = @intCast(try r.ueMax(h.num_ref_idx[list] - 1));
            }
            if ((pps.weighted_pred and h.type == .p) or (pps.weighted_bipred and h.type == .b)) {
                try weightTable(&r, &h, sps.bit_depth);
                h.weighted = true;
            }
            h.max_merge = @intCast(5 - try r.ueMax(4));
        }
        const qp_bd: i32 = 6 * @as(i32, sps.bit_depth - 8);
        const qp = @as(i32, pps.init_qp) + try r.seRange(-128, 127);
        if (qp < -qp_bd or qp > 51) return error.Malformed;
        h.qp = @intCast(qp);
        if (pps.slice_chroma_qp_offsets) {
            const cb = try r.seRange(-12, 12);
            const cr = try r.seRange(-12, 12);
            if (@abs(cb + pps.cb_qp_offset) > 12 or @abs(cr + pps.cr_qp_offset) > 12) return error.Malformed;
            h.cb_qp_offset = @intCast(cb);
            h.cr_qp_offset = @intCast(cr);
        }
        h.deblocking_disabled = pps.deblocking_disabled;
        h.beta_offset = pps.beta_offset;
        h.tc_offset = pps.tc_offset;
        if (pps.deblocking_override and try r.flag()) {
            h.deblocking_disabled = try r.flag();
            if (!h.deblocking_disabled) {
                h.beta_offset = @intCast(try r.seRange(-6, 6) * 2);
                h.tc_offset = @intCast(try r.seRange(-6, 6) * 2);
            }
        }
        h.loop_filter_across_slices = pps.loop_filter_across_slices;
        if (pps.loop_filter_across_slices and (h.sao_luma or h.sao_chroma or !h.deblocking_disabled)) h.loop_filter_across_slices = try r.flag();
    }
    h.entry_points = 0;
    if (pps.tiles or pps.wavefronts) {
        h.entry_points = try r.ueMax(@intCast(@min(ctbs, 1 << 16)));
        if (h.entry_points > 0) {
            const len = try r.ueMax(31) + 1;
            // The offsets themselves aren't needed: the substreams are read in order (end_of_subset_one_bit).
            for (0..h.entry_points) |_| try r.skip(len);
        }
    }
    if (pps.slice_header_extension) {
        const n = try r.ueMax(256);
        try r.skip(n * 8);
    }
    // byte_alignment(): a 1 then zeros.
    if (try r.bit() != 1) return error.Malformed;
    while (!r.aligned()) if (try r.bit() != 0) return error.Malformed;
    h.data_at = r.at;
    return h;
}

/// pred_weight_table (§7.3.6.3, 7-56): the weights and offsets of each reference, both lists.
fn weightTable(r: *Reader, h: *Header, bit_depth: u4) Error!void {
    h.luma_log2_denom = @intCast(try r.ueMax(7));
    const c = @as(i32, h.luma_log2_denom) + try r.seRange(-7, 7);
    if (c < 0 or c > 7) return error.Malformed;
    h.chroma_log2_denom = @intCast(c);
    const shift: u5 = bit_depth - 8;
    const half: i32 = 1 << 7; // wpOffsetHalfRangeC, high_precision_offsets off
    for (0..@as(usize, if (h.type == .b) 2 else 1)) |l| {
        const n = h.num_ref_idx[l];
        for (0..n) |i| h.weights[l][i].on[0] = try r.flag();
        for (0..n) |i| h.weights[l][i].on[1] = try r.flag();
        for (0..n) |i| {
            const w = &h.weights[l][i];
            w.w = .{ @as(i32, 1) << h.luma_log2_denom, @as(i32, 1) << h.chroma_log2_denom, @as(i32, 1) << h.chroma_log2_denom };
            w.o = .{ 0, 0, 0 };
            if (w.on[0]) {
                w.w[0] += try r.seRange(-128, 127);
                w.o[0] = try r.seRange(-128, 127) << shift;
            }
            if (w.on[1]) for (1..3) |j| {
                w.w[j] += try r.seRange(-128, 127);
                const d = try r.seRange(-4 * half, 4 * half - 1);
                const o = std.math.clamp((half - ((half * w.w[j]) >> h.chroma_log2_denom)) + d, -half, half - 1);
                w.o[j] = o << shift;
            };
        }
    }
}
