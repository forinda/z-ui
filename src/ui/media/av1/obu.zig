// SPDX-License-Identifier: MIT

//! AV1's open bitstream units (§5.3, §6.2) and the headers an intra frame
//! needs: the sequence header (§5.5) and the uncompressed frame header
//! (§5.9) of a key or intra-only frame, its tile info, quantizer,
//! segmentation, loop filter, CDEF, restoration and transform mode, and
//! the film grain parameters it carries (read, not applied). Inter frames,
//! a frame shown again and a header that only copies another are
//! `error.Unsupported`.

const std = @import("std");
const bits = @import("bits.zig");
const t = @import("tables.zig");

pub const Error = bits.Error || error{Unsupported};

pub const Obu = struct {
    kind: u4,
    /// Its payload.
    data: []const u8,
    temporal_id: u3 = 0,
    spatial_id: u2 = 0,
};

/// The OBUs of a sequence of them with size fields (the low overhead
/// format, §5.2, AVIF's `av01` items): one at a time.
pub const Iterator = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(it: *Iterator) Error!?Obu {
        if (it.at >= it.bytes.len) return null;
        var r: bits.Reader = .init(it.bytes[it.at..]);
        if (try r.f(1) != 0) return error.Malformed; // forbidden bit
        const kind: u4 = @intCast(try r.f(4));
        const ext = try r.flag();
        const has_size = try r.flag();
        _ = try r.f(1);
        var obu: Obu = .{ .kind = kind, .data = undefined };
        if (ext) {
            obu.temporal_id = @intCast(try r.f(3));
            obu.spatial_id = @intCast(try r.f(2));
            _ = try r.f(3);
        }
        const size: usize = if (has_size) try r.leb128() else it.bytes.len - it.at - r.bytePos();
        const start = it.at + r.bytePos();
        if (size > it.bytes.len - start) return error.Truncated;
        obu.data = it.bytes[start..][0..size];
        it.at = start + size;
        return obu;
    }
};

pub const Sequence = struct {
    profile: u3,
    still_picture: bool,
    reduced_still_picture_header: bool,
    operating_point_idc: u12 = 0,
    frame_width_bits: u5,
    frame_height_bits: u5,
    max_frame_width: u32,
    max_frame_height: u32,
    frame_id_numbers_present: bool = false,
    delta_frame_id_length: u5 = 0,
    additional_frame_id_length: u4 = 0,
    use_128x128_superblock: bool,
    enable_filter_intra: bool,
    enable_intra_edge_filter: bool,
    enable_order_hint: bool = false,
    order_hint_bits: u4 = 0,
    enable_interintra_compound: bool = false,
    enable_masked_compound: bool = false,
    enable_warped_motion: bool = false,
    enable_dual_filter: bool = false,
    enable_jnt_comp: bool = false,
    enable_ref_frame_mvs: bool = false,
    seq_force_screen_content_tools: u2 = t.SELECT_SCREEN_CONTENT_TOOLS,
    seq_force_integer_mv: u2 = t.SELECT_INTEGER_MV,
    enable_superres: bool,
    enable_cdef: bool,
    enable_restoration: bool,
    color: Color,
    film_grain_params_present: bool,
    decoder_model_info_present: bool = false,
    equal_picture_interval: bool = false,
    frame_presentation_time_length: u6 = 0,
    buffer_removal_time_length: u6 = 0,
    /// Per operating point: its idc and whether a decoder model is there.
    op_idc: [32]u12 = @splat(0),
    op_model: [32]bool = @splat(false),
    op_count: u6 = 1,
};

pub const Color = struct {
    bit_depth: u8,
    mono_chrome: bool,
    num_planes: u8,
    color_primaries: u8 = t.CP_UNSPECIFIED,
    transfer_characteristics: u8 = t.TC_UNSPECIFIED,
    matrix_coefficients: u8 = t.MC_UNSPECIFIED,
    /// Full range.
    color_range: bool,
    subsampling_x: u1,
    subsampling_y: u1,
    chroma_sample_position: u2 = t.CSP_UNKNOWN,
    separate_uv_delta_q: bool = false,
};

/// §5.5.1.
pub fn sequenceHeader(data: []const u8) Error!Sequence {
    var r: bits.Reader = .init(data);
    const profile: u3 = @intCast(try r.f(3));
    if (profile > 2) return error.Unsupported;
    const still = try r.flag();
    const reduced = try r.flag();
    var s: Sequence = undefined;
    s.profile = profile;
    s.still_picture = still;
    s.reduced_still_picture_header = reduced;
    s.decoder_model_info_present = false;
    s.equal_picture_interval = false;
    s.frame_presentation_time_length = 0;
    s.buffer_removal_time_length = 0;
    s.op_idc = @splat(0);
    s.op_model = @splat(false);
    s.op_count = 1;
    if (reduced) {
        if (!still) return error.Malformed;
        _ = try r.f(5); // seq_level_idx
    } else {
        var buffer_delay_length: u6 = 0;
        if (try r.flag()) { // timing_info_present_flag
            _ = try r.f(32);
            _ = try r.f(32);
            s.equal_picture_interval = try r.flag();
            if (s.equal_picture_interval) _ = try r.uvlc();
            s.decoder_model_info_present = try r.flag();
            if (s.decoder_model_info_present) {
                buffer_delay_length = @intCast(try r.f(5) + 1);
                _ = try r.f(32);
                s.buffer_removal_time_length = @intCast(try r.f(5) + 1);
                s.frame_presentation_time_length = @intCast(try r.f(5) + 1);
            }
        }
        const initial_display_delay = try r.flag();
        s.op_count = @intCast(try r.f(5) + 1);
        for (0..s.op_count) |i| {
            s.op_idc[i] = @intCast(try r.f(12));
            const level = try r.f(5);
            if (level > 7) _ = try r.f(1);
            if (s.decoder_model_info_present) {
                s.op_model[i] = try r.flag();
                if (s.op_model[i]) {
                    _ = try r.f(buffer_delay_length);
                    _ = try r.f(buffer_delay_length);
                    _ = try r.f(1);
                }
            }
            if (initial_display_delay) {
                if (try r.flag()) _ = try r.f(4);
            }
        }
    }
    // Operating point 0 (choose_operating_point's default).
    s.operating_point_idc = s.op_idc[0];
    s.frame_width_bits = @intCast(try r.f(4) + 1);
    s.frame_height_bits = @intCast(try r.f(4) + 1);
    s.max_frame_width = try r.f(s.frame_width_bits) + 1;
    s.max_frame_height = try r.f(s.frame_height_bits) + 1;
    s.frame_id_numbers_present = if (reduced) false else try r.flag();
    s.delta_frame_id_length = 0;
    s.additional_frame_id_length = 0;
    if (s.frame_id_numbers_present) {
        s.delta_frame_id_length = @intCast(try r.f(4) + 2);
        s.additional_frame_id_length = @intCast(try r.f(3) + 1);
    }
    s.use_128x128_superblock = try r.flag();
    s.enable_filter_intra = try r.flag();
    s.enable_intra_edge_filter = try r.flag();
    s.enable_order_hint = false;
    s.order_hint_bits = 0;
    s.enable_interintra_compound = false;
    s.enable_masked_compound = false;
    s.enable_warped_motion = false;
    s.enable_dual_filter = false;
    s.enable_jnt_comp = false;
    s.enable_ref_frame_mvs = false;
    s.seq_force_screen_content_tools = t.SELECT_SCREEN_CONTENT_TOOLS;
    s.seq_force_integer_mv = t.SELECT_INTEGER_MV;
    if (!reduced) {
        s.enable_interintra_compound = try r.flag();
        s.enable_masked_compound = try r.flag();
        s.enable_warped_motion = try r.flag();
        s.enable_dual_filter = try r.flag();
        s.enable_order_hint = try r.flag();
        if (s.enable_order_hint) {
            s.enable_jnt_comp = try r.flag();
            s.enable_ref_frame_mvs = try r.flag();
        }
        if (try r.flag()) { // seq_choose_screen_content_tools
            s.seq_force_screen_content_tools = t.SELECT_SCREEN_CONTENT_TOOLS;
        } else s.seq_force_screen_content_tools = @intCast(try r.f(1));
        if (s.seq_force_screen_content_tools > 0) {
            if (try r.flag()) {
                s.seq_force_integer_mv = t.SELECT_INTEGER_MV;
            } else s.seq_force_integer_mv = @intCast(try r.f(1));
        } else s.seq_force_integer_mv = t.SELECT_INTEGER_MV;
        if (s.enable_order_hint) s.order_hint_bits = @intCast(try r.f(3) + 1);
    }
    s.enable_superres = try r.flag();
    s.enable_cdef = try r.flag();
    s.enable_restoration = try r.flag();
    s.color = try colorConfig(&r, profile);
    s.film_grain_params_present = try r.flag();
    return s;
}

fn colorConfig(r: *bits.Reader, profile: u3) Error!Color {
    var c: Color = undefined;
    const high = try r.flag();
    c.bit_depth = if (profile == 2 and high) (if (try r.flag()) 12 else 10) else if (high) 10 else 8;
    c.mono_chrome = if (profile == 1) false else try r.flag();
    c.num_planes = if (c.mono_chrome) 1 else 3;
    c.color_primaries = t.CP_UNSPECIFIED;
    c.transfer_characteristics = t.TC_UNSPECIFIED;
    c.matrix_coefficients = t.MC_UNSPECIFIED;
    if (try r.flag()) {
        c.color_primaries = @intCast(try r.f(8));
        c.transfer_characteristics = @intCast(try r.f(8));
        c.matrix_coefficients = @intCast(try r.f(8));
    }
    c.chroma_sample_position = t.CSP_UNKNOWN;
    c.separate_uv_delta_q = false;
    if (c.mono_chrome) {
        c.color_range = try r.flag();
        c.subsampling_x = 1;
        c.subsampling_y = 1;
        return c;
    }
    if (c.color_primaries == t.CP_BT_709 and c.transfer_characteristics == t.TC_SRGB and c.matrix_coefficients == t.MC_IDENTITY) {
        c.color_range = true;
        c.subsampling_x = 0;
        c.subsampling_y = 0;
    } else {
        c.color_range = try r.flag();
        switch (profile) {
            0 => {
                c.subsampling_x = 1;
                c.subsampling_y = 1;
            },
            1 => {
                c.subsampling_x = 0;
                c.subsampling_y = 0;
            },
            else => if (c.bit_depth == 12) {
                c.subsampling_x = @intCast(try r.f(1));
                c.subsampling_y = if (c.subsampling_x == 1) @intCast(try r.f(1)) else 0;
            } else {
                c.subsampling_x = 1;
                c.subsampling_y = 0;
            },
        }
        if (c.subsampling_x == 1 and c.subsampling_y == 1) c.chroma_sample_position = @intCast(try r.f(2));
    }
    c.separate_uv_delta_q = try r.flag();
    return c;
}

pub const Frame = struct {
    frame_type: u2,
    show_frame: bool,
    showable_frame: bool,
    error_resilient_mode: bool,
    disable_cdf_update: bool,
    allow_screen_content_tools: bool,
    force_integer_mv: bool,
    frame_size_override: bool,
    order_hint: u32,
    refresh_frame_flags: u8,
    /// The coded size (after superres's downscale).
    frame_width: u32,
    frame_height: u32,
    upscaled_width: u32,
    render_width: u32,
    render_height: u32,
    use_superres: bool,
    superres_denom: u32,
    mi_cols: u32,
    mi_rows: u32,
    allow_intrabc: bool,
    disable_frame_end_update_cdf: bool,
    tile: Tiles,
    quant: Quant,
    seg: Segmentation,
    delta_q_present: bool,
    delta_q_res: u2,
    delta_lf_present: bool,
    delta_lf_res: u2,
    delta_lf_multi: bool,
    coded_lossless: bool,
    all_lossless: bool,
    lossless: [t.MAX_SEGMENTS]bool,
    seg_qm_level: [3][t.MAX_SEGMENTS]u4,
    lf: LoopFilter,
    cdef: Cdef,
    lr: Restoration,
    tx_mode: u2,
    reduced_tx_set: bool,
    /// The film grain is read, not applied (`ponytail:` in av1.zig).
    apply_grain: bool,
    /// Where the tile group starts in an OBU_FRAME's payload (bytes).
    header_bytes: usize,

    // #987: inter frames.
    /// A frame shown again (`frame_to_show_map_idx`): nothing else is read.
    show_existing_frame: bool = false,
    frame_to_show_map_idx: u3 = 0,
    frame_is_intra: bool = true,
    current_frame_id: u32 = 0,
    primary_ref_frame: u3 = t.PRIMARY_REF_NONE,
    /// The slot each of LAST_FRAME..ALTREF_FRAME is read from.
    ref_frame_idx: [t.REFS_PER_FRAME]u3 = @splat(0),
    allow_high_precision_mv: bool = false,
    interpolation_filter: u3 = t.EIGHTTAP,
    is_motion_mode_switchable: bool = false,
    use_ref_frame_mvs: bool = false,
    /// Per reference frame (INTRA_FRAME..ALTREF_FRAME): its order hint and whether it's later than this one.
    order_hints: [t.TOTAL_REFS_PER_FRAME]u32 = @splat(0),
    ref_frame_sign_bias: [t.TOTAL_REFS_PER_FRAME]bool = @splat(false),
    reference_select: bool = false,
    skip_mode_present: bool = false,
    skip_mode_frame: [2]u8 = .{ 0, 0 },
    allow_warped_motion: bool = false,
    gm_type: [t.TOTAL_REFS_PER_FRAME]u8 = @splat(t.IDENTITY),
    gm_params: [t.TOTAL_REFS_PER_FRAME][6]i32 = @splat(identity_gm),
    grain: Grain = .{},
    /// Slots this header found stale (ref_order_hint or frame ids): no longer valid unless refreshed.
    invalidated: u8 = 0,
};

/// A global motion model's identity parameters.
pub const identity_gm: [6]i32 = .{ 0, 0, 1 << t.WARPEDMODEL_PREC_BITS, 0, 0, 1 << t.WARPEDMODEL_PREC_BITS };

/// Film grain parameters (§5.9.30), applied by the output process.
pub const Grain = struct {
    apply: bool = false,
    seed: u16 = 0,
    update: bool = true,
    num_y_points: u4 = 0,
    point_y_value: [16]u8 = @splat(0),
    point_y_scaling: [16]u8 = @splat(0),
    chroma_scaling_from_luma: bool = false,
    num_cb_points: u4 = 0,
    point_cb_value: [16]u8 = @splat(0),
    point_cb_scaling: [16]u8 = @splat(0),
    num_cr_points: u4 = 0,
    point_cr_value: [16]u8 = @splat(0),
    point_cr_scaling: [16]u8 = @splat(0),
    grain_scaling_minus_8: u2 = 0,
    ar_coeff_lag: u2 = 0,
    ar_coeffs_y_plus_128: [24]u8 = @splat(0),
    ar_coeffs_cb_plus_128: [25]u8 = @splat(0),
    ar_coeffs_cr_plus_128: [25]u8 = @splat(0),
    ar_coeff_shift_minus_6: u2 = 0,
    grain_scale_shift: u2 = 0,
    cb_mult: u8 = 0,
    cb_luma_mult: u8 = 0,
    cb_offset: u9 = 0,
    cr_mult: u8 = 0,
    cr_luma_mult: u8 = 0,
    cr_offset: u9 = 0,
    overlap_flag: bool = false,
    clip_to_restricted_range: bool = false,
};

/// #987: what the reference slots hold that a frame header reads (§7.20): their validity, ids, types, order hints,
/// sizes, and the state a frame loads from its primary reference (global motion, loop filter deltas, segmentation,
/// film grain). The decoder keeps it, the pictures beside it.
pub const Refs = struct {
    valid: [t.NUM_REF_FRAMES]bool = @splat(false),
    frame_id: [t.NUM_REF_FRAMES]u32 = @splat(0),
    frame_type: [t.NUM_REF_FRAMES]u2 = @splat(0),
    order_hint: [t.NUM_REF_FRAMES]u32 = @splat(0),
    upscaled_width: [t.NUM_REF_FRAMES]u32 = @splat(0),
    frame_width: [t.NUM_REF_FRAMES]u32 = @splat(0),
    frame_height: [t.NUM_REF_FRAMES]u32 = @splat(0),
    render_width: [t.NUM_REF_FRAMES]u32 = @splat(0),
    render_height: [t.NUM_REF_FRAMES]u32 = @splat(0),
    gm_params: [t.NUM_REF_FRAMES][t.TOTAL_REFS_PER_FRAME][6]i32 = @splat(@splat(identity_gm)),
    lf_ref_deltas: [t.NUM_REF_FRAMES][t.TOTAL_REFS_PER_FRAME]i32 = @splat(.{ 1, 0, 0, 0, -1, 0, -1, -1 }),
    lf_mode_deltas: [t.NUM_REF_FRAMES][2]i32 = @splat(.{ 0, 0 }),
    seg_enabled: [t.NUM_REF_FRAMES][t.MAX_SEGMENTS][t.SEG_LVL_MAX]bool = @splat(@splat(@splat(false))),
    seg_data: [t.NUM_REF_FRAMES][t.MAX_SEGMENTS][t.SEG_LVL_MAX]i32 = @splat(@splat(@splat(0))),
    grain: [t.NUM_REF_FRAMES]Grain = @splat(.{}),

    pub const empty: Refs = .{};
};

pub const Tiles = struct {
    cols: u32,
    rows: u32,
    cols_log2: u32,
    rows_log2: u32,
    mi_col_starts: [t.MAX_TILE_COLS + 1]u32,
    mi_row_starts: [t.MAX_TILE_ROWS + 1]u32,
    context_update_tile_id: u32,
    size_bytes: u3,
};

pub const Quant = struct {
    base_q_idx: u8,
    delta_q_y_dc: i32,
    delta_q_u_dc: i32,
    delta_q_u_ac: i32,
    delta_q_v_dc: i32,
    delta_q_v_ac: i32,
    using_qmatrix: bool,
    qm_y: u4,
    qm_u: u4,
    qm_v: u4,
};

pub const Segmentation = struct {
    enabled: bool,
    update_map: bool,
    temporal_update: bool,
    feature_enabled: [t.MAX_SEGMENTS][t.SEG_LVL_MAX]bool,
    feature_data: [t.MAX_SEGMENTS][t.SEG_LVL_MAX]i32,
    seg_id_pre_skip: bool,
    last_active_seg_id: u3,
    update_data: bool = false,
};

pub const LoopFilter = struct {
    level: [4]u6,
    sharpness: u3,
    delta_enabled: bool,
    ref_deltas: [t.TOTAL_REFS_PER_FRAME]i32,
    mode_deltas: [2]i32,
};

pub const Cdef = struct {
    damping: u32,
    bits: u2,
    y_pri: [8]u32,
    y_sec: [8]u32,
    uv_pri: [8]u32,
    uv_sec: [8]u32,
};

pub const Restoration = struct {
    types: [3]u8,
    uses_lr: bool,
    /// Its units' size per plane, in samples.
    unit_size: [3]u32,
};

/// The uncompressed header of a key or intra-only frame alone (§5.9.2): a still image's, no references.
pub fn frameHeader(s: *const Sequence, data: []const u8, temporal_id: u3, spatial_id: u2) Error!Frame {
    return frameHeaderWith(s, data, temporal_id, spatial_id, &Refs.empty);
}

/// The uncompressed header of any frame (§5.9.2), read from `data` (an OBU_FRAME_HEADER's or OBU_FRAME's
/// payload) against what the reference slots hold. A frame naming a slot that holds nothing valid is
/// `Malformed` (#987: skipped, as a stream joined mid-way).
pub fn frameHeaderWith(s: *const Sequence, data: []const u8, temporal_id: u3, spatial_id: u2, refs: *const Refs) Error!Frame {
    var r: bits.Reader = .init(data);
    var h: Frame = undefined;
    h.show_existing_frame = false;
    h.frame_to_show_map_idx = 0;
    h.invalidated = 0;
    h.current_frame_id = 0;
    var valid = refs.valid;
    var ref_hint = refs.order_hint;
    const id_len: u6 = if (s.frame_id_numbers_present) @intCast(@as(u32, s.additional_frame_id_length) + s.delta_frame_id_length) else 0;
    if (s.reduced_still_picture_header) {
        h.frame_type = t.KEY_FRAME;
        h.show_frame = true;
        h.showable_frame = false;
        h.error_resilient_mode = true;
    } else {
        if (try r.flag()) {
            h.show_existing_frame = true;
            h.frame_to_show_map_idx = @intCast(try r.f(3));
            if (s.decoder_model_info_present and !s.equal_picture_interval) _ = try r.f(s.frame_presentation_time_length);
            h.refresh_frame_flags = 0;
            if (s.frame_id_numbers_present) _ = try r.f(id_len);
            if (!valid[h.frame_to_show_map_idx]) return error.Malformed;
            h.frame_type = refs.frame_type[h.frame_to_show_map_idx];
            if (h.frame_type == t.KEY_FRAME) h.refresh_frame_flags = 0xff;
            h.grain = refs.grain[h.frame_to_show_map_idx];
            h.show_frame = true;
            h.header_bytes = r.bytePos();
            return h;
        }
        h.frame_type = @intCast(try r.f(2));
        h.show_frame = try r.flag();
        if (h.show_frame and s.decoder_model_info_present and !s.equal_picture_interval) _ = try r.f(s.frame_presentation_time_length);
        h.showable_frame = if (h.show_frame) h.frame_type != t.KEY_FRAME else try r.flag();
        h.error_resilient_mode = if (h.frame_type == t.SWITCH_FRAME or (h.frame_type == t.KEY_FRAME and h.show_frame)) true else try r.flag();
    }
    h.frame_is_intra = h.frame_type == t.KEY_FRAME or h.frame_type == t.INTRA_ONLY_FRAME;
    if (h.frame_type == t.KEY_FRAME and h.show_frame) {
        valid = @splat(false);
        ref_hint = @splat(0);
    }
    h.disable_cdf_update = try r.flag();
    h.allow_screen_content_tools = if (s.seq_force_screen_content_tools == t.SELECT_SCREEN_CONTENT_TOOLS) try r.flag() else s.seq_force_screen_content_tools == 1;
    h.force_integer_mv = false;
    if (h.allow_screen_content_tools) {
        h.force_integer_mv = if (s.seq_force_integer_mv == t.SELECT_INTEGER_MV) try r.flag() else s.seq_force_integer_mv == 1;
    }
    if (h.frame_is_intra) h.force_integer_mv = true;
    if (s.frame_id_numbers_present) {
        h.current_frame_id = try r.f(id_len);
        // mark_ref_frames
        const diff_len: u6 = s.delta_frame_id_length;
        const cur = h.current_frame_id;
        for (0..t.NUM_REF_FRAMES) |i| {
            const id = refs.frame_id[i];
            const stale = if (cur > (@as(u32, 1) << @intCast(diff_len)))
                id > cur or id < cur - (@as(u32, 1) << @intCast(diff_len))
            else
                id > cur and id < (@as(u32, 1) << @intCast(id_len)) + cur - (@as(u32, 1) << @intCast(diff_len));
            if (stale and valid[i]) {
                valid[i] = false;
                h.invalidated |= @as(u8, 1) << @intCast(i);
            }
        }
    }
    h.frame_size_override = if (h.frame_type == t.SWITCH_FRAME) true else if (s.reduced_still_picture_header) false else try r.flag();
    h.order_hint = try r.f(s.order_hint_bits);
    h.primary_ref_frame = if (h.frame_is_intra or h.error_resilient_mode) t.PRIMARY_REF_NONE else @intCast(try r.f(3));
    if (s.decoder_model_info_present) {
        if (try r.flag()) { // buffer_removal_time_present_flag
            for (0..s.op_count) |op| if (s.op_model[op]) {
                const idc = s.op_idc[op];
                const in_t = (idc >> temporal_id) & 1;
                const in_s = (idc >> (@as(u4, spatial_id) + 8)) & 1;
                if (idc == 0 or (in_t == 1 and in_s == 1)) _ = try r.f(s.buffer_removal_time_length);
            };
        }
    }
    h.allow_high_precision_mv = false;
    h.use_ref_frame_mvs = false;
    h.allow_intrabc = false;
    const all_frames: u8 = 0xff;
    h.refresh_frame_flags = if (h.frame_type == t.SWITCH_FRAME or (h.frame_type == t.KEY_FRAME and h.show_frame)) all_frames else @intCast(try r.f(8));
    if (h.frame_type == t.INTRA_ONLY_FRAME and h.refresh_frame_flags == all_frames) return error.Malformed;
    if (!h.frame_is_intra or h.refresh_frame_flags != all_frames) {
        if (h.error_resilient_mode and s.enable_order_hint) {
            for (0..t.NUM_REF_FRAMES) |i| {
                const hint = try r.f(s.order_hint_bits);
                if (hint != ref_hint[i] and valid[i]) {
                    valid[i] = false;
                    h.invalidated |= @as(u8, 1) << @intCast(i);
                }
            }
        }
    }
    h.ref_frame_idx = @splat(0);
    h.interpolation_filter = t.EIGHTTAP;
    h.is_motion_mode_switchable = false;
    h.order_hints = @splat(0);
    h.ref_frame_sign_bias = @splat(false);
    if (h.frame_is_intra) {
        try frameSize(&r, s, &h);
        try renderSize(&r, &h);
        if (h.allow_screen_content_tools and h.upscaled_width == h.frame_width) h.allow_intrabc = try r.flag();
    } else {
        var short = false;
        if (s.enable_order_hint) {
            short = try r.flag();
            if (short) {
                const last: u3 = @intCast(try r.f(3));
                const gold: u3 = @intCast(try r.f(3));
                setFrameRefs(s, &h, &ref_hint, last, gold);
            }
        }
        for (0..t.REFS_PER_FRAME) |i| {
            if (!short) h.ref_frame_idx[i] = @intCast(try r.f(3));
            if (s.frame_id_numbers_present) _ = try r.f(s.delta_frame_id_length);
        }
        // #987: a reference that holds nothing: the frame is skipped.
        for (h.ref_frame_idx) |i| if (!valid[i]) return error.Malformed;
        if (h.frame_size_override and !h.error_resilient_mode) {
            var found = false;
            for (0..t.REFS_PER_FRAME) |i| {
                if (try r.flag()) {
                    const idx = h.ref_frame_idx[i];
                    h.upscaled_width = refs.upscaled_width[idx];
                    h.frame_width = h.upscaled_width;
                    h.frame_height = refs.frame_height[idx];
                    h.render_width = refs.render_width[idx];
                    h.render_height = refs.render_height[idx];
                    found = true;
                    break;
                }
            }
            if (found) {
                if (h.frame_width == 0 or h.frame_height == 0 or h.frame_width > s.max_frame_width or h.frame_height > s.max_frame_height) return error.Malformed;
                try superres(&r, s, &h);
            } else {
                try frameSize(&r, s, &h);
                try renderSize(&r, &h);
            }
        } else {
            try frameSize(&r, s, &h);
            try renderSize(&r, &h);
        }
        h.allow_high_precision_mv = if (h.force_integer_mv) false else try r.flag();
        h.interpolation_filter = if (try r.flag()) t.SWITCHABLE else @intCast(try r.f(2));
        h.is_motion_mode_switchable = try r.flag();
        h.use_ref_frame_mvs = if (h.error_resilient_mode or !s.enable_ref_frame_mvs) false else try r.flag();
        for (0..t.REFS_PER_FRAME) |i| {
            const rf = t.LAST_FRAME + i;
            const hint = ref_hint[h.ref_frame_idx[i]];
            h.order_hints[rf] = hint;
            h.ref_frame_sign_bias[rf] = s.enable_order_hint and relDist(s, hint, h.order_hint) > 0;
        }
    }
    h.disable_frame_end_update_cdf = if (s.reduced_still_picture_header or h.disable_cdf_update) true else try r.flag();
    // load_previous: what the primary reference left.
    var prev_gm: [t.TOTAL_REFS_PER_FRAME][6]i32 = @splat(identity_gm);
    if (h.primary_ref_frame != t.PRIMARY_REF_NONE) {
        const prev = h.ref_frame_idx[h.primary_ref_frame];
        prev_gm = refs.gm_params[prev];
        h.lf.ref_deltas = refs.lf_ref_deltas[prev];
        h.lf.mode_deltas = refs.lf_mode_deltas[prev];
        h.seg.feature_enabled = refs.seg_enabled[prev];
        h.seg.feature_data = refs.seg_data[prev];
    } else {
        h.lf.ref_deltas = .{ 1, 0, 0, 0, -1, 0, -1, -1 };
        h.lf.mode_deltas = .{ 0, 0 };
        h.seg.feature_enabled = @splat(@splat(false));
        h.seg.feature_data = @splat(@splat(0));
    }
    try tileInfo(&r, s, &h);
    try quantization(&r, s, &h.quant);
    try segmentation(&r, &h.seg, h.primary_ref_frame);
    h.delta_q_res = 0;
    h.delta_q_present = false;
    if (h.quant.base_q_idx > 0) h.delta_q_present = try r.flag();
    if (h.delta_q_present) h.delta_q_res = @intCast(try r.f(2));
    h.delta_lf_present = false;
    h.delta_lf_res = 0;
    h.delta_lf_multi = false;
    if (h.delta_q_present) {
        if (!h.allow_intrabc) h.delta_lf_present = try r.flag();
        if (h.delta_lf_present) {
            h.delta_lf_res = @intCast(try r.f(2));
            h.delta_lf_multi = try r.flag();
        }
    }
    h.coded_lossless = true;
    for (0..t.MAX_SEGMENTS) |seg| {
        const q = qindex(&h, true, @intCast(seg), 0);
        const ql = &h.quant;
        h.lossless[seg] = q == 0 and ql.delta_q_y_dc == 0 and ql.delta_q_u_ac == 0 and ql.delta_q_u_dc == 0 and ql.delta_q_v_ac == 0 and ql.delta_q_v_dc == 0;
        if (!h.lossless[seg]) h.coded_lossless = false;
        if (ql.using_qmatrix) {
            if (h.lossless[seg]) {
                for (0..3) |p| h.seg_qm_level[p][seg] = 15;
            } else {
                h.seg_qm_level[0][seg] = ql.qm_y;
                h.seg_qm_level[1][seg] = ql.qm_u;
                h.seg_qm_level[2][seg] = ql.qm_v;
            }
        }
    }
    h.all_lossless = h.coded_lossless and h.frame_width == h.upscaled_width;
    try loopFilter(&r, s, &h);
    try cdef(&r, s, &h);
    try restoration(&r, s, &h);
    // read_tx_mode
    h.tx_mode = if (h.coded_lossless) t.ONLY_4X4 else if (try r.flag()) t.TX_MODE_SELECT else t.TX_MODE_LARGEST;
    h.reference_select = if (h.frame_is_intra) false else try r.flag();
    try skipModeParams(&r, s, &h, &ref_hint);
    h.allow_warped_motion = if (h.frame_is_intra or h.error_resilient_mode or !s.enable_warped_motion) false else try r.flag();
    h.reduced_tx_set = try r.flag();
    try globalMotion(&r, &h, &prev_gm);
    h.apply_grain = false;
    h.grain = .{};
    if (s.film_grain_params_present and (h.show_frame or h.showable_frame)) try filmGrain(&r, s, &h, refs, &valid);
    try r.alignByte();
    h.header_bytes = r.bytePos();
    return h;
}

/// get_relative_dist (§5.9.3).
pub fn relDist(s: *const Sequence, a: u32, b: u32) i32 {
    if (!s.enable_order_hint) return 0;
    const bits_: u5 = s.order_hint_bits;
    const diff: i64 = @as(i64, a) - @as(i64, b);
    const m: i64 = @as(i64, 1) << (bits_ - 1);
    return @intCast((diff & (m - 1)) - (diff & m));
}

/// set_frame_refs (§7.8).
fn setFrameRefs(s: *const Sequence, h: *Frame, ref_hint: *const [t.NUM_REF_FRAMES]u32, last: u3, gold: u3) void {
    var idx: [t.REFS_PER_FRAME]i8 = @splat(-1);
    idx[t.LAST_FRAME - t.LAST_FRAME] = last;
    idx[t.GOLDEN_FRAME - t.LAST_FRAME] = gold;
    var used: [t.NUM_REF_FRAMES]bool = @splat(false);
    used[last] = true;
    used[gold] = true;
    const cur: i32 = @as(i32, 1) << (s.order_hint_bits - 1);
    var shifted: [t.NUM_REF_FRAMES]i32 = undefined;
    for (0..t.NUM_REF_FRAMES) |i| shifted[i] = cur + relDist(s, ref_hint[i], h.order_hint);
    const F = struct {
        fn latestBackward(sh: []const i32, u: []const bool, c: i32) i8 {
            var ref: i8 = -1;
            var best: i32 = 0;
            for (0..t.NUM_REF_FRAMES) |i| if (!u[i] and sh[i] >= c and (ref < 0 or sh[i] >= best)) {
                ref = @intCast(i);
                best = sh[i];
            };
            return ref;
        }
        fn earliestBackward(sh: []const i32, u: []const bool, c: i32) i8 {
            var ref: i8 = -1;
            var best: i32 = 0;
            for (0..t.NUM_REF_FRAMES) |i| if (!u[i] and sh[i] >= c and (ref < 0 or sh[i] < best)) {
                ref = @intCast(i);
                best = sh[i];
            };
            return ref;
        }
        fn latestForward(sh: []const i32, u: []const bool, c: i32) i8 {
            var ref: i8 = -1;
            var best: i32 = 0;
            for (0..t.NUM_REF_FRAMES) |i| if (!u[i] and sh[i] < c and (ref < 0 or sh[i] >= best)) {
                ref = @intCast(i);
                best = sh[i];
            };
            return ref;
        }
    };
    var ref = F.latestBackward(&shifted, &used, cur);
    if (ref >= 0) {
        idx[t.ALTREF_FRAME - t.LAST_FRAME] = ref;
        used[@intCast(ref)] = true;
    }
    ref = F.earliestBackward(&shifted, &used, cur);
    if (ref >= 0) {
        idx[t.BWDREF_FRAME - t.LAST_FRAME] = ref;
        used[@intCast(ref)] = true;
    }
    ref = F.earliestBackward(&shifted, &used, cur);
    if (ref >= 0) {
        idx[t.ALTREF2_FRAME - t.LAST_FRAME] = ref;
        used[@intCast(ref)] = true;
    }
    for (0..t.REFS_PER_FRAME - 2) |i| {
        const rf: usize = t.Ref_Frame_List[i];
        if (idx[rf - t.LAST_FRAME] < 0) {
            ref = F.latestForward(&shifted, &used, cur);
            if (ref >= 0) {
                idx[rf - t.LAST_FRAME] = ref;
                used[@intCast(ref)] = true;
            }
        }
    }
    var earliest: u3 = 0;
    for (1..t.NUM_REF_FRAMES) |i| if (shifted[i] < shifted[earliest]) {
        earliest = @intCast(i);
    };
    for (0..t.REFS_PER_FRAME) |i| h.ref_frame_idx[i] = if (idx[i] < 0) earliest else @intCast(idx[i]);
}

fn renderSize(r: *bits.Reader, h: *Frame) Error!void {
    if (try r.flag()) {
        h.render_width = try r.f(16) + 1;
        h.render_height = try r.f(16) + 1;
    } else {
        h.render_width = h.upscaled_width;
        h.render_height = h.frame_height;
    }
}

/// skip_mode_params (§5.9.22).
fn skipModeParams(r: *bits.Reader, s: *const Sequence, h: *Frame, ref_hint: *const [t.NUM_REF_FRAMES]u32) Error!void {
    h.skip_mode_present = false;
    h.skip_mode_frame = .{ 0, 0 };
    if (h.frame_is_intra or !h.reference_select or !s.enable_order_hint) return;
    var fwd: i32 = -1;
    var bwd: i32 = -1;
    var fwd_hint: u32 = 0;
    var bwd_hint: u32 = 0;
    for (0..t.REFS_PER_FRAME) |i| {
        const hint = ref_hint[h.ref_frame_idx[i]];
        if (relDist(s, hint, h.order_hint) < 0) {
            if (fwd < 0 or relDist(s, hint, fwd_hint) > 0) {
                fwd = @intCast(i);
                fwd_hint = hint;
            }
        } else if (relDist(s, hint, h.order_hint) > 0) {
            if (bwd < 0 or relDist(s, hint, bwd_hint) < 0) {
                bwd = @intCast(i);
                bwd_hint = hint;
            }
        }
    }
    var allowed = false;
    if (fwd < 0) {
        allowed = false;
    } else if (bwd >= 0) {
        allowed = true;
        h.skip_mode_frame = .{ @intCast(t.LAST_FRAME + @min(fwd, bwd)), @intCast(t.LAST_FRAME + @max(fwd, bwd)) };
    } else {
        var second: i32 = -1;
        var second_hint: u32 = 0;
        for (0..t.REFS_PER_FRAME) |i| {
            const hint = ref_hint[h.ref_frame_idx[i]];
            if (relDist(s, hint, fwd_hint) < 0) {
                if (second < 0 or relDist(s, hint, second_hint) > 0) {
                    second = @intCast(i);
                    second_hint = hint;
                }
            }
        }
        if (second >= 0) {
            allowed = true;
            h.skip_mode_frame = .{ @intCast(t.LAST_FRAME + @min(fwd, second)), @intCast(t.LAST_FRAME + @max(fwd, second)) };
        }
    }
    if (allowed) h.skip_mode_present = try r.flag();
}

/// global_motion_params (§5.9.24).
fn globalMotion(r: *bits.Reader, h: *Frame, prev: *const [t.TOTAL_REFS_PER_FRAME][6]i32) Error!void {
    h.gm_type = @splat(t.IDENTITY);
    h.gm_params = @splat(identity_gm);
    if (h.frame_is_intra) return;
    for (t.LAST_FRAME..t.ALTREF_FRAME + 1) |ref| {
        var ty: u8 = t.IDENTITY;
        if (try r.flag()) {
            ty = if (try r.flag()) t.ROTZOOM else if (try r.flag()) t.TRANSLATION else t.AFFINE;
        }
        h.gm_type[ref] = ty;
        if (ty >= t.ROTZOOM) {
            h.gm_params[ref][2] = try globalParam(r, h, prev, ty, ref, 2);
            h.gm_params[ref][3] = try globalParam(r, h, prev, ty, ref, 3);
            if (ty == t.AFFINE) {
                h.gm_params[ref][4] = try globalParam(r, h, prev, ty, ref, 4);
                h.gm_params[ref][5] = try globalParam(r, h, prev, ty, ref, 5);
            } else {
                h.gm_params[ref][4] = -h.gm_params[ref][3];
                h.gm_params[ref][5] = h.gm_params[ref][2];
            }
        }
        if (ty >= t.TRANSLATION) {
            h.gm_params[ref][0] = try globalParam(r, h, prev, ty, ref, 0);
            h.gm_params[ref][1] = try globalParam(r, h, prev, ty, ref, 1);
        }
    }
}

fn globalParam(r: *bits.Reader, h: *const Frame, prev: *const [t.TOTAL_REFS_PER_FRAME][6]i32, ty: u8, ref: usize, idx: usize) Error!i32 {
    var abs_bits: u5 = t.GM_ABS_ALPHA_BITS;
    var prec_bits: u5 = t.GM_ALPHA_PREC_BITS;
    if (idx < 2) {
        if (ty == t.TRANSLATION) {
            const hp: u5 = @intFromBool(!h.allow_high_precision_mv);
            abs_bits = t.GM_ABS_TRANS_ONLY_BITS - hp;
            prec_bits = t.GM_TRANS_ONLY_PREC_BITS - hp;
        } else {
            abs_bits = t.GM_ABS_TRANS_BITS;
            prec_bits = t.GM_TRANS_PREC_BITS;
        }
    }
    const prec_diff: u5 = t.WARPEDMODEL_PREC_BITS - prec_bits;
    const round: i32 = if (idx % 3 == 2) 1 << t.WARPEDMODEL_PREC_BITS else 0;
    const sub: i32 = if (idx % 3 == 2) @as(i32, 1) << prec_bits else 0;
    const mx: i32 = @as(i32, 1) << abs_bits;
    const ref_v = (prev[ref][idx] >> prec_diff) - sub;
    return ((try signedSubexpWithRef(r, -mx, mx + 1, ref_v)) << prec_diff) + round;
}

fn signedSubexpWithRef(r: *bits.Reader, low: i32, high: i32, ref: i32) Error!i32 {
    const mx = high - low;
    const rr = ref - low;
    const v = try subexp(r, @intCast(mx));
    const x = if ((rr << 1) <= mx) inverseRecenter(rr, v) else mx - 1 - inverseRecenter(mx - 1 - rr, v);
    return x + low;
}

fn subexp(r: *bits.Reader, num: u32) Error!i32 {
    var i: u5 = 0;
    var mk: u32 = 0;
    const k: u5 = 3;
    while (true) {
        const b2: u5 = if (i > 0) k + i - 1 else k;
        const a = @as(u32, 1) << b2;
        if (num <= mk + 3 * a) return @intCast(try r.ns(num - mk) + mk);
        if (try r.flag()) {
            i += 1;
            mk += a;
            if (i > 20) return error.Malformed;
        } else return @intCast(try r.f(b2) + mk);
    }
}

fn inverseRecenter(r: i32, v: i32) i32 {
    if (v > 2 * r) return v;
    if (v & 1 == 1) return r - ((v + 1) >> 1);
    return r + (v >> 1);
}

fn frameSize(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    if (h.frame_size_override) {
        h.frame_width = try r.f(s.frame_width_bits) + 1;
        h.frame_height = try r.f(s.frame_height_bits) + 1;
        if (h.frame_width > s.max_frame_width or h.frame_height > s.max_frame_height) return error.Malformed;
    } else {
        h.frame_width = s.max_frame_width;
        h.frame_height = s.max_frame_height;
    }
    try superres(r, s, h);
}

/// superres_params and compute_image_size (§5.9.8, §5.9.9).
fn superres(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    h.use_superres = if (s.enable_superres) try r.flag() else false;
    h.superres_denom = if (h.use_superres) try r.f(t.SUPERRES_DENOM_BITS) + t.SUPERRES_DENOM_MIN else t.SUPERRES_NUM;
    h.upscaled_width = h.frame_width;
    h.frame_width = @intCast((@as(u64, h.upscaled_width) * t.SUPERRES_NUM + h.superres_denom / 2) / h.superres_denom);
    // compute_image_size
    h.mi_cols = 2 * ((h.frame_width + 7) >> 3);
    h.mi_rows = 2 * ((h.frame_height + 7) >> 3);
}

fn tileLog2(blk: u32, target: u32) u32 {
    var k: u5 = 0;
    while ((@as(u64, blk) << k) < target) k += 1;
    return k;
}

fn tileInfo(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    const ti = &h.tile;
    const sb128 = s.use_128x128_superblock;
    const sb_cols: u32 = if (sb128) (h.mi_cols + 31) >> 5 else (h.mi_cols + 15) >> 4;
    const sb_rows: u32 = if (sb128) (h.mi_rows + 31) >> 5 else (h.mi_rows + 15) >> 4;
    const sb_shift: u5 = if (sb128) 5 else 4;
    const sb_size: u5 = sb_shift + 2;
    const max_tile_width_sb: u32 = @as(u32, t.MAX_TILE_WIDTH) >> sb_size;
    var max_tile_area_sb: u32 = @as(u32, t.MAX_TILE_AREA) >> (2 * sb_size);
    const min_log2_cols = tileLog2(max_tile_width_sb, sb_cols);
    const max_log2_cols = tileLog2(1, @min(sb_cols, t.MAX_TILE_COLS));
    const max_log2_rows = tileLog2(1, @min(sb_rows, t.MAX_TILE_ROWS));
    const min_log2_tiles = @max(min_log2_cols, tileLog2(max_tile_area_sb, sb_rows * sb_cols));
    if (try r.flag()) { // uniform_tile_spacing_flag
        ti.cols_log2 = min_log2_cols;
        while (ti.cols_log2 < max_log2_cols) {
            if (!try r.flag()) break;
            ti.cols_log2 += 1;
        }
        const w_sb = (sb_cols + (@as(u32, 1) << @intCast(ti.cols_log2)) - 1) >> @intCast(ti.cols_log2);
        var i: u32 = 0;
        var start: u32 = 0;
        while (start < sb_cols) : (start += w_sb) {
            if (i >= t.MAX_TILE_COLS) return error.Malformed;
            ti.mi_col_starts[i] = start << sb_shift;
            i += 1;
        }
        ti.mi_col_starts[i] = h.mi_cols;
        ti.cols = i;
        const min_log2_rows = min_log2_tiles -| ti.cols_log2;
        ti.rows_log2 = min_log2_rows;
        while (ti.rows_log2 < max_log2_rows) {
            if (!try r.flag()) break;
            ti.rows_log2 += 1;
        }
        const h_sb = (sb_rows + (@as(u32, 1) << @intCast(ti.rows_log2)) - 1) >> @intCast(ti.rows_log2);
        i = 0;
        start = 0;
        while (start < sb_rows) : (start += h_sb) {
            if (i >= t.MAX_TILE_ROWS) return error.Malformed;
            ti.mi_row_starts[i] = start << sb_shift;
            i += 1;
        }
        ti.mi_row_starts[i] = h.mi_rows;
        ti.rows = i;
    } else {
        var widest: u32 = 0;
        var start: u32 = 0;
        var i: u32 = 0;
        while (start < sb_cols) : (i += 1) {
            if (i >= t.MAX_TILE_COLS) return error.Malformed;
            ti.mi_col_starts[i] = start << sb_shift;
            const size = try r.ns(@min(sb_cols - start, max_tile_width_sb)) + 1;
            widest = @max(size, widest);
            start += size;
        }
        ti.mi_col_starts[i] = h.mi_cols;
        ti.cols = i;
        ti.cols_log2 = tileLog2(1, ti.cols);
        max_tile_area_sb = if (min_log2_tiles > 0) (sb_rows * sb_cols) >> @intCast(min_log2_tiles + 1) else sb_rows * sb_cols;
        const max_h = @max(max_tile_area_sb / widest, 1);
        start = 0;
        i = 0;
        while (start < sb_rows) : (i += 1) {
            if (i >= t.MAX_TILE_ROWS) return error.Malformed;
            ti.mi_row_starts[i] = start << sb_shift;
            start += try r.ns(@min(sb_rows - start, max_h)) + 1;
        }
        ti.mi_row_starts[i] = h.mi_rows;
        ti.rows = i;
        ti.rows_log2 = tileLog2(1, ti.rows);
    }
    ti.context_update_tile_id = 0;
    ti.size_bytes = 4;
    if (ti.cols_log2 > 0 or ti.rows_log2 > 0) {
        ti.context_update_tile_id = try r.f(@intCast(ti.rows_log2 + ti.cols_log2));
        if (ti.context_update_tile_id >= ti.cols * ti.rows) return error.Malformed;
        ti.size_bytes = @intCast(try r.f(2) + 1);
    }
}

fn deltaQ(r: *bits.Reader) Error!i32 {
    return if (try r.flag()) try r.su(7) else 0;
}

fn quantization(r: *bits.Reader, s: *const Sequence, q: *Quant) Error!void {
    q.base_q_idx = @intCast(try r.f(8));
    q.delta_q_y_dc = try deltaQ(r);
    q.delta_q_u_dc = 0;
    q.delta_q_u_ac = 0;
    q.delta_q_v_dc = 0;
    q.delta_q_v_ac = 0;
    if (s.color.num_planes > 1) {
        const diff = if (s.color.separate_uv_delta_q) try r.flag() else false;
        q.delta_q_u_dc = try deltaQ(r);
        q.delta_q_u_ac = try deltaQ(r);
        if (diff) {
            q.delta_q_v_dc = try deltaQ(r);
            q.delta_q_v_ac = try deltaQ(r);
        } else {
            q.delta_q_v_dc = q.delta_q_u_dc;
            q.delta_q_v_ac = q.delta_q_u_ac;
        }
    }
    q.using_qmatrix = try r.flag();
    q.qm_y = 0;
    q.qm_u = 0;
    q.qm_v = 0;
    if (q.using_qmatrix) {
        q.qm_y = @intCast(try r.f(4));
        q.qm_u = @intCast(try r.f(4));
        q.qm_v = if (s.color.separate_uv_delta_q) @intCast(try r.f(4)) else q.qm_u;
    }
}

/// segmentation_params (§5.9.14): with a primary reference the features it left stand unless updated.
fn segmentation(r: *bits.Reader, g: *Segmentation, primary_ref_frame: u3) Error!void {
    g.enabled = try r.flag();
    g.update_map = g.enabled;
    g.temporal_update = false;
    g.update_data = g.enabled;
    if (!g.enabled) {
        g.feature_enabled = @splat(@splat(false));
        g.feature_data = @splat(@splat(0));
    } else if (primary_ref_frame != t.PRIMARY_REF_NONE) {
        g.update_map = try r.flag();
        if (g.update_map) g.temporal_update = try r.flag();
        g.update_data = try r.flag();
    }
    if (g.enabled and g.update_data) {
        for (0..t.MAX_SEGMENTS) |i| for (0..t.SEG_LVL_MAX) |j| {
            const on = try r.flag();
            g.feature_enabled[i][j] = on;
            var v: i32 = 0;
            if (on) {
                const n: u6 = @intCast(t.Segmentation_Feature_Bits[j]);
                const limit: i32 = t.Segmentation_Feature_Max[j];
                if (t.Segmentation_Feature_Signed[j] == 1) {
                    v = std.math.clamp(try r.su(1 + n), -limit, limit);
                } else {
                    v = std.math.clamp(@as(i32, @intCast(try r.f(n))), 0, limit);
                }
            }
            g.feature_data[i][j] = v;
        };
    }
    g.seg_id_pre_skip = false;
    g.last_active_seg_id = 0;
    for (0..t.MAX_SEGMENTS) |i| for (0..t.SEG_LVL_MAX) |j| if (g.feature_enabled[i][j]) {
        g.last_active_seg_id = @intCast(i);
        if (j >= t.SEG_LVL_REF_FRAME) g.seg_id_pre_skip = true;
    };
}

/// get_qindex (§7.12.2): `ignore_delta` false uses `current` (CurrentQIndex).
pub fn qindex(h: *const Frame, ignore_delta: bool, seg: u3, current: i32) i32 {
    if (h.seg.enabled and h.seg.feature_enabled[seg][t.SEG_LVL_ALT_Q]) {
        const data = h.seg.feature_data[seg][t.SEG_LVL_ALT_Q];
        const q = (if (!ignore_delta and h.delta_q_present) current else @as(i32, h.quant.base_q_idx)) + data;
        return std.math.clamp(q, 0, 255);
    }
    if (!ignore_delta and h.delta_q_present) return current;
    return h.quant.base_q_idx;
}

fn loopFilter(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    const lf = &h.lf;
    lf.level = @splat(0);
    lf.sharpness = 0;
    lf.delta_enabled = false;
    // The deltas a primary reference left (load_previous) stand unless updated.
    if (h.coded_lossless or h.allow_intrabc) {
        lf.ref_deltas = .{ 1, 0, 0, 0, -1, 0, -1, -1 };
        lf.mode_deltas = .{ 0, 0 };
        return;
    }
    lf.level[0] = @intCast(try r.f(6));
    lf.level[1] = @intCast(try r.f(6));
    if (s.color.num_planes > 1 and (lf.level[0] != 0 or lf.level[1] != 0)) {
        lf.level[2] = @intCast(try r.f(6));
        lf.level[3] = @intCast(try r.f(6));
    }
    lf.sharpness = @intCast(try r.f(3));
    lf.delta_enabled = try r.flag();
    if (lf.delta_enabled and try r.flag()) {
        for (&lf.ref_deltas) |*d| if (try r.flag()) {
            d.* = try r.su(7);
        };
        for (&lf.mode_deltas) |*d| if (try r.flag()) {
            d.* = try r.su(7);
        };
    }
}

fn cdef(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    const c = &h.cdef;
    c.bits = 0;
    c.y_pri = @splat(0);
    c.y_sec = @splat(0);
    c.uv_pri = @splat(0);
    c.uv_sec = @splat(0);
    c.damping = 3;
    if (h.coded_lossless or h.allow_intrabc or !s.enable_cdef) return;
    c.damping = try r.f(2) + 3;
    c.bits = @intCast(try r.f(2));
    for (0..@as(usize, 1) << c.bits) |i| {
        c.y_pri[i] = try r.f(4);
        c.y_sec[i] = try r.f(2);
        if (c.y_sec[i] == 3) c.y_sec[i] += 1;
        if (s.color.num_planes > 1) {
            c.uv_pri[i] = try r.f(4);
            c.uv_sec[i] = try r.f(2);
            if (c.uv_sec[i] == 3) c.uv_sec[i] += 1;
        }
    }
}

fn restoration(r: *bits.Reader, s: *const Sequence, h: *Frame) Error!void {
    const lr = &h.lr;
    lr.types = @splat(t.RESTORE_NONE);
    lr.uses_lr = false;
    lr.unit_size = @splat(t.RESTORATION_TILESIZE_MAX);
    if (h.all_lossless or h.allow_intrabc or !s.enable_restoration) return;
    var chroma = false;
    for (0..s.color.num_planes) |i| {
        lr.types[i] = t.Remap_Lr_Type[try r.f(2)];
        if (lr.types[i] != t.RESTORE_NONE) {
            lr.uses_lr = true;
            if (i > 0) chroma = true;
        }
    }
    if (!lr.uses_lr) return;
    var shift: u32 = try r.f(1);
    if (s.use_128x128_superblock) {
        shift += 1;
    } else if (shift == 1) shift += try r.f(1);
    lr.unit_size[0] = @as(u32, t.RESTORATION_TILESIZE_MAX) >> @intCast(2 - shift);
    const uv: u5 = if (s.color.subsampling_x == 1 and s.color.subsampling_y == 1 and chroma) @intCast(try r.f(1)) else 0;
    lr.unit_size[1] = lr.unit_size[0] >> uv;
    lr.unit_size[2] = lr.unit_size[0] >> uv;
}

/// film_grain_params (§5.9.30): read in full, or loaded from a reference's (all but the seed).
fn filmGrain(r: *bits.Reader, s: *const Sequence, h: *Frame, refs: *const Refs, valid: *const [t.NUM_REF_FRAMES]bool) Error!void {
    var g: Grain = .{};
    g.apply = try r.flag();
    h.apply_grain = g.apply;
    if (!g.apply) {
        h.grain = .{};
        return;
    }
    g.seed = @intCast(try r.f(16));
    g.update = if (h.frame_type == t.INTER_FRAME) try r.flag() else true;
    if (!g.update) {
        const idx: u3 = @intCast(try r.f(3));
        // It must be one of this frame's references.
        var ok = false;
        for (h.ref_frame_idx) |x| if (x == idx) {
            ok = true;
        };
        if (!ok or !valid[idx]) return error.Malformed;
        const seed = g.seed;
        g = refs.grain[idx];
        g.seed = seed;
        g.apply = true;
        h.grain = g;
        return;
    }
    g.num_y_points = @intCast(try r.f(4));
    if (g.num_y_points > 14) return error.Malformed;
    for (0..g.num_y_points) |i| {
        g.point_y_value[i] = @intCast(try r.f(8));
        g.point_y_scaling[i] = @intCast(try r.f(8));
        if (i > 0 and g.point_y_value[i] <= g.point_y_value[i - 1]) return error.Malformed;
    }
    g.chroma_scaling_from_luma = if (s.color.mono_chrome) false else try r.flag();
    if (!(s.color.mono_chrome or g.chroma_scaling_from_luma or (s.color.subsampling_x == 1 and s.color.subsampling_y == 1 and g.num_y_points == 0))) {
        g.num_cb_points = @intCast(try r.f(4));
        if (g.num_cb_points > 10) return error.Malformed;
        for (0..g.num_cb_points) |i| {
            g.point_cb_value[i] = @intCast(try r.f(8));
            g.point_cb_scaling[i] = @intCast(try r.f(8));
            if (i > 0 and g.point_cb_value[i] <= g.point_cb_value[i - 1]) return error.Malformed;
        }
        g.num_cr_points = @intCast(try r.f(4));
        if (g.num_cr_points > 10) return error.Malformed;
        for (0..g.num_cr_points) |i| {
            g.point_cr_value[i] = @intCast(try r.f(8));
            g.point_cr_scaling[i] = @intCast(try r.f(8));
            if (i > 0 and g.point_cr_value[i] <= g.point_cr_value[i - 1]) return error.Malformed;
        }
    }
    g.grain_scaling_minus_8 = @intCast(try r.f(2));
    g.ar_coeff_lag = @intCast(try r.f(2));
    const pos_luma: usize = 2 * @as(usize, g.ar_coeff_lag) * (@as(usize, g.ar_coeff_lag) + 1);
    var pos_chroma = pos_luma;
    if (g.num_y_points > 0) {
        pos_chroma += 1;
        for (0..pos_luma) |i| g.ar_coeffs_y_plus_128[i] = @intCast(try r.f(8));
    }
    if (g.chroma_scaling_from_luma or g.num_cb_points > 0) for (0..pos_chroma) |i| {
        g.ar_coeffs_cb_plus_128[i] = @intCast(try r.f(8));
    };
    if (g.chroma_scaling_from_luma or g.num_cr_points > 0) for (0..pos_chroma) |i| {
        g.ar_coeffs_cr_plus_128[i] = @intCast(try r.f(8));
    };
    g.ar_coeff_shift_minus_6 = @intCast(try r.f(2));
    g.grain_scale_shift = @intCast(try r.f(2));
    if (g.num_cb_points > 0) {
        g.cb_mult = @intCast(try r.f(8));
        g.cb_luma_mult = @intCast(try r.f(8));
        g.cb_offset = @intCast(try r.f(9));
    }
    if (g.num_cr_points > 0) {
        g.cr_mult = @intCast(try r.f(8));
        g.cr_luma_mult = @intCast(try r.f(8));
        g.cr_offset = @intCast(try r.f(9));
    }
    g.overlap_flag = try r.flag();
    g.clip_to_restricted_range = try r.flag();
    h.grain = g;
}

test "OBUs with size fields are walked one at a time; a size past the end is Truncated" {
    // A temporal delimiter (type 2, size 0), then padding (type 15) of 2 bytes.
    const bytes = [_]u8{ 0x12, 0x00, 0x7a, 0x02, 0xaa, 0xbb };
    var it: Iterator = .{ .bytes = &bytes };
    const a = (try it.next()).?;
    try std.testing.expectEqual(2, a.kind);
    try std.testing.expectEqual(0, a.data.len);
    const b = (try it.next()).?;
    try std.testing.expectEqual(15, b.kind);
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, b.data);
    try std.testing.expectEqual(null, try it.next());
    it = .{ .bytes = &.{ 0x7a, 0x05, 0xaa } };
    try std.testing.expectError(error.Truncated, it.next());
    it = .{ .bytes = &.{0xfa} };
    try std.testing.expectError(error.Malformed, it.next());
}

test "a libaom still's sequence and frame headers" {
    var it: Iterator = .{ .bytes = @embedFile("../testdata/av1/basic_420.obu") };
    var seq: ?Sequence = null;
    var frame: ?Frame = null;
    while (try it.next()) |o| switch (o.kind) {
        t.OBU_SEQUENCE_HEADER => seq = try sequenceHeader(o.data),
        t.OBU_FRAME, t.OBU_FRAME_HEADER => frame = try frameHeader(&seq.?, o.data, o.temporal_id, o.spatial_id),
        else => {},
    };
    const s = seq.?;
    try std.testing.expect(s.still_picture);
    try std.testing.expectEqual(64, s.max_frame_width);
    try std.testing.expectEqual(48, s.max_frame_height);
    try std.testing.expectEqual(8, s.color.bit_depth);
    try std.testing.expectEqual(3, s.color.num_planes);
    try std.testing.expectEqual(1, s.color.subsampling_x);
    const h = frame.?;
    try std.testing.expectEqual(t.KEY_FRAME, h.frame_type);
    try std.testing.expectEqual(64, h.frame_width);
    try std.testing.expectEqual(16, h.mi_cols);
    try std.testing.expectEqual(12, h.mi_rows);
    try std.testing.expectEqual(1, h.tile.cols);
    try std.testing.expect(h.quant.base_q_idx > 0);
}
