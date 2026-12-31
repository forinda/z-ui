// SPDX-License-Identifier: MIT

//! H.264's slice header (Rec. ITU-T H.264 §7.3.3, §7.4.3) of a frame
//! (frame_mbs_only): its picture's numbering and order count, the
//! reference list modifications (§7.3.3.1), the weighted prediction table
//! (§7.3.3.2), the reference marking (§7.3.3.3), the quantizer and the
//! deblocking filter's controls.
//!
//! Untrusted input: every field held to its range; SP and SI slices
//! (the Extended profile) `Unsupported`.

const std = @import("std");
const bits = @import("bits.zig");
const params = @import("params.zig");

const Error = bits.Error;
const Reader = bits.Reader;

pub const Type = enum(u3) { p = 0, b = 1, i = 2 };

/// One modification_of_pic_nums_idc and its value.
pub const Modification = struct { idc: u2, value: u32 };

/// One memory_management_control_operation (§7.4.3.3).
pub const Mmco = struct { op: u3, a: u32 = 0, b: u32 = 0 };

/// A list entry's explicit weights (§7.4.3.2): luma, then Cb and Cr; weight and offset.
pub const Weight = struct { w: [3]i16, o: [3]i16, luma: bool = false, chroma: bool = false };

pub const max_mods = 33;
pub const max_mmcos = 66;

pub const Header = struct {
    first_mb: u32,
    type: Type,
    pps_id: u8,
    frame_num: u32,
    idr: bool,
    nal_ref_idc: u2,
    idr_pic_id: u32 = 0,
    poc_lsb: u32 = 0,
    delta_poc_bottom: i32 = 0,
    delta_poc: [2]i32 = .{ 0, 0 },
    direct_spatial: bool = false,
    num_ref_idx: [2]u8 = .{ 0, 0 },
    mods: [2][max_mods]Modification = undefined,
    mod_count: [2]u8 = .{ 0, 0 },
    weighted: bool = false,
    luma_log2_denom: u3 = 0,
    chroma_log2_denom: u3 = 0,
    weights: [2][32]Weight = undefined,
    no_output_of_prior_pics: bool = false,
    long_term_reference: bool = false,
    adaptive_marking: bool = false,
    mmcos: [max_mmcos]Mmco = undefined,
    mmco_count: u8 = 0,
    cabac_init_idc: u2 = 0,
    qp: i8 = 26,
    disable_deblocking: u2 = 0,
    alpha_offset: i8 = 0,
    beta_offset: i8 = 0,
    /// Where the slice data starts (in bits).
    data_at: usize = 0,
};

fn listMods(r: *Reader, h: *Header, list: usize) Error!void {
    if (!try r.flag()) return;
    while (true) {
        const idc = try r.ueMax(3);
        if (idc == 3) return;
        if (h.mod_count[list] >= max_mods) return error.Malformed;
        const v = try r.ue();
        h.mods[list][h.mod_count[list]] = .{ .idc = @intCast(idc), .value = v };
        h.mod_count[list] += 1;
    }
}

fn weightTable(r: *Reader, h: *Header) Error!void {
    h.weighted = true;
    h.luma_log2_denom = @intCast(try r.ueMax(7));
    h.chroma_log2_denom = @intCast(try r.ueMax(7));
    const lists: usize = if (h.type == .b) 2 else 1;
    for (0..lists) |l| for (0..h.num_ref_idx[l]) |i| {
        const ld: i16 = @as(i16, 1) << h.luma_log2_denom;
        const cd: i16 = @as(i16, 1) << h.chroma_log2_denom;
        var w: Weight = .{ .w = .{ ld, cd, cd }, .o = .{ 0, 0, 0 } };
        if (try r.flag()) {
            w.luma = true;
            w.w[0] = @intCast(try r.seRange(-128, 127));
            w.o[0] = @intCast(try r.seRange(-128, 127));
        }
        if (try r.flag()) {
            w.chroma = true;
            for (1..3) |c| {
                w.w[c] = @intCast(try r.seRange(-128, 127));
                w.o[c] = @intCast(try r.seRange(-128, 127));
            }
        }
        h.weights[l][i] = w;
    };
}

fn marking(r: *Reader, h: *Header) Error!void {
    if (h.idr) {
        h.no_output_of_prior_pics = try r.flag();
        h.long_term_reference = try r.flag();
        return;
    }
    h.adaptive_marking = try r.flag();
    if (!h.adaptive_marking) return;
    while (true) {
        const op = try r.ueMax(6);
        if (op == 0) return;
        if (h.mmco_count >= max_mmcos) return error.Malformed;
        var m: Mmco = .{ .op = @intCast(op) };
        if (op == 1 or op == 3) m.a = try r.ue();
        if (op == 2) m.a = try r.ue();
        if (op == 3 or op == 6) m.b = try r.ue();
        if (op == 4) m.a = try r.ue();
        h.mmcos[h.mmco_count] = m;
        h.mmco_count += 1;
    }
}

/// The slice id and PPS a slice header names, before its sets are known (to look them up).
pub fn ppsId(rbsp: []const u8) Error!u8 {
    var r: Reader = .{ .b = rbsp };
    _ = try r.ue();
    _ = try r.ue();
    return @intCast(try r.ueMax(255));
}

/// slice_header (§7.3.3) of a NAL unit of `nal_type` (5: IDR, 1: not) and `nal_ref_idc`.
pub fn parse(rbsp: []const u8, nal_type: u5, nal_ref_idc: u2, sps: *const params.Sps, pps: *const params.Pps) Error!Header {
    var r: Reader = .{ .b = rbsp };
    const first_mb = try r.ue();
    if (first_mb >= sps.width_mbs * sps.height_mbs) return error.Malformed;
    const st = try r.ueMax(9);
    const ty: Type = switch (st % 5) {
        0 => .p,
        1 => .b,
        2 => .i,
        else => return error.Unsupported, // SP, SI
    };
    var h: Header = .{ .first_mb = first_mb, .type = ty, .pps_id = @intCast(try r.ueMax(255)), .frame_num = 0, .idr = nal_type == 5, .nal_ref_idc = nal_ref_idc };
    if (h.pps_id != pps.id) return error.Malformed;
    h.frame_num = try r.u(sps.log2_max_frame_num);
    if (h.idr) {
        if (ty != .i) return error.Malformed;
        h.idr_pic_id = try r.ueMax(65535);
    }
    if (sps.poc_type == 0) {
        h.poc_lsb = try r.u(sps.log2_max_poc_lsb);
        if (pps.bottom_field_pic_order_in_frame_present) h.delta_poc_bottom = try r.se();
    }
    if (sps.poc_type == 1 and !sps.delta_pic_order_always_zero) {
        h.delta_poc[0] = try r.se();
        if (pps.bottom_field_pic_order_in_frame_present) h.delta_poc[1] = try r.se();
    }
    if (pps.redundant_pic_cnt_present) {
        // ponytail: redundant pictures decoded as any other (a primary one is always there in our streams).
        if (try r.ueMax(127) != 0) return error.Unsupported;
    }
    if (ty == .b) h.direct_spatial = try r.flag();
    if (ty != .i) {
        h.num_ref_idx = pps.num_ref_idx_default;
        if (ty == .p) h.num_ref_idx[1] = 0;
        if (try r.flag()) {
            h.num_ref_idx[0] = @intCast(try r.ueMax(31) + 1);
            if (ty == .b) h.num_ref_idx[1] = @intCast(try r.ueMax(31) + 1);
        }
        try listMods(&r, &h, 0);
        if (ty == .b) try listMods(&r, &h, 1);
    }
    if ((pps.weighted_pred and ty == .p) or (pps.weighted_bipred_idc == 1 and ty == .b)) try weightTable(&r, &h);
    if (nal_ref_idc != 0) try marking(&r, &h);
    if (pps.cabac and ty != .i) h.cabac_init_idc = @intCast(try r.ueMax(2));
    const qp = @as(i32, pps.pic_init_qp) + try r.seRange(-87, 77);
    if (qp < 0 or qp > 51) return error.Malformed;
    h.qp = @intCast(qp);
    if (pps.deblocking_filter_control_present) {
        h.disable_deblocking = @intCast(try r.ueMax(2));
        if (h.disable_deblocking != 1) {
            h.alpha_offset = @intCast(try r.seRange(-6, 6) * 2);
            h.beta_offset = @intCast(try r.seRange(-6, 6) * 2);
        }
    }
    h.data_at = r.at;
    return h;
}
