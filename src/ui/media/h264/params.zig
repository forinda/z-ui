// SPDX-License-Identifier: MIT

//! H.264's parameter sets (Rec. ITU-T H.264 §7.3.2.1, §7.3.2.2, §7.4.2):
//! the sequence parameter set (profile, sizes, frame numbering, picture
//! order count, cropping, the VUI's colour and reordering fields) and the
//! picture parameter set (entropy coder, reference counts, weighted
//! prediction, quantizer offsets, 8×8 transforms), with their scaling
//! matrices and the fall-back rules of Table 7-2.
//!
//! Untrusted input: every value held to the range the Recommendation
//! gives it, else `Malformed`; what zui doesn't decode (4:2:2 and 4:4:4,
//! more than 8 bits, fields, slice groups) `Unsupported`.

const std = @import("std");
const bits = @import("bits.zig");

const Error = bits.Error;
const Reader = bits.Reader;

/// The zigzag scan of a 4×4 block (Table 8-13, frames): index in scan order to raster.
pub const zigzag4 = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };

/// The zigzag scan of an 8×8 block (Table 8-14, frames).
pub const zigzag8 = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

pub const default_4x4_intra = [16]u8{ 6, 13, 13, 20, 20, 20, 28, 28, 28, 28, 32, 32, 32, 37, 37, 42 };
pub const default_4x4_inter = [16]u8{ 10, 14, 14, 20, 20, 20, 24, 24, 24, 24, 27, 27, 27, 30, 30, 34 };
pub const default_8x8_intra = [64]u8{
    6,  10, 10, 13, 11, 13, 16, 16, 16, 16, 18, 18, 18, 18, 18, 23,
    23, 23, 23, 23, 23, 25, 25, 25, 25, 25, 25, 25, 27, 27, 27, 27,
    27, 27, 27, 27, 29, 29, 29, 29, 29, 29, 29, 31, 31, 31, 31, 31,
    31, 33, 33, 33, 33, 33, 36, 36, 36, 36, 38, 38, 38, 40, 40, 42,
};
pub const default_8x8_inter = [64]u8{
    9,  13, 13, 15, 13, 15, 17, 17, 17, 17, 19, 19, 19, 19, 19, 21,
    21, 21, 21, 21, 21, 22, 22, 22, 22, 22, 22, 22, 24, 24, 24, 24,
    24, 24, 24, 24, 25, 25, 25, 25, 25, 25, 25, 27, 27, 27, 27, 27,
    27, 28, 28, 28, 28, 28, 30, 30, 30, 30, 32, 32, 32, 33, 33, 35,
};

/// A set's scaling matrices, in zigzag order: six 4×4 (Y, Cb, Cr intra, then inter) and two 8×8 (Y intra,
/// inter).
pub const Scaling = struct {
    m4: [6][16]u8 = @splat(@splat(16)),
    m8: [2][64]u8 = @splat(@splat(16)),
};

/// scaling_list (§7.3.2.1.1.1): the list read, or its default (useDefaultScalingMatrixFlag) when it says so;
/// null when not present (the caller's fall-back).
fn scalingList(r: *Reader, out: []u8, default: []const u8) Error!void {
    var last: i32 = 8;
    var next: i32 = 8;
    for (0..out.len) |j| {
        if (next != 0) {
            const delta = try r.seRange(-128, 127);
            next = @mod(last + delta + 256, 256);
            if (j == 0 and next == 0) {
                @memcpy(out, default);
                return;
            }
        }
        out[j] = @intCast(if (next == 0) last else next);
        last = out[j];
    }
}

/// The scaling lists of an SPS or PPS (§7.3.2.1.1, §7.3.2.2), with Table 7-2's fall-backs: rule A from the
/// defaults (an SPS), rule B from the sequence's (`base`: a PPS).
fn readScaling(r: *Reader, count: usize, base: ?*const Scaling) Error!Scaling {
    var s: Scaling = .{};
    for (0..count) |i| {
        const present = try r.flag();
        if (i < 6) {
            const default: []const u8 = if (i < 3) &default_4x4_intra else &default_4x4_inter;
            if (present) {
                try scalingList(r, &s.m4[i], default);
            } else if (i == 0 or i == 3) {
                s.m4[i] = if (base) |b| b.m4[i] else default[0..16].*;
            } else s.m4[i] = s.m4[i - 1];
        } else {
            const k = i - 6;
            if (k >= 2) return error.Unsupported; // 4:4:4's chroma 8×8 lists
            const default: []const u8 = if (k == 0) &default_8x8_intra else &default_8x8_inter;
            if (present) {
                try scalingList(r, &s.m8[k], default);
            } else s.m8[k] = if (base) |b| b.m8[k] else default[0..64].*;
        }
    }
    return s;
}

/// A sequence parameter set (§7.3.2.1.1).
pub const Sps = struct {
    id: u8 = 0,
    profile: u8 = 0,
    level: u8 = 0,
    width_mbs: u32 = 0,
    height_mbs: u32 = 0,
    log2_max_frame_num: u5 = 4,
    poc_type: u2 = 0,
    log2_max_poc_lsb: u5 = 4,
    delta_pic_order_always_zero: bool = false,
    offset_for_non_ref_pic: i32 = 0,
    offset_for_top_to_bottom_field: i32 = 0,
    offsets_for_ref_frame: [255]i32 = @splat(0),
    num_ref_frames_in_poc_cycle: u8 = 0,
    max_num_ref_frames: u8 = 0,
    gaps_in_frame_num_allowed: bool = false,
    direct_8x8_inference: bool = false,
    /// Cropping in luma samples (§7.4.2.1.1: CropUnitX and Y of 2 for 4:2:0).
    crop_left: u32 = 0,
    crop_right: u32 = 0,
    crop_top: u32 = 0,
    crop_bottom: u32 = 0,
    scaling_present: bool = false,
    scaling: Scaling = .{},
    /// VUI: the video's range and matrix coefficients (H.273), its reorder depth.
    full_range: bool = false,
    matrix: u8 = 2,
    max_num_reorder_frames: ?u8 = null,
    max_dec_frame_buffering: ?u8 = null,

    pub fn width(s: *const Sps) u32 {
        return s.width_mbs * 16;
    }
    pub fn height(s: *const Sps) u32 {
        return s.height_mbs * 16;
    }
    /// The frames the decoded picture buffer holds (Annex A's MaxDpbMbs by level over the frame's size, at
    /// most 16; the VUI's max_dec_frame_buffering when it says less).
    pub fn dpbFrames(s: *const Sps) u8 {
        const mbs: u32 = switch (s.level) {
            9, 10 => 396,
            11 => 900,
            12, 13, 20 => 2376,
            21 => 4752,
            22, 30 => 8100,
            31 => 18000,
            32 => 20480,
            40, 41 => 32768,
            42 => 34816,
            50 => 110400,
            51, 52 => 184320,
            else => 696320, // 6.x
        };
        var n: u32 = @min(16, mbs / @max(1, s.width_mbs * s.height_mbs));
        if (s.max_dec_frame_buffering) |m| n = @min(n, @max(m, 1));
        return @intCast(@max(@max(n, s.max_num_ref_frames), 1));
    }
};

fn hrd(r: *Reader) Error!void {
    const cpb = try r.ueMax(31);
    try r.skip(8);
    for (0..cpb + 1) |_| {
        _ = try r.ue();
        _ = try r.ue();
        try r.skip(1);
    }
    try r.skip(20);
}

fn vui(r: *Reader, s: *Sps) Error!void {
    if (try r.flag()) { // aspect_ratio_info_present_flag
        if (try r.u(8) == 255) try r.skip(32);
    }
    if (try r.flag()) try r.skip(1); // overscan
    if (try r.flag()) { // video_signal_type_present_flag
        try r.skip(3);
        s.full_range = try r.flag();
        if (try r.flag()) {
            try r.skip(16); // colour primaries, transfer
            s.matrix = @intCast(try r.u(8));
        }
    }
    if (try r.flag()) { // chroma_loc_info_present_flag
        _ = try r.ue();
        _ = try r.ue();
    }
    if (try r.flag()) try r.skip(65); // timing
    const nal_hrd = try r.flag();
    if (nal_hrd) try hrd(r);
    const vcl_hrd = try r.flag();
    if (vcl_hrd) try hrd(r);
    if (nal_hrd or vcl_hrd) try r.skip(1);
    try r.skip(1); // pic_struct_present_flag
    if (try r.flag()) { // bitstream_restriction_flag
        try r.skip(1);
        for (0..4) |_| _ = try r.ue();
        s.max_num_reorder_frames = @intCast(try r.ueMax(16));
        s.max_dec_frame_buffering = @intCast(try r.ueMax(16));
    }
}

/// seq_parameter_set_rbsp (§7.3.2.1.1). `max_mbs`: the most macroblocks a frame may have (`max_pixels` / 256).
pub fn parseSps(rbsp: []const u8, max_mbs: u64) Error!Sps {
    var r: Reader = .{ .b = rbsp };
    var s: Sps = .{};
    s.profile = @intCast(try r.u(8));
    try r.skip(8); // constraint flags
    s.level = @intCast(try r.u(8));
    s.id = @intCast(try r.ueMax(31));
    switch (s.profile) {
        100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135 => {
            const chroma = try r.ueMax(3);
            if (chroma != 1) return error.Unsupported;
            if (try r.ueMax(6) != 0 or try r.ueMax(6) != 0) return error.Unsupported; // more than 8 bits
            if (try r.flag()) return error.Unsupported; // qpprime_y_zero_transform_bypass: lossless
            s.scaling_present = try r.flag();
            if (s.scaling_present) s.scaling = try readScaling(&r, 8, null);
        },
        66, 77, 88 => {},
        else => return error.Unsupported,
    }
    s.log2_max_frame_num = @intCast(try r.ueMax(12) + 4);
    s.poc_type = @intCast(try r.ueMax(2));
    switch (s.poc_type) {
        0 => s.log2_max_poc_lsb = @intCast(try r.ueMax(12) + 4),
        1 => {
            s.delta_pic_order_always_zero = try r.flag();
            s.offset_for_non_ref_pic = try r.seRange(-(1 << 31) + 1, (1 << 31) - 1);
            s.offset_for_top_to_bottom_field = try r.seRange(-(1 << 31) + 1, (1 << 31) - 1);
            s.num_ref_frames_in_poc_cycle = @intCast(try r.ueMax(254));
            for (0..s.num_ref_frames_in_poc_cycle) |i| s.offsets_for_ref_frame[i] = try r.seRange(-(1 << 31) + 1, (1 << 31) - 1);
        },
        else => {},
    }
    s.max_num_ref_frames = @intCast(try r.ueMax(16));
    s.gaps_in_frame_num_allowed = try r.flag();
    s.width_mbs = try r.ueMax(1 << 16) + 1;
    s.height_mbs = try r.ueMax(1 << 16) + 1;
    if (@as(u64, s.width_mbs) * s.height_mbs > max_mbs) return error.TooLarge;
    if (!try r.flag()) return error.Unsupported; // frame_mbs_only_flag: fields and MBAFF
    s.direct_8x8_inference = try r.flag();
    if (try r.flag()) { // frame_cropping_flag
        // Each bounded before it's doubled (security review of #988), the sums checked after.
        s.crop_left = try r.ueMax(s.width() / 2) * 2;
        s.crop_right = try r.ueMax(s.width() / 2) * 2;
        s.crop_top = try r.ueMax(s.height() / 2) * 2;
        s.crop_bottom = try r.ueMax(s.height() / 2) * 2;
        if (@as(u64, s.crop_left) + s.crop_right >= s.width() or @as(u64, s.crop_top) + s.crop_bottom >= s.height()) return error.Malformed;
    }
    if (try r.flag()) vui(&r, &s) catch |e| switch (e) {
        // A VUI cut short (some encoders' are) leaves what was read: it changes nothing decoded.
        error.Malformed => {},
        else => return e,
    };
    return s;
}

/// A picture parameter set (§7.3.2.2).
pub const Pps = struct {
    id: u8 = 0,
    sps_id: u8 = 0,
    cabac: bool = false,
    bottom_field_pic_order_in_frame_present: bool = false,
    num_ref_idx_default: [2]u8 = .{ 1, 1 },
    weighted_pred: bool = false,
    weighted_bipred_idc: u2 = 0,
    pic_init_qp: i8 = 26,
    chroma_qp_index_offset: [2]i8 = .{ 0, 0 },
    deblocking_filter_control_present: bool = false,
    constrained_intra_pred: bool = false,
    redundant_pic_cnt_present: bool = false,
    transform_8x8_mode: bool = false,
    /// The matrices in force: the PPS's own, else the sequence's (copied at parse time).
    scaling: Scaling = .{},
};

/// pic_parameter_set_rbsp (§7.3.2.2), against its sequence (`spss` by id).
pub fn parsePps(rbsp: []const u8, spss: *const [32]?Sps) Error!Pps {
    var r: Reader = .{ .b = rbsp };
    var p: Pps = .{};
    p.id = @intCast(try r.ueMax(255));
    p.sps_id = @intCast(try r.ueMax(31));
    if (spss[p.sps_id] == null) return error.Malformed;
    const sps = &spss[p.sps_id].?;
    p.cabac = try r.flag();
    p.bottom_field_pic_order_in_frame_present = try r.flag();
    if (try r.ueMax(7) != 0) return error.Unsupported; // slice groups (FMO)
    p.num_ref_idx_default[0] = @intCast(try r.ueMax(31) + 1);
    p.num_ref_idx_default[1] = @intCast(try r.ueMax(31) + 1);
    p.weighted_pred = try r.flag();
    p.weighted_bipred_idc = @intCast(try r.u(2));
    if (p.weighted_bipred_idc == 3) return error.Malformed;
    p.pic_init_qp = @intCast(try r.seRange(-26, 25) + 26);
    _ = try r.seRange(-26, 25); // pic_init_qs: SP and SI slices
    p.chroma_qp_index_offset[0] = @intCast(try r.seRange(-12, 12));
    p.chroma_qp_index_offset[1] = p.chroma_qp_index_offset[0];
    p.deblocking_filter_control_present = try r.flag();
    p.constrained_intra_pred = try r.flag();
    p.redundant_pic_cnt_present = try r.flag();
    p.scaling = sps.scaling;
    if (r.moreRbspData()) {
        p.transform_8x8_mode = try r.flag();
        if (try r.flag()) {
            // Fall-back rule B when the sequence has matrices, else A (Table 7-2).
            p.scaling = try readScaling(&r, 6 + 2 * @as(usize, @intFromBool(p.transform_8x8_mode)), if (sps.scaling_present) &sps.scaling else null);
        }
        p.chroma_qp_index_offset[1] = @intCast(try r.seRange(-12, 12));
    }
    return p;
}

test "#988: a scaling list's default chosen by its first delta; one not sent falls back as Table 7-2 says" {
    // One flag per list: Y intra 4×4 sent with delta -8 (its first value 0: the default), the rest not.
    // 1 (present), se(-8) = ue(16) = 0000 10001, then seven 0 flags.
    const bytes = [_]u8{ 0b1000_0100, 0b0100_0000, 0b0000_0000 };
    var r: Reader = .{ .b = &bytes };
    const s = try readScaling(&r, 8, null);
    try std.testing.expectEqualSlices(u8, &default_4x4_intra, &s.m4[0]);
    try std.testing.expectEqualSlices(u8, &default_4x4_intra, &s.m4[1]);
    try std.testing.expectEqualSlices(u8, &default_4x4_inter, &s.m4[3]);
    try std.testing.expectEqualSlices(u8, &default_8x8_inter, &s.m8[1]);
}

/// Test-only: bits written most significant first, Exp-Golomb codes too.
const TestBits = struct {
    buf: [64]u8 = @splat(0),
    at: usize = 0,
    fn bits(w: *TestBits, v: u64, n: u6) void {
        var i = n;
        while (i > 0) {
            i -= 1;
            if ((v >> i) & 1 == 1) w.buf[w.at / 8] |= @as(u8, 0x80) >> @intCast(w.at % 8);
            w.at += 1;
        }
    }
    fn ue(w: *TestBits, v: u64) void {
        const x = v + 1;
        const len: u6 = @intCast(64 - @clz(x));
        w.bits(0, len - 1);
        w.bits(x, len);
    }
    fn done(w: *TestBits) []const u8 {
        w.bits(1, 1);
        return w.buf[0 .. (w.at + 7) / 8];
    }
};

test "security review of #988: crop offsets near 2^32 refused, not doubled past a u32" {
    var w: TestBits = .{};
    w.bits(66, 8);
    w.bits(0, 8);
    w.bits(30, 8);
    w.ue(0); // sps id
    w.ue(0); // log2_max_frame_num - 4
    w.ue(2); // poc type
    w.ue(1); // references
    w.bits(0, 1); // gaps
    w.ue(3); // width in macroblocks - 1
    w.ue(2); // height - 1
    w.bits(1, 1); // frames only
    w.bits(1, 1); // direct 8×8
    w.bits(1, 1); // cropping
    w.ue((1 << 31) + 7);
    w.ue(0);
    w.ue(0);
    w.ue(0);
    w.bits(0, 1); // no VUI
    try std.testing.expectError(error.Malformed, parseSps(w.done(), 1 << 20));
}
