// SPDX-License-Identifier: MIT

//! HEVC's CABAC context initialization values (Rec. ITU-T H.265 (01/2026)
//! §9.3.2.2, Tables 9-5 to 9-31) by initType (Table 9-4): `offsets` names
//! where each syntax element's contexts start, `init[t]` the initValue of
//! every context for initType t (154, which init gives as the equiprobable
//! state, where the element has none for that type). Extracted once from
//! the Recommendation's text; the range extensions' and SCC's elements left
//! out (`ponytail:` in hevc.zig). The LPS ranges and transitions are
//! H.264's (Tables 9-52 and 9-53 are 9-44 and 9-45 there).

/// Each element's first context and how many it has.
pub const Ctx = enum(u16) {
    sao_merge = 0,
    sao_type = 1,
    split_cu = 2,
    transquant_bypass = 5,
    cu_skip = 6,
    pred_mode = 9,
    part_mode = 10,
    prev_intra_luma_pred = 14,
    intra_chroma_pred_mode = 15,
    rqt_root_cbf = 16,
    merge_flag = 17,
    merge_idx = 18,
    inter_pred_idc = 19,
    ref_idx = 24,
    mvp_flag = 26,
    split_transform = 27,
    cbf_luma = 30,
    cbf_chroma = 32,
    abs_mvd_gt0 = 37,
    abs_mvd_gt1 = 38,
    cu_qp_delta_abs = 39,
    transform_skip = 41,
    last_x_prefix = 43,
    last_y_prefix = 61,
    coded_sub_block = 79,
    sig_coeff = 83,
    gt1 = 127,
    gt2 = 151,
};

/// How many contexts each element has, by `Ctx`.
pub fn count(c: Ctx) u16 {
    return switch (c) {
        .sao_merge => 1,
        .sao_type => 1,
        .split_cu => 3,
        .transquant_bypass => 1,
        .cu_skip => 3,
        .pred_mode => 1,
        .part_mode => 4,
        .prev_intra_luma_pred => 1,
        .intra_chroma_pred_mode => 1,
        .rqt_root_cbf => 1,
        .merge_flag => 1,
        .merge_idx => 1,
        .inter_pred_idc => 5,
        .ref_idx => 2,
        .mvp_flag => 1,
        .split_transform => 3,
        .cbf_luma => 2,
        .cbf_chroma => 5,
        .abs_mvd_gt0 => 1,
        .abs_mvd_gt1 => 1,
        .cu_qp_delta_abs => 2,
        .transform_skip => 2,
        .last_x_prefix => 18,
        .last_y_prefix => 18,
        .coded_sub_block => 4,
        .sig_coeff => 44,
        .gt1 => 24,
        .gt2 => 6,
    };
}

pub const total = 157;

/// initValue of every context, by initType.
pub const init = [3][total]u8{
    .{ 153, 200, 139, 141, 157, 154, 154, 154, 154, 154, 184, 154, 154, 154, 184, 63, 154, 154, 154, 154, 154, 154, 154, 154, 154, 154, 154, 153, 138, 138, 111, 141, 94, 138, 182, 154, 154, 154, 154, 154, 154, 139, 139, 110, 110, 124, 125, 140, 153, 125, 127, 140, 109, 111, 143, 127, 111, 79, 108, 123, 63, 110, 110, 124, 125, 140, 153, 125, 127, 140, 109, 111, 143, 127, 111, 79, 108, 123, 63, 91, 171, 134, 141, 111, 111, 125, 110, 110, 94, 124, 108, 124, 107, 125, 141, 179, 153, 125, 107, 125, 141, 179, 153, 125, 107, 125, 141, 179, 153, 125, 140, 139, 182, 182, 152, 136, 152, 136, 153, 136, 139, 111, 136, 139, 111, 141, 111, 140, 92, 137, 138, 140, 152, 138, 139, 153, 74, 149, 92, 139, 107, 122, 152, 140, 179, 166, 182, 140, 227, 122, 197, 138, 153, 136, 167, 152, 152 },
    .{ 153, 185, 107, 139, 126, 154, 197, 185, 201, 149, 154, 139, 154, 154, 154, 152, 79, 110, 122, 95, 79, 63, 31, 31, 153, 153, 168, 124, 138, 94, 153, 111, 149, 107, 167, 154, 154, 140, 198, 154, 154, 139, 139, 125, 110, 94, 110, 95, 79, 125, 111, 110, 78, 110, 111, 111, 95, 94, 108, 123, 108, 125, 110, 94, 110, 95, 79, 125, 111, 110, 78, 110, 111, 111, 95, 94, 108, 123, 108, 121, 140, 61, 154, 155, 154, 139, 153, 139, 123, 123, 63, 153, 166, 183, 140, 136, 153, 154, 166, 183, 140, 136, 153, 154, 166, 183, 140, 136, 153, 154, 170, 153, 123, 123, 107, 121, 107, 121, 167, 151, 183, 140, 151, 183, 140, 140, 140, 154, 196, 196, 167, 154, 152, 167, 182, 182, 134, 149, 136, 153, 121, 136, 137, 169, 194, 166, 167, 154, 167, 137, 182, 107, 167, 91, 122, 107, 167 },
    .{ 153, 160, 107, 139, 126, 154, 197, 185, 201, 134, 154, 139, 154, 154, 183, 152, 79, 154, 137, 95, 79, 63, 31, 31, 153, 153, 168, 224, 167, 122, 153, 111, 149, 92, 167, 154, 154, 169, 198, 154, 154, 139, 139, 125, 110, 124, 110, 95, 94, 125, 111, 111, 79, 125, 126, 111, 111, 79, 108, 123, 93, 125, 110, 124, 110, 95, 94, 125, 111, 111, 79, 125, 126, 111, 111, 79, 108, 123, 93, 121, 140, 61, 154, 170, 154, 139, 153, 139, 123, 123, 63, 124, 166, 183, 140, 136, 153, 154, 166, 183, 140, 136, 153, 154, 166, 183, 140, 136, 153, 154, 170, 153, 138, 138, 122, 121, 122, 121, 167, 151, 183, 140, 151, 183, 140, 140, 140, 154, 196, 167, 167, 154, 152, 167, 182, 182, 134, 149, 136, 153, 121, 136, 122, 169, 208, 166, 167, 154, 152, 167, 182, 107, 167, 91, 107, 107, 167 },
};
