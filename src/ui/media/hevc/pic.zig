// SPDX-License-Identifier: MIT

//! An HEVC picture (Rec. ITU-T H.265 §8.3) and what decoding keeps of it:
//! the samples (16 bits each, any bit depth to 10), and per 4×4 block the
//! prediction mode, intra mode, coding tree depth, skip flag, QP, edges and
//! coefficients the deblocking filter reads, the motion a later picture's
//! temporal candidates read; per CTB its slice, tile and SAO parameters.

const std = @import("std");

pub const Mv = [2]i16;

pub const Mode = enum(u2) { none, intra, inter, skip };

/// What decoding keeps of each 4×4 block.
pub const Blk = struct {
    mode: Mode = .none,
    intra_mode: u6 = 1,
    depth: u3 = 0,
    qp: i8 = 0,
    /// PCM or transquant bypass: the loop filters leave it (when PCM's filtering is off).
    no_filter: bool = false,
    /// Its luma transform block had a coefficient (bS 1).
    coded: bool = false,
    /// Transform and prediction block edges at its left and top (deblocking's).
    tu_left: bool = false,
    tu_top: bool = false,
    pu_left: bool = false,
    pu_top: bool = false,
    /// Motion: each list's vector and reference index (−1 none), and the reference's id.
    mv: [2]Mv = .{ .{ 0, 0 }, .{ 0, 0 } },
    ref: [2]i8 = .{ -1, -1 },
    /// The referenced pictures' order counts and whether each was long-term (temporal candidates', bS's).
    ref_poc: [2]i32 = .{ 0, 0 },
    ref_long: [2]bool = .{ false, false },
};

/// A CTB's SAO parameters (7.4.9.3): per component its type (0 none, 1 band, 2 edge), offsets (signed, the
/// bit depth's shift applied), band position or edge class.
pub const Sao = struct {
    type: [3]u2 = .{ 0, 0, 0 },
    offset: [3][4]i16 = @splat(@splat(0)),
    band: [3]u5 = .{ 0, 0, 0 },
    class: [3]u2 = .{ 0, 0, 0 },
};

/// Each slice's parameters the loop filters read (by `Ctb.slice`).
pub const SliceFilter = struct {
    deblocking_disabled: bool,
    beta_offset: i8,
    tc_offset: i8,
    across_slices: bool,
    cb_qp_offset: i8,
    cr_qp_offset: i8,
    /// SliceAddrRs: the address of the slice's first CTB (its independent segment's).
    addr: u32,
    sao_luma: bool,
    sao_chroma: bool,
};

pub const Ctb = struct {
    /// Its slice segment's index (a picture of 8192 × 4320 in 16 × 16 CTBs holds 138,240).
    slice: u32 = 0,
    decoded: bool = false,
    sao: Sao = .{},
};

pub const Picture = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    bit_depth: u4,
    y: []u16,
    cb: []u16,
    cr: []u16,
    /// Per 4×4 block, raster, `blk_w` across.
    blks: []Blk,
    blk_w: u32,
    blk_h: u32,
    poc: i32 = 0,
    id: u32 = 0,
    /// A reference: short-term or long-term (8.3.2), or none.
    reference: enum { none, short, long } = .none,
    waiting: bool = false,
    output: bool = false,
    used: bool = false,
    /// PicOutputFlag (8.1.3): given out once decoded.
    pic_output: bool = true,
    pts: i64 = 0,
    crop: [4]u32 = .{ 0, 0, 0, 0 },
    full_range: bool = false,
    matrix: u8 = 2,

    pub fn init(gpa: std.mem.Allocator, w: u32, h: u32, bit_depth: u4) !Picture {
        const n = @as(usize, w) * h;
        const y = try gpa.alloc(u16, n);
        errdefer gpa.free(y);
        const cb = try gpa.alloc(u16, n / 4);
        errdefer gpa.free(cb);
        const cr = try gpa.alloc(u16, n / 4);
        errdefer gpa.free(cr);
        const bw = (w + 3) / 4;
        const bh = (h + 3) / 4;
        const blks = try gpa.alloc(Blk, @as(usize, bw) * bh);
        return .{ .gpa = gpa, .width = w, .height = h, .bit_depth = bit_depth, .y = y, .cb = cb, .cr = cr, .blks = blks, .blk_w = bw, .blk_h = bh };
    }

    pub fn deinit(p: *Picture) void {
        p.gpa.free(p.y);
        p.gpa.free(p.cb);
        p.gpa.free(p.cr);
        p.gpa.free(p.blks);
        p.* = undefined;
    }

    pub fn plane(p: *const Picture, c: usize) []u16 {
        return switch (c) {
            0 => p.y,
            1 => p.cb,
            else => p.cr,
        };
    }
    pub fn stride(p: *const Picture, c: usize) usize {
        return if (c == 0) p.width else p.width / 2;
    }

    /// The 4×4 block holding luma sample (x, y).
    pub fn blk(p: *const Picture, x: usize, y: usize) *Blk {
        return &p.blks[(y >> 2) * p.blk_w + (x >> 2)];
    }
};
