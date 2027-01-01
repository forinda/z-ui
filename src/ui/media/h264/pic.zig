// SPDX-License-Identifier: MIT

//! H.264's decoded pictures and what a macroblock leaves for those after
//! it: the current picture's macroblocks (`Mb`: types, prediction modes,
//! coefficient counts and coded block flags, motion vectors and their
//! differences, references, quantizers) for neighbour contexts,
//! prediction and deblocking, and each picture's co-located motion
//! (`Col`) for the direct modes of the B pictures that follow (§8.4.1.2).
//! Blocks are kept in raster order of a macroblock's 4×4 blocks.

const std = @import("std");

pub const Mv = [2]i16;

pub const Kind = enum(u3) { i4x4, i8x8, i16x16, pcm, inter };

/// luma4x4BlkIdx (Figure 6-10's z order) to the 4×4 block's raster index, and back.
pub const z_to_raster = [16]u8{ 0, 1, 4, 5, 2, 3, 6, 7, 8, 9, 12, 13, 10, 11, 14, 15 };
pub const raster_to_z = [16]u8{ 0, 1, 4, 5, 2, 3, 6, 7, 8, 9, 12, 13, 10, 11, 14, 15 };

/// The 8×8 quadrant (raster 0..3) of a 4×4 block's raster index.
pub fn quad(r: usize) usize {
    return ((r >> 3) << 1) | ((r & 3) >> 1);
}

pub const Mb = struct {
    /// The slice it is in, by its number in the picture; `none`: not decoded yet.
    slice: u32 = none,
    kind: Kind = .inter,
    /// P_Skip or B_Skip.
    skip: bool = false,
    /// B_Skip or B_Direct_16x16 (CABAC's mb_type context).
    direct16: bool = false,
    qp: i8 = 0,
    qpc: [2]i8 = .{ 0, 0 },
    t8x8: bool = false,
    cbp: u8 = 0,
    i_modes: [16]u4 = @splat(2),
    chroma_mode: u2 = 0,
    /// CAVLC's TotalCoeff of each luma 4×4 block, then Cb's and Cr's AC blocks (nC, §9.2.1).
    nnz: [16]u8 = @splat(0),
    cnnz: [2][4]u8 = @splat(@splat(0)),
    /// CABAC's coded_block_flag of each block: bits 0..15 luma (raster), 16..19 Cb AC, 20..23 Cr AC, 24 luma
    /// DC, 25 Cb DC, 26 Cr DC.
    cbf: u32 = 0,
    /// Luma 4×4 blocks with coefficients (raster; an 8×8 transform's four together): deblocking's bS 2.
    coded: u16 = 0,
    mv: [2][16]Mv = @splat(@splat(.{ 0, 0 })),
    /// Per 8×8 quadrant: the reference index (−1 none) and the picture it names (its `Picture.id`, −1 none).
    ref: [2][4]i8 = @splat(@splat(-1)),
    ref_pic: [2][4]i32 = @splat(@splat(-1)),
    mvd: [2][16][2]u8 = @splat(@splat(.{ 0, 0 })),
    /// B_8x8's sub-macroblocks that are B_Direct_8x8.
    direct8: [4]bool = @splat(false),

    pub const none = std.math.maxInt(u32);

    pub fn intra(m: *const Mb) bool {
        return m.kind != .inter;
    }
};

/// A picture's motion for the direct modes of later B pictures (§8.4.1.2.1).
pub const Col = struct {
    mv: [2][16]Mv,
    ref: [2][4]i8,
    /// The reference pictures' `Picture.id`s (−1 none).
    ref_id: [2][4]i32,
    intra: bool,
};

pub const Picture = struct {
    gpa: std.mem.Allocator,
    /// A serial number of its own: what a macroblock's `ref_pic` names.
    id: i32,
    y: []u8,
    cb: []u8,
    cr: []u8,
    /// Luma width and height in samples (whole macroblocks); chroma half of each.
    width: usize,
    height: usize,
    col: []Col,
    poc: i32 = 0,
    frame_num: u32 = 0,
    frame_num_wrap: i32 = 0,
    long_term_idx: u32 = 0,
    reference: enum { none, short, long } = .none,
    /// Waiting to be output (bumped).
    waiting: bool = false,
    /// Bumped and queued to be given out (h264.zig's `ready`).
    output: bool = false,
    /// The packet's time it came with.
    pts: i64 = 0,
    /// Its SPS's cropping (left, right, top, bottom, in luma samples) and colour (VUI's range and matrix), kept
    /// with it: a later SPS may say otherwise (security review of #988).
    crop: [4]u32 = .{ 0, 0, 0, 0 },
    full_range: bool = false,
    matrix: u8 = 2,
    /// Used by the decoder (in the DPB, or as the current picture).
    used: bool = false,

    pub fn init(gpa: std.mem.Allocator, width_mbs: usize, height_mbs: usize) !Picture {
        const w = width_mbs * 16;
        const h = height_mbs * 16;
        const y = try gpa.alloc(u8, w * h);
        errdefer gpa.free(y);
        const cb = try gpa.alloc(u8, w * h / 4);
        errdefer gpa.free(cb);
        const cr = try gpa.alloc(u8, w * h / 4);
        errdefer gpa.free(cr);
        const col = try gpa.alloc(Col, width_mbs * height_mbs);
        return .{ .gpa = gpa, .id = 0, .y = y, .cb = cb, .cr = cr, .width = w, .height = h, .col = col };
    }

    pub fn deinit(p: *Picture) void {
        p.gpa.free(p.y);
        p.gpa.free(p.cb);
        p.gpa.free(p.cr);
        p.gpa.free(p.col);
    }

    pub fn plane(p: *const Picture, c: usize) []u8 {
        return switch (c) {
            0 => p.y,
            1 => p.cb,
            else => p.cr,
        };
    }

    pub fn stride(p: *const Picture, c: usize) usize {
        return if (c == 0) p.width else p.width / 2;
    }
};
