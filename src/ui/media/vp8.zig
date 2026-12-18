// SPDX-License-Identifier: MIT

//! WebP lossy decoding: a 'VP8 ' chunk's key frame to RGB pixels.
//!
//! Spec: RFC 6386, "VP8 Data Format and Decoding Guide" (key frames
//! only: WebP holds one; its reference decoder, §20, settles the exact
//! arithmetic); the conversion to RGB is libwebp's, what browsers show.
//! https://www.rfc-editor.org/rfc/rfc6386
//!
//! A key frame is a 10-byte header (frame tag, start code, size), a
//! first partition read with a boolean (arithmetic) decoder: the frame
//! header (segments, loop filter, quantizers, token probability updates)
//! and each macroblock's segment, skip flag and intra modes (a 16×16
//! luma mode or sixteen 4×4 ones, a chroma mode); then 1 to 8 token
//! partitions, one per macroblock row in turn, of DCT coefficients
//! (a tree of tokens with contexts from the blocks above and left, the
//! luma DCs of a 16×16 macroblock in their own block through a
//! Walsh-Hadamard transform). Each block is predicted from the pixels
//! above and left, its inverse DCT added; then the whole frame goes
//! through the loop filter, edge by edge in macroblock order. The YUV
//! 4:2:0 result is made RGB with libwebp's "fancy" chroma upsampling and
//! its integer BT.601 conversion.
//!
//! Untrusted input: partition sizes are checked against the data; the
//! boolean decoder reads zeros past its end (as the spec's does), so a
//! short stream decodes to something, never out of bounds. The size is
//! capped before memory is taken.
// ponytail: inter frames aren't decoded (WebP has none); no dithering.

const std = @import("std");
const tables = @import("vp8_tables.zig");

/// Why a VP8 frame couldn't be decoded.
pub const Error = error{
    /// Not a VP8 key frame, or a broken one.
    Malformed,
    /// A frame not meant to be shown.
    Unsupported,
    /// Bigger than the caller allows.
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded frame: its size and straight, opaque 0xFFRRGGBB pixels.
pub const Frame = struct { width: u32, height: u32, pixels: []u32 };

/// Reads a 'VP8 ' chunk's frame size without decoding it.
pub fn size(data: []const u8) Error![2]u32 {
    if (data.len < 10 or data[0] & 1 != 0 or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return error.Malformed;
    const w = std.mem.readInt(u16, data[6..8], .little) & 0x3fff;
    const h = std.mem.readInt(u16, data[8..10], .little) & 0x3fff;
    if (w == 0 or h == 0) return error.Malformed;
    return .{ w, h };
}

/// Decodes a 'VP8 ' chunk's key frame; the caller frees the pixels.
pub fn decode(gpa: std.mem.Allocator, data: []const u8, max_pixels: u64) Error!Frame {
    var yuv = try decodeYuv(gpa, data, max_pixels);
    defer yuv.deinit(gpa);
    const px = try gpa.alloc(u32, @as(usize, yuv.width) * yuv.height);
    toRgb(&yuv, px);
    return .{ .width = yuv.width, .height = yuv.height, .pixels = px };
}

/// A decoded frame's planes, with a border row above and a column left
/// (and four columns right of luma, for prediction above right).
pub const Yuv = struct {
    width: u32,
    height: u32,
    y: []u8,
    u: []u8,
    v: []u8,
    y_stride: usize,
    uv_stride: usize,

    /// Frees the three planes, with the allocator `decodeYuv` was given.
    pub fn deinit(p: *Yuv, gpa: std.mem.Allocator) void {
        gpa.free(p.y);
        gpa.free(p.u);
        gpa.free(p.v);
    }

    /// Luma at (x, y) of the frame.
    pub fn luma(p: *const Yuv, x: usize, y: usize) u8 {
        return p.y[(y + 1) * p.y_stride + x + 1];
    }

    /// Chroma (U and V) at (x, y) of the half-size planes.
    pub fn chroma(p: *const Yuv, x: usize, y: usize) [2]u8 {
        const i = (y + 1) * p.uv_stride + x + 1;
        return .{ p.u[i], p.v[i] };
    }
};

/// The boolean entropy decoder (RFC 6386 §7, §20.2).
const Bools = struct {
    data: []const u8,
    pos: usize = 0,
    value: u32 = 0,
    range: u32 = 255,
    bit_count: u4 = 0,
    /// Bytes wanted past the end, at most 2. The value reads a byte ahead,
    /// so the second is where libwebp's reader sets `eof_`.
    missed: u2 = 0,

    fn init(data: []const u8) Bools {
        var b: Bools = .{ .data = data };
        for (0..2) |_| b.load();
        return b;
    }

    fn load(b: *Bools) void {
        if (b.pos < b.data.len) {
            b.value = b.value << 8 | b.data[b.pos];
            b.pos += 1;
        } else {
            b.value <<= 8;
            b.missed +|= 1;
        }
    }

    /// The partition ran out: the frame needs more than it holds.
    fn eof(b: *const Bools) bool {
        return b.missed >= 2;
    }

    fn get(b: *Bools, prob: u8) bool {
        const split = 1 + (((b.range - 1) * prob) >> 8);
        const big = split << 8;
        var one = false;
        if (b.value >= big) {
            one = true;
            b.range -= split;
            b.value -= big;
        } else b.range = split;
        while (b.range < 128) {
            b.value <<= 1;
            b.range <<= 1;
            b.bit_count += 1;
            if (b.bit_count == 8) {
                b.bit_count = 0;
                if (b.pos < b.data.len) {
                    b.value |= b.data[b.pos];
                    b.pos += 1;
                } else b.missed +|= 1;
            }
        }
        return one;
    }

    fn uint(b: *Bools, n: u5) u32 {
        var z: u32 = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            if (b.get(128)) z |= @as(u32, 1) << i;
        }
        return z;
    }

    /// A magnitude of `n` bits then its sign, if a flag says it's there.
    fn maybeInt(b: *Bools, n: u5) i32 {
        if (!b.get(128)) return 0;
        const z: i32 = @intCast(b.uint(n));
        return if (b.get(128)) -z else z;
    }

    fn tree(b: *Bools, t: []const i8, probs: []const u8) u8 {
        var i: i8 = 0;
        while (true) {
            i = t[@as(usize, @intCast(i)) + @intFromBool(b.get(probs[@as(usize, @intCast(i)) >> 1]))];
            if (i <= 0) return @intCast(-i);
        }
    }
};

// Modes: 16×16 luma and chroma, and 4×4 subblocks (RFC 6386 §8.1, §11).
const dc_pred = 0;
const v_pred = 1;
const h_pred = 2;
const tm_pred = 3;
const b_pred = 4;

const b_dc = 0;
const b_tm = 1;
const b_ve = 2;
const b_he = 3;
const b_ld = 4;
const b_rd = 5;
const b_vr = 6;
const b_vl = 7;
const b_hd = 8;
const b_hu = 9;

const kf_ymode_tree = [8]i8{ -b_pred, 2, 4, 6, -dc_pred, -v_pred, -h_pred, -tm_pred };
const kf_ymode_probs = [4]u8{ 145, 156, 163, 128 };
const uv_mode_tree = [6]i8{ -dc_pred, 2, -v_pred, 4, -h_pred, -tm_pred };
const kf_uv_mode_probs = [3]u8{ 142, 114, 183 };
const bmode_tree = [18]i8{ -b_dc, 2, -b_tm, 4, -b_ve, 6, 8, 12, -b_he, 10, -b_rd, -b_vr, -b_ld, 14, -b_vl, 16, -b_hd, -b_hu };
const segment_tree = [6]i8{ 2, 4, 0, -1, -2, -3 };

const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
const bands = [17]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0 };

/// A 16×16 mode's subblock mode, for its neighbors' contexts.
fn impliedBmode(ymode: u8) u8 {
    return switch (ymode) {
        v_pred => b_ve,
        h_pred => b_he,
        tm_pred => b_tm,
        else => b_dc,
    };
}

/// What the loop filter needs of a macroblock.
const Filter = struct { level: u8, interior: u8, hev: u8, inner: bool };

const Header = struct {
    segmentation: bool = false,
    update_map: bool = false,
    absolute: bool = false,
    seg_quant: [4]i32 = @splat(0),
    seg_filter: [4]i32 = @splat(0),
    seg_probs: [3]u8 = @splat(255),
    simple: bool = false,
    level: i32 = 0,
    sharpness: i32 = 0,
    deltas: bool = false,
    ref_delta: [4]i32 = @splat(0),
    mode_delta: [4]i32 = @splat(0),
    skip_prob: ?u8 = null,
};

/// Dequantization factors of one segment: [Y, Y2, UV][DC, AC].
const Quant = [3][2]i32;

fn clampQ(q: i32) usize {
    return @intCast(std.math.clamp(q, 0, 127));
}

/// The frame header after the frame tag (§9.2 to §9.11, §19.2): what
/// decoding the macroblocks needs.
const FrameHeader = struct {
    hdr: Header,
    parts_n: usize,
    q_index: i32,
    /// Y1 DC, Y2 DC, Y2 AC, UV DC, UV AC.
    q_deltas: [5]i32,
};

/// Reads the frame header from the first partition, and the token
/// probabilities into `probs`.
fn readHeader(bd: *Bools, probs: *[4][8][3][11]u8) FrameHeader {
    var hdr: Header = .{};
    _ = bd.uint(2); // color space and clamping: both ignored, as libwebp does
    hdr.segmentation = bd.get(128);
    if (hdr.segmentation) {
        hdr.update_map = bd.get(128);
        if (bd.get(128)) {
            hdr.absolute = bd.get(128);
            for (&hdr.seg_quant) |*q| q.* = bd.maybeInt(7);
            for (&hdr.seg_filter) |*f| f.* = bd.maybeInt(6);
        }
        if (hdr.update_map) for (&hdr.seg_probs) |*p| {
            p.* = if (bd.get(128)) @intCast(bd.uint(8)) else 255;
        };
    }
    hdr.simple = bd.get(128);
    hdr.level = @intCast(bd.uint(6));
    hdr.sharpness = @intCast(bd.uint(3));
    hdr.deltas = bd.get(128);
    if (hdr.deltas and bd.get(128)) {
        for (&hdr.ref_delta) |*d| d.* = bd.maybeInt(6);
        for (&hdr.mode_delta) |*d| d.* = bd.maybeInt(6);
    }
    const parts_n = @as(usize, 1) << @intCast(bd.uint(2));
    const q_index: i32 = @intCast(bd.uint(7));
    var d: [5]i32 = undefined;
    for (&d) |*x| x.* = bd.maybeInt(4);
    _ = bd.get(128); // refresh_entropy_probs: one frame, nothing to keep
    probs.* = tables.default_coeff_probs;
    for (probs, 0..) |*t, i| for (t, 0..) |*b, j| for (b, 0..) |*c, k| for (c, 0..) |*p, l| {
        if (bd.get(tables.coeff_update_probs[i][j][k][l])) p.* = @intCast(bd.uint(8));
    };
    if (bd.get(128)) hdr.skip_prob = @intCast(bd.uint(8));
    return .{ .hdr = hdr, .parts_n = parts_n, .q_index = q_index, .q_deltas = d };
}

/// The token partitions after the first (§9.5): their sizes, three bytes
/// each but the last's, then their data, each within the bytes.
fn partitions(rest: []const u8, n: usize, parts: *[8]Bools) Error!void {
    if (rest.len < 3 * (n - 1)) return error.Malformed;
    var at: usize = 3 * (n - 1);
    for (0..n) |i| {
        const len = if (i < n - 1)
            @as(usize, rest[3 * i]) | @as(usize, rest[3 * i + 1]) << 8 | @as(usize, rest[3 * i + 2]) << 16
        else
            rest.len - at;
        if (len > rest.len - at) return error.Malformed;
        // libwebp's ParsePartitions: the last holds something.
        if (i == n - 1 and len == 0) return error.Malformed;
        parts[i] = Bools.init(rest[at..][0..len]);
        at += len;
    }
}

/// Each segment's dequantization factors (§9.6, §14.1, §20.4's
/// dequant_init).
fn quantsOf(hdr: *const Header, q_index: i32, d: [5]i32) [4]Quant {
    var quants: [4]Quant = undefined;
    for (&quants, 0..) |*qf, s| {
        var q = q_index;
        if (hdr.segmentation) q = if (hdr.absolute) hdr.seg_quant[s] else q + hdr.seg_quant[s];
        qf[0] = .{ tables.dc_qlookup[clampQ(q + d[0])], tables.ac_qlookup[clampQ(q)] };
        qf[1] = .{ @as(i32, tables.dc_qlookup[clampQ(q + d[1])]) * 2, @max(8, @divTrunc(@as(i32, tables.ac_qlookup[clampQ(q + d[2])]) * 155, 100)) };
        qf[2] = .{ @min(132, tables.dc_qlookup[clampQ(q + d[3])]), tables.ac_qlookup[clampQ(q + d[4])] };
    }
    return quants;
}

/// Decodes a key frame to its planes; the caller frees them with
/// `Yuv.deinit`.
pub fn decodeYuv(gpa: std.mem.Allocator, data: []const u8, max_pixels: u64) Error!Yuv {
    const wh = try size(data);
    const w = wh[0];
    const h = wh[1];
    if (@as(u64, w) * h > max_pixels) return error.TooLarge;
    const tag = @as(u32, data[0]) | @as(u32, data[1]) << 8 | @as(u32, data[2]) << 16;
    if (tag >> 1 & 7 > 3) return error.Malformed;
    if (tag >> 4 & 1 == 0) return error.Unsupported;
    const part0_len = tag >> 5;
    if (part0_len > data.len - 10) return error.Malformed;
    var bd = Bools.init(data[10..][0..part0_len]);
    var probs: [4][8][3][11]u8 = undefined;
    const fh = readHeader(&bd, &probs);
    if (bd.eof()) return error.Malformed;
    const hdr = fh.hdr;
    const parts_n = fh.parts_n;
    var parts: [8]Bools = undefined;
    try partitions(data[10 + part0_len ..], parts_n, &parts);
    const quants = quantsOf(&hdr, fh.q_index, fh.q_deltas);

    // Planes with a border: 127 above, 129 left (§12.2, §20.14).
    const mbw: usize = (w + 15) / 16;
    const mbh: usize = (h + 15) / 16;
    // The partitions rows read (row r reads r mod n); one that no row
    // reads may be empty, as libwebp takes it (the last never is).
    const used = parts[0..@min(parts_n, mbh)];
    for (used) |*p| if (p.eof()) return error.Malformed;
    var yuv: Yuv = .{
        .width = w,
        .height = h,
        .y_stride = 16 * mbw + 5,
        .uv_stride = 8 * mbw + 1,
        .y = &.{},
        .u = &.{},
        .v = &.{},
    };
    yuv.y = try gpa.alloc(u8, yuv.y_stride * (16 * mbh + 1));
    errdefer gpa.free(yuv.y);
    yuv.u = try gpa.alloc(u8, yuv.uv_stride * (8 * mbh + 1));
    errdefer gpa.free(yuv.u);
    yuv.v = try gpa.alloc(u8, yuv.uv_stride * (8 * mbh + 1));
    errdefer gpa.free(yuv.v);
    inline for (.{ .{ "y", "y_stride" }, .{ "u", "uv_stride" }, .{ "v", "uv_stride" } }) |pl| {
        const buf = @field(yuv, pl[0]);
        const stride = @field(yuv, pl[1]);
        @memset(buf, 129);
        @memset(buf[0..stride], 127);
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const filters = try arena.allocator().alloc(Filter, mbw * mbh);
    // Contexts: each column's subblock modes and non-zero flags above
    // (4 Y, 2 U, 2 V, 1 Y2), the left ones for the row.
    const above_modes = try arena.allocator().alloc([4]u8, mbw);
    const above_nz = try arena.allocator().alloc([9]u1, mbw);
    @memset(above_modes, @splat(b_dc));
    @memset(above_nz, @splat(0));

    for (0..mbh) |my| {
        var left_modes: [4]u8 = @splat(b_dc);
        var left_nz: [9]u1 = @splat(0);
        const tokens = &parts[my & (parts_n - 1)];
        for (0..mbw) |mx| {
            // Macroblock header (§19.3).
            const seg: usize = if (hdr.update_map) bd.tree(&segment_tree, &hdr.seg_probs) else 0;
            const skip = if (hdr.skip_prob) |p| bd.get(p) else false;
            const ymode = bd.tree(&kf_ymode_tree, &kf_ymode_probs);
            var bmodes: [16]u8 = undefined;
            if (ymode == b_pred) {
                for (0..16) |i| {
                    const a = if (i < 4) above_modes[mx][i] else bmodes[i - 4];
                    const l = if (i & 3 == 0) left_modes[i >> 2] else bmodes[i - 1];
                    bmodes[i] = bd.tree(&bmode_tree, &tables.kf_bmode_probs[a][l]);
                }
            } else @memset(&bmodes, impliedBmode(ymode));
            const uvmode = bd.tree(&uv_mode_tree, &kf_uv_mode_probs);
            for (0..4) |i| {
                above_modes[mx][i] = bmodes[12 + i];
                left_modes[i] = bmodes[4 * i + 3];
            }

            // Coefficients (§13), dequantized as read.
            var coeffs: [25][16]i16 = @splat(@splat(0));
            var any = false;
            const an = &above_nz[mx];
            if (skip) {
                @memset(an[0..8], 0);
                @memset(left_nz[0..8], 0);
                if (ymode != b_pred) {
                    an[8] = 0;
                    left_nz[8] = 0;
                }
            } else {
                const qf = quants[seg];
                var first: u5 = 0;
                if (ymode != b_pred) {
                    const nz = readBlock(tokens, &probs[1], @as(u2, an[8]) + left_nz[8], 0, qf[1], &coeffs[24]);
                    an[8] = nz;
                    left_nz[8] = nz;
                    any = any or nz != 0;
                    first = 1;
                }
                const ytype: usize = if (ymode == b_pred) 3 else 0;
                for (0..16) |i| {
                    const nz = readBlock(tokens, &probs[ytype], @as(u2, an[i & 3]) + left_nz[i >> 2], first, qf[0], &coeffs[i]);
                    an[i & 3] = nz;
                    left_nz[i >> 2] = nz;
                    any = any or nz != 0;
                }
                for (16..24) |i| {
                    // U then V: 2 × 2 blocks each.
                    const k = i - 16;
                    const ai = 4 + (k & 1) + (k / 4) * 2;
                    const li = 4 + ((k >> 1) & 1) + (k / 4) * 2;
                    const nz = readBlock(tokens, &probs[2], @as(u2, an[ai]) + left_nz[li], 0, qf[2], &coeffs[i]);
                    an[ai] = nz;
                    left_nz[li] = nz;
                    any = any or nz != 0;
                }
            }

            reconstruct(&yuv, mx, my, ymode, &bmodes, uvmode, &coeffs);
            filters[my * mbw + mx] = filterOf(&hdr, seg, ymode, any);
        }
        // The last column's above right, for the next row: its bottom
        // row's last pixel, four times (§20.14).
        const row = (16 * my + 16) * yuv.y_stride;
        @memset(yuv.y[row + 16 * mbw + 1 ..][0..4], yuv.y[row + 16 * mbw]);
    }
    // Data ran out on the way (libwebp: "Premature end-of-file").
    if (bd.eof()) return error.Malformed;
    for (used) |*p| if (p.eof()) return error.Malformed;
    if (hdr.level != 0) loopFilter(&yuv, filters, mbw, mbh, hdr.simple);
    return yuv;
}

/// The loop filter's levels for a macroblock (§9.3, §9.6, §20.6).
fn filterOf(hdr: *const Header, seg: usize, ymode: u8, any: bool) Filter {
    var level = hdr.level;
    if (hdr.segmentation) level = if (hdr.absolute) hdr.seg_filter[seg] else level + hdr.seg_filter[seg];
    // Clamped once, after the deltas, as libwebp (RFC 6386's sample
    // decoder clamps before them too).
    if (hdr.deltas) {
        level += hdr.ref_delta[0];
        if (ymode == b_pred) level += hdr.mode_delta[0];
    }
    level = std.math.clamp(level, 0, 63);
    var interior = level;
    if (hdr.sharpness != 0) {
        interior >>= if (hdr.sharpness > 4) 2 else 1;
        interior = @min(interior, 9 - hdr.sharpness);
    }
    interior = @max(interior, 1);
    const hev: u8 = @as(u8, @intFromBool(level >= 15)) + @intFromBool(level >= 40);
    return .{ .level = @intCast(level), .interior = @intCast(interior), .hev = hev, .inner = any or ymode == b_pred };
}

const cat3 = [_]u8{ 173, 148, 140 };
const cat4 = [_]u8{ 176, 155, 140, 135 };
const cat5 = [_]u8{ 180, 157, 141, 134, 130 };
const cat6 = [_]u8{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 };

fn extra(b: *Bools, base: i32, ps: []const u8) i32 {
    var v: i32 = 0;
    for (ps) |p| v = v + v + @intFromBool(b.get(p));
    return base + v;
}

/// One block's tokens (§13, §20.16) into `out`, dequantized; whether it
/// had any (past its first position).
fn readBlock(b: *Bools, probs: *const [8][3][11]u8, ctx: u2, first: u5, dq: [2]i32, out: *[16]i16) u1 {
    var c: usize = first;
    var p = &probs[bands[c]][ctx];
    if (!b.get(p[0])) return 0;
    while (true) {
        if (!b.get(p[1])) {
            // A zero: no end of block can follow it.
            c += 1;
            if (c == 16) return 1;
            p = &probs[bands[c]][0];
            continue;
        }
        var v: i32 = undefined;
        var next: usize = 2;
        if (!b.get(p[2])) {
            v = 1;
            next = 1;
        } else if (!b.get(p[3])) {
            v = if (!b.get(p[4])) 2 else if (!b.get(p[5])) 3 else 4;
        } else if (!b.get(p[6])) {
            v = if (!b.get(p[7])) extra(b, 5, &.{159}) else extra(b, 7, &.{ 165, 145 });
        } else if (!b.get(p[8])) {
            v = if (!b.get(p[9])) extra(b, 11, &cat3) else extra(b, 19, &cat4);
        } else {
            v = if (!b.get(p[10])) extra(b, 35, &cat5) else extra(b, 67, &cat6);
        }
        if (b.get(128)) v = -v;
        // Kept in 16 bits, as libvpx and libwebp keep them.
        out[zigzag[c]] = @truncate(v * dq[@intFromBool(c > 0)]);
        c += 1;
        if (c == 16) return 1;
        p = &probs[bands[c]][next];
        if (!b.get(p[0])) return 1;
    }
}

/// The inverse Walsh-Hadamard transform of the Y2 block (§14.3).
fn walsh(in: *const [16]i16, out: *[16]i16) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a1 = @as(i32, in[i]) + in[12 + i];
        const b1 = @as(i32, in[4 + i]) + in[8 + i];
        const c1 = @as(i32, in[4 + i]) - in[8 + i];
        const d1 = @as(i32, in[i]) - in[12 + i];
        t[i] = a1 + b1;
        t[4 + i] = c1 + d1;
        t[8 + i] = a1 - b1;
        t[12 + i] = d1 - c1;
    }
    for (0..4) |i| {
        const r = t[4 * i ..][0..4];
        const a1 = r[0] + r[3];
        const b1 = r[1] + r[2];
        const c1 = r[1] - r[2];
        const d1 = r[0] - r[3];
        out[4 * i] = @truncate((a1 + b1 + 3) >> 3);
        out[4 * i + 1] = @truncate((c1 + d1 + 3) >> 3);
        out[4 * i + 2] = @truncate((a1 - b1 + 3) >> 3);
        out[4 * i + 3] = @truncate((d1 - c1 + 3) >> 3);
    }
}

fn mulSin(x: i32) i32 {
    return (x * 35468) >> 16;
}

fn mulCos(x: i32) i32 {
    return x + ((x * 20091) >> 16);
}

/// The inverse DCT of a block, added to the 4×4 pixels at `at` (§14.4,
/// §20.8).
fn idctAdd(c: *const [16]i16, buf: []u8, at: usize, stride: usize) void {
    var t: [16]i16 = undefined;
    for (0..4) |i| {
        const a1 = @as(i32, c[i]) + c[8 + i];
        const b1 = @as(i32, c[i]) - c[8 + i];
        const c1 = mulSin(c[4 + i]) - mulCos(c[12 + i]);
        const d1 = mulCos(c[4 + i]) + mulSin(c[12 + i]);
        t[i] = @truncate(a1 + d1);
        t[12 + i] = @truncate(a1 - d1);
        t[4 + i] = @truncate(b1 + c1);
        t[8 + i] = @truncate(b1 - c1);
    }
    for (0..4) |i| {
        const r = t[4 * i ..][0..4];
        const a1 = @as(i32, r[0]) + r[2];
        const b1 = @as(i32, r[0]) - r[2];
        const c1 = mulSin(r[1]) - mulCos(r[3]);
        const d1 = mulCos(r[1]) + mulSin(r[3]);
        const row = buf[at + i * stride ..][0..4];
        const out = [4]i32{ (a1 + d1 + 4) >> 3, (b1 + c1 + 4) >> 3, (b1 - c1 + 4) >> 3, (a1 - d1 + 4) >> 3 };
        for (row, out) |*p, o| p.* = clamp255(@as(i32, p.*) + o);
    }
}

fn clamp255(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn avg2(a: u8, b: u8) u8 {
    return @intCast((@as(u16, a) + b + 1) >> 1);
}

fn avg3(a: u8, b: u8, c: u8) u8 {
    return @intCast((@as(u16, a) + 2 * @as(u16, b) + c + 2) >> 2);
}

/// Predicts and reconstructs one macroblock in place (§12, §14).
fn reconstruct(p: *Yuv, mx: usize, my: usize, ymode: u8, bmodes: *const [16]u8, uvmode: u8, coeffs: *[25][16]i16) void {
    const ys = p.y_stride;
    const y0 = (16 * my + 1) * ys + 16 * mx + 1;
    if (ymode == b_pred) {
        // The row above the macroblock, past its right edge: what every
        // subblock on the right takes as above right.
        const ar = (16 * my) * ys + 16 * mx + 17;
        for (0..16) |i| {
            const bx = i & 3;
            const by = i >> 2;
            const at = y0 + 4 * by * ys + 4 * bx;
            var a: [8]u8 = undefined;
            @memcpy(a[0..4], p.y[at - ys ..][0..4]);
            if (bx < 3) @memcpy(a[4..8], p.y[at - ys + 4 ..][0..4]) else @memcpy(a[4..8], p.y[ar..][0..4]);
            const l = [4]u8{ p.y[at - 1], p.y[at + ys - 1], p.y[at + 2 * ys - 1], p.y[at + 3 * ys - 1] };
            predict4(p.y, at, ys, bmodes[i], a, l, p.y[at - ys - 1]);
            idctAdd(&coeffs[i], p.y, at, ys);
        }
    } else {
        predictBlock(p.y, y0, ys, 16, ymode, mx > 0, my > 0);
        var dc: [16]i16 = undefined;
        walsh(&coeffs[24], &dc);
        for (0..16) |i| {
            coeffs[i][0] = dc[i];
            idctAdd(&coeffs[i], p.y, y0 + 4 * (i >> 2) * ys + 4 * (i & 3), ys);
        }
    }
    const cs = p.uv_stride;
    const c0 = (8 * my + 1) * cs + 8 * mx + 1;
    inline for (.{ "u", "v" }, .{ 16, 20 }) |pl, base| {
        const buf = @field(p, pl);
        predictBlock(buf, c0, cs, 8, uvmode, mx > 0, my > 0);
        for (0..4) |i| idctAdd(&coeffs[base + i], buf, c0 + 4 * (i >> 1) * cs + 4 * (i & 1), cs);
    }
}

/// A 16×16 or 8×8 block predicted: DC from the edges inside the frame,
/// the rest from the border too.
fn predictBlock(buf: []u8, at: usize, stride: usize, n: usize, mode: u8, has_left: bool, has_above: bool) void {
    const above = buf[at - stride ..][0..n];
    switch (mode) {
        dc_pred => {
            var sum: u32 = 0;
            var count: u5 = 0;
            if (has_above) {
                for (above) |v| sum += v;
                count += 1;
            }
            if (has_left) {
                for (0..n) |r| sum += buf[at + r * stride - 1];
                count += 1;
            }
            const shift: u5 = if (n == 16) 3 else 2;
            const dc: u8 = if (count == 0) 128 else @intCast((sum + (@as(u32, 1) << (shift + count - 1))) >> (shift + count));
            for (0..n) |r| @memset(buf[at + r * stride ..][0..n], dc);
        },
        v_pred => for (0..n) |r| @memcpy(buf[at + r * stride ..][0..n], above),
        h_pred => for (0..n) |r| @memset(buf[at + r * stride ..][0..n], buf[at + r * stride - 1]),
        else => {
            const tl: i32 = buf[at - stride - 1];
            for (0..n) |r| {
                const l: i32 = buf[at + r * stride - 1];
                for (0..n) |c| buf[at + r * stride + c] = clamp255(l + above[c] - tl);
            }
        },
    }
}

/// A 4×4 subblock predicted from the 8 pixels above (`a`), 4 left (`l`)
/// and the one above left (§12.3, §20.14).
fn predict4(buf: []u8, at: usize, stride: usize, mode: u8, a: [8]u8, l: [4]u8, tl: u8) void {
    var o: [4][4]u8 = undefined;
    switch (mode) {
        b_dc => {
            var s: u32 = 4;
            for (0..4) |i| s += @as(u32, a[i]) + l[i];
            o = @splat(@splat(@intCast(s >> 3)));
        },
        b_tm => for (0..4) |r| for (0..4) |c| {
            o[r][c] = clamp255(@as(i32, l[r]) + a[c] - tl);
        },
        b_ve => {
            const row = [4]u8{ avg3(tl, a[0], a[1]), avg3(a[0], a[1], a[2]), avg3(a[1], a[2], a[3]), avg3(a[2], a[3], a[4]) };
            o = @splat(row);
        },
        b_he => {
            const col = [4]u8{ avg3(tl, l[0], l[1]), avg3(l[0], l[1], l[2]), avg3(l[1], l[2], l[3]), avg3(l[2], l[3], l[3]) };
            for (0..4) |r| o[r] = @splat(col[r]);
        },
        b_ld => for (0..4) |r| for (0..4) |c| {
            const k = r + c;
            o[r][c] = if (k < 6) avg3(a[k], a[k + 1], a[k + 2]) else avg3(a[6], a[7], a[7]);
        },
        b_rd => {
            const e = [9]u8{ l[3], l[2], l[1], l[0], tl, a[0], a[1], a[2], a[3] };
            for (0..4) |r| for (0..4) |c| {
                const i = 4 + c - r;
                o[r][c] = avg3(e[i - 1], e[i], e[i + 1]);
            };
        },
        b_vr => {
            o[0] = .{ avg2(tl, a[0]), avg2(a[0], a[1]), avg2(a[1], a[2]), avg2(a[2], a[3]) };
            o[1] = .{ avg3(l[0], tl, a[0]), avg3(tl, a[0], a[1]), avg3(a[0], a[1], a[2]), avg3(a[1], a[2], a[3]) };
            o[2] = .{ avg3(l[1], l[0], tl), o[0][0], o[0][1], o[0][2] };
            o[3] = .{ avg3(l[2], l[1], l[0]), o[1][0], o[1][1], o[1][2] };
        },
        b_vl => {
            o[0] = .{ avg2(a[0], a[1]), avg2(a[1], a[2]), avg2(a[2], a[3]), avg2(a[3], a[4]) };
            o[1] = .{ avg3(a[0], a[1], a[2]), avg3(a[1], a[2], a[3]), avg3(a[2], a[3], a[4]), avg3(a[3], a[4], a[5]) };
            o[2] = .{ o[0][1], o[0][2], o[0][3], avg3(a[4], a[5], a[6]) };
            o[3] = .{ o[1][1], o[1][2], o[1][3], avg3(a[5], a[6], a[7]) };
        },
        b_hd => {
            o[0] = .{ avg2(l[0], tl), avg3(l[0], tl, a[0]), avg3(tl, a[0], a[1]), avg3(a[0], a[1], a[2]) };
            o[1] = .{ avg2(l[1], l[0]), avg3(l[1], l[0], tl), o[0][0], o[0][1] };
            o[2] = .{ avg2(l[2], l[1]), avg3(l[2], l[1], l[0]), o[1][0], o[1][1] };
            o[3] = .{ avg2(l[3], l[2]), avg3(l[3], l[2], l[1]), o[2][0], o[2][1] };
        },
        else => {
            o[0] = .{ avg2(l[0], l[1]), avg3(l[0], l[1], l[2]), avg2(l[1], l[2]), avg3(l[1], l[2], l[3]) };
            o[1] = .{ o[0][2], o[0][3], avg2(l[2], l[3]), avg3(l[2], l[3], l[3]) };
            o[2] = .{ o[1][2], o[1][3], l[3], l[3] };
            o[3] = @splat(l[3]);
        },
    }
    for (0..4) |r| @memcpy(buf[at + r * stride ..][0..4], &o[r]);
}

fn sat8(x: i32) i32 {
    return std.math.clamp(x, -128, 127);
}

/// Pixels across an edge: `px[at + k * step]` for k in -4..4.
const Edge = struct {
    px: []u8,
    at: usize,
    step: usize,

    fn get(e: Edge, k: i32) i32 {
        return e.px[@intCast(@as(isize, @intCast(e.at)) + k * @as(isize, @intCast(e.step)))];
    }

    fn set(e: Edge, k: i32, v: i32) void {
        e.px[@intCast(@as(isize, @intCast(e.at)) + k * @as(isize, @intCast(e.step)))] = clamp255(v);
    }

    fn simpleOk(e: Edge, limit: i32) bool {
        return @abs(e.get(-1) - e.get(0)) * 2 + (@abs(e.get(-2) - e.get(1)) >> 1) <= limit;
    }

    fn normalOk(e: Edge, edge: i32, interior: i32) bool {
        if (!e.simpleOk(2 * edge + interior)) return false;
        inline for (.{ .{ -4, -3 }, .{ -3, -2 }, .{ -2, -1 }, .{ 3, 2 }, .{ 2, 1 }, .{ 1, 0 } }) |pair| {
            if (@abs(e.get(pair[0]) - e.get(pair[1])) > interior) return false;
        }
        return true;
    }

    fn hev(e: Edge, t: i32) bool {
        return @abs(e.get(-2) - e.get(-1)) > t or @abs(e.get(1) - e.get(0)) > t;
    }

    fn common(e: Edge, outer: bool) void {
        const p1 = e.get(-2);
        const p0 = e.get(-1);
        const q0 = e.get(0);
        const q1 = e.get(1);
        var a = 3 * (q0 - p0);
        if (outer) a += sat8(p1 - q1);
        a = sat8(a);
        const f1 = @min(a + 4, 127) >> 3;
        const f2 = @min(a + 3, 127) >> 3;
        e.set(-1, p0 + f2);
        e.set(0, q0 - f1);
        if (!outer) {
            const u = (f1 + 1) >> 1;
            e.set(-2, p1 + u);
            e.set(1, q1 - u);
        }
    }

    fn mbEdge(e: Edge) void {
        const w = sat8(sat8(e.get(-2) - e.get(1)) + 3 * (e.get(0) - e.get(-1)));
        inline for (.{ .{ 27, 1 }, .{ 18, 2 }, .{ 9, 3 } }) |t| {
            const a = (t[0] * w + 63) >> 7;
            e.set(-t[1], e.get(-t[1]) + a);
            e.set(t[1] - 1, e.get(t[1] - 1) - a);
        }
    }
};

/// One edge of `n` pixels: across it each pixel steps `across`, along
/// it `along`.
fn filterEdge(buf: []u8, at: usize, across: usize, along: usize, n: usize, f: Filter, mb: bool, simple: bool) void {
    const edge: i32 = @as(i32, f.level) + @as(i32, if (mb) 2 else 0);
    for (0..n) |i| {
        const e: Edge = .{ .px = buf, .at = at + i * along, .step = across };
        if (simple) {
            if (e.simpleOk(2 * edge + f.interior)) e.common(true);
        } else if (e.normalOk(edge, f.interior)) {
            if (mb) {
                if (e.hev(f.hev)) e.common(true) else e.mbEdge();
            } else e.common(e.hev(f.hev));
        }
    }
}

/// The loop filter over the frame, macroblock by macroblock (§15).
fn loopFilter(p: *Yuv, filters: []const Filter, mbw: usize, mbh: usize, simple: bool) void {
    for (0..mbh) |my| for (0..mbw) |mx| {
        const f = filters[my * mbw + mx];
        if (f.level == 0) continue;
        const ys = p.y_stride;
        const y0 = (16 * my + 1) * ys + 16 * mx + 1;
        const cs = p.uv_stride;
        const c0 = (8 * my + 1) * cs + 8 * mx + 1;
        const planes = [_]struct { []u8, usize, usize, usize }{
            .{ p.y, y0, ys, 16 }, .{ p.u, c0, cs, 8 }, .{ p.v, c0, cs, 8 },
        };
        const count: usize = if (simple) 1 else 3;
        // Left edges, then inner vertical ones, then top, then inner
        // horizontal ones (§20.6).
        if (mx > 0) for (planes[0..count]) |pl| filterEdge(pl[0], pl[1], 1, pl[2], pl[3], f, true, simple);
        if (f.inner) for (planes[0..count]) |pl| {
            var x: usize = 4;
            while (x < pl[3]) : (x += 4) filterEdge(pl[0], pl[1] + x, 1, pl[2], pl[3], f, false, simple);
        };
        if (my > 0) for (planes[0..count]) |pl| filterEdge(pl[0], pl[1], pl[2], 1, pl[3], f, true, simple);
        if (f.inner) for (planes[0..count]) |pl| {
            var y: usize = 4;
            while (y < pl[3]) : (y += 4) filterEdge(pl[0], pl[1] + y * pl[2], pl[2], 1, pl[3], f, false, simple);
        };
    };
}

// libwebp's YUV to RGB (src/dsp/yuv.h): BT.601, limited range, 14-bit
// fixed point.
fn clip8(v: i32) u8 {
    return if (v & ~@as(i32, (256 << 6) - 1) == 0) @intCast(v >> 6) else if (v < 0) 0 else 255;
}

fn multHi(v: i32, c: i32) i32 {
    return (v * c) >> 8;
}

fn rgb(y: u8, u: u8, v: u8) u32 {
    const r = clip8(multHi(y, 19077) + multHi(v, 26149) - 14234);
    const g = clip8(multHi(y, 19077) - multHi(u, 6419) - multHi(v, 13320) + 8708);
    const b = clip8(multHi(y, 19077) + multHi(u, 33050) - 17685);
    return 0xff000000 | @as(u32, r) << 16 | @as(u32, g) << 8 | b;
}

/// One output row from luma and two chroma rows, the nearer `near`
/// weighted 3 to 1 against `far` (libwebp's fancy upsampler, both
/// directions).
fn upsampleRow(p: *const Yuv, y: usize, near: usize, far: usize, out: []u32) void {
    const w = p.width;
    var tl = p.chroma(0, far);
    var l = p.chroma(0, near);
    out[0] = edgePixel(p, 0, y, l, tl);
    var x: usize = 1;
    while (x <= (w - 1) / 2) : (x += 1) {
        const t = p.chroma(x, far);
        const c = p.chroma(x, near);
        var uv0: [2]u8 = undefined;
        var uv1: [2]u8 = undefined;
        for (0..2) |ch| {
            const avg: u32 = @as(u32, tl[ch]) + t[ch] + l[ch] + c[ch] + 8;
            // near row: weights toward the near chroma row's samples
            const diag_near_left = (avg + 2 * (@as(u32, t[ch]) + l[ch])) >> 3;
            const diag_near_right = (avg + 2 * (@as(u32, tl[ch]) + c[ch])) >> 3;
            uv0[ch] = @intCast((diag_near_right + l[ch]) >> 1);
            uv1[ch] = @intCast((diag_near_left + c[ch]) >> 1);
        }
        out[2 * x - 1] = rgb(p.luma(2 * x - 1, y), uv0[0], uv0[1]);
        out[2 * x] = rgb(p.luma(2 * x, y), uv1[0], uv1[1]);
        tl = t;
        l = c;
    }
    if (w & 1 == 0) out[w - 1] = edgePixel(p, w - 1, y, l, tl);
}

fn edgePixel(p: *const Yuv, x: usize, y: usize, near: [2]u8, far: [2]u8) u32 {
    var uv: [2]u8 = undefined;
    for (0..2) |ch| uv[ch] = @intCast((3 * @as(u32, near[ch]) + far[ch] + 2) >> 2);
    return rgb(p.luma(x, y), uv[0], uv[1]);
}

/// The planes as straight, opaque 0xFFRRGGBB pixels.
fn toRgb(p: *const Yuv, out: []u32) void {
    const w = p.width;
    const ch = (p.height + 1) / 2;
    for (0..p.height) |y| {
        // Row y sits between chroma rows (y - 1) / 2 and (y + 1) / 2: the
        // one it's in is near, the other far; the first and (an even
        // height's) last row have one.
        const near = y / 2;
        const far = if (y == 0) 0 else if (y & 1 == 1) @min((y + 1) / 2, ch - 1) else (y - 1) / 2;
        upsampleRow(p, y, near, far, out[y * w ..][0..w]);
    }
}

const testing = std.testing;

test "the frame header: size, key frames only, shown frames only, partitions within the data" {
    const file = @embedFile("testdata/webp/lossy_text.webp");
    const bits = file[20..][0..std.mem.readInt(u32, file[16..20], .little)];
    try testing.expectEqual([2]u32{ 64, 48 }, try size(bits));
    var buf: [4096]u8 = undefined;
    const b = buf[0..bits.len];
    @memcpy(b, bits);
    b[0] |= 1; // an inter frame
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, b, 1 << 20));
    @memcpy(b, bits);
    b[0] &= ~@as(u8, 0x10); // not shown
    try testing.expectError(error.Unsupported, decodeYuv(testing.allocator, b, 1 << 20));
    @memcpy(b, bits);
    b[4] = 0; // no start code
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, b, 1 << 20));
    @memcpy(b, bits);
    b[6] = 0;
    b[7] = 0; // no width
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, b, 1 << 20));
    @memcpy(b, bits);
    b[2] = 0xff; // a first partition longer than the data
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, b, 1 << 20));
    try testing.expectError(error.TooLarge, decodeYuv(testing.allocator, bits, 64 * 48 - 1));
    var yuv = try decodeYuv(testing.allocator, bits, 64 * 48);
    yuv.deinit(testing.allocator);
}

/// RFC 6386 §7.3's boolean encoder, to check the decoder against.
const TestEncoder = struct {
    out: std.ArrayList(u8) = .empty,
    range: u32 = 255,
    bottom: u32 = 0,
    bit_count: i32 = 24,

    fn carry(e: *TestEncoder) void {
        var i = e.out.items.len;
        while (i > 0) {
            i -= 1;
            if (e.out.items[i] != 255) {
                e.out.items[i] += 1;
                return;
            }
            e.out.items[i] = 0;
        }
    }

    fn put(e: *TestEncoder, gpa: std.mem.Allocator, prob: u8, bit: bool) !void {
        const split = 1 + (((e.range - 1) * prob) >> 8);
        if (bit) {
            e.bottom +%= split;
            e.range -= split;
        } else e.range = split;
        while (e.range < 128) {
            e.range <<= 1;
            if (e.bottom & (1 << 31) != 0) e.carry();
            e.bottom <<= 1;
            e.bit_count -= 1;
            if (e.bit_count == 0) {
                try e.out.append(gpa, @truncate(e.bottom >> 24));
                e.bottom &= (1 << 24) - 1;
                e.bit_count = 8;
            }
        }
    }

    fn flush(e: *TestEncoder, gpa: std.mem.Allocator) !void {
        var c = e.bit_count;
        var v = e.bottom;
        if (v & (@as(u32, 1) << @intCast(32 - c)) != 0) e.carry();
        v <<= @intCast(@as(u32, @intCast(c)) & 7);
        c >>= 3;
        while (c > 0) : (c -= 1) v <<= 8;
        for (0..4) |_| {
            try e.out.append(gpa, @truncate(v >> 24));
            v <<= 8;
        }
    }
};

test "the boolean decoder reads back what RFC 6386's encoder wrote, and zeros past its end" {
    var e: TestEncoder = .{};
    defer e.out.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(6386);
    const r = prng.random();
    var probs: [2000]u8 = undefined;
    var bits: [2000]bool = undefined;
    for (&probs, &bits) |*p, *b| {
        p.* = r.intRangeAtMost(u8, 1, 255);
        // Mostly the likely value, as real streams are.
        b.* = r.uintLessThan(u16, 256) >= p.*;
        try e.put(testing.allocator, p.*, b.*);
    }
    try e.flush(testing.allocator);
    var d = Bools.init(e.out.items);
    for (probs, bits) |p, b| try testing.expectEqual(b, d.get(p));
    var empty = Bools.init(&.{});
    try testing.expectEqual(@as(u32, 0), empty.uint(16));
}

/// Writes `v` in `n` bits at probability 128, as `Bools.uint` reads them.
fn putUint(e: *TestEncoder, gpa: std.mem.Allocator, v: u32, n: u5) !void {
    var i = n;
    while (i > 0) {
        i -= 1;
        try e.put(gpa, 128, v >> i & 1 != 0);
    }
}

/// Writes an optional signed value, as `Bools.maybeInt` reads it.
fn putInt(e: *TestEncoder, gpa: std.mem.Allocator, v: ?i32, n: u5) !void {
    try e.put(gpa, 128, v != null);
    const x = v orelse return;
    try putUint(e, gpa, @abs(x), n);
    try e.put(gpa, 128, x < 0);
}

test "the frame header: every field read at its width, in order" {
    const gpa = testing.allocator;
    var e: TestEncoder = .{};
    defer e.out.deinit(gpa);
    try putUint(&e, gpa, 0, 2); // color space, clamping
    try e.put(gpa, 128, true); // segmentation
    try e.put(gpa, 128, true); // update map
    try e.put(gpa, 128, true); // update data
    try e.put(gpa, 128, false); // deltas, not absolute
    for ([4]?i32{ -100, null, 7, 127 }) |q| try putInt(&e, gpa, q, 7);
    for ([4]?i32{ 63, -2, null, -63 }) |f| try putInt(&e, gpa, f, 6);
    for ([3]?u32{ 200, null, 1 }) |p| {
        try e.put(gpa, 128, p != null);
        if (p) |v| try putUint(&e, gpa, v, 8);
    }
    try e.put(gpa, 128, true); // simple filter
    try putUint(&e, gpa, 45, 6);
    try putUint(&e, gpa, 5, 3);
    try e.put(gpa, 128, true); // loop filter deltas
    try e.put(gpa, 128, true); // updated
    for ([4]?i32{ 1, -60, null, 33 }) |d| try putInt(&e, gpa, d, 6);
    for ([4]?i32{ -5, 0, 62, null }) |d| try putInt(&e, gpa, d, 6);
    try putUint(&e, gpa, 3, 2); // 8 partitions
    try putUint(&e, gpa, 99, 7);
    for ([5]?i32{ -15, 15, null, 3, -1 }) |d| try putInt(&e, gpa, d, 4);
    try e.put(gpa, 128, false); // refresh entropy probs
    // One token probability updated: the first of the last plane's last
    // context.
    for (tables.coeff_update_probs, 0..) |t, i| for (t, 0..) |b, j| for (b, 0..) |c, k| for (c, 0..) |p, l| {
        const here = i == 3 and j == 7 and k == 2 and l == 0;
        try e.put(gpa, p, here);
        if (here) try putUint(&e, gpa, 77, 8);
    };
    try e.put(gpa, 128, true); // skip flags
    try putUint(&e, gpa, 201, 8);
    try putUint(&e, gpa, 0x2a5, 10); // what the macroblocks would read next
    try e.flush(gpa);

    var bd = Bools.init(e.out.items);
    var probs: [4][8][3][11]u8 = undefined;
    const fh = readHeader(&bd, &probs);
    const h = fh.hdr;
    try testing.expect(h.segmentation and h.update_map and !h.absolute);
    try testing.expectEqual([4]i32{ -100, 0, 7, 127 }, h.seg_quant);
    try testing.expectEqual([4]i32{ 63, -2, 0, -63 }, h.seg_filter);
    try testing.expectEqual([3]u8{ 200, 255, 1 }, h.seg_probs);
    try testing.expect(h.simple);
    try testing.expectEqual(45, h.level);
    try testing.expectEqual(5, h.sharpness);
    try testing.expect(h.deltas);
    try testing.expectEqual([4]i32{ 1, -60, 0, 33 }, h.ref_delta);
    try testing.expectEqual([4]i32{ -5, 0, 62, 0 }, h.mode_delta);
    try testing.expectEqual(8, fh.parts_n);
    try testing.expectEqual(99, fh.q_index);
    try testing.expectEqual([5]i32{ -15, 15, 0, 3, -1 }, fh.q_deltas);
    try testing.expectEqual(77, probs[3][7][2][0]);
    try testing.expectEqual(tables.default_coeff_probs[3][7][2][1], probs[3][7][2][1]);
    try testing.expectEqual(201, h.skip_prob.?);
    try testing.expectEqual(0x2a5, bd.uint(10));
}

test "quantizers per segment: deltas, absolute values, the Y2 and UV rules, clamped indexes" {
    var h: Header = .{};
    // Y1 DC, Y2 DC ×2, Y2 AC ×155/100, UV DC: the tables at q plus each delta.
    var q = quantsOf(&h, 10, .{ 5, -3, 2, 1, -1 });
    try testing.expectEqual(Quant{
        .{ tables.dc_qlookup[15], tables.ac_qlookup[10] },
        .{ @as(i32, tables.dc_qlookup[7]) * 2, @divTrunc(@as(i32, tables.ac_qlookup[12]) * 155, 100) },
        .{ tables.dc_qlookup[11], tables.ac_qlookup[9] },
    }, q[0]);
    // Y2 AC at least 8; UV DC at most 132; indexes kept within 0..127.
    q = quantsOf(&h, 0, .{ -9, 0, 0, 0, 0 });
    try testing.expectEqual(8, q[0][1][1]);
    try testing.expectEqual(tables.dc_qlookup[0], q[0][0][0]);
    q = quantsOf(&h, 127, .{ 9, 0, 0, 0, 0 });
    try testing.expectEqual(132, q[0][2][0]);
    try testing.expectEqual(tables.dc_qlookup[127], q[0][0][0]);
    // Segments: added to the frame's, or in its place.
    h.segmentation = true;
    h.seg_quant = .{ 0, 20, -20, 117 };
    q = quantsOf(&h, 30, @splat(0));
    try testing.expectEqual(tables.ac_qlookup[50], q[1][0][1]);
    try testing.expectEqual(tables.ac_qlookup[10], q[2][0][1]);
    try testing.expectEqual(tables.ac_qlookup[127], q[3][0][1]);
    h.absolute = true;
    q = quantsOf(&h, 30, @splat(0));
    try testing.expectEqual(tables.ac_qlookup[20], q[1][0][1]);
    try testing.expectEqual(tables.ac_qlookup[0], q[2][0][1]);
}

test "loop filter levels: segments, deltas for 4×4 macroblocks, sharpness, thresholds" {
    var h: Header = .{ .level = 30 };
    try testing.expectEqual(Filter{ .level = 30, .interior = 30, .hev = 1, .inner = false }, filterOf(&h, 0, dc_pred, false));
    try testing.expect(filterOf(&h, 0, b_pred, false).inner);
    try testing.expect(filterOf(&h, 0, dc_pred, true).inner);
    // High edge variance thresholds at 15 and 40.
    h.level = 14;
    try testing.expectEqual(0, filterOf(&h, 0, dc_pred, false).hev);
    h.level = 15;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, false).hev);
    h.level = 39;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, false).hev);
    h.level = 40;
    try testing.expectEqual(2, filterOf(&h, 0, dc_pred, false).hev);
    // Sharpness: interior halved up to 4, quartered past it, at most
    // 9 - sharpness, at least 1.
    h.level = 32;
    h.sharpness = 4;
    try testing.expectEqual(5, filterOf(&h, 0, dc_pred, false).interior);
    h.level = 12;
    try testing.expectEqual(5, filterOf(&h, 0, dc_pred, false).interior);
    h.sharpness = 5;
    try testing.expectEqual(3, filterOf(&h, 0, dc_pred, false).interior);
    h.level = 2;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, false).interior);
    // Deltas: the intra frame's and, for 4×4 macroblocks, mode 0's;
    // clamped before and after.
    h = .{ .level = 30, .deltas = true, .ref_delta = .{ 5, 50, 50, 50 }, .mode_delta = .{ -20, 50, 50, 50 } };
    try testing.expectEqual(35, filterOf(&h, 0, dc_pred, false).level);
    try testing.expectEqual(15, filterOf(&h, 0, b_pred, false).level);
    h.ref_delta[0] = 40;
    try testing.expectEqual(63, filterOf(&h, 0, dc_pred, false).level);
    h = .{ .level = 50, .segmentation = true, .seg_filter = .{ 30, -60, 0, 0 } };
    try testing.expectEqual(63, filterOf(&h, 0, dc_pred, false).level);
    try testing.expectEqual(0, filterOf(&h, 1, dc_pred, false).level);
    h.absolute = true;
    try testing.expectEqual(30, filterOf(&h, 0, dc_pred, false).level);
    // Clamped once, after every delta, as libwebp's
    // PrecomputeFilterStrengths (RFC 6386's sample clamps twice): segment
    // level 70 and a delta of -10 are 60, not 53.
    h = .{ .segmentation = true, .absolute = true, .seg_filter = .{ 70, 0, 0, 0 }, .deltas = true, .ref_delta = .{ -10, 0, 0, 0 } };
    try testing.expectEqual(60, filterOf(&h, 0, dc_pred, false).level);
    // 20 - 30 + 10 is 0: no filtering, not 10.
    h = .{ .level = 20, .segmentation = true, .seg_filter = .{ -30, 0, 0, 0 }, .deltas = true, .ref_delta = .{ 10, 0, 0, 0 } };
    try testing.expectEqual(0, filterOf(&h, 0, dc_pred, false).level);
}

test "a frame whose partitions run out is refused before its planes are allocated" {
    // A shown 1×1 key frame, its first partition 0 bytes long.
    const empty = [_]u8{ 0x10, 0, 0, 0x9d, 0x01, 0x2a, 1, 0, 1, 0 };
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.Malformed, decodeYuv(failing.allocator(), &empty, 1 << 20));
    // A first partition of zeros and no token partition.
    const no_tokens = [_]u8{ 0x10 | 4 << 5, 0, 0, 0x9d, 0x01, 0x2a, 1, 0, 1, 0, 0, 0, 0, 0 };
    try testing.expectError(error.Malformed, decodeYuv(failing.allocator(), &no_tokens, 1 << 20));
}

test "a first partition that ran out stays run out however much more is read" {
    // An empty first partition, then token data of zeros.
    var frame: [42]u8 = @splat(0);
    frame[0..10].* = .{ 0x10, 0, 0, 0x9d, 0x01, 0x2a, 1, 0, 1, 0 };
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, &frame, 1 << 20));
}

test "token partitions no macroblock row reads may be empty (libwebp); the last isn't" {
    const gpa = testing.allocator;
    var e: TestEncoder = .{};
    defer e.out.deinit(gpa);
    try putUint(&e, gpa, 0, 2); // color space, clamping
    try e.put(gpa, 128, false); // no segmentation
    try e.put(gpa, 128, false); // normal filter
    try putUint(&e, gpa, 0, 6); // level
    try putUint(&e, gpa, 0, 3); // sharpness
    try e.put(gpa, 128, false); // no deltas
    try putUint(&e, gpa, 2, 2); // 4 partitions
    try putUint(&e, gpa, 10, 7);
    for (0..5) |_| try putInt(&e, gpa, null, 4);
    try e.put(gpa, 128, false); // refresh entropy probs
    for (tables.coeff_update_probs) |t| for (t) |b| for (b) |c| for (c) |p| try e.put(gpa, p, false);
    try e.put(gpa, 128, true); // skip flags
    try putUint(&e, gpa, 1, 8); // almost surely skipped
    // The one macroblock: skipped, DC prediction for Y and UV.
    try e.put(gpa, 1, true);
    try e.put(gpa, 145, true);
    try e.put(gpa, 156, false);
    try e.put(gpa, 163, false);
    try e.put(gpa, 142, false);
    try e.flush(gpa);
    const p0 = e.out.items;
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    const tag: u32 = 0x10 | @as(u32, @intCast(p0.len)) << 5;
    try frame.appendSlice(gpa, &.{ @truncate(tag), @truncate(tag >> 8), @truncate(tag >> 16), 0x9d, 0x01, 0x2a, 1, 0, 1, 0 });
    try frame.appendSlice(gpa, p0);
    // Partition sizes 4, 0, 0, then the last: 4 bytes.
    try frame.appendSlice(gpa, &.{ 4, 0, 0, 0, 0, 0, 0, 0, 0 });
    try frame.appendNTimes(gpa, 0, 8);
    var yuv = try decodeYuv(gpa, frame.items, 1 << 20);
    yuv.deinit(gpa);
    // The last empty: refused.
    frame.shrinkRetainingCapacity(frame.items.len - 4);
    try testing.expectError(error.Malformed, decodeYuv(gpa, frame.items, 1 << 20));
}

test "4×4 prediction: each mode as RFC 6386's reference code computes it" {
    // From a port of §20.14's predict.c, for these edges.
    const a = [8]u8{ 10, 200, 30, 180, 50, 160, 70, 140 };
    const l = [4]u8{ 220, 15, 240, 5 };
    const want = [_]struct { u8, [4][4]u8 }{
        .{ b_dc, [4][4]u8{ .{ 113, 113, 113, 113 }, .{ 113, 113, 113, 113 }, .{ 113, 113, 113, 113 }, .{ 113, 113, 113, 113 } } },
        .{ b_tm, [4][4]u8{ .{ 130, 255, 150, 255 }, .{ 0, 115, 0, 95 }, .{ 150, 255, 170, 255 }, .{ 0, 105, 0, 85 } } },
        .{ b_ve, [4][4]u8{ .{ 80, 110, 110, 110 }, .{ 80, 110, 110, 110 }, .{ 80, 110, 110, 110 }, .{ 80, 110, 110, 110 } } },
        .{ b_he, [4][4]u8{ .{ 139, 139, 139, 139 }, .{ 123, 123, 123, 123 }, .{ 125, 125, 125, 125 }, .{ 64, 64, 64, 64 } } },
        .{ b_ld, [4][4]u8{ .{ 110, 110, 110, 110 }, .{ 110, 110, 110, 110 }, .{ 110, 110, 110, 110 }, .{ 110, 110, 110, 123 } } },
        .{ b_rd, [4][4]u8{ .{ 108, 80, 110, 110 }, .{ 139, 108, 80, 110 }, .{ 123, 139, 108, 80 }, .{ 125, 123, 139, 108 } } },
        .{ b_vr, [4][4]u8{ .{ 55, 105, 115, 105 }, .{ 108, 80, 110, 110 }, .{ 139, 55, 105, 115 }, .{ 123, 108, 80, 110 } } },
        .{ b_vl, [4][4]u8{ .{ 105, 115, 105, 115 }, .{ 110, 110, 110, 110 }, .{ 115, 105, 115, 110 }, .{ 110, 110, 110, 110 } } },
        .{ b_hd, [4][4]u8{ .{ 160, 108, 80, 110 }, .{ 118, 139, 160, 108 }, .{ 128, 123, 118, 139 }, .{ 123, 125, 128, 123 } } },
        .{ b_hu, [4][4]u8{ .{ 118, 123, 128, 125 }, .{ 128, 125, 123, 64 }, .{ 123, 64, 5, 5 }, .{ 5, 5, 5, 5 } } },
    };
    for (want) |m| {
        var buf: [16]u8 = undefined;
        predict4(&buf, 0, 4, m[0], a, l, 100);
        for (0..4) |r| try testing.expectEqualSlices(u8, &m[1][r], buf[4 * r ..][0..4]);
    }
}

test "the inverse DCT's constants, at values where one off would show" {
    // (x * 35468) >> 16 and x + ((x * 20091) >> 16), §14.4.
    try testing.expectEqual(-17733, mulSin(-32765));
    try testing.expectEqual(-42810, mulCos(-32765));
    try testing.expectEqual(-17732, mulSin(-32763));
    try testing.expectEqual(-42807, mulCos(-32763));
}

test "frame versions past 3 are malformed" {
    const file = @embedFile("testdata/webp/lossy_text.webp");
    var b: [4096]u8 = undefined;
    const bits = file[20..][0..std.mem.readInt(u32, file[16..20], .little)];
    @memcpy(b[0..bits.len], bits);
    b[0] = (b[0] & ~@as(u8, 0x0e)) | 4 << 1;
    try testing.expectError(error.Malformed, decodeYuv(testing.allocator, b[0..bits.len], 1 << 20));
}

test "partition sizes: each within what follows the size table" {
    var parts: [8]Bools = undefined;
    // Two partitions: the first 2 bytes long, the second the rest.
    try partitions("\x02\x00\x00abcd", 2, &parts);
    try testing.expectEqual(2, parts[0].data.len);
    try testing.expectEqual(2, parts[1].data.len);
    // The last empty: refused, as libwebp does.
    try testing.expectError(error.Malformed, partitions("\x04\x00\x00abcd", 2, &parts));
    try partitions("\x03\x00\x00abcd", 2, &parts);
    try testing.expectError(error.Malformed, partitions("\x05\x00\x00abcd", 2, &parts));
    try testing.expectError(error.Malformed, partitions("\x01\x00\x00a\x05\x00\x00bc", 3, &parts));
    try testing.expectError(error.Malformed, partitions("\x01\x00", 2, &parts));
}
