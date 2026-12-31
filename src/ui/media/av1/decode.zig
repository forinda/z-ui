// SPDX-License-Identifier: MIT

//! An AV1 intra frame's tiles (§5.11, §6.10, §7.11.2, §7.12): each tile's
//! symbols read through the CDFs and contexts of §8.3, its blocks
//! predicted and reconstructed into the frame. The loop filter, CDEF and
//! loop restoration (filter.zig) then run over the whole frame.
//!
//! Inter frames' blocks take their mode info from inter.zig and their
//! prediction from mc.zig, given a `Context` of the references; intra
//! block copy predicts from the frame itself. A tile's data that runs
//! out reads as zeros, as the symbol decoder pads it: the frame still
//! decodes, its last blocks wrong.

const std = @import("std");
const t = @import("tables.zig");
const obu = @import("obu.zig");
const symbol = @import("symbol.zig");
const predict = @import("predict.zig");
const transform = @import("transform.zig");
const inter = @import("inter.zig");
const mc = @import("mc.zig");

pub const Error = obu.Error || error{ OutOfMemory, TooLarge };

pub const Plane = predict.Plane;

/// What a block left behind, per 4×4 of luma (mode info).
pub const Mi = struct {
    y_mode: u8 = t.DC_PRED,
    uv_mode: u8 = t.DC_PRED,
    size: u8 = 0,
    skip: bool = false,
    tx_size: u8 = 0,
    seg: u3 = 0,
    pal: [2]u4 = .{ 0, 0 },
    delta_lf: [4]i8 = .{ 0, 0, 0, 0 },
    // #987: inter coding.
    /// Whether this frame's block here has been decoded yet (RefFrames written).
    written: bool = false,
    is_inter: bool = false,
    skip_mode: bool = false,
    /// RefFrames: INTRA_FRAME (0), LAST_FRAME..ALTREF_FRAME, NONE (-1).
    ref_frame: [2]i8 = .{ t.INTRA_FRAME, NONE },
    mv: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } },
    interp: [2]u8 = .{ 0, 0 },
    comp_group: u1 = 0,
    compound_idx: u1 = 0,
    /// InterTxSizes: the transform size at this 4×4 (a tree's leaf for inter blocks).
    inter_tx: u8 = 0,
};

/// A motion vector, row then column, in eighths of a luma sample.
pub const Mv = [2]i32;

/// RefFrame's "none": no second reference.
pub const NONE: i8 = -1;

/// A loop restoration unit's parameters (§5.11.58).
pub const LrUnit = struct {
    kind: u8 = t.RESTORE_NONE,
    wiener: [2][3]i8 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    sgr_set: u4 = 0,
    sgr_xqd: [2]i8 = .{ 0, 0 },
};

/// The frame as its tiles leave it, before the in-loop filters.
pub const Frame = struct {
    gpa: std.mem.Allocator,
    seq: *const obu.Sequence,
    h: *const obu.Frame,
    planes: [3]Plane,
    /// Each plane's allocated size, a superblock's multiple.
    width: [3]usize,
    height: [3]usize,
    mi: []Mi,
    /// Luma 4×4s' transform types.
    tx_types: []u8,
    /// Per plane, per 4×4 of that plane: the transform size (LoopfilterTxSizes).
    lf_tx: [3][]u8,
    /// Per 64×64: its CDEF strength's index, -1 none.
    cdef_idx: []i8,
    cdef_stride: usize,
    /// Palette colours per luma 4×4, only with screen content tools.
    pal_colors: ?[][2][8]u16,
    lr: [3][]LrUnit,
    lr_cols: [3]usize,
    lr_rows: [3]usize,
    /// The tile the next tile group must start with: each tile is
    /// decoded once, in order.
    next_tile: u32 = 0,
    /// #987: the frame's CDFs as its tiles start (made new, or loaded from
    /// its primary reference by the caller), and the update tile's as it
    /// ends (`saved_cdf`, frame_end_update_cdf's source).
    cdf: *Cdfs,
    saved_cdf: *Cdfs,
    saved: bool = false,
    /// What an inter frame predicts from; null for an intra frame.
    ctx: ?*const Context = null,

    pub fn deinit(f: *Frame) void {
        f.gpa.destroy(f.cdf);
        f.gpa.destroy(f.saved_cdf);
        for (f.planes) |p| f.gpa.free(p.data);
        f.gpa.free(f.mi);
        f.gpa.free(f.tx_types);
        for (f.lf_tx) |x| f.gpa.free(x);
        f.gpa.free(f.cdef_idx);
        if (f.pal_colors) |p| f.gpa.free(p);
        for (f.lr) |x| f.gpa.free(x);
        f.* = undefined;
    }

    pub fn miAt(f: *const Frame, row: usize, col: usize) *Mi {
        return &f.mi[row * f.h.mi_cols + col];
    }

    pub fn sub(f: *const Frame, plane: usize) [2]u1 {
        if (plane == 0) return .{ 0, 0 };
        return .{ f.seq.color.subsampling_x, f.seq.color.subsampling_y };
    }
};

/// A reference picture an inter frame predicts from (#987): the frame as
/// the reference update process kept it (LrFrame, upscaled_width ×
/// frame_height).
pub const Ref = struct {
    planes: [3][]const u16,
    stride: [3]usize,
    upscaled_width: u32,
    frame_width: u32,
    frame_height: u32,
};

/// What an inter frame reads from the frames before it (#987).
pub const Context = struct {
    /// Per reference frame LAST_FRAME..ALTREF_FRAME (index ref - LAST_FRAME).
    refs: [t.REFS_PER_FRAME]Ref,
    /// MotionFieldMvs per reference frame (index ref - LAST_FRAME),
    /// (mi_rows >> 1) × (mi_cols >> 1); empty when use_ref_frame_mvs is 0.
    motion_field: [t.REFS_PER_FRAME][]const Mv = @splat(&.{}),
    /// PrevSegmentIds, mi_rows × mi_cols; empty: all 0.
    prev_segment_ids: []const u8 = &.{},
};

fn countUnits(unit: usize, size: usize) usize {
    return @max((size + (unit >> 1)) / unit, 1);
}

/// Makes the frame's buffers: planes at the frame's size rounded up to
/// whole superblocks, and its mode info. `max_pixels` bounds them first.
pub fn initFrame(gpa: std.mem.Allocator, seq: *const obu.Sequence, h: *const obu.Frame, max_pixels: u64) Error!Frame {
    const sb: usize = if (seq.use_128x128_superblock) 128 else 64;
    const mi_cols: usize = h.mi_cols;
    const mi_rows: usize = h.mi_rows;
    const w = std.mem.alignForward(usize, mi_cols * 4, sb);
    const hh = std.mem.alignForward(usize, mi_rows * 4, sb);
    // The frame as shown within the limit; its planes (whole superblocks) at most a superblock's strip more
    // along each side, so a 64 × 48 video fits a limit of 64 × 48.
    const vis: u64 = @as(u64, h.upscaled_width) * h.frame_height;
    const strips: u64 = @as(u64, sb) * (@as(u64, h.upscaled_width) + h.frame_height + sb);
    if (vis > max_pixels or @as(u64, mi_cols) * 4 * mi_rows * 4 > max_pixels + strips or @as(u64, w) * hh > max_pixels + strips) return error.TooLarge;
    var f: Frame = .{
        .gpa = gpa,
        .seq = seq,
        .h = h,
        .planes = undefined,
        .width = .{ 0, 0, 0 },
        .height = .{ 0, 0, 0 },
        .mi = &.{},
        .tx_types = &.{},
        .lf_tx = .{ &.{}, &.{}, &.{} },
        .cdef_idx = &.{},
        .cdef_stride = 0,
        .pal_colors = null,
        .lr = .{ &.{}, &.{}, &.{} },
        .lr_cols = .{ 0, 0, 0 },
        .lr_rows = .{ 0, 0, 0 },
        .cdf = try gpa.create(Cdfs),
        .saved_cdf = undefined,
    };
    f.saved_cdf = gpa.create(Cdfs) catch |e| {
        gpa.destroy(f.cdf);
        return e;
    };
    f.cdf.* = .init(h.quant.base_q_idx);
    for (&f.planes) |*p| p.* = .{ .data = &.{}, .stride = 0 };
    errdefer f.deinit();
    const planes: usize = seq.color.num_planes;
    for (0..planes) |p| {
        const s = f.sub(p);
        f.width[p] = w >> s[0];
        f.height[p] = hh >> s[1];
        f.planes[p] = .{ .data = try gpa.alloc(u16, f.width[p] * f.height[p]), .stride = f.width[p] };
        @memset(f.planes[p].data, 0);
        f.lf_tx[p] = try gpa.alloc(u8, (w / 4) * (hh / 4));
        @memset(f.lf_tx[p], 0);
    }
    f.mi = try gpa.alloc(Mi, mi_cols * mi_rows);
    @memset(f.mi, .{});
    f.tx_types = try gpa.alloc(u8, (w / 4) * (hh / 4));
    @memset(f.tx_types, t.DCT_DCT);
    f.cdef_stride = w / 64 + 1;
    f.cdef_idx = try gpa.alloc(i8, f.cdef_stride * (hh / 64 + 1));
    @memset(f.cdef_idx, -1);
    if (h.allow_screen_content_tools) {
        f.pal_colors = try gpa.alloc([2][8]u16, mi_cols * mi_rows);
        @memset(f.pal_colors.?, .{ @splat(0), @splat(0) });
    }
    for (0..planes) |p| {
        if (h.lr.types[p] == t.RESTORE_NONE) continue;
        const s = f.sub(p);
        const unit = h.lr.unit_size[p];
        f.lr_rows[p] = countUnits(unit, (h.frame_height + s[1]) >> s[1]);
        f.lr_cols[p] = countUnits(unit, (h.upscaled_width + s[0]) >> s[0]);
        f.lr[p] = try gpa.alloc(LrUnit, f.lr_rows[p] * f.lr_cols[p]);
        @memset(f.lr[p], .{});
    }
    return f;
}

fn TypeOfDefault(comptime name: []const u8) type {
    return @TypeOf(@field(t, name));
}

fn MvCdfs(comptime name: []const u8) type {
    return [t.MV_CONTEXTS][2]TypeOfDefault(name);
}

/// The CDFs a tile adapts as it reads (§8.2's Tile* copies), a frame's
/// (loaded from its primary reference or made new) and a reference's.
pub const Cdfs = struct {
    // #987: inter frames' own.
    y_mode: TypeOfDefault("Default_Y_Mode_Cdf") = t.Default_Y_Mode_Cdf,
    intrabc: TypeOfDefault("Default_Intrabc_Cdf") = t.Default_Intrabc_Cdf,
    txfm_split: TypeOfDefault("Default_Txfm_Split_Cdf") = t.Default_Txfm_Split_Cdf,
    segment_id_predicted: TypeOfDefault("Default_Segment_Id_Predicted_Cdf") = t.Default_Segment_Id_Predicted_Cdf,
    new_mv: TypeOfDefault("Default_New_Mv_Cdf") = t.Default_New_Mv_Cdf,
    zero_mv: TypeOfDefault("Default_Zero_Mv_Cdf") = t.Default_Zero_Mv_Cdf,
    ref_mv: TypeOfDefault("Default_Ref_Mv_Cdf") = t.Default_Ref_Mv_Cdf,
    drl_mode: TypeOfDefault("Default_Drl_Mode_Cdf") = t.Default_Drl_Mode_Cdf,
    is_inter: TypeOfDefault("Default_Is_Inter_Cdf") = t.Default_Is_Inter_Cdf,
    comp_mode: TypeOfDefault("Default_Comp_Mode_Cdf") = t.Default_Comp_Mode_Cdf,
    skip_mode: TypeOfDefault("Default_Skip_Mode_Cdf") = t.Default_Skip_Mode_Cdf,
    comp_ref: TypeOfDefault("Default_Comp_Ref_Cdf") = t.Default_Comp_Ref_Cdf,
    comp_bwd_ref: TypeOfDefault("Default_Comp_Bwd_Ref_Cdf") = t.Default_Comp_Bwd_Ref_Cdf,
    single_ref: TypeOfDefault("Default_Single_Ref_Cdf") = t.Default_Single_Ref_Cdf,
    compound_mode: TypeOfDefault("Default_Compound_Mode_Cdf") = t.Default_Compound_Mode_Cdf,
    interp_filter: TypeOfDefault("Default_Interp_Filter_Cdf") = t.Default_Interp_Filter_Cdf,
    motion_mode: TypeOfDefault("Default_Motion_Mode_Cdf") = t.Default_Motion_Mode_Cdf,
    mv_joint: [t.MV_CONTEXTS]TypeOfDefault("Default_Mv_Joint_Cdf") = @splat(t.Default_Mv_Joint_Cdf),
    mv_class: [t.MV_CONTEXTS]TypeOfDefault("Default_Mv_Class_Cdf") = @splat(t.Default_Mv_Class_Cdf),
    mv_class0_bit: MvCdfs("Default_Mv_Class0_Bit_Cdf") = @splat(@splat(t.Default_Mv_Class0_Bit_Cdf)),
    mv_fr: [t.MV_CONTEXTS]TypeOfDefault("Default_Mv_Fr_Cdf") = @splat(t.Default_Mv_Fr_Cdf),
    mv_class0_fr: [t.MV_CONTEXTS]TypeOfDefault("Default_Mv_Class0_Fr_Cdf") = @splat(t.Default_Mv_Class0_Fr_Cdf),
    mv_class0_hp: MvCdfs("Default_Mv_Class0_Hp_Cdf") = @splat(@splat(t.Default_Mv_Class0_Hp_Cdf)),
    mv_sign: MvCdfs("Default_Mv_Sign_Cdf") = @splat(@splat(t.Default_Mv_Sign_Cdf)),
    mv_bit: MvCdfs("Default_Mv_Bit_Cdf") = @splat(@splat(t.Default_Mv_Bit_Cdf)),
    mv_hp: MvCdfs("Default_Mv_Hp_Cdf") = @splat(@splat(t.Default_Mv_Hp_Cdf)),
    inter_tx_set1: TypeOfDefault("Default_Inter_Tx_Type_Set1_Cdf") = t.Default_Inter_Tx_Type_Set1_Cdf,
    inter_tx_set2: TypeOfDefault("Default_Inter_Tx_Type_Set2_Cdf") = t.Default_Inter_Tx_Type_Set2_Cdf,
    inter_tx_set3: TypeOfDefault("Default_Inter_Tx_Type_Set3_Cdf") = t.Default_Inter_Tx_Type_Set3_Cdf,
    use_obmc: TypeOfDefault("Default_Use_Obmc_Cdf") = t.Default_Use_Obmc_Cdf,
    inter_intra: TypeOfDefault("Default_Inter_Intra_Cdf") = t.Default_Inter_Intra_Cdf,
    comp_ref_type: TypeOfDefault("Default_Comp_Ref_Type_Cdf") = t.Default_Comp_Ref_Type_Cdf,
    uni_comp_ref: TypeOfDefault("Default_Uni_Comp_Ref_Cdf") = t.Default_Uni_Comp_Ref_Cdf,
    wedge_inter_intra: TypeOfDefault("Default_Wedge_Inter_Intra_Cdf") = t.Default_Wedge_Inter_Intra_Cdf,
    comp_group_idx: TypeOfDefault("Default_Comp_Group_Idx_Cdf") = t.Default_Comp_Group_Idx_Cdf,
    compound_idx: TypeOfDefault("Default_Compound_Idx_Cdf") = t.Default_Compound_Idx_Cdf,
    compound_type: TypeOfDefault("Default_Compound_Type_Cdf") = t.Default_Compound_Type_Cdf,
    inter_intra_mode: TypeOfDefault("Default_Inter_Intra_Mode_Cdf") = t.Default_Inter_Intra_Mode_Cdf,
    wedge_index: TypeOfDefault("Default_Wedge_Index_Cdf") = t.Default_Wedge_Index_Cdf,

    intra_frame_y_mode: TypeOfDefault("Default_Intra_Frame_Y_Mode_Cdf") = t.Default_Intra_Frame_Y_Mode_Cdf,
    uv_cfl_no: TypeOfDefault("Default_Uv_Mode_Cfl_Not_Allowed_Cdf") = t.Default_Uv_Mode_Cfl_Not_Allowed_Cdf,
    uv_cfl: TypeOfDefault("Default_Uv_Mode_Cfl_Allowed_Cdf") = t.Default_Uv_Mode_Cfl_Allowed_Cdf,
    angle_delta: TypeOfDefault("Default_Angle_Delta_Cdf") = t.Default_Angle_Delta_Cdf,
    partition_w8: TypeOfDefault("Default_Partition_W8_Cdf") = t.Default_Partition_W8_Cdf,
    partition_w16: TypeOfDefault("Default_Partition_W16_Cdf") = t.Default_Partition_W16_Cdf,
    partition_w32: TypeOfDefault("Default_Partition_W32_Cdf") = t.Default_Partition_W32_Cdf,
    partition_w64: TypeOfDefault("Default_Partition_W64_Cdf") = t.Default_Partition_W64_Cdf,
    partition_w128: TypeOfDefault("Default_Partition_W128_Cdf") = t.Default_Partition_W128_Cdf,
    segment_id: TypeOfDefault("Default_Segment_Id_Cdf") = t.Default_Segment_Id_Cdf,
    tx_8x8: TypeOfDefault("Default_Tx_8x8_Cdf") = t.Default_Tx_8x8_Cdf,
    tx_16x16: TypeOfDefault("Default_Tx_16x16_Cdf") = t.Default_Tx_16x16_Cdf,
    tx_32x32: TypeOfDefault("Default_Tx_32x32_Cdf") = t.Default_Tx_32x32_Cdf,
    tx_64x64: TypeOfDefault("Default_Tx_64x64_Cdf") = t.Default_Tx_64x64_Cdf,
    filter_intra_mode: TypeOfDefault("Default_Filter_Intra_Mode_Cdf") = t.Default_Filter_Intra_Mode_Cdf,
    filter_intra: TypeOfDefault("Default_Filter_Intra_Cdf") = t.Default_Filter_Intra_Cdf,
    skip: TypeOfDefault("Default_Skip_Cdf") = t.Default_Skip_Cdf,
    palette_y_mode: TypeOfDefault("Default_Palette_Y_Mode_Cdf") = t.Default_Palette_Y_Mode_Cdf,
    palette_uv_mode: TypeOfDefault("Default_Palette_Uv_Mode_Cdf") = t.Default_Palette_Uv_Mode_Cdf,
    palette_y_size: TypeOfDefault("Default_Palette_Y_Size_Cdf") = t.Default_Palette_Y_Size_Cdf,
    palette_uv_size: TypeOfDefault("Default_Palette_Uv_Size_Cdf") = t.Default_Palette_Uv_Size_Cdf,
    pal_y_2: TypeOfDefault("Default_Palette_Size_2_Y_Color_Cdf") = t.Default_Palette_Size_2_Y_Color_Cdf,
    pal_y_3: TypeOfDefault("Default_Palette_Size_3_Y_Color_Cdf") = t.Default_Palette_Size_3_Y_Color_Cdf,
    pal_y_4: TypeOfDefault("Default_Palette_Size_4_Y_Color_Cdf") = t.Default_Palette_Size_4_Y_Color_Cdf,
    pal_y_5: TypeOfDefault("Default_Palette_Size_5_Y_Color_Cdf") = t.Default_Palette_Size_5_Y_Color_Cdf,
    pal_y_6: TypeOfDefault("Default_Palette_Size_6_Y_Color_Cdf") = t.Default_Palette_Size_6_Y_Color_Cdf,
    pal_y_7: TypeOfDefault("Default_Palette_Size_7_Y_Color_Cdf") = t.Default_Palette_Size_7_Y_Color_Cdf,
    pal_y_8: TypeOfDefault("Default_Palette_Size_8_Y_Color_Cdf") = t.Default_Palette_Size_8_Y_Color_Cdf,
    pal_uv_2: TypeOfDefault("Default_Palette_Size_2_Uv_Color_Cdf") = t.Default_Palette_Size_2_Uv_Color_Cdf,
    pal_uv_3: TypeOfDefault("Default_Palette_Size_3_Uv_Color_Cdf") = t.Default_Palette_Size_3_Uv_Color_Cdf,
    pal_uv_4: TypeOfDefault("Default_Palette_Size_4_Uv_Color_Cdf") = t.Default_Palette_Size_4_Uv_Color_Cdf,
    pal_uv_5: TypeOfDefault("Default_Palette_Size_5_Uv_Color_Cdf") = t.Default_Palette_Size_5_Uv_Color_Cdf,
    pal_uv_6: TypeOfDefault("Default_Palette_Size_6_Uv_Color_Cdf") = t.Default_Palette_Size_6_Uv_Color_Cdf,
    pal_uv_7: TypeOfDefault("Default_Palette_Size_7_Uv_Color_Cdf") = t.Default_Palette_Size_7_Uv_Color_Cdf,
    pal_uv_8: TypeOfDefault("Default_Palette_Size_8_Uv_Color_Cdf") = t.Default_Palette_Size_8_Uv_Color_Cdf,
    delta_q: TypeOfDefault("Default_Delta_Q_Cdf") = t.Default_Delta_Q_Cdf,
    delta_lf: TypeOfDefault("Default_Delta_Lf_Cdf") = t.Default_Delta_Lf_Cdf,
    delta_lf_multi: [t.FRAME_LF_COUNT]TypeOfDefault("Default_Delta_Lf_Cdf") = @splat(t.Default_Delta_Lf_Cdf),
    intra_tx_set1: TypeOfDefault("Default_Intra_Tx_Type_Set1_Cdf") = t.Default_Intra_Tx_Type_Set1_Cdf,
    intra_tx_set2: TypeOfDefault("Default_Intra_Tx_Type_Set2_Cdf") = t.Default_Intra_Tx_Type_Set2_Cdf,
    cfl_sign: TypeOfDefault("Default_Cfl_Sign_Cdf") = t.Default_Cfl_Sign_Cdf,
    cfl_alpha: TypeOfDefault("Default_Cfl_Alpha_Cdf") = t.Default_Cfl_Alpha_Cdf,
    use_wiener: TypeOfDefault("Default_Use_Wiener_Cdf") = t.Default_Use_Wiener_Cdf,
    use_sgrproj: TypeOfDefault("Default_Use_Sgrproj_Cdf") = t.Default_Use_Sgrproj_Cdf,
    restoration_type: TypeOfDefault("Default_Restoration_Type_Cdf") = t.Default_Restoration_Type_Cdf,
    txb_skip: @TypeOf(t.Default_Txb_Skip_Cdf[0]),
    eob_16: @TypeOf(t.Default_Eob_Pt_16_Cdf[0]),
    eob_32: @TypeOf(t.Default_Eob_Pt_32_Cdf[0]),
    eob_64: @TypeOf(t.Default_Eob_Pt_64_Cdf[0]),
    eob_128: @TypeOf(t.Default_Eob_Pt_128_Cdf[0]),
    eob_256: @TypeOf(t.Default_Eob_Pt_256_Cdf[0]),
    eob_512: @TypeOf(t.Default_Eob_Pt_512_Cdf[0]),
    eob_1024: @TypeOf(t.Default_Eob_Pt_1024_Cdf[0]),
    eob_extra: @TypeOf(t.Default_Eob_Extra_Cdf[0]),
    dc_sign: @TypeOf(t.Default_Dc_Sign_Cdf[0]),
    coeff_base_eob: @TypeOf(t.Default_Coeff_Base_Eob_Cdf[0]),
    coeff_base: @TypeOf(t.Default_Coeff_Base_Cdf[0]),
    coeff_br: @TypeOf(t.Default_Coeff_Br_Cdf[0]),

    /// load_cdfs: each CDF's symbol count set back to 0.
    pub fn zeroCounters(c: *Cdfs) void {
        inline for (@typeInfo(Cdfs).@"struct".field_names) |name| zeroIn(&@field(c, name));
    }

    fn zeroIn(x: anytype) void {
        const T = @typeInfo(@TypeOf(x)).pointer.child;
        if (@typeInfo(T).array.child == u16) {
            x[x.len - 1] = 0;
        } else {
            for (x) |*e| zeroIn(e);
        }
    }

    pub fn init(base_q_idx: u8) Cdfs {
        const i: usize = if (base_q_idx <= 20) 0 else if (base_q_idx <= 60) 1 else if (base_q_idx <= 120) 2 else 3;
        return .{
            .txb_skip = t.Default_Txb_Skip_Cdf[i],
            .eob_16 = t.Default_Eob_Pt_16_Cdf[i],
            .eob_32 = t.Default_Eob_Pt_32_Cdf[i],
            .eob_64 = t.Default_Eob_Pt_64_Cdf[i],
            .eob_128 = t.Default_Eob_Pt_128_Cdf[i],
            .eob_256 = t.Default_Eob_Pt_256_Cdf[i],
            .eob_512 = t.Default_Eob_Pt_512_Cdf[i],
            .eob_1024 = t.Default_Eob_Pt_1024_Cdf[i],
            .eob_extra = t.Default_Eob_Extra_Cdf[i],
            .dc_sign = t.Default_Dc_Sign_Cdf[i],
            .coeff_base_eob = t.Default_Coeff_Base_Eob_Cdf[i],
            .coeff_base = t.Default_Coeff_Base_Cdf[i],
            .coeff_br = t.Default_Coeff_Br_Cdf[i],
        };
    }
};

fn blockW(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_Wide[b]) * 4;
}

fn blockH(b: usize) usize {
    return @as(usize, t.Num_4x4_Blocks_High[b]) * 4;
}

pub fn planeSize(bsize: usize, sx: u1, sy: u1) usize {
    return t.Subsampled_Size[bsize][sx][sy];
}

const Scan = union(enum) {
    b: []const u8,
    w: []const u16,
    fn at(s: Scan, i: usize) usize {
        return switch (s) {
            .b => |x| x[i],
            .w => |x| x[i],
        };
    }
};

fn scanOf(comptime x: anytype) Scan {
    return if (@TypeOf(x[0]) == u8) .{ .b = &x } else .{ .w = &x };
}

fn defaultScan(tx: usize) Scan {
    return switch (tx) {
        t.TX_4X4 => scanOf(t.Default_Scan_4x4),
        t.TX_4X8 => scanOf(t.Default_Scan_4x8),
        t.TX_8X4 => scanOf(t.Default_Scan_8x4),
        t.TX_8X8 => scanOf(t.Default_Scan_8x8),
        t.TX_8X16 => scanOf(t.Default_Scan_8x16),
        t.TX_16X8 => scanOf(t.Default_Scan_16x8),
        t.TX_16X16 => scanOf(t.Default_Scan_16x16),
        t.TX_16X32 => scanOf(t.Default_Scan_16x32),
        t.TX_32X16 => scanOf(t.Default_Scan_32x16),
        t.TX_4X16 => scanOf(t.Default_Scan_4x16),
        t.TX_16X4 => scanOf(t.Default_Scan_16x4),
        t.TX_8X32 => scanOf(t.Default_Scan_8x32),
        t.TX_32X8 => scanOf(t.Default_Scan_32x8),
        else => scanOf(t.Default_Scan_32x32),
    };
}

fn mrowScan(tx: usize) Scan {
    return switch (tx) {
        t.TX_4X4 => scanOf(t.Mrow_Scan_4x4),
        t.TX_4X8 => scanOf(t.Mrow_Scan_4x8),
        t.TX_8X4 => scanOf(t.Mrow_Scan_8x4),
        t.TX_8X8 => scanOf(t.Mrow_Scan_8x8),
        t.TX_8X16 => scanOf(t.Mrow_Scan_8x16),
        t.TX_16X8 => scanOf(t.Mrow_Scan_16x8),
        t.TX_16X16 => scanOf(t.Mrow_Scan_16x16),
        t.TX_4X16 => scanOf(t.Mrow_Scan_4x16),
        else => scanOf(t.Mrow_Scan_16x4),
    };
}

fn mcolScan(tx: usize) Scan {
    return switch (tx) {
        t.TX_4X4 => scanOf(t.Mcol_Scan_4x4),
        t.TX_4X8 => scanOf(t.Mcol_Scan_4x8),
        t.TX_8X4 => scanOf(t.Mcol_Scan_8x4),
        t.TX_8X8 => scanOf(t.Mcol_Scan_8x8),
        t.TX_8X16 => scanOf(t.Mcol_Scan_8x16),
        t.TX_16X8 => scanOf(t.Mcol_Scan_16x8),
        t.TX_16X16 => scanOf(t.Mcol_Scan_16x16),
        t.TX_4X16 => scanOf(t.Mcol_Scan_4x16),
        else => scanOf(t.Mcol_Scan_16x4),
    };
}

fn scanFor(tx: usize, tx_type: u8) Scan {
    if (tx == t.TX_16X64) return scanOf(t.Default_Scan_16x32);
    if (tx == t.TX_64X16) return scanOf(t.Default_Scan_32x16);
    if (t.Tx_Size_Sqr_Up[tx] == t.TX_64X64) return scanOf(t.Default_Scan_32x32);
    if (tx_type == t.IDTX) return defaultScan(tx);
    if (tx_type == t.V_DCT or tx_type == t.V_ADST or tx_type == t.V_FLIPADST) return mrowScan(tx);
    if (tx_type == t.H_DCT or tx_type == t.H_ADST or tx_type == t.H_FLIPADST) return mcolScan(tx);
    return defaultScan(tx);
}

fn txClass(tx_type: u8) u2 {
    return switch (tx_type) {
        t.V_DCT, t.V_ADST, t.V_FLIPADST => t.TX_CLASS_VERT,
        t.H_DCT, t.H_ADST, t.H_FLIPADST => t.TX_CLASS_HORIZ,
        else => t.TX_CLASS_2D,
    };
}

fn txSet(tx: usize, reduced: bool) u8 {
    const sqr = t.Tx_Size_Sqr[tx];
    const up = t.Tx_Size_Sqr_Up[tx];
    if (up > t.TX_32X32) return t.TX_SET_DCTONLY;
    if (up == t.TX_32X32) return t.TX_SET_DCTONLY;
    if (reduced) return t.TX_SET_INTRA_2;
    if (sqr == t.TX_16X16) return t.TX_SET_INTRA_2;
    return t.TX_SET_INTRA_1;
}

/// get_tx_set (§5.11.48), for an inter block or an intra one.
fn txSetFor(tx: usize, reduced: bool, is_inter: bool) u8 {
    if (!is_inter) return txSet(tx, reduced);
    const up = t.Tx_Size_Sqr_Up[tx];
    if (up > t.TX_32X32) return t.TX_SET_DCTONLY;
    if (reduced or up == t.TX_32X32) return t.TX_SET_INTER_3;
    if (t.Tx_Size_Sqr[tx] == t.TX_16X16) return t.TX_SET_INTER_2;
    return t.TX_SET_INTER_1;
}

fn findTx(w: usize, h: usize) usize {
    for (0..t.TX_SIZES_ALL) |i| if (t.Tx_Width[i] == w and t.Tx_Height[i] == h) return i;
    return t.TX_4X4;
}

pub const Tile = struct {
    f: *Frame,
    sd: symbol.Decoder,
    cdf: Cdfs,
    row_start: usize,
    row_end: usize,
    col_start: usize,
    col_end: usize,
    current_q: i32,
    /// A block no stream may have (a chroma block of no size, 4:2:2's
    /// 4×8): the tile stops there, and the frame is `Malformed`.
    broken: bool = false,
    delta_lf: [4]i32 = .{ 0, 0, 0, 0 },
    read_deltas: bool = false,
    ref_wiener: [3][2][3]i32 = undefined,
    ref_sgr: [3][2]i32 = undefined,
    /// BlockDecoded, its indexes one up (index 0 is -1).
    decoded: [3][34][34]bool = undefined,
    /// Per plane, per 4×4 column/row of that plane.
    above_level: [3][]u8,
    above_dc: [3][]u8,
    left_level: [3][]u8,
    left_dc: [3][]u8,

    // The block being decoded.
    row: usize = 0,
    col: usize = 0,
    size: u8 = 0,
    has_chroma: bool = false,
    avail_u: bool = false,
    avail_l: bool = false,
    avail_uc: bool = false,
    avail_lc: bool = false,
    skip: bool = false,
    seg: u3 = 0,
    lossless: bool = false,
    y_mode: u8 = 0,
    uv_mode: u8 = 0,
    angle_y: i32 = 0,
    angle_uv: i32 = 0,
    cfl_u: i32 = 0,
    cfl_v: i32 = 0,
    filter_mode: ?u3 = null,
    pal_y: u4 = 0,
    pal_uv: u4 = 0,
    colors: [3][8]u16 = @splat(@splat(0)),
    map_y: [64 * 64]u8 = undefined,
    map_uv: [64 * 64]u8 = undefined,
    tx_size: u8 = 0,
    max_luma_w: usize = 0,
    max_luma_h: usize = 0,
    quant: [1024]i32 = undefined,

    // #987: inter blocks (inter.zig reads their syntax, mc.zig predicts them).
    above_seg_pred: []u8,
    left_seg_pred: [32]u8 = @splat(0),
    is_inter: bool = false,
    use_intrabc: bool = false,
    skip_mode: bool = false,
    ref_frame: [2]i8 = .{ t.INTRA_FRAME, NONE },
    mv: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } },
    interp: [2]u8 = .{ 0, 0 },
    motion_mode: u8 = t.SIMPLE,
    interintra: bool = false,
    interintra_mode: u8 = 0,
    wedge_interintra: bool = false,
    wedge_index: u8 = 0,
    wedge_sign: u1 = 0,
    mask_type: u1 = 0,
    comp_group: u1 = 0,
    compound_idx: u1 = 1,
    compound_type: u8 = t.COMPOUND_AVERAGE,
    ref_mv_idx: usize = 0,
    /// find_mv_stack's results.
    stack: [t.MAX_REF_MV_STACK_SIZE][2]Mv = undefined,
    weights: [t.MAX_REF_MV_STACK_SIZE]u32 = undefined,
    num_mv_found: usize = 0,
    new_mv_count: usize = 0,
    global_mvs: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } },
    drl_ctx: [t.MAX_REF_MV_STACK_SIZE]u8 = undefined,
    new_mv_ctx: usize = 0,
    ref_mv_ctx: usize = 0,
    zero_mv_ctx: usize = 0,
    found_match: bool = false,
    close_matches: usize = 0,
    total_matches: usize = 0,
    /// find_warp_samples's results, and the local warp they make.
    num_samples: usize = 0,
    num_samples_scanned: usize = 0,
    cand_list: [t.LEAST_SQUARES_SAMPLES_MAX][4]i32 = undefined,
    local_warp: [6]i32 = undefined,
    local_valid: bool = false,
    /// Prediction scratch: two references' samples before rounding, a
    /// mask, a neighbour's overlapped prediction.
    preds: [2][128 * 128]i32 = undefined,
    mask: [128 * 128]u8 = undefined,
    mc_tmp: [mc.mc_rows * 128]i32 = undefined,

    pub fn h(tl: *const Tile) *const obu.Frame {
        return tl.f.h;
    }

    pub fn sym(tl: *Tile, cdf: []u16) u32 {
        return tl.sd.symbol(cdf);
    }

    pub fn lit(tl: *Tile, n: u5) u32 {
        return tl.sd.literal(n);
    }

    pub fn inside(tl: *const Tile, r: isize, c: isize) bool {
        return c >= @as(isize, @intCast(tl.col_start)) and c < @as(isize, @intCast(tl.col_end)) and
            r >= @as(isize, @intCast(tl.row_start)) and r < @as(isize, @intCast(tl.row_end));
    }

    pub fn mi(tl: *const Tile, r: usize, c: usize) *Mi {
        return tl.f.miAt(r, c);
    }

    pub fn sbSize(tl: *const Tile) u8 {
        return if (tl.f.seq.use_128x128_superblock) t.BLOCK_128X128 else t.BLOCK_64X64;
    }

    pub fn bd(tl: *const Tile) u5 {
        return @intCast(tl.f.seq.color.bit_depth);
    }

    pub fn segActive(tl: *const Tile, feature: usize) bool {
        return tl.h().seg.enabled and tl.h().seg.feature_enabled[tl.seg][feature];
    }

    fn decodeTile(tl: *Tile) void {
        const nplanes: usize = tl.f.seq.color.num_planes;
        @memset(tl.above_seg_pred, 0);
        for (0..nplanes) |p| {
            @memset(tl.above_level[p], 0);
            @memset(tl.above_dc[p], 0);
            for (0..2) |pass| {
                tl.ref_sgr[p][pass] = t.Sgrproj_Xqd_Mid[pass];
                for (0..t.WIENER_COEFFS) |i| tl.ref_wiener[p][pass][i] = t.Wiener_Taps_Mid[i];
            }
        }
        const sb = tl.sbSize();
        const sb4: usize = t.Num_4x4_Blocks_Wide[sb];
        var r = tl.row_start;
        while (r < tl.row_end) : (r += sb4) {
            for (0..nplanes) |p| {
                @memset(tl.left_level[p], 0);
                @memset(tl.left_dc[p], 0);
            }
            @memset(&tl.left_seg_pred, 0);
            var c = tl.col_start;
            while (c < tl.col_end) : (c += sb4) {
                tl.read_deltas = tl.h().delta_q_present;
                tl.clearCdef(r, c);
                tl.clearDecoded(r, c, sb4);
                tl.readLr(r, c, sb);
                tl.partition(r, c, sb);
            }
        }
    }

    fn clearCdef(tl: *Tile, r: usize, c: usize) void {
        const f = tl.f;
        f.cdef_idx[(r >> 4) * f.cdef_stride + (c >> 4)] = -1;
        if (f.seq.use_128x128_superblock) {
            f.cdef_idx[(r >> 4) * f.cdef_stride + (c >> 4) + 1] = -1;
            f.cdef_idx[((r >> 4) + 1) * f.cdef_stride + (c >> 4)] = -1;
            f.cdef_idx[((r >> 4) + 1) * f.cdef_stride + (c >> 4) + 1] = -1;
        }
    }

    fn clearDecoded(tl: *Tile, r: usize, c: usize, sb4: usize) void {
        for (0..tl.f.seq.color.num_planes) |p| {
            const s = tl.f.sub(p);
            const w4: isize = @intCast((tl.col_end - c) >> s[0]);
            const h4: isize = @intCast((tl.row_end - r) >> s[1]);
            var y: isize = -1;
            while (y <= @as(isize, @intCast(sb4 >> s[1]))) : (y += 1) {
                var x: isize = -1;
                while (x <= @as(isize, @intCast(sb4 >> s[0]))) : (x += 1) {
                    tl.decoded[p][@intCast(y + 1)][@intCast(x + 1)] = (y < 0 and x < w4) or (x < 0 and y < h4);
                }
            }
            tl.decoded[p][(sb4 >> s[1]) + 1][0] = false;
        }
    }

    pub fn isDecoded(tl: *const Tile, p: usize, y: isize, x: isize) bool {
        if (y < -1 or x < -1 or y > 32 or x > 32) return false;
        return tl.decoded[p][@intCast(y + 1)][@intCast(x + 1)];
    }

    fn partitionCdf(tl: *Tile, bsl: usize, ctx: usize) []u16 {
        return switch (bsl) {
            1 => &tl.cdf.partition_w8[ctx],
            2 => &tl.cdf.partition_w16[ctx],
            3 => &tl.cdf.partition_w32[ctx],
            4 => &tl.cdf.partition_w64[ctx],
            else => &tl.cdf.partition_w128[ctx],
        };
    }

    fn partition(tl: *Tile, r: usize, c: usize, bsize: u8) void {
        const f = tl.f;
        if (tl.broken or r >= f.h.mi_rows or c >= f.h.mi_cols) return;
        const ri: isize = @intCast(r);
        const ci: isize = @intCast(c);
        const avail_u = tl.inside(ri - 1, ci);
        const avail_l = tl.inside(ri, ci - 1);
        const num4: usize = t.Num_4x4_Blocks_Wide[bsize];
        const half = num4 >> 1;
        const quarter = half >> 1;
        const has_rows = r + half < f.h.mi_rows;
        const has_cols = c + half < f.h.mi_cols;
        var part: u8 = undefined;
        if (bsize < t.BLOCK_8X8) {
            part = t.PARTITION_NONE;
        } else {
            const bsl: usize = t.Mi_Width_Log2[bsize];
            const above: usize = @intFromBool(avail_u and t.Mi_Width_Log2[tl.mi(r - 1, c).size] < bsl);
            const left: usize = @intFromBool(avail_l and t.Mi_Height_Log2[tl.mi(r, c - 1).size] < bsl);
            const ctx = left * 2 + above;
            const cdf = tl.partitionCdf(bsl, ctx);
            if (has_rows and has_cols) {
                part = @intCast(tl.sym(cdf));
            } else if (has_cols or has_rows) {
                const P = struct {
                    fn d(cd: []u16, i: usize) u32 {
                        return @as(u32, cd[i]) -% (if (i == 0) 0 else @as(u32, cd[i - 1]));
                    }
                };
                // The probability of the two choices from the full CDF (§8.3.2).
                var psum: u32 = 0;
                if (has_cols) {
                    for ([_]usize{ t.PARTITION_VERT, t.PARTITION_SPLIT, t.PARTITION_HORZ_A, t.PARTITION_VERT_A, t.PARTITION_VERT_B }) |i| psum +%= P.d(cdf, i);
                    if (bsize != t.BLOCK_128X128) psum +%= P.d(cdf, t.PARTITION_VERT_4);
                } else {
                    for ([_]usize{ t.PARTITION_HORZ, t.PARTITION_SPLIT, t.PARTITION_HORZ_A, t.PARTITION_HORZ_B, t.PARTITION_VERT_A }) |i| psum +%= P.d(cdf, i);
                    if (bsize != t.BLOCK_128X128) psum +%= P.d(cdf, t.PARTITION_HORZ_4);
                }
                // A broken CDF's sum is held to one, so the CDF still is one.
                var two = [3]u16{ @intCast((@as(u32, 1) << 15) - @min(psum, 1 << 15)), 1 << 15, 0 };
                const split = tl.sym(&two) == 1;
                part = if (split) t.PARTITION_SPLIT else if (has_cols) t.PARTITION_HORZ else t.PARTITION_VERT;
            } else {
                part = t.PARTITION_SPLIT;
            }
        }
        const sub_size: u8 = t.Partition_Subsize[part][bsize];
        const split_size: u8 = t.Partition_Subsize[t.PARTITION_SPLIT][bsize];
        switch (part) {
            t.PARTITION_NONE => tl.block(r, c, sub_size),
            t.PARTITION_HORZ => {
                tl.block(r, c, sub_size);
                if (has_rows) tl.block(r + half, c, sub_size);
            },
            t.PARTITION_VERT => {
                tl.block(r, c, sub_size);
                if (has_cols) tl.block(r, c + half, sub_size);
            },
            t.PARTITION_SPLIT => {
                tl.partition(r, c, sub_size);
                tl.partition(r, c + half, sub_size);
                tl.partition(r + half, c, sub_size);
                tl.partition(r + half, c + half, sub_size);
            },
            t.PARTITION_HORZ_A => {
                tl.block(r, c, split_size);
                tl.block(r, c + half, split_size);
                tl.block(r + half, c, sub_size);
            },
            t.PARTITION_HORZ_B => {
                tl.block(r, c, sub_size);
                tl.block(r + half, c, split_size);
                tl.block(r + half, c + half, split_size);
            },
            t.PARTITION_VERT_A => {
                tl.block(r, c, split_size);
                tl.block(r + half, c, split_size);
                tl.block(r, c + half, sub_size);
            },
            t.PARTITION_VERT_B => {
                tl.block(r, c, sub_size);
                tl.block(r, c + half, split_size);
                tl.block(r + half, c + half, split_size);
            },
            t.PARTITION_HORZ_4 => {
                for (0..4) |i| if (i < 3 or r + quarter * 3 < f.h.mi_rows) tl.block(r + quarter * i, c, sub_size);
            },
            else => {
                for (0..4) |i| if (i < 3 or c + quarter * 3 < f.h.mi_cols) tl.block(r, c + quarter * i, sub_size);
            },
        }
    }

    fn block(tl: *Tile, r: usize, c: usize, bsize: u8) void {
        const f = tl.f;
        // A partition beyond the frame (HORZ_A's third, for one) isn't
        // decoded: the specification's streams never ask for it there.
        if (tl.broken or r >= f.h.mi_rows or c >= f.h.mi_cols) return;
        tl.row = r;
        tl.col = c;
        tl.size = bsize;
        const bw4: usize = t.Num_4x4_Blocks_Wide[bsize];
        const bh4: usize = t.Num_4x4_Blocks_High[bsize];
        const sx = f.seq.color.subsampling_x;
        const sy = f.seq.color.subsampling_y;
        tl.has_chroma = if (bh4 == 1 and sy == 1 and r & 1 == 0)
            false
        else if (bw4 == 1 and sx == 1 and c & 1 == 0)
            false
        else
            f.seq.color.num_planes > 1;
        const ri: isize = @intCast(r);
        const ci: isize = @intCast(c);
        tl.avail_u = tl.inside(ri - 1, ci);
        tl.avail_l = tl.inside(ri, ci - 1);
        tl.avail_uc = tl.avail_u;
        tl.avail_lc = tl.avail_l;
        if (tl.has_chroma) {
            if (sy == 1 and bh4 == 1) tl.avail_uc = tl.inside(ri - 2, ci);
            if (sx == 1 and bw4 == 1) tl.avail_lc = tl.inside(ri, ci - 2);
        } else {
            tl.avail_uc = false;
            tl.avail_lc = false;
        }
        if (tl.has_chroma and planeSize(bsize, sx, sy) == t.BLOCK_INVALID) {
            tl.broken = true;
            return;
        }
        if (f.h.frame_is_intra) tl.modeInfo() else inter.frameModeInfo(tl);
        if (tl.broken) return;
        tl.paletteTokens();
        tl.readBlockTxSize();
        if (tl.skip) tl.resetContext(bw4, bh4);
        const rows = @min(bh4, f.h.mi_rows - r);
        const cols = @min(bw4, f.h.mi_cols - c);
        const compound = tl.ref_frame[1] > t.INTRA_FRAME;
        for (0..rows) |y| for (0..cols) |x| {
            const m = tl.mi(r + y, c + x);
            m.y_mode = tl.y_mode;
            if (tl.ref_frame[0] == t.INTRA_FRAME and tl.has_chroma) m.uv_mode = tl.uv_mode;
            m.ref_frame = tl.ref_frame;
            m.written = true;
            if (tl.is_inter) {
                m.comp_group = tl.comp_group;
                m.compound_idx = tl.compound_idx;
                m.interp = tl.interp;
                m.mv[0] = tl.mv[0];
                if (compound) m.mv[1] = tl.mv[1];
            }
        };
        if (tl.is_inter) mc.computePrediction(tl);
        tl.residual();
        for (0..rows) |y| for (0..cols) |x| {
            const m = tl.mi(r + y, c + x);
            m.is_inter = tl.is_inter;
            m.skip_mode = tl.skip_mode;
            m.skip = tl.skip;
            m.tx_size = tl.tx_size;
            m.size = bsize;
            m.seg = tl.seg;
            m.pal = .{ tl.pal_y, tl.pal_uv };
            for (0..4) |i| m.delta_lf[i] = @intCast(tl.delta_lf[i]);
            if (f.pal_colors) |pc| {
                pc[(r + y) * f.h.mi_cols + c + x] = .{ tl.colors[0], tl.colors[1] };
            }
        };
    }

    fn resetContext(tl: *Tile, bw4: usize, bh4: usize) void {
        const planes: usize = if (tl.has_chroma) 3 else 1;
        for (0..planes) |p| {
            const s = tl.f.sub(p);
            for ((tl.col >> s[0])..((tl.col + bw4) >> s[0])) |i| {
                tl.above_level[p][i] = 0;
                tl.above_dc[p][i] = 0;
            }
            for ((tl.row >> s[1])..((tl.row + bh4) >> s[1])) |i| {
                tl.left_level[p][i & 31] = 0;
                tl.left_dc[p][i & 31] = 0;
            }
        }
    }

    fn modeInfo(tl: *Tile) void {
        const h_ = tl.h();
        tl.skip = false;
        tl.is_inter = false;
        tl.use_intrabc = false;
        tl.skip_mode = false;
        tl.ref_frame = .{ t.INTRA_FRAME, NONE };
        tl.motion_mode = t.SIMPLE;
        tl.interintra = false;
        tl.compound_type = t.COMPOUND_AVERAGE;
        if (h_.seg.seg_id_pre_skip) tl.segmentId();
        tl.readSkip();
        if (!h_.seg.seg_id_pre_skip) tl.segmentId();
        tl.readCdef();
        tl.readDeltaQ();
        tl.readDeltaLf();
        tl.read_deltas = false;
        if (h_.allow_intrabc and tl.sym(&tl.cdf.intrabc) == 1) {
            tl.use_intrabc = true;
            tl.is_inter = true;
            tl.y_mode = t.DC_PRED;
            tl.uv_mode = t.DC_PRED;
            tl.pal_y = 0;
            tl.pal_uv = 0;
            tl.filter_mode = null;
            tl.angle_y = 0;
            tl.angle_uv = 0;
            tl.interp = .{ t.BILINEAR, t.BILINEAR };
            inter.intraBlockCopy(tl);
            return;
        }
        const above_mode: u8 = if (tl.avail_u) tl.mi(tl.row - 1, tl.col).y_mode else t.DC_PRED;
        const left_mode: u8 = if (tl.avail_l) tl.mi(tl.row, tl.col - 1).y_mode else t.DC_PRED;
        tl.y_mode = @intCast(tl.sym(&tl.cdf.intra_frame_y_mode[t.Intra_Mode_Context[above_mode]][t.Intra_Mode_Context[left_mode]]));
        tl.intraInfo();
    }

    /// The rest of intra_frame_mode_info and intra_block_mode_info, after y_mode.
    pub fn intraInfo(tl: *Tile) void {
        const h_ = tl.h();
        tl.angle_y = tl.angleInfo(tl.y_mode);
        tl.uv_mode = t.DC_PRED;
        tl.angle_uv = 0;
        tl.cfl_u = 0;
        tl.cfl_v = 0;
        if (tl.has_chroma) {
            const cfl_ok = if (tl.lossless)
                planeSize(tl.size, tl.f.seq.color.subsampling_x, tl.f.seq.color.subsampling_y) == t.BLOCK_4X4
            else
                @max(blockW(tl.size), blockH(tl.size)) <= 32;
            tl.uv_mode = @intCast(if (cfl_ok) tl.sym(&tl.cdf.uv_cfl[tl.y_mode]) else tl.sym(&tl.cdf.uv_cfl_no[tl.y_mode]));
            if (tl.uv_mode == t.UV_CFL_PRED) tl.cflAlphas();
            tl.angle_uv = tl.angleInfo(tl.uv_mode);
        }
        tl.pal_y = 0;
        tl.pal_uv = 0;
        if (tl.size >= t.BLOCK_8X8 and blockW(tl.size) <= 64 and blockH(tl.size) <= 64 and h_.allow_screen_content_tools)
            tl.paletteModeInfo();
        tl.filter_mode = null;
        if (tl.f.seq.enable_filter_intra and tl.y_mode == t.DC_PRED and tl.pal_y == 0 and @max(blockW(tl.size), blockH(tl.size)) <= 32) {
            if (tl.sym(&tl.cdf.filter_intra[tl.size]) == 1) tl.filter_mode = @intCast(tl.sym(&tl.cdf.filter_intra_mode));
        }
    }

    fn angleInfo(tl: *Tile, mode: u8) i32 {
        if (tl.size < t.BLOCK_8X8 or mode < t.V_PRED or mode > t.D67_PRED) return 0;
        return @as(i32, @intCast(tl.sym(&tl.cdf.angle_delta[mode - t.V_PRED]))) - t.MAX_ANGLE_DELTA;
    }

    fn cflAlphas(tl: *Tile) void {
        const signs = tl.sym(&tl.cdf.cfl_sign);
        const su = (signs + 1) / 3;
        const sv = (signs + 1) % 3;
        if (su != t.CFL_SIGN_ZERO) {
            const a: i32 = @intCast(1 + tl.sym(&tl.cdf.cfl_alpha[(su - 1) * 3 + sv]));
            tl.cfl_u = if (su == t.CFL_SIGN_NEG) -a else a;
        }
        if (sv != t.CFL_SIGN_ZERO) {
            const a: i32 = @intCast(1 + tl.sym(&tl.cdf.cfl_alpha[(sv - 1) * 3 + su]));
            tl.cfl_v = if (sv == t.CFL_SIGN_NEG) -a else a;
        }
    }

    pub fn segmentId(tl: *Tile) void {
        const h_ = tl.h();
        if (!h_.seg.enabled) {
            tl.seg = 0;
        } else {
            tl.readSegmentId();
        }
        tl.lossless = h_.lossless[tl.seg];
    }

    /// read_segment_id (§5.11.9).
    pub fn readSegmentId(tl: *Tile) void {
        const h_ = tl.h();
        {
            const prev_ul: i32 = if (tl.avail_u and tl.avail_l) tl.mi(tl.row - 1, tl.col - 1).seg else -1;
            const prev_u: i32 = if (tl.avail_u) tl.mi(tl.row - 1, tl.col).seg else -1;
            const prev_l: i32 = if (tl.avail_l) tl.mi(tl.row, tl.col - 1).seg else -1;
            const pred: i32 = if (prev_u == -1) (if (prev_l == -1) 0 else prev_l) else if (prev_l == -1) prev_u else if (prev_ul == prev_u) prev_u else prev_l;
            if (tl.skip) {
                tl.seg = @intCast(pred);
            } else {
                const ctx: usize = if (prev_ul < 0) 0 else if (prev_ul == prev_u and prev_ul == prev_l) 2 else if (prev_ul == prev_u or prev_ul == prev_l or prev_u == prev_l) 1 else 0;
                const diff: i32 = @intCast(tl.sym(&tl.cdf.segment_id[ctx]));
                const v = negDeinterleave(diff, pred, @as(i32, h_.seg.last_active_seg_id) + 1);
                tl.seg = @intCast(std.math.clamp(v, 0, 7));
            }
        }
    }

    pub fn readSkip(tl: *Tile) void {
        if (tl.h().seg.seg_id_pre_skip and tl.segActive(t.SEG_LVL_SKIP)) {
            tl.skip = true;
            return;
        }
        var ctx: usize = 0;
        if (tl.avail_u) ctx += @intFromBool(tl.mi(tl.row - 1, tl.col).skip);
        if (tl.avail_l) ctx += @intFromBool(tl.mi(tl.row, tl.col - 1).skip);
        tl.skip = tl.sym(&tl.cdf.skip[ctx]) == 1;
    }

    pub fn readCdef(tl: *Tile) void {
        const h_ = tl.h();
        if (tl.skip or h_.coded_lossless or !tl.f.seq.enable_cdef or h_.allow_intrabc) return;
        const f = tl.f;
        const r = tl.row & ~@as(usize, 15);
        const c = tl.col & ~@as(usize, 15);
        const at = (r >> 4) * f.cdef_stride + (c >> 4);
        if (f.cdef_idx[at] != -1) return;
        const v: i8 = @intCast(tl.lit(h_.cdef.bits));
        const w4: usize = t.Num_4x4_Blocks_Wide[tl.size];
        const h4: usize = t.Num_4x4_Blocks_High[tl.size];
        var i = r;
        while (i < r + h4) : (i += 16) {
            var j = c;
            while (j < c + w4) : (j += 16) f.cdef_idx[(i >> 4) * f.cdef_stride + (j >> 4)] = v;
        }
    }

    pub fn readDeltaQ(tl: *Tile) void {
        const h_ = tl.h();
        if (tl.size == tl.sbSize() and tl.skip) return;
        if (!tl.read_deltas) return;
        var abs: u32 = tl.sym(&tl.cdf.delta_q);
        if (abs == t.DELTA_Q_SMALL) {
            const rem: u5 = @intCast(tl.lit(3) + 1);
            abs = tl.lit(rem) + (@as(u32, 1) << rem) + 1;
        }
        if (abs != 0) {
            const sign = tl.lit(1) == 1;
            const red: i32 = if (sign) -@as(i32, @intCast(abs)) else @intCast(abs);
            tl.current_q = std.math.clamp(tl.current_q + (red << h_.delta_q_res), 1, 255);
        }
    }

    pub fn readDeltaLf(tl: *Tile) void {
        const h_ = tl.h();
        if (tl.size == tl.sbSize() and tl.skip) return;
        if (!tl.read_deltas or !h_.delta_lf_present) return;
        const count: usize = if (h_.delta_lf_multi) (if (tl.f.seq.color.num_planes > 1) t.FRAME_LF_COUNT else t.FRAME_LF_COUNT - 2) else 1;
        for (0..count) |i| {
            const cdf: []u16 = if (h_.delta_lf_multi) &tl.cdf.delta_lf_multi[i] else &tl.cdf.delta_lf;
            var abs: u32 = tl.sym(cdf);
            if (abs == t.DELTA_LF_SMALL) {
                const n: u5 = @intCast(tl.lit(3) + 1);
                abs = tl.lit(n) + (@as(u32, 1) << n) + 1;
            }
            if (abs != 0) {
                const sign = tl.lit(1) == 1;
                const red: i32 = if (sign) -@as(i32, @intCast(abs)) else @intCast(abs);
                tl.delta_lf[i] = std.math.clamp(tl.delta_lf[i] + (red << h_.delta_lf_res), -t.MAX_LOOP_FILTER, t.MAX_LOOP_FILTER);
            }
        }
    }

    /// read_block_tx_size (§5.11.16): InterTxSizes written as it goes.
    fn readBlockTxSize(tl: *Tile) void {
        const f = tl.f;
        const bw4: usize = t.Num_4x4_Blocks_Wide[tl.size];
        const bh4: usize = t.Num_4x4_Blocks_High[tl.size];
        if (tl.h().tx_mode == t.TX_MODE_SELECT and tl.size > t.BLOCK_4X4 and tl.is_inter and !tl.skip and !tl.lossless) {
            const max_tx: u8 = t.Max_Tx_Size_Rect[tl.size];
            const tw4: usize = t.Tx_Width[max_tx] / 4;
            const th4: usize = t.Tx_Height[max_tx] / 4;
            var row = tl.row;
            while (row < tl.row + bh4) : (row += th4) {
                var col = tl.col;
                while (col < tl.col + bw4) : (col += tw4) tl.readVarTxSize(row, col, max_tx, 0);
            }
        } else {
            tl.readTxSize(!tl.skip or !tl.is_inter);
            for (tl.row..@min(tl.row + bh4, f.h.mi_rows)) |row| for (tl.col..@min(tl.col + bw4, f.h.mi_cols)) |col| {
                tl.mi(row, col).inter_tx = tl.tx_size;
            };
        }
    }

    fn readVarTxSize(tl: *Tile, row: usize, col: usize, tx: u8, depth: usize) void {
        const f = tl.f;
        if (row >= f.h.mi_rows or col >= f.h.mi_cols) return;
        var split = false;
        if (tx != t.TX_4X4 and depth != t.MAX_VARTX_DEPTH) {
            const above = tl.aboveTxWidth(row, col) < t.Tx_Width[tx];
            const left = tl.leftTxHeight(row, col) < t.Tx_Height[tx];
            const size = @min(64, @max(blockW(tl.size), blockH(tl.size)));
            const max_tx = findTx(size, size);
            const sqr_up: usize = t.Tx_Size_Sqr_Up[tx];
            const ctx = @as(usize, @intFromBool(sqr_up != max_tx)) * 3 + (t.TX_SIZES - 1 - max_tx) * 6 + @intFromBool(above) + @intFromBool(left);
            split = tl.sym(&tl.cdf.txfm_split[@min(ctx, t.TXFM_PARTITION_CONTEXTS - 1)]) == 1;
        }
        const w4: usize = t.Tx_Width[tx] / 4;
        const h4: usize = t.Tx_Height[tx] / 4;
        if (split) {
            const sub: u8 = t.Split_Tx_Size[tx];
            const sw: usize = t.Tx_Width[sub] / 4;
            const sh: usize = t.Tx_Height[sub] / 4;
            var i: usize = 0;
            while (i < h4) : (i += sh) {
                var j: usize = 0;
                while (j < w4) : (j += sw) tl.readVarTxSize(row + i, col + j, sub, depth + 1);
            }
        } else {
            for (row..@min(row + h4, f.h.mi_rows)) |r| for (col..@min(col + w4, f.h.mi_cols)) |c| {
                tl.mi(r, c).inter_tx = tx;
            };
            tl.tx_size = tx;
        }
    }

    fn aboveTxWidth(tl: *const Tile, row: usize, col: usize) usize {
        if (row == tl.row) {
            if (!tl.avail_u) return 64;
            const m = tl.mi(row - 1, col);
            if (m.skip and m.is_inter) return blockW(m.size);
        }
        return t.Tx_Width[tl.mi(row - 1, col).inter_tx];
    }

    fn leftTxHeight(tl: *const Tile, row: usize, col: usize) usize {
        if (col == tl.col) {
            if (!tl.avail_l) return 64;
            const m = tl.mi(row, col - 1);
            if (m.skip and m.is_inter) return blockH(m.size);
        }
        return t.Tx_Height[tl.mi(row, col - 1).inter_tx];
    }

    fn readTxSize(tl: *Tile, allow_select: bool) void {
        if (tl.lossless) {
            tl.tx_size = t.TX_4X4;
            return;
        }
        const max_rect: u8 = t.Max_Tx_Size_Rect[tl.size];
        const max_depth: usize = t.Max_Tx_Depth[tl.size];
        tl.tx_size = max_rect;
        if (tl.size > t.BLOCK_4X4 and allow_select and tl.h().tx_mode == t.TX_MODE_SELECT) {
            const above_w: usize = if (!tl.avail_u) 0 else if (tl.mi(tl.row - 1, tl.col).is_inter) blockW(tl.mi(tl.row - 1, tl.col).size) else tl.aboveTxWidth(tl.row, tl.col);
            const left_h: usize = if (!tl.avail_l) 0 else if (tl.mi(tl.row, tl.col - 1).is_inter) blockH(tl.mi(tl.row, tl.col - 1).size) else tl.leftTxHeight(tl.row, tl.col);
            const ctx: usize = @as(usize, @intFromBool(above_w >= t.Tx_Width[max_rect])) + @intFromBool(left_h >= t.Tx_Height[max_rect]);
            const depth = switch (max_depth) {
                4 => tl.sym(&tl.cdf.tx_64x64[ctx]),
                3 => tl.sym(&tl.cdf.tx_32x32[ctx]),
                2 => tl.sym(&tl.cdf.tx_16x16[ctx]),
                else => tl.sym(&tl.cdf.tx_8x8[ctx]),
            };
            for (0..depth) |_| tl.tx_size = t.Split_Tx_Size[tl.tx_size];
        }
    }

    fn paletteCache(tl: *Tile, plane: usize, out: *[16]u16) usize {
        const f = tl.f;
        const pc = f.pal_colors.?;
        const above_n: usize = if ((tl.row * 4) % 64 != 0 and tl.avail_u) tl.mi(tl.row - 1, tl.col).pal[plane] else 0;
        const left_n: usize = if (tl.avail_l) tl.mi(tl.row, tl.col - 1).pal[plane] else 0;
        const above = if (above_n > 0) pc[(tl.row - 1) * f.h.mi_cols + tl.col][plane][0..above_n] else &[_]u16{};
        const left = if (left_n > 0) pc[tl.row * f.h.mi_cols + tl.col - 1][plane][0..left_n] else &[_]u16{};
        var ai: usize = 0;
        var li: usize = 0;
        var n: usize = 0;
        while (ai < above.len and li < left.len) {
            const a = above[ai];
            const l = left[li];
            if (l < a) {
                if (n == 0 or l != out[n - 1]) {
                    out[n] = l;
                    n += 1;
                }
                li += 1;
            } else {
                if (n == 0 or a != out[n - 1]) {
                    out[n] = a;
                    n += 1;
                }
                ai += 1;
                if (l == a) li += 1;
            }
        }
        for (above[ai..]) |v| if (n == 0 or v != out[n - 1]) {
            out[n] = v;
            n += 1;
        };
        for (left[li..]) |v| if (n == 0 or v != out[n - 1]) {
            out[n] = v;
            n += 1;
        };
        return n;
    }

    pub fn clip1(tl: *const Tile, v: i64) u16 {
        return @intCast(std.math.clamp(v, 0, (@as(i64, 1) << tl.bd()) - 1));
    }

    fn readColors(tl: *Tile, plane: usize, size: usize, y_plane: bool) void {
        var cache: [16]u16 = undefined;
        const n = tl.paletteCache(plane, &cache);
        const colors = &tl.colors[plane];
        var idx: usize = 0;
        var i: usize = 0;
        while (i < n and idx < size) : (i += 1) {
            if (tl.lit(1) == 1) {
                colors[idx] = cache[i];
                idx += 1;
            }
        }
        if (idx < size) {
            colors[idx] = @intCast(tl.lit(tl.bd()));
            idx += 1;
        }
        var bits_: u5 = 0;
        if (idx < size) bits_ = @intCast(tl.bd() - 3 + tl.lit(2));
        while (idx < size) : (idx += 1) {
            var delta: i64 = tl.lit(bits_);
            if (y_plane) delta += 1;
            colors[idx] = tl.clip1(@as(i64, colors[idx - 1]) + delta);
            const range = (@as(i64, 1) << tl.bd()) - colors[idx] - @intFromBool(y_plane);
            bits_ = @min(bits_, ceilLog2(range));
        }
        std.mem.sort(u16, colors[0..size], {}, std.sort.asc(u16));
    }

    fn paletteModeInfo(tl: *Tile) void {
        const bctx: usize = @as(usize, t.Mi_Width_Log2[tl.size]) + t.Mi_Height_Log2[tl.size] - 2;
        if (tl.y_mode == t.DC_PRED) {
            var ctx: usize = 0;
            if (tl.avail_u and tl.mi(tl.row - 1, tl.col).pal[0] > 0) ctx += 1;
            if (tl.avail_l and tl.mi(tl.row, tl.col - 1).pal[0] > 0) ctx += 1;
            if (tl.sym(&tl.cdf.palette_y_mode[bctx][ctx]) == 1) {
                tl.pal_y = @intCast(tl.sym(&tl.cdf.palette_y_size[bctx]) + 2);
                tl.readColors(0, tl.pal_y, true);
            }
        }
        if (tl.has_chroma and tl.uv_mode == t.DC_PRED) {
            if (tl.sym(&tl.cdf.palette_uv_mode[@intFromBool(tl.pal_y > 0)]) == 1) {
                tl.pal_uv = @intCast(tl.sym(&tl.cdf.palette_uv_size[bctx]) + 2);
                tl.readColors(1, tl.pal_uv, false);
                const bd_ = tl.bd();
                if (tl.lit(1) == 1) {
                    const bits_: u5 = @intCast(bd_ - 4 + tl.lit(2));
                    const max_val = @as(i64, 1) << bd_;
                    tl.colors[2][0] = @intCast(tl.lit(bd_));
                    for (1..tl.pal_uv) |idx| {
                        var d: i64 = tl.lit(bits_);
                        if (d != 0 and tl.lit(1) == 1) d = -d;
                        var val = @as(i64, tl.colors[2][idx - 1]) + d;
                        if (val < 0) val += max_val;
                        if (val >= max_val) val -= max_val;
                        tl.colors[2][idx] = tl.clip1(val);
                    }
                } else {
                    for (0..tl.pal_uv) |idx| tl.colors[2][idx] = @intCast(tl.lit(bd_));
                }
            }
        }
    }

    fn colorCdf(tl: *Tile, uv: bool, n: usize, ctx: usize) []u16 {
        const c = &tl.cdf;
        return if (!uv) switch (n) {
            2 => &c.pal_y_2[ctx],
            3 => &c.pal_y_3[ctx],
            4 => &c.pal_y_4[ctx],
            5 => &c.pal_y_5[ctx],
            6 => &c.pal_y_6[ctx],
            7 => &c.pal_y_7[ctx],
            else => &c.pal_y_8[ctx],
        } else switch (n) {
            2 => &c.pal_uv_2[ctx],
            3 => &c.pal_uv_3[ctx],
            4 => &c.pal_uv_4[ctx],
            5 => &c.pal_uv_5[ctx],
            6 => &c.pal_uv_6[ctx],
            7 => &c.pal_uv_7[ctx],
            else => &c.pal_uv_8[ctx],
        };
    }

    fn readMap(tl: *Tile, map: *[64 * 64]u8, n: usize, bw: usize, bh: usize, ow: usize, oh: usize, uv: bool) void {
        map[0] = @intCast(tl.ns(@intCast(n)));
        var i: usize = 1;
        while (i < oh + ow - 1) : (i += 1) {
            var j: isize = @intCast(@min(i, ow - 1));
            const lo: isize = @max(0, @as(isize, @intCast(i)) - @as(isize, @intCast(oh)) + 1);
            while (j >= lo) : (j -= 1) {
                const ju: usize = @intCast(j);
                const r = i - ju;
                var order: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
                const hash = colorContext(map, r, ju, n, &order);
                const ctx: usize = @intCast(t.Palette_Color_Context[hash]);
                const v = tl.sym(tl.colorCdf(uv, n, ctx));
                map[r * 64 + ju] = order[@min(v, 7)];
            }
        }
        for (0..oh) |y| for (ow..bw) |x| {
            map[y * 64 + x] = map[y * 64 + ow - 1];
        };
        for (oh..bh) |y| for (0..bw) |x| {
            map[y * 64 + x] = map[(oh - 1) * 64 + x];
        };
    }

    pub fn ns(tl: *Tile, n: u32) u32 {
        const w: u5 = @intCast(std.math.log2_int(u32, n) + 1);
        const m = (@as(u32, 1) << w) - n;
        const v = tl.lit(w - 1);
        if (v < m) return v;
        return (v << 1) - m + tl.lit(1);
    }

    fn paletteTokens(tl: *Tile) void {
        const f = tl.f;
        const bh = blockH(tl.size);
        const bw = blockW(tl.size);
        const oh = @min(bh, (f.h.mi_rows - tl.row) * 4);
        const ow = @min(bw, (f.h.mi_cols - tl.col) * 4);
        if (tl.pal_y > 0) tl.readMap(&tl.map_y, tl.pal_y, bw, bh, ow, oh, false);
        if (tl.pal_uv > 0) {
            const sx = f.seq.color.subsampling_x;
            const sy = f.seq.color.subsampling_y;
            var cbw = bw >> sx;
            var cbh = bh >> sy;
            var cow = ow >> sx;
            var coh = oh >> sy;
            if (cbw < 4) {
                cbw += 2;
                cow += 2;
            }
            if (cbh < 4) {
                cbh += 2;
                coh += 2;
            }
            tl.readMap(&tl.map_uv, tl.pal_uv, cbw, cbh, cow, coh, true);
        }
    }

    fn txSizeOf(tl: *const Tile, plane: usize) u8 {
        if (tl.lossless) return t.TX_4X4;
        if (plane == 0) return tl.tx_size;
        const s = tl.f.sub(plane);
        const uv: u8 = t.Max_Tx_Size_Rect[planeSize(tl.size, s[0], s[1])];
        if (t.Tx_Width[uv] == 64 or t.Tx_Height[uv] == 64) {
            if (t.Tx_Width[uv] == 16) return t.TX_16X32;
            if (t.Tx_Height[uv] == 16) return t.TX_32X16;
            return t.TX_32X32;
        }
        return uv;
    }

    fn residual(tl: *Tile) void {
        const wc = @max(1, blockW(tl.size) >> 6);
        const hc = @max(1, blockH(tl.size) >> 6);
        const chunk_size: u8 = if (wc > 1 or hc > 1) t.BLOCK_64X64 else tl.size;
        for (0..hc) |cy| for (0..wc) |cx| {
            const planes: usize = if (tl.has_chroma) 3 else 1;
            for (0..planes) |p| {
                const tx = tl.txSizeOf(p);
                const step_x: usize = t.Tx_Width[tx] >> 2;
                const step_y: usize = t.Tx_Height[tx] >> 2;
                const s = tl.f.sub(p);
                const psz = planeSize(chunk_size, s[0], s[1]);
                const n4w: usize = t.Num_4x4_Blocks_Wide[psz];
                const n4h: usize = t.Num_4x4_Blocks_High[psz];
                const base_x = (tl.col >> s[0]) * 4;
                const base_y = (tl.row >> s[1]) * 4;
                if (tl.is_inter and !tl.lossless and p == 0) {
                    tl.transformTree((tl.col + (cx << 4)) * 4, (tl.row + (cy << 4)) * 4, n4w * 4, n4h * 4);
                    continue;
                }
                var y: usize = 0;
                while (y < n4h) : (y += step_y) {
                    var x: usize = 0;
                    while (x < n4w) : (x += step_x)
                        tl.transformBlock(p, base_x, base_y, tx, x + ((cx << 4) >> s[0]), y + ((cy << 4) >> s[1]));
                }
            }
        };
    }

    fn transformTree(tl: *Tile, x: usize, y: usize, w: usize, hh: usize) void {
        const f = tl.f;
        if (x >= f.h.mi_cols * 4 or y >= f.h.mi_rows * 4) return;
        const luma: u8 = tl.mi(y >> 2, x >> 2).inter_tx;
        if (w <= t.Tx_Width[luma] and hh <= t.Tx_Height[luma]) {
            tl.transformBlock(0, x, y, @intCast(findTx(w, hh)), 0, 0);
        } else if (w > hh) {
            tl.transformTree(x, y, w / 2, hh);
            tl.transformTree(x + w / 2, y, w / 2, hh);
        } else if (w < hh) {
            tl.transformTree(x, y, w, hh / 2);
            tl.transformTree(x, y + hh / 2, w, hh / 2);
        } else {
            tl.transformTree(x, y, w / 2, hh / 2);
            tl.transformTree(x + w / 2, y, w / 2, hh / 2);
            tl.transformTree(x, y + hh / 2, w / 2, hh / 2);
            tl.transformTree(x + w / 2, y + hh / 2, w / 2, hh / 2);
        }
    }

    fn smoothAt(tl: *const Tile, r: usize, c: usize, plane: usize) bool {
        const m = tl.mi(r, c);
        const mode = if (plane == 0) m.y_mode else m.uv_mode;
        return mode == t.SMOOTH_PRED or mode == t.SMOOTH_V_PRED or mode == t.SMOOTH_H_PRED;
    }

    pub fn filterType(tl: *const Tile, plane: usize) bool {
        const sx = tl.f.seq.color.subsampling_x;
        const sy = tl.f.seq.color.subsampling_y;
        var above = false;
        var left = false;
        if (if (plane == 0) tl.avail_u else tl.avail_uc) {
            var r = tl.row - 1;
            var c = tl.col;
            if (plane > 0) {
                if (sx == 1 and tl.col & 1 == 0) c += 1;
                if (sy == 1 and tl.row & 1 == 1) r -= 1;
            }
            above = tl.smoothAt(r, @min(c, tl.f.h.mi_cols - 1), plane);
        }
        if (if (plane == 0) tl.avail_l else tl.avail_lc) {
            var r = tl.row;
            var c = tl.col - 1;
            if (plane > 0) {
                if (sx == 1 and tl.col & 1 == 1) c -= 1;
                if (sy == 1 and tl.row & 1 == 0) r += 1;
            }
            left = tl.smoothAt(@min(r, tl.f.h.mi_rows - 1), c, plane);
        }
        return above or left;
    }

    fn transformBlock(tl: *Tile, plane: usize, base_x: usize, base_y: usize, tx: u8, x: usize, y: usize) void {
        const f = tl.f;
        const s = f.sub(plane);
        const start_x = base_x + 4 * x;
        const start_y = base_y + 4 * y;
        const row = (start_y << s[1]) >> 2;
        const col = (start_x << s[0]) >> 2;
        const mask: usize = if (f.seq.use_128x128_superblock) 31 else 15;
        const sb_row = row & mask;
        const sb_col = col & mask;
        const step_x: usize = t.Tx_Width[tx] >> 2;
        const step_y: usize = t.Tx_Height[tx] >> 2;
        const max_x = (f.h.mi_cols * 4) >> s[0];
        const max_y = (f.h.mi_rows * 4) >> s[1];
        if (start_x >= max_x or start_y >= max_y) return;
        const pl = f.planes[plane];
        const pal = if (plane == 0) tl.pal_y else tl.pal_uv;
        if (tl.is_inter) {
            // Predicted already (mc.computePrediction).
        } else if (pal > 0) {
            const w: usize = t.Tx_Width[tx];
            const hh: usize = t.Tx_Height[tx];
            const map = if (plane == 0) &tl.map_y else &tl.map_uv;
            for (0..hh) |i| for (0..w) |j| {
                pl.put(start_x + j, start_y + i, tl.colors[plane][map[(y * 4 + i) * 64 + x * 4 + j] & 7]);
            };
        } else {
            const is_cfl = plane > 0 and tl.uv_mode == t.UV_CFL_PRED;
            const mode: u8 = if (plane == 0) tl.y_mode else if (is_cfl) t.DC_PRED else tl.uv_mode;
            const log2w: u3 = @intCast(t.Tx_Width_Log2[tx]);
            const log2h: u3 = @intCast(t.Tx_Height_Log2[tx]);
            const ry: isize = @intCast(sb_row >> s[1]);
            const rx: isize = @intCast(sb_col >> s[0]);
            predict.intra(.{
                .plane = pl,
                .max_x = max_x - 1,
                .max_y = max_y - 1,
                .bit_depth = tl.bd(),
                .have_left = (if (plane == 0) tl.avail_l else tl.avail_lc) or x > 0,
                .have_above = (if (plane == 0) tl.avail_u else tl.avail_uc) or y > 0,
                .have_above_right = tl.isDecoded(plane, ry - 1, rx + @as(isize, @intCast(step_x))),
                .have_below_left = tl.isDecoded(plane, ry + @as(isize, @intCast(step_y)), rx - 1),
                .angle_delta = if (plane == 0) tl.angle_y else tl.angle_uv,
                .filter_mode = if (plane == 0) tl.filter_mode else null,
                .edge_filter = f.seq.enable_intra_edge_filter,
                .smooth_near = if (f.seq.enable_intra_edge_filter) tl.filterType(plane) else false,
            }, start_x, start_y, mode, log2w, log2h);
            if (is_cfl) {
                predict.cfl(pl, f.planes[0], start_x, start_y, log2w, log2h, s[0], s[1], tl.max_luma_w, tl.max_luma_h, if (plane == 1) tl.cfl_u else tl.cfl_v, tl.bd());
            }
        }
        if (plane == 0 and !tl.is_inter) {
            tl.max_luma_w = start_x + step_x * 4;
            tl.max_luma_h = start_y + step_y * 4;
        }
        if (!tl.skip) {
            const eob = tl.coeffs(plane, start_x, start_y, tx);
            if (eob > 0) tl.reconstruct(plane, start_x, start_y, tx);
        }
        const lstride = f.width[0] / 4;
        for (0..step_y) |i| for (0..step_x) |j| {
            const ly = (row >> s[1]) + i;
            const lx = (col >> s[0]) + j;
            if (ly * lstride + lx < f.lf_tx[plane].len) f.lf_tx[plane][ly * lstride + lx] = tx;
            const dy = (sb_row >> s[1]) + i + 1;
            const dx = (sb_col >> s[0]) + j + 1;
            if (dy < 34 and dx < 34) tl.decoded[plane][dy][dx] = true;
        };
    }

    fn txTypeOf(tl: *const Tile, plane: usize, tx: u8, x4: usize, y4: usize) u8 {
        if (tl.lossless or t.Tx_Size_Sqr_Up[tx] > t.TX_32X32) return t.DCT_DCT;
        const set = txSetFor(tx, tl.h().reduced_tx_set, tl.is_inter);
        if (plane == 0) return tl.f.tx_types[y4 * (tl.f.width[0] / 4) + x4];
        if (tl.is_inter) {
            const s = tl.f.sub(plane);
            const lx = @max(tl.col, x4 << s[0]);
            const ly = @max(tl.row, y4 << s[1]);
            const ty = tl.f.tx_types[ly * (tl.f.width[0] / 4) + lx];
            if (t.Tx_Type_In_Set_Inter[set][ty] == 0) return t.DCT_DCT;
            return ty;
        }
        const ty: u8 = t.Mode_To_Txfm[tl.uv_mode];
        if (t.Tx_Type_In_Set_Intra[set][ty] == 0) return t.DCT_DCT;
        return ty;
    }

    fn readTxType(tl: *Tile, x4: usize, y4: usize, tx: u8) void {
        const h_ = tl.h();
        const set = txSetFor(tx, h_.reduced_tx_set, tl.is_inter);
        var ty: u8 = t.DCT_DCT;
        const q = if (h_.seg.enabled) obu.qindex(h_, true, tl.seg, tl.current_q) else h_.quant.base_q_idx;
        if (set > 0 and q > 0 and tl.is_inter) {
            const sqr = t.Tx_Size_Sqr[tx];
            ty = switch (set) {
                t.TX_SET_INTER_1 => t.Tx_Type_Inter_Inv_Set1[tl.sym(&tl.cdf.inter_tx_set1[@min(sqr, 1)])],
                t.TX_SET_INTER_2 => t.Tx_Type_Inter_Inv_Set2[tl.sym(&tl.cdf.inter_tx_set2)],
                else => t.Tx_Type_Inter_Inv_Set3[tl.sym(&tl.cdf.inter_tx_set3[@min(sqr, 3)])],
            };
        } else if (set > 0 and q > 0) {
            const dir: u8 = if (tl.filter_mode) |fm| t.Filter_Intra_Mode_To_Intra_Dir[fm] else tl.y_mode;
            const sqr = t.Tx_Size_Sqr[tx];
            if (set == t.TX_SET_INTRA_1) {
                ty = t.Tx_Type_Intra_Inv_Set1[tl.sym(&tl.cdf.intra_tx_set1[@min(sqr, 1)][dir])];
            } else {
                ty = t.Tx_Type_Intra_Inv_Set2[tl.sym(&tl.cdf.intra_tx_set2[@min(sqr, 2)][dir])];
            }
        }
        const stride = tl.f.width[0] / 4;
        for (0..(t.Tx_Width[tx] >> 2)) |i| for (0..(t.Tx_Height[tx] >> 2)) |j| {
            tl.f.tx_types[(y4 + j) * stride + x4 + i] = ty;
        };
    }

    fn coeffs(tl: *Tile, plane: usize, start_x: usize, start_y: usize, tx: u8) usize {
        const f = tl.f;
        const x4 = start_x >> 2;
        const y4 = start_y >> 2;
        const w4: usize = t.Tx_Width[tx] >> 2;
        const h4: usize = t.Tx_Height[tx] >> 2;
        const tx_ctx: usize = (@as(usize, t.Tx_Size_Sqr[tx]) + t.Tx_Size_Sqr_Up[tx] + 1) >> 1;
        const ptype: usize = @intFromBool(plane > 0);
        const seg_eob: usize = if (tx == t.TX_16X64 or tx == t.TX_64X16) 512 else @min(1024, @as(usize, t.Tx_Width[tx]) * t.Tx_Height[tx]);
        @memset(tl.quant[0..seg_eob], 0);
        const s = f.sub(plane);
        var max_x4: usize = f.h.mi_cols;
        var max_y4: usize = f.h.mi_rows;
        if (plane > 0) {
            max_x4 >>= s[0];
            max_y4 >>= s[1];
        }
        // all_zero's context (§8.3.2).
        const w: usize = t.Tx_Width[tx];
        const hh: usize = t.Tx_Height[tx];
        const bsize = planeSize(tl.size, s[0], s[1]);
        const bw = blockW(bsize);
        const bh = blockH(bsize);
        var ctx: usize = 0;
        if (plane == 0) {
            var top: usize = 0;
            var left: usize = 0;
            for (0..w4) |k| if (x4 + k < max_x4) {
                top = @max(top, tl.above_level[0][x4 + k]);
            };
            for (0..h4) |k| if (y4 + k < max_y4) {
                left = @max(left, tl.left_level[0][(y4 + k) & 31]);
            };
            ctx = if (bw == w and bh == hh) 0 else if (top == 0 and left == 0) 1 else if (top == 0 or left == 0) 2 + @as(usize, @intFromBool(@max(top, left) > 3)) else if (@max(top, left) <= 3) 4 else if (@min(top, left) <= 3) 5 else 6;
        } else {
            var above: u8 = 0;
            var left: u8 = 0;
            for (0..w4) |k| if (x4 + k < max_x4) {
                above |= tl.above_level[plane][x4 + k] | tl.above_dc[plane][x4 + k];
            };
            for (0..h4) |k| if (y4 + k < max_y4) {
                left |= tl.left_level[plane][(y4 + k) & 31] | tl.left_dc[plane][(y4 + k) & 31];
            };
            ctx = 7 + @as(usize, @intFromBool(above != 0)) + @intFromBool(left != 0);
            if (bw * bh > w * hh) ctx += 3;
        }
        var eob: usize = 0;
        var cul: u32 = 0;
        var dc_cat: u8 = 0;
        if (tl.sym(&tl.cdf.txb_skip[tx_ctx][ctx]) == 1) {
            if (plane == 0) {
                const stride = f.width[0] / 4;
                for (0..w4) |i| for (0..h4) |j| {
                    f.tx_types[(y4 + j) * stride + x4 + i] = t.DCT_DCT;
                };
            }
        } else {
            if (plane == 0) tl.readTxType(x4, y4, tx);
            const ty = tl.txTypeOf(plane, tx, x4, y4);
            const scan = scanFor(tx, ty);
            const eob_ms = @as(usize, @min(t.Tx_Width_Log2[tx], 5)) + @min(t.Tx_Height_Log2[tx], 5) - 4;
            const cls = txClass(ty);
            const ectx: usize = if (cls == t.TX_CLASS_2D) 0 else 1;
            const eob_pt: u32 = 1 + switch (eob_ms) {
                0 => tl.sym(&tl.cdf.eob_16[ptype][ectx]),
                1 => tl.sym(&tl.cdf.eob_32[ptype][ectx]),
                2 => tl.sym(&tl.cdf.eob_64[ptype][ectx]),
                3 => tl.sym(&tl.cdf.eob_128[ptype][ectx]),
                4 => tl.sym(&tl.cdf.eob_256[ptype][ectx]),
                5 => tl.sym(&tl.cdf.eob_512[ptype]),
                else => tl.sym(&tl.cdf.eob_1024[ptype]),
            };
            eob = if (eob_pt < 2) eob_pt else (@as(usize, 1) << @intCast(eob_pt - 2)) + 1;
            if (eob_pt >= 3) {
                const shift: u5 = @intCast(eob_pt - 3);
                if (tl.sym(&tl.cdf.eob_extra[tx_ctx][ptype][eob_pt - 3]) == 1) eob += @as(usize, 1) << shift;
                var i: u32 = 1;
                while (i < eob_pt - 2) : (i += 1) {
                    const sh: u5 = @intCast(eob_pt - 2 - 1 - i);
                    if (tl.lit(1) == 1) eob += @as(usize, 1) << sh;
                }
            }
            eob = @min(eob, seg_eob);
            const adj: usize = t.Adjusted_Tx_Size[tx];
            const bwl: u3 = @intCast(t.Tx_Width_Log2[adj]);
            const height: usize = t.Tx_Height[adj];
            const width = @as(usize, 1) << bwl;
            var c: usize = eob;
            while (c > 0) {
                c -= 1;
                const pos = scan.at(c);
                var level: i32 = undefined;
                if (c == eob - 1) {
                    const bctx: usize = if (c == 0) 0 else if (c <= (height << bwl) / 8) 1 else if (c <= (height << bwl) / 4) 2 else 3;
                    level = @intCast(tl.sym(&tl.cdf.coeff_base_eob[tx_ctx][ptype][bctx]) + 1);
                } else {
                    level = @intCast(tl.sym(&tl.cdf.coeff_base[tx_ctx][ptype][baseCtx(&tl.quant, tx, cls, pos, bwl, width, height)]));
                }
                if (level > t.NUM_BASE_LEVELS) {
                    const bctx = brCtx(&tl.quant, cls, pos, bwl, width, height);
                    for (0..t.COEFF_BASE_RANGE / (t.BR_CDF_SIZE - 1)) |_| {
                        const br: i32 = @intCast(tl.sym(&tl.cdf.coeff_br[@min(tx_ctx, t.TX_32X32)][ptype][bctx]));
                        level += br;
                        if (br < t.BR_CDF_SIZE - 1) break;
                    }
                }
                tl.quant[pos] = level;
            }
            for (0..eob) |ci| {
                const pos = scan.at(ci);
                var sign = false;
                if (tl.quant[pos] != 0) {
                    if (ci == 0) {
                        sign = tl.sym(&tl.cdf.dc_sign[ptype][tl.dcSignCtx(plane, x4, y4, w4, h4, max_x4, max_y4)]) == 1;
                    } else {
                        sign = tl.lit(1) == 1;
                    }
                }
                if (tl.quant[pos] > t.NUM_BASE_LEVELS + t.COEFF_BASE_RANGE) {
                    var length: u32 = 0;
                    while (true) {
                        length += 1;
                        if (tl.lit(1) == 1) break;
                        // A Golomb code past 32 bits isn't any value's.
                        if (length >= 32) break;
                    }
                    var xv: u64 = 1;
                    var i: u32 = length;
                    while (i >= 2) : (i -= 1) xv = (xv << 1) | tl.lit(1);
                    tl.quant[pos] = @intCast((xv + t.COEFF_BASE_RANGE + t.NUM_BASE_LEVELS) & 0xFFFFF);
                }
                if (pos == 0 and tl.quant[pos] > 0) dc_cat = if (sign) 1 else 2;
                tl.quant[pos] &= 0xFFFFF;
                cul +|= @intCast(tl.quant[pos]);
                if (sign) tl.quant[pos] = -tl.quant[pos];
            }
            cul = @min(63, cul);
        }
        for (0..w4) |i| if (x4 + i < tl.above_level[plane].len) {
            tl.above_level[plane][x4 + i] = @intCast(cul);
            tl.above_dc[plane][x4 + i] = dc_cat;
        };
        for (0..h4) |i| {
            tl.left_level[plane][(y4 + i) & 31] = @intCast(cul);
            tl.left_dc[plane][(y4 + i) & 31] = dc_cat;
        }
        return eob;
    }

    fn dcSignCtx(tl: *const Tile, plane: usize, x4: usize, y4: usize, w4: usize, h4: usize, max_x4: usize, max_y4: usize) usize {
        var s: i32 = 0;
        for (0..w4) |k| if (x4 + k < max_x4) {
            const v = tl.above_dc[plane][x4 + k];
            if (v == 1) s -= 1 else if (v == 2) s += 1;
        };
        for (0..h4) |k| if (y4 + k < max_y4) {
            const v = tl.left_dc[plane][(y4 + k) & 31];
            if (v == 1) s -= 1 else if (v == 2) s += 1;
        };
        return if (s < 0) 1 else if (s > 0) 2 else 0;
    }

    fn dequant(tl: *const Tile, plane: usize, dc: bool) i64 {
        const h_ = tl.h();
        const q = obu.qindex(h_, false, tl.seg, tl.current_q);
        const b = q + if (dc) switch (plane) {
            0 => h_.quant.delta_q_y_dc,
            1 => h_.quant.delta_q_u_dc,
            else => h_.quant.delta_q_v_dc,
        } else switch (plane) {
            0 => 0,
            1 => h_.quant.delta_q_u_ac,
            else => h_.quant.delta_q_v_ac,
        };
        const i: usize = @intCast(std.math.clamp(b, 0, 255));
        const depth: usize = (tl.bd() - 8) >> 1;
        return if (dc) t.Dc_Qlookup[depth][i] else t.Ac_Qlookup[depth][i];
    }

    fn reconstruct(tl: *Tile, plane: usize, x: usize, y: usize, tx: u8) void {
        const f = tl.f;
        const h_ = tl.h();
        const ty = tl.txTypeOf(plane, tx, x >> 2, y >> 2);
        const denom: i64 = switch (tx) {
            t.TX_32X32, t.TX_16X32, t.TX_32X16, t.TX_16X64, t.TX_64X16 => 2,
            t.TX_64X64, t.TX_32X64, t.TX_64X32 => 4,
            else => 1,
        };
        const log2w: u3 = @intCast(t.Tx_Width_Log2[tx]);
        const log2h: u3 = @intCast(t.Tx_Height_Log2[tx]);
        const w = @as(usize, 1) << log2w;
        const hh = @as(usize, 1) << log2h;
        const tw = @min(32, w);
        const th = @min(32, hh);
        const flip_ud = ty == t.FLIPADST_DCT or ty == t.FLIPADST_ADST or ty == t.V_FLIPADST or ty == t.FLIPADST_FLIPADST;
        const flip_lr = ty == t.DCT_FLIPADST or ty == t.ADST_FLIPADST or ty == t.H_FLIPADST or ty == t.FLIPADST_FLIPADST;
        const qm_level: u4 = h_.seg_qm_level[plane][tl.seg];
        const use_qm = h_.quant.using_qmatrix and ty < t.IDTX and qm_level < 15;
        const dc_q = tl.dequant(plane, true);
        const ac_q = tl.dequant(plane, false);
        const lim = @as(i64, 1) << (@as(u6, tl.bd()) + 7);
        var coef: [32 * 32]i32 = undefined;
        for (0..th) |i| for (0..tw) |j| {
            const q = if (i == 0 and j == 0) dc_q else ac_q;
            const q2 = if (use_qm) transform.round2(q * t.Quantizer_Matrix[qm_level][@intFromBool(plane > 0)][t.Qm_Offset[tx] + i * tw + j], 5) else q;
            const dq = @as(i64, tl.quant[i * tw + j]) * q2;
            const mag = @divTrunc(@as(i64, @intCast(@abs(dq) & 0xFFFFFF)), denom);
            const dq2 = if (dq < 0) -mag else mag;
            coef[i * tw + j] = @intCast(std.math.clamp(dq2, -lim, lim - 1));
        };
        var res: [64 * 64]i32 = undefined;
        transform.inverse(&res, &coef, tx, ty, tl.lossless, tl.bd());
        const pl = f.planes[plane];
        for (0..hh) |i| for (0..w) |j| {
            const xx = if (flip_lr) w - j - 1 else j;
            const yy = if (flip_ud) hh - i - 1 else i;
            const old: i64 = pl.at(x + xx, y + yy);
            pl.put(x + xx, y + yy, tl.clip1(old + res[i * w + j]));
        };
    }

    fn readLr(tl: *Tile, r: usize, c: usize, bsize: u8) void {
        const f = tl.f;
        const h_ = tl.h();
        if (h_.allow_intrabc) return;
        const w: usize = t.Num_4x4_Blocks_Wide[bsize];
        const hh: usize = t.Num_4x4_Blocks_High[bsize];
        for (0..f.seq.color.num_planes) |p| {
            if (h_.lr.types[p] == t.RESTORE_NONE) continue;
            const s = f.sub(p);
            const unit: usize = h_.lr.unit_size[p];
            const rows = f.lr_rows[p];
            const cols = f.lr_cols[p];
            const row_start = (r * (@as(usize, 4) >> s[1]) + unit - 1) / unit;
            const row_end = @min(rows, ((r + hh) * (@as(usize, 4) >> s[1]) + unit - 1) / unit);
            var num: usize = @as(usize, 4) >> s[0];
            var den: usize = unit;
            if (h_.use_superres) {
                num = (@as(usize, 4) >> s[0]) * h_.superres_denom;
                den = unit * t.SUPERRES_NUM;
            }
            const col_start = (c * num + den - 1) / den;
            const col_end = @min(cols, ((c + w) * num + den - 1) / den);
            // A start can pass its end (the frame's last unit absorbs a
            // short one): then no unit starts in this superblock.
            var ur = row_start;
            while (ur < row_end) : (ur += 1) {
                var uc = col_start;
                while (uc < col_end) : (uc += 1) tl.readLrUnit(p, ur, uc);
            }
        }
    }

    fn readLrUnit(tl: *Tile, p: usize, ur: usize, uc: usize) void {
        const f = tl.f;
        const ft = tl.h().lr.types[p];
        const kind: u8 = switch (ft) {
            t.RESTORE_WIENER => if (tl.sym(&tl.cdf.use_wiener) == 1) t.RESTORE_WIENER else t.RESTORE_NONE,
            t.RESTORE_SGRPROJ => if (tl.sym(&tl.cdf.use_sgrproj) == 1) t.RESTORE_SGRPROJ else t.RESTORE_NONE,
            else => @intCast(tl.sym(&tl.cdf.restoration_type)),
        };
        const u = &f.lr[p][ur * f.lr_cols[p] + uc];
        u.kind = kind;
        if (kind == t.RESTORE_WIENER) {
            for (0..2) |pass| {
                const first: usize = if (p > 0) 1 else 0;
                if (p > 0) u.wiener[pass][0] = 0;
                for (first..3) |j| {
                    const lo: i32 = t.Wiener_Taps_Min[j];
                    const hi: i32 = t.Wiener_Taps_Max[j];
                    const v = tl.subexpSigned(lo, hi + 1, @intCast(t.Wiener_Taps_K[j]), tl.ref_wiener[p][pass][j]);
                    u.wiener[pass][j] = @intCast(v);
                    tl.ref_wiener[p][pass][j] = v;
                }
            }
        } else if (kind == t.RESTORE_SGRPROJ) {
            const set: u4 = @intCast(tl.lit(t.SGRPROJ_PARAMS_BITS));
            u.sgr_set = set;
            for (0..2) |i| {
                const radius = t.Sgr_Params[set][i * 2];
                const lo: i32 = t.Sgrproj_Xqd_Min[i];
                const hi: i32 = t.Sgrproj_Xqd_Max[i];
                var v: i32 = 0;
                if (radius != 0) {
                    v = tl.subexpSigned(lo, hi + 1, t.SGRPROJ_PRJ_SUBEXP_K, tl.ref_sgr[p][i]);
                } else if (i == 1) {
                    v = std.math.clamp((@as(i32, 1) << t.SGRPROJ_PRJ_BITS) - tl.ref_sgr[p][0], lo, hi);
                }
                u.sgr_xqd[i] = @intCast(v);
                tl.ref_sgr[p][i] = v;
            }
        }
    }

    fn subexpSigned(tl: *Tile, low: i32, high: i32, k: u5, r: i32) i32 {
        const mx = high - low;
        const rr = std.math.clamp(r - low, 0, mx - 1);
        const v = tl.subexp(@intCast(mx), k);
        const x = if ((rr << 1) <= mx) inverseRecenter(rr, v) else mx - 1 - inverseRecenter(mx - 1 - rr, v);
        return std.math.clamp(x, 0, mx - 1) + low;
    }

    fn subexp(tl: *Tile, num: u32, k: u5) i32 {
        var i: u5 = 0;
        var mk: u32 = 0;
        while (true) {
            const b2: u5 = if (i > 0) k + i - 1 else k;
            const a = @as(u32, 1) << b2;
            if (num <= mk + 3 * a) return @intCast(tl.ns(num - mk) + mk);
            if (tl.lit(1) == 1) {
                i += 1;
                mk += a;
                // num is at most 128 or so: more steps than that are a
                // broken stream; stop where a value still fits.
                if (i > 20) return @intCast(mk);
            } else {
                return @intCast(tl.lit(b2) + mk);
            }
        }
    }
};

fn inverseRecenter(r: i32, v: i32) i32 {
    if (v > 2 * r) return v;
    if (v & 1 == 1) return r - ((v + 1) >> 1);
    return r + (v >> 1);
}

fn ceilLog2(x: i64) u5 {
    if (x < 2) return 0;
    var i: u5 = 1;
    var p: i64 = 2;
    while (p < x) : (i += 1) p <<= 1;
    return i;
}

fn negDeinterleave(diff: i32, ref: i32, max: i32) i32 {
    if (ref == 0) return diff;
    if (ref >= max - 1) return max - diff - 1;
    if (2 * ref < max) {
        if (diff <= 2 * ref) {
            if (diff & 1 == 1) return ref + ((diff + 1) >> 1);
            return ref - (diff >> 1);
        }
        return diff;
    }
    if (diff <= 2 * (max - ref - 1)) {
        if (diff & 1 == 1) return ref + ((diff + 1) >> 1);
        return ref - (diff >> 1);
    }
    return max - (diff + 1);
}

fn colorContext(map: *const [64 * 64]u8, r: usize, c: usize, n: usize, order: *[8]u8) usize {
    var scores: [8]u32 = @splat(0);
    if (c > 0) scores[map[r * 64 + c - 1] & 7] += 2;
    if (r > 0 and c > 0) scores[map[(r - 1) * 64 + c - 1] & 7] += 1;
    if (r > 0) scores[map[(r - 1) * 64 + c] & 7] += 2;
    for (0..t.PALETTE_NUM_NEIGHBORS) |i| {
        var max = scores[i];
        var max_i = i;
        var j = i + 1;
        while (j < n) : (j += 1) if (scores[j] > max) {
            max = scores[j];
            max_i = j;
        };
        if (max_i != i) {
            const ms = scores[max_i];
            const mo = order[max_i];
            var k = max_i;
            while (k > i) : (k -= 1) {
                scores[k] = scores[k - 1];
                order[k] = order[k - 1];
            }
            scores[i] = ms;
            order[i] = mo;
        }
    }
    var hash: usize = 0;
    for (0..t.PALETTE_NUM_NEIGHBORS) |i| hash += scores[i] * t.Palette_Color_Hash_Multipliers[i];
    return @min(hash, t.Palette_Color_Context.len - 1);
}

fn baseCtx(quant: *const [1024]i32, tx: usize, cls: u2, pos: usize, bwl: u3, width: usize, height: usize) usize {
    const row = pos >> bwl;
    const col = pos - (row << bwl);
    var mag: u32 = 0;
    for (0..t.SIG_REF_DIFF_OFFSET_NUM) |idx| {
        const rr = @as(isize, @intCast(row)) + t.Sig_Ref_Diff_Offset[cls][idx][0];
        const rc = @as(isize, @intCast(col)) + t.Sig_Ref_Diff_Offset[cls][idx][1];
        if (rr >= 0 and rc >= 0 and rr < height and rc < width)
            mag += @min(@abs(quant[(@as(usize, @intCast(rr)) << bwl) + @as(usize, @intCast(rc))]), 3);
    }
    const ctx: usize = @min((mag + 1) >> 1, 4);
    if (cls == t.TX_CLASS_2D) {
        if (row == 0 and col == 0) return 0;
        return ctx + t.Coeff_Base_Ctx_Offset[tx][@min(row, 4)][@min(col, 4)];
    }
    const idx = if (cls == t.TX_CLASS_VERT) row else col;
    return ctx + t.Coeff_Base_Pos_Ctx_Offset[@min(idx, 2)];
}

fn brCtx(quant: *const [1024]i32, cls: u2, pos: usize, bwl: u3, width: usize, height: usize) usize {
    const row = pos >> bwl;
    const col = pos - (row << bwl);
    var mag: i64 = 0;
    for (0..3) |idx| {
        const rr = @as(isize, @intCast(row)) + t.Mag_Ref_Offset_With_Tx_Class[cls][idx][0];
        const rc = @as(isize, @intCast(col)) + t.Mag_Ref_Offset_With_Tx_Class[cls][idx][1];
        if (rr >= 0 and rc >= 0 and rr < height and rc < width)
            mag += @min(quant[@as(usize, @intCast(rr)) * width + @as(usize, @intCast(rc))], t.COEFF_BASE_RANGE + t.NUM_BASE_LEVELS + 1);
    }
    const m: usize = @intCast(@min((mag + 1) >> 1, 6));
    if (pos == 0) return m;
    if (cls == t.TX_CLASS_2D) return if (row < 2 and col < 2) m + 7 else m + 14;
    if (cls == t.TX_CLASS_HORIZ) return if (col == 0) m + 7 else m + 14;
    return if (row == 0) m + 7 else m + 14;
}

/// Decodes one tile group's tiles (`data`: the tile group OBU's payload,
/// or an OBU_FRAME's past its header) into `f`.
pub fn tileGroup(f: *Frame, data: []const u8) Error!void {
    const h = f.h;
    var r: @import("bits.zig").Reader = .init(data);
    const num_tiles = h.tile.cols * h.tile.rows;
    var start: u32 = 0;
    var end: u32 = num_tiles - 1;
    if (num_tiles > 1 and try r.flag()) {
        const tile_bits: u5 = @intCast(h.tile.cols_log2 + h.tile.rows_log2);
        start = try r.f(tile_bits);
        end = try r.f(tile_bits);
        if (end < start or end >= num_tiles) return error.Malformed;
    }
    if (start != f.next_tile) return error.Malformed;
    try r.alignByte();
    var at = r.bytePos();
    const gpa = f.gpa;
    const seg_pred = try gpa.alloc(u8, f.width[0] / 4 + 32);
    defer gpa.free(seg_pred);
    var ctx: [4][3][]u8 = undefined;
    for (0..4) |i| for (0..3) |p| {
        ctx[i][p] = &.{};
    };
    defer for (0..4) |i| for (0..3) |p| gpa.free(ctx[i][p]);
    for (0..3) |p| {
        ctx[0][p] = try gpa.alloc(u8, f.width[0] / 4 + 32);
        ctx[1][p] = try gpa.alloc(u8, f.width[0] / 4 + 32);
        ctx[2][p] = try gpa.alloc(u8, 32);
        ctx[3][p] = try gpa.alloc(u8, 32);
    }
    var n = start;
    while (n <= end) : (n += 1) {
        const row = n / h.tile.cols;
        const col = n % h.tile.cols;
        var size: usize = undefined;
        if (n == end) {
            size = data.len - at;
            if (size == 0) return error.Truncated;
        } else {
            const sb: usize = h.tile.size_bytes;
            if (data.len - at < sb) return error.Truncated;
            var v: usize = 0;
            for (0..sb) |i| v |= @as(usize, data[at + i]) << @intCast(8 * i);
            at += sb;
            size = v + 1;
            if (size > data.len - at) return error.Truncated;
        }
        // Each tile's state is large: on the heap.
        const tile = try gpa.create(Tile);
        defer gpa.destroy(tile);
        tile.* = .{
            .f = f,
            .sd = .init(data[at..][0..size], h.disable_cdf_update),
            .cdf = f.cdf.*,
            .row_start = h.tile.mi_row_starts[row],
            .row_end = @min(h.tile.mi_row_starts[row + 1], h.mi_rows),
            .col_start = h.tile.mi_col_starts[col],
            .col_end = @min(h.tile.mi_col_starts[col + 1], h.mi_cols),
            .current_q = h.quant.base_q_idx,
            .above_level = .{ ctx[0][0], ctx[0][1], ctx[0][2] },
            .above_dc = .{ ctx[1][0], ctx[1][1], ctx[1][2] },
            .left_level = .{ ctx[2][0], ctx[2][1], ctx[2][2] },
            .left_dc = .{ ctx[3][0], ctx[3][1], ctx[3][2] },
            .above_seg_pred = seg_pred,
        };
        tile.decodeTile();
        if (tile.broken) return error.Malformed;
        if (n == h.tile.context_update_tile_id) {
            f.saved_cdf.* = tile.cdf;
            f.saved = true;
        }
        at += size;
    }
    f.next_tile = end + 1;
}

/// Test-only: the fixture's frame decoded through its tiles alone.
fn testFrame(gpa: std.mem.Allocator, bytes: []const u8, seq: *obu.Sequence, h: *obu.Frame) !Frame {
    var it: obu.Iterator = .{ .bytes = bytes };
    var frame: ?Frame = null;
    errdefer if (frame) |*fr| fr.deinit();
    while (try it.next()) |o| switch (o.kind) {
        t.OBU_SEQUENCE_HEADER => seq.* = try obu.sequenceHeader(o.data),
        t.OBU_FRAME => {
            h.* = try obu.frameHeader(seq, o.data, o.temporal_id, o.spatial_id);
            frame = try initFrame(gpa, seq, h, 1 << 24);
            try tileGroup(&frame.?, o.data[h.header_bytes..]);
        },
        else => {},
    };
    return frame orelse error.Malformed;
}

test "a libaom still's luma decodes to dav1d's through its tiles alone (no luma filter on)" {
    const gpa = std.testing.allocator;
    var seq: obu.Sequence = undefined;
    var h: obu.Frame = undefined;
    var fr = try testFrame(gpa, @embedFile("../testdata/av1/basic_420.obu"), &seq, &h);
    defer fr.deinit();
    const want = @embedFile("../testdata/av1/basic_420.yuv");
    for (0..48) |y| for (0..64) |x| try std.testing.expectEqual(want[y * 64 + x], fr.planes[0].at(x, y));
}
