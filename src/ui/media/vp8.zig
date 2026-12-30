// SPDX-License-Identifier: MIT

//! VP8: WebP's lossy key frames and a VP8 video's frames, to YUV planes and RGB pixels.
//!
//! Spec: RFC 6386, "VP8 Data Format and Decoding Guide" (its reference decoder, §20, settles the exact
//! arithmetic); WebP's conversion to RGB is libwebp's, what browsers show.
//! https://www.rfc-editor.org/rfc/rfc6386
//!
//! A frame is a frame tag (a key frame's followed by a start code and its size), a first partition read
//! with a boolean (arithmetic) decoder: the frame header (segments, loop filter, quantizers, which
//! reference frames it updates, probability updates) and each macroblock's segment, skip flag and modes;
//! then 1 to 8 token partitions, one per macroblock row in turn, of DCT coefficients (a tree of tokens
//! with contexts from the blocks above and left, the luma DCs of most macroblocks in their own block
//! through a Walsh-Hadamard transform). A key frame's macroblocks are predicted from the pixels above and
//! left (a 16×16 luma mode or sixteen 4×4 ones, a chroma mode); an inter frame's mostly from one of three
//! reference frames, the last, golden and altref, moved by motion vectors (`vp8_inter.zig`). Each
//! block's inverse DCT is added; then the whole frame goes through the loop filter, edge by edge in
//! macroblock order, and becomes the references the header says. The probabilities a frame updates are
//! kept for the next unless it says otherwise; a key frame starts them over. The YUV 4:2:0 result is
//! made RGB with libwebp's "fancy" chroma upsampling and its integer BT.601 conversion.
//!
//! `Decoder` keeps what a video's frames share; WebP decodes one key frame with libwebp's stricter
//! rules (`Decoder.webp`).
//!
//! Untrusted input: partition sizes are checked against the data; the boolean decoder reads zeros past
//! its end (as the spec's does), so a short stream decodes to something, never out of bounds; motion
//! vectors read only inside their reference frame. The size is capped before memory is taken.
// ponytail: no dithering; a frame that fails leaves no reference frames until the next key frame.

const std = @import("std");
const tables = @import("vp8_tables.zig");
const inter = @import("vp8_inter.zig");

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
pub const Bools = struct {
    data: []const u8,
    pos: usize = 0,
    value: u32 = 0,
    range: u32 = 255,
    bit_count: u4 = 0,
    /// Bytes wanted past the end, at most 2. The value reads a byte ahead,
    /// so the second is where libwebp's reader sets `eof_`.
    missed: u2 = 0,

    /// A boolean decoder over `data` (RFC 6386 §7.3).
    pub fn init(data: []const u8) Bools {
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

    /// The next bool, `prob` its chance in 256 of being false.
    pub fn get(b: *Bools, prob: u8) bool {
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

    /// An `n`-bit literal, most significant first, each at probability 128 (VP9's L(n)).
    pub fn uint(b: *Bools, n: u5) u32 {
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

    /// As `maybeInt`, but `old` when its flag is clear.
    fn maybeUpdate(b: *Bools, n: u5, old: i32) i32 {
        if (!b.get(128)) return old;
        const z: i32 = @intCast(b.uint(n));
        return if (b.get(128)) -z else z;
    }

    /// A value read down a tree (§8.1): leaves negated, `probs` per node.
    pub fn tree(b: *Bools, t: []const i8, probs: []const u8) u8 {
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

/// The frame header's segment and loop filter fields; a key frame starts them over, an inter frame keeps
/// those it doesn't update.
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

/// Token, vector and mode probabilities: what a frame's header updates and the next frames keep, unless
/// it says not to; a key frame starts them over.
const Probs = struct {
    coeff: [4][8][3][11]u8 = tables.default_coeff_probs,
    mv: [2][19]u8 = inter.default_mv_probs,
    ymode: [4]u8 = inter.default_ymode_probs,
    uvmode: [3]u8 = inter.default_uvmode_probs,
};

/// Dequantization factors of one segment: [Y, Y2, UV][DC, AC].
const Quant = [3][2]i32;

fn clampQ(q: i32) usize {
    return @intCast(std.math.clamp(q, 0, 127));
}

/// The frame header's fields for this frame alone (§9.2 to §9.11, §19.2).
const FrameHeader = struct {
    parts_n: usize,
    q_index: i32,
    /// Y1 DC, Y2 DC, Y2 AC, UV DC, UV AC.
    q_deltas: [5]i32,
    refresh_golden: bool = true,
    refresh_alt: bool = true,
    /// 1: the last frame, 2: altref (for golden) or golden (for altref); 0 and 3 nothing.
    copy_golden: u2 = 0,
    copy_alt: u2 = 0,
    /// Per reference frame (intra, last, golden, altref).
    sign_bias: [4]bool = @splat(false),
    refresh_last: bool = true,
    /// The probabilities to go back to after this frame, when it doesn't keep its own.
    saved: ?Probs = null,
    prob_intra: u8 = 0,
    prob_last: u8 = 0,
    prob_gf: u8 = 0,
};

/// Reads the frame header from the first partition into `hdr` and `probs` (§19.2, §20.4's decode_frame).
fn readHeader(bd: *Bools, hdr: *Header, probs: *Probs, key: bool) FrameHeader {
    if (key) {
        hdr.* = .{};
        probs.* = .{};
        _ = bd.uint(2); // color space and clamping: both ignored, as libwebp does
    }
    hdr.segmentation = bd.get(128);
    hdr.update_map = false;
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
        // Review of #1083: a delta whose flag is clear keeps its value (libvpx's; a key frame starts them at 0).
        for (&hdr.ref_delta) |*d| d.* = bd.maybeUpdate(6, d.*);
        for (&hdr.mode_delta) |*d| d.* = bd.maybeUpdate(6, d.*);
    }
    var fh: FrameHeader = .{ .parts_n = @as(usize, 1) << @intCast(bd.uint(2)), .q_index = @intCast(bd.uint(7)), .q_deltas = undefined };
    for (&fh.q_deltas) |*x| x.* = bd.maybeInt(4);
    if (!key) {
        fh.refresh_golden = bd.get(128);
        fh.refresh_alt = bd.get(128);
        if (!fh.refresh_golden) fh.copy_golden = @intCast(bd.uint(2));
        if (!fh.refresh_alt) fh.copy_alt = @intCast(bd.uint(2));
        fh.sign_bias[2] = bd.get(128);
        fh.sign_bias[3] = bd.get(128);
    }
    const refresh_entropy = bd.get(128);
    if (!key) fh.refresh_last = bd.get(128);
    if (!refresh_entropy) fh.saved = probs.*;
    for (&probs.coeff, 0..) |*t, i| for (t, 0..) |*b, j| for (b, 0..) |*c, k| for (c, 0..) |*p, l| {
        if (bd.get(tables.coeff_update_probs[i][j][k][l])) p.* = @intCast(bd.uint(8));
    };
    hdr.skip_prob = if (bd.get(128)) @intCast(bd.uint(8)) else null;
    if (!key) {
        fh.prob_intra = @intCast(bd.uint(8));
        fh.prob_last = @intCast(bd.uint(8));
        fh.prob_gf = @intCast(bd.uint(8));
        if (bd.get(128)) for (&probs.ymode) |*p| {
            p.* = @intCast(bd.uint(8));
        };
        if (bd.get(128)) for (&probs.uvmode) |*p| {
            p.* = @intCast(bd.uint(8));
        };
        for (&probs.mv, inter.mv_update_probs) |*c, u| for (c, u) |*p, up| {
            if (bd.get(up)) {
                const x = bd.uint(7);
                p.* = if (x != 0) @intCast(x << 1) else 1;
            }
        };
    }
    return fh;
}

/// The token partitions after the first (§9.5): their sizes, three bytes each but the last's, then their
/// data, each within the bytes. `strict`: the last holds something (libwebp's ParsePartitions).
fn partitions(rest: []const u8, n: usize, parts: *[8]Bools, strict: bool) Error!void {
    if (rest.len < 3 * (n - 1)) return error.Malformed;
    var at: usize = 3 * (n - 1);
    for (0..n) |i| {
        const len = if (i < n - 1)
            @as(usize, rest[3 * i]) | @as(usize, rest[3 * i + 1]) << 8 | @as(usize, rest[3 * i + 2]) << 16
        else
            rest.len - at;
        if (len > rest.len - at) return error.Malformed;
        if (strict and i == n - 1 and len == 0) return error.Malformed;
        parts[i] = Bools.init(rest[at..][0..len]);
        at += len;
    }
}

/// Each segment's dequantization factors (§9.6, §14.1, §20.4's dequant_init).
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

/// Decodes a WebP's key frame to its planes; the caller frees them with `Yuv.deinit`.
pub fn decodeYuv(gpa: std.mem.Allocator, data: []const u8, max_pixels: u64) Error!Yuv {
    var d: Decoder = .{ .gpa = gpa, .max_pixels = max_pixels, .webp = true };
    defer d.deinit();
    _ = try d.decodeFrame(data);
    const i = d.refs[1];
    const yuv = d.frames[i].?;
    d.frames[i] = null;
    return yuv;
}

/// A frame's planes: a border row above and column left, 127 and 129, four more columns right of luma
/// (the last macroblock's above right), all made once and never written by decoding.
fn newYuv(gpa: std.mem.Allocator, w: u32, h: u32, mbw: usize, mbh: usize) Error!Yuv {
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
    inline for (.{ .{ "y", "y_stride" }, .{ "u", "uv_stride" }, .{ "v", "uv_stride" } }) |pl| {
        const buf = @field(yuv, pl[0]);
        const stride = @field(yuv, pl[1]);
        @memset(buf, 129);
        @memset(buf[0..stride], 127);
    }
    return yuv;
}

/// The three planes of a frame as prediction reads and writes them: every decoded pixel, the macroblocks
/// past the shown size too.
fn planesOf(p: *Yuv) [3]inter.Plane {
    const yw = p.y_stride - 5;
    const cw = p.uv_stride - 1;
    const yh = p.y.len / p.y_stride - 1;
    const ch = p.u.len / p.uv_stride - 1;
    return .{
        .{ .px = p.y, .origin = p.y_stride + 1, .stride = p.y_stride, .w = @intCast(yw), .h = @intCast(yh) },
        .{ .px = p.u, .origin = p.uv_stride + 1, .stride = p.uv_stride, .w = @intCast(cw), .h = @intCast(ch) },
        .{ .px = p.v, .origin = p.uv_stride + 1, .stride = p.uv_stride, .w = @intCast(cw), .h = @intCast(ch) },
    };
}

/// What a VP8 video's frames share: the reference frames, the probabilities and header fields frames
/// keep, the segment map. One frame at a time, from a key frame on.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    max_pixels: u64,
    /// WebP's rules, libwebp's: a key frame, shown; every partition the macroblocks read holding what
    /// they read, the last never empty; the loop filter's level clamped once, after its deltas. Off, a
    /// video's, libvpx's: data running out reads zeros, a segment's level clamped before the deltas too.
    webp: bool = false,
    /// The last key frame's size.
    width: u32 = 0,
    height: u32 = 0,
    mbw: usize = 0,
    mbh: usize = 0,
    /// Frame buffers, made as needed: the references and the one being decoded.
    frames: [4]?Yuv = @splat(null),
    /// Which buffer each reference frame is: [1] last, [2] golden, [3] altref ([0] unused).
    refs: [4]u2 = @splat(0),
    /// A key frame decoded, nothing failed since: inter frames have their references.
    keyed: bool = false,
    hdr: Header = .{},
    probs: Probs = .{},
    mbs: []inter.Mb = &.{},
    segmap: []u8 = &.{},
    filters: []Filter = &.{},
    above_modes: [][4]u8 = &.{},
    above_nz: [][9]u1 = &.{},

    /// Frees its frame buffers.
    pub fn deinit(d: *Decoder) void {
        d.free();
    }

    fn free(d: *Decoder) void {
        for (&d.frames) |*f| if (f.*) |*y| {
            y.deinit(d.gpa);
            f.* = null;
        };
        d.gpa.free(d.mbs);
        d.gpa.free(d.segmap);
        d.gpa.free(d.filters);
        d.gpa.free(d.above_modes);
        d.gpa.free(d.above_nz);
        d.mbs = &.{};
        d.segmap = &.{};
        d.filters = &.{};
        d.above_modes = &.{};
        d.above_nz = &.{};
        d.width = 0;
        d.height = 0;
        d.mbw = 0;
        d.mbh = 0;
        d.keyed = false;
    }

    /// The next frame must be a key frame (a seek).
    pub fn reset(d: *Decoder) void {
        d.keyed = false;
    }

    /// Everything sized for a key frame of `w` × `h`; the frames themselves made when first decoded into.
    fn resize(d: *Decoder, w: u32, h: u32) Error!void {
        if (w == d.width and h == d.height and d.mbs.len != 0) return;
        d.free();
        errdefer d.free();
        const mbw: usize = (w + 15) / 16;
        const mbh: usize = (h + 15) / 16;
        d.mbs = try d.gpa.alloc(inter.Mb, mbw * mbh);
        d.segmap = try d.gpa.alloc(u8, mbw * mbh);
        @memset(d.segmap, 0);
        d.filters = try d.gpa.alloc(Filter, mbw * mbh);
        d.above_modes = try d.gpa.alloc([4]u8, mbw);
        d.above_nz = try d.gpa.alloc([9]u1, mbw);
        d.width = w;
        d.height = h;
        d.mbw = mbw;
        d.mbh = mbh;
    }

    /// A buffer no reference frame is, made if it isn't yet.
    fn slot(d: *Decoder) Error!u2 {
        for (0..4) |i| {
            const s: u2 = @intCast(i);
            if (d.keyed and (s == d.refs[1] or s == d.refs[2] or s == d.refs[3])) continue;
            if (d.frames[i] == null) d.frames[i] = try newYuv(d.gpa, d.width, d.height, d.mbw, d.mbh);
            return s;
        }
        unreachable; // three references, four buffers
    }

    /// Decodes one frame: the frame to show, valid until the next call, or null for one not shown (an
    /// altref). An inter frame before a key frame, or after one that failed, is `Malformed`.
    pub fn decodeFrame(d: *Decoder, data: []const u8) Error!?*const Yuv {
        // Whatever fails leaves the references unknown.
        errdefer d.keyed = false;
        if (data.len < 3) return error.Malformed;
        const tag = @as(u32, data[0]) | @as(u32, data[1]) << 8 | @as(u32, data[2]) << 16;
        const key = tag & 1 == 0;
        const version = tag >> 1 & 7;
        const shown = tag >> 4 & 1 != 0;
        var w = d.width;
        var h = d.height;
        if (key) {
            const wh = try size(data);
            w = wh[0];
            h = wh[1];
            if (@as(u64, w) * h > d.max_pixels) return error.TooLarge;
        } else if (d.webp) return error.Malformed;
        if (version > 3) return error.Malformed;
        if (d.webp and !shown) return error.Unsupported;
        if (!key and !d.keyed) return error.Malformed;
        const head: usize = if (key) 10 else 3;
        const part0_len = tag >> 5;
        if (part0_len > data.len - head) return error.Malformed;
        // A key frame's buffer is any: the references are its.
        d.keyed = d.keyed and !key;
        var bd = Bools.init(data[head..][0..part0_len]);
        const fh = readHeader(&bd, &d.hdr, &d.probs, key);
        if (d.webp and bd.eof()) return error.Malformed;
        var parts: [8]Bools = undefined;
        try partitions(data[head + part0_len ..], fh.parts_n, &parts, d.webp);
        const mbh_new: usize = (h + 15) / 16;
        // The partitions rows read (row r reads r mod n); one that no row reads may be empty, as
        // libwebp takes it (the last never is).
        const used = parts[0..@min(fh.parts_n, mbh_new)];
        if (d.webp) for (used) |*p| if (p.eof()) return error.Malformed;
        if (key) try d.resize(w, h);
        const ci = try d.slot();
        const cur = &d.frames[ci].?;
        try d.macroblocks(&bd, &parts, &fh, cur, key, version);
        if (d.webp) {
            // Data ran out on the way (libwebp: "Premature end-of-file").
            if (bd.eof()) return error.Malformed;
            for (used) |*p| if (p.eof()) return error.Malformed;
        }
        if (d.hdr.level != 0) loopFilter(cur, d.filters, d.mbw, d.mbh, d.hdr.simple);
        updateRefs(&d.refs, &fh, ci, key);
        if (fh.saved) |s| d.probs = s;
        d.keyed = true;
        return if (shown) cur else null;
    }

    /// Every macroblock: its header, modes and tokens read, predicted and reconstructed into `cur`.
    fn macroblocks(d: *Decoder, bd: *Bools, parts: *[8]Bools, fh: *const FrameHeader, cur: *Yuv, key: bool, version: u32) Error!void {
        const hdr = &d.hdr;
        const probs = &d.probs.coeff;
        const quants = quantsOf(hdr, fh.q_index, fh.q_deltas);
        const mbw = d.mbw;
        const ctx: inter.Context = .{ .prob_last = fh.prob_last, .prob_gf = fh.prob_gf, .sign_bias = fh.sign_bias, .mv_probs = &d.probs.mv };
        const subpixel: *const inter.Filters = if (version == 0) &inter.sixtap else &inter.bilinear;
        // Contexts: each column's subblock modes and non-zero flags above (4 Y, 2 U, 2 V, 1 Y2), the
        // left ones for the row.
        @memset(d.above_modes, @splat(b_dc));
        @memset(d.above_nz, @splat(0));
        for (0..d.mbh) |my| {
            var left_modes: [4]u8 = @splat(b_dc);
            var left_nz: [9]u1 = @splat(0);
            const tokens = &parts[my & (fh.parts_n - 1)];
            for (0..mbw) |mx| {
                const i = my * mbw + mx;
                const mb = &d.mbs[i];
                // Macroblock header (§19.3): a segment kept from the frame before unless the map is
                // updated, a key frame's none then.
                if (hdr.update_map) d.segmap[i] = bd.tree(&segment_tree, &hdr.seg_probs) else if (key) d.segmap[i] = 0;
                const seg = d.segmap[i];
                const skip = if (hdr.skip_prob) |p| bd.get(p) else false;
                var bmodes: [16]u8 = undefined;
                var uvmode: u8 = dc_pred;
                if (key) {
                    const ymode = bd.tree(&kf_ymode_tree, &kf_ymode_probs);
                    if (ymode == b_pred) {
                        for (0..16) |b| {
                            const a = if (b < 4) d.above_modes[mx][b] else bmodes[b - 4];
                            const l = if (b & 3 == 0) left_modes[b >> 2] else bmodes[b - 1];
                            bmodes[b] = bd.tree(&bmode_tree, &tables.kf_bmode_probs[a][l]);
                        }
                    } else @memset(&bmodes, impliedBmode(ymode));
                    uvmode = bd.tree(&uv_mode_tree, &kf_uv_mode_probs);
                    for (0..4) |b| {
                        d.above_modes[mx][b] = bmodes[12 + b];
                        left_modes[b] = bmodes[4 * b + 3];
                    }
                    mb.* = .{ .ymode = ymode };
                } else if (bd.get(fh.prob_intra)) {
                    const left = if (mx > 0) &d.mbs[i - 1] else &inter.outside;
                    const above = if (my > 0) &d.mbs[i - mbw] else &inter.outside;
                    const above_left = if (mx > 0 and my > 0) &d.mbs[i - mbw - 1] else &inter.outside;
                    inter.readInter(bd, &ctx, mb, left, above, above_left, inter.boundsOf(mx, my, mbw, d.mbh));
                } else {
                    // An intra macroblock of an inter frame: no contexts for its modes (§16.1).
                    const ymode = bd.tree(&inter.ymode_tree, &d.probs.ymode);
                    if (ymode == b_pred) {
                        for (&bmodes) |*b| b.* = bd.tree(&bmode_tree, &inter.default_bmode_probs);
                    } else @memset(&bmodes, impliedBmode(ymode));
                    uvmode = bd.tree(&uv_mode_tree, &d.probs.uvmode);
                    mb.* = .{ .ymode = ymode };
                }
                const ymode = mb.ymode;
                // B_PRED and SPLITMV macroblocks have no Y2 block: their luma blocks hold their DCs.
                const has_y2 = ymode != b_pred and ymode != inter.split;

                // Coefficients (§13), dequantized as read.
                var coeffs: [25][16]i16 = @splat(@splat(0));
                var any = false;
                const an = &d.above_nz[mx];
                if (skip) {
                    @memset(an[0..8], 0);
                    @memset(left_nz[0..8], 0);
                    if (has_y2) {
                        an[8] = 0;
                        left_nz[8] = 0;
                    }
                } else {
                    const qf = quants[seg];
                    var first: u5 = 0;
                    if (has_y2) {
                        const nz = readBlock(tokens, &probs[1], @as(u2, an[8]) + left_nz[8], 0, qf[1], &coeffs[24]);
                        an[8] = nz;
                        left_nz[8] = nz;
                        any = any or nz != 0;
                        first = 1;
                    }
                    const ytype: usize = if (has_y2) 0 else 3;
                    for (0..16) |b| {
                        const nz = readBlock(tokens, &probs[ytype], @as(u2, an[b & 3]) + left_nz[b >> 2], first, qf[0], &coeffs[b]);
                        an[b & 3] = nz;
                        left_nz[b >> 2] = nz;
                        any = any or nz != 0;
                    }
                    for (16..24) |b| {
                        // U then V: 2 × 2 blocks each.
                        const k = b - 16;
                        const ai = 4 + (k & 1) + (k / 4) * 2;
                        const li = 4 + ((k >> 1) & 1) + (k / 4) * 2;
                        const nz = readBlock(tokens, &probs[2], @as(u2, an[ai]) + left_nz[li], 0, qf[2], &coeffs[b]);
                        an[ai] = nz;
                        left_nz[li] = nz;
                        any = any or nz != 0;
                    }
                }

                if (mb.ref == 0) {
                    reconstruct(cur, mx, my, ymode, &bmodes, uvmode, &coeffs);
                } else {
                    const ref = &d.frames[d.refs[mb.ref]].?;
                    reconstructInter(cur, ref, mx, my, mb, &coeffs, subpixel, version == 3);
                }
                d.filters[i] = filterOf(hdr, seg, ymode, mb.ref, any, !key, !d.webp);
            }
            // The last column's above right, for the next row: its bottom row's last pixel, four times
            // (§20.14).
            const row = (16 * my + 16) * cur.y_stride;
            @memset(cur.y[row + 16 * mbw + 1 ..][0..4], cur.y[row + 16 * mbw]);
        }
    }
};

/// The references after a frame decoded into buffer `ci` (libvpx's swap_frame_buffers, §20.4's order):
/// altref's copy first, then golden's (from the altref as it now is), then the refreshes.
fn updateRefs(refs: *[4]u2, fh: *const FrameHeader, ci: u2, key: bool) void {
    if (key) {
        refs.* = .{ 0, ci, ci, ci };
        return;
    }
    switch (fh.copy_alt) {
        1 => refs[3] = refs[1],
        2 => refs[3] = refs[2],
        else => {},
    }
    switch (fh.copy_golden) {
        1 => refs[2] = refs[1],
        2 => refs[2] = refs[3],
        else => {},
    }
    if (fh.refresh_golden) refs[2] = ci;
    if (fh.refresh_alt) refs[3] = ci;
    if (fh.refresh_last) refs[1] = ci;
}

/// The loop filter's levels for a macroblock (§9.3, §9.6, §20.6): `ref` its reference frame (0 intra),
/// `inter_frame` raising the high edge variance threshold at 20, `libvpx` clamping a segment's level
/// before the deltas too.
fn filterOf(hdr: *const Header, seg: usize, ymode: u8, ref: u2, any: bool, inter_frame: bool, libvpx: bool) Filter {
    var level = hdr.level;
    if (hdr.segmentation) level = if (hdr.absolute) hdr.seg_filter[seg] else level + hdr.seg_filter[seg];
    // libvpx (and RFC 6386's sample) clamp here and after the deltas; libwebp once, after them.
    if (libvpx) level = std.math.clamp(level, 0, 63);
    if (hdr.deltas) {
        level += hdr.ref_delta[ref];
        if (ref == 0) {
            if (ymode == b_pred) level += hdr.mode_delta[0];
        } else level += hdr.mode_delta[
            switch (ymode) {
                inter.zero => 1,
                inter.split => 3,
                else => 2,
            }
        ];
    }
    level = std.math.clamp(level, 0, 63);
    var interior = level;
    if (hdr.sharpness != 0) {
        interior >>= if (hdr.sharpness > 4) 2 else 1;
        interior = @min(interior, 9 - hdr.sharpness);
    }
    interior = @max(interior, 1);
    const hev: u8 = @as(u8, @intFromBool(level >= 15)) + @intFromBool(level >= 40) + @intFromBool(inter_frame and level >= 20);
    return .{ .level = @intCast(level), .interior = @intCast(interior), .hev = hev, .inner = any or ymode == b_pred or ymode == inter.split };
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
        addLuma(p, y0, coeffs, true);
    }
    const cs = p.uv_stride;
    const c0 = (8 * my + 1) * cs + 8 * mx + 1;
    inline for (.{ "u", "v" }) |pl| predictBlock(@field(p, pl), c0, cs, 8, uvmode, mx > 0, my > 0);
    addChroma(p, c0, coeffs);
}

/// The luma blocks' inverse DCTs added from `y0`, their DCs from the Y2 block's Walsh-Hadamard transform
/// when there is one.
fn addLuma(p: *Yuv, y0: usize, coeffs: *[25][16]i16, y2: bool) void {
    const ys = p.y_stride;
    if (y2) {
        var dc: [16]i16 = undefined;
        walsh(&coeffs[24], &dc);
        for (0..16) |i| coeffs[i][0] = dc[i];
    }
    for (0..16) |i| idctAdd(&coeffs[i], p.y, y0 + 4 * (i >> 2) * ys + 4 * (i & 3), ys);
}

fn addChroma(p: *Yuv, c0: usize, coeffs: *[25][16]i16) void {
    const cs = p.uv_stride;
    inline for (.{ "u", "v" }, .{ 16, 20 }) |pl, base| {
        for (0..4) |i| idctAdd(&coeffs[base + i], @field(p, pl), c0 + 4 * (i >> 1) * cs + 4 * (i & 1), cs);
    }
}

/// An inter macroblock predicted from `ref` by its vectors (one, or a split one's sixteen and their four
/// chroma ones), then reconstructed (§18, §20.14's predict_inter).
fn reconstructInter(p: *Yuv, ref: *Yuv, mx: usize, my: usize, mb: *const inter.Mb, coeffs: *[25][16]i16, f: *const inter.Filters, full_pixel: bool) void {
    const out = planesOf(p);
    const from = planesOf(ref);
    const x: i32 = @intCast(16 * mx);
    const y: i32 = @intCast(16 * my);
    if (mb.ymode != inter.split) {
        inter.predict(out[0], from[0], x, y, 16, 16, mb.mv, f);
        const c = inter.chromaOf(mb.mv, full_pixel);
        for (1..3) |k| inter.predict(out[k], from[k], x >> 1, y >> 1, 8, 8, c, f);
    } else {
        for (0..16) |b| {
            const bx: i32 = @intCast(4 * (b & 3));
            const by: i32 = @intCast(4 * (b >> 2));
            inter.predict(out[0], from[0], x + bx, y + by, 4, 4, mb.mvs[b], f);
        }
        for (0..4) |b| {
            const first = [4]usize{ 0, 2, 8, 10 };
            const c = inter.chromaSplit(&mb.mvs, first[b], full_pixel);
            const bx: i32 = @intCast(4 * (b & 1));
            const by: i32 = @intCast(4 * (b >> 1));
            for (1..3) |k| inter.predict(out[k], from[k], (x >> 1) + bx, (y >> 1) + by, 4, 4, c, f);
        }
    }
    addLuma(p, (16 * my + 1) * p.y_stride + 16 * mx + 1, coeffs, mb.ymode != inter.split);
    addChroma(p, (8 * my + 1) * p.uv_stride + 8 * mx + 1, coeffs);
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
    for (0..p.height) |y| rgbRow(p, y, out[y * w ..][0..w]);
}

/// Row y of the frame, `p.width` pixels into `out`.
fn rgbRow(p: *const Yuv, y: usize, out: []u32) void {
    const ch = (p.height + 1) / 2;
    // Row y sits between chroma rows (y - 1) / 2 and (y + 1) / 2: the one it's in is near, the other
    // far; the first and (an even height's) last row have one.
    const near = y / 2;
    const far = if (y == 0) 0 else if (y & 1 == 1) @min((y + 1) / 2, ch - 1) else (y - 1) / 2;
    upsampleRow(p, y, near, far, out);
}

/// The planes into `out`, `w` × `h` pixels: a frame of another size (a key frame that changed it) kept
/// to its top left, black around it.
pub fn toRgbInto(p: *const Yuv, out: []u32, w: u32, h: u32) void {
    if (p.width == w and p.height == h) return toRgb(p, out);
    @memset(out, 0xff000000);
    var row: [16384]u32 = undefined; // VP8's widest frame
    for (0..@min(h, p.height)) |y| {
        rgbRow(p, y, row[0..p.width]);
        const n = @min(w, p.width);
        @memcpy(out[y * w ..][0..n], row[0..n]);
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

/// Test-only: RFC 6386 §7.3's boolean encoder, to check the decoder against (`vp8_inter.zig`'s tests too).
pub const TestEncoder = struct {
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

    /// Writes a bool at `prob` (RFC 6386 §7.3's encoder).
    pub fn put(e: *TestEncoder, gpa: std.mem.Allocator, prob: u8, bit: bool) !void {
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

    /// Writes out what the encoder holds.
    pub fn flush(e: *TestEncoder, gpa: std.mem.Allocator) !void {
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

test "review of #1083: loop filter deltas whose update flags are clear keep their values" {
    const gpa = testing.allocator;
    var e: TestEncoder = .{};
    defer e.out.deinit(gpa);
    try e.put(gpa, 128, false); // no segmentation
    try e.put(gpa, 128, false); // normal filter
    try putUint(&e, gpa, 20, 6);
    try putUint(&e, gpa, 0, 3);
    try e.put(gpa, 128, true); // deltas on
    try e.put(gpa, 128, true); // updated
    for ([_]?i32{ null, null, 7, null }) |d| try putInt(&e, gpa, d, 6);
    for ([_]?i32{ -3, null, null, null }) |d| try putInt(&e, gpa, d, 6);
    try e.flush(gpa);
    var bd = Bools.init(e.out.items);
    var h: Header = .{ .ref_delta = .{ 1, -2, 0, 4 }, .mode_delta = .{ 0, 5, 6, -7 } };
    var probs: Probs = .{};
    _ = readHeader(&bd, &h, &probs, false);
    try testing.expectEqual([4]i32{ 1, -2, 7, 4 }, h.ref_delta);
    try testing.expectEqual([4]i32{ -3, 5, 6, -7 }, h.mode_delta);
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
    var h: Header = .{};
    var probs: Probs = .{};
    const fh = readHeader(&bd, &h, &probs, true);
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
    try testing.expectEqual(77, probs.coeff[3][7][2][0]);
    try testing.expectEqual(tables.default_coeff_probs[3][7][2][1], probs.coeff[3][7][2][1]);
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
    try testing.expectEqual(Filter{ .level = 30, .interior = 30, .hev = 1, .inner = false }, filterOf(&h, 0, dc_pred, 0, false, false, false));
    try testing.expect(filterOf(&h, 0, b_pred, 0, false, false, false).inner);
    try testing.expect(filterOf(&h, 0, dc_pred, 0, true, false, false).inner);
    // High edge variance thresholds at 15 and 40.
    h.level = 14;
    try testing.expectEqual(0, filterOf(&h, 0, dc_pred, 0, false, false, false).hev);
    h.level = 15;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, 0, false, false, false).hev);
    h.level = 39;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, 0, false, false, false).hev);
    h.level = 40;
    try testing.expectEqual(2, filterOf(&h, 0, dc_pred, 0, false, false, false).hev);
    // Sharpness: interior halved up to 4, quartered past it, at most
    // 9 - sharpness, at least 1.
    h.level = 32;
    h.sharpness = 4;
    try testing.expectEqual(5, filterOf(&h, 0, dc_pred, 0, false, false, false).interior);
    h.level = 12;
    try testing.expectEqual(5, filterOf(&h, 0, dc_pred, 0, false, false, false).interior);
    h.sharpness = 5;
    try testing.expectEqual(3, filterOf(&h, 0, dc_pred, 0, false, false, false).interior);
    h.level = 2;
    try testing.expectEqual(1, filterOf(&h, 0, dc_pred, 0, false, false, false).interior);
    // Deltas: the intra frame's and, for 4×4 macroblocks, mode 0's;
    // clamped before and after.
    h = .{ .level = 30, .deltas = true, .ref_delta = .{ 5, 50, 50, 50 }, .mode_delta = .{ -20, 50, 50, 50 } };
    try testing.expectEqual(35, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
    try testing.expectEqual(15, filterOf(&h, 0, b_pred, 0, false, false, false).level);
    h.ref_delta[0] = 40;
    try testing.expectEqual(63, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
    h = .{ .level = 50, .segmentation = true, .seg_filter = .{ 30, -60, 0, 0 } };
    try testing.expectEqual(63, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
    try testing.expectEqual(0, filterOf(&h, 1, dc_pred, 0, false, false, false).level);
    h.absolute = true;
    try testing.expectEqual(30, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
    // Clamped once, after every delta, as libwebp's
    // PrecomputeFilterStrengths (RFC 6386's sample clamps twice): segment
    // level 70 and a delta of -10 are 60, not 53.
    h = .{ .segmentation = true, .absolute = true, .seg_filter = .{ 70, 0, 0, 0 }, .deltas = true, .ref_delta = .{ -10, 0, 0, 0 } };
    try testing.expectEqual(60, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
    // 20 - 30 + 10 is 0: no filtering, not 10.
    h = .{ .level = 20, .segmentation = true, .seg_filter = .{ -30, 0, 0, 0 }, .deltas = true, .ref_delta = .{ 10, 0, 0, 0 } };
    try testing.expectEqual(0, filterOf(&h, 0, dc_pred, 0, false, false, false).level);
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
    try partitions("\x02\x00\x00abcd", 2, &parts, true);
    try testing.expectEqual(2, parts[0].data.len);
    try testing.expectEqual(2, parts[1].data.len);
    // The last empty: refused, as libwebp does.
    try testing.expectError(error.Malformed, partitions("\x04\x00\x00abcd", 2, &parts, true));
    try partitions("\x03\x00\x00abcd", 2, &parts, true);
    try testing.expectError(error.Malformed, partitions("\x05\x00\x00abcd", 2, &parts, true));
    try testing.expectError(error.Malformed, partitions("\x01\x00\x00a\x05\x00\x00bc", 3, &parts, true));
    try testing.expectError(error.Malformed, partitions("\x01\x00", 2, &parts, true));
}

/// A frame's planes at its shown size, hashed as ffmpeg's framemd5 hashes a yuv420p frame.
fn frameMd5(p: *const Yuv) [32]u8 {
    var md5 = std.crypto.hash.Md5.init(.{});
    for (0..p.height) |y| md5.update(p.y[(y + 1) * p.y_stride + 1 ..][0..p.width]);
    const cw = (p.width + 1) / 2;
    const ch = (p.height + 1) / 2;
    for ([2][]const u8{ p.u, p.v }) |plane| {
        for (0..ch) |y| md5.update(plane[(y + 1) * p.uv_stride + 1 ..][0..cw]);
    }
    var sum: [16]u8 = undefined;
    md5.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

const fixtures = [_][]const u8{ "motion", "altref", "odd", "parts", "resilient", "bilinear", "bilinear2", "fullpel", "mandel" };

/// Decodes a fixture's packets in order, calling `each` with every shown frame.
fn decodeFixture(gpa: std.mem.Allocator, comptime name: []const u8, ctx: anytype, comptime each: anytype) !void {
    const mkv = @import("mkv.zig");
    var demuxed = try mkv.parse(gpa, @embedFile("testdata/vp8/" ++ name ++ ".webm"), .{});
    defer demuxed.deinit(gpa);
    var d: Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
    defer d.deinit();
    for (demuxed.packets) |pk| {
        if (pk.track != demuxed.tracks[0].number) continue;
        if (try d.decodeFrame(pk.data)) |f| try each(ctx, f);
    }
}

test "#985: every shown frame of libvpx's VP8 videos as ffmpeg decodes it" {
    const Check = struct {
        lines: std.mem.TokenIterator(u8, .scalar),
        name: []const u8,
        n: usize = 0,
        fn each(c: *@This(), f: *const Yuv) !void {
            const line = c.lines.next() orelse return error.TestUnexpectedResult;
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            try testing.expectEqualStrings(c.name, it.next().?);
            _ = it.next();
            const want = it.next().?;
            const got = frameMd5(f);
            if (!std.mem.eql(u8, want, &got)) {
                std.debug.print("{s}: frame {d} differs\n", .{ c.name, c.n });
                return error.TestUnexpectedResult;
            }
            c.n += 1;
        }
    };
    var all = std.mem.tokenizeScalar(u8, @embedFile("testdata/vp8/frames.txt"), '\n');
    inline for (fixtures) |name| {
        var c: Check = .{ .lines = all, .name = name };
        try decodeFixture(testing.allocator, name, &c, Check.each);
        all = c.lines;
    }
    try testing.expectEqual(null, all.next());
}

test "#985: inter frames need a key frame first, and again after one that failed" {
    const gpa = testing.allocator;
    const mkv = @import("mkv.zig");
    var demuxed = try mkv.parse(gpa, @embedFile("testdata/vp8/motion.webm"), .{});
    defer demuxed.deinit(gpa);
    const pk = demuxed.packets;
    var d: Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
    defer d.deinit();
    try testing.expectError(error.Malformed, d.decodeFrame(pk[1].data));
    _ = try d.decodeFrame(pk[0].data);
    _ = try d.decodeFrame(pk[1].data);
    // A broken key frame (version 7): the references are gone.
    var bad: [16]u8 = undefined;
    @memcpy(&bad, pk[0].data[0..16]);
    bad[0] |= 7 << 1;
    try testing.expectError(error.Malformed, d.decodeFrame(&bad));
    try testing.expectError(error.Malformed, d.decodeFrame(pk[2].data));
    d.reset();
    _ = try d.decodeFrame(pk[0].data);
    _ = try d.decodeFrame(pk[1].data);
    try testing.expectError(error.Malformed, d.decodeFrame(pk[2].data[0..2]));
    // Too big: refused before anything is made.
    var small: Decoder = .{ .gpa = gpa, .max_pixels = 64 * 48 - 1 };
    defer small.deinit();
    try testing.expectError(error.TooLarge, small.decodeFrame(pk[0].data));
}

test "#985: a key frame of another size starts the stream over at it" {
    const gpa = testing.allocator;
    const mkv = @import("mkv.zig");
    var first = try mkv.parse(gpa, @embedFile("testdata/vp8/motion.webm"), .{});
    defer first.deinit(gpa);
    var second = try mkv.parse(gpa, @embedFile("testdata/vp8/odd.webm"), .{});
    defer second.deinit(gpa);
    var d: Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
    defer d.deinit();
    for (first.packets[0..5]) |p| _ = try d.decodeFrame(p.data);
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/vp8/frames.txt"), '\n');
    var n: usize = 0;
    for (second.packets) |p| {
        const f = (try d.decodeFrame(p.data)).?;
        try testing.expectEqual(@as(u32, 70), f.width);
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "odd ")) {
            try testing.expectEqualStrings(line[line.len - 32 ..], &frameMd5(f));
            break;
        };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 10), n);
    // Into a buffer of the old size: its top left, cut; into a bigger one, black around it.
    const f = &d.frames[d.refs[1]].?;
    var whole: [70 * 46]u32 = undefined;
    toRgbInto(f, &whole, 70, 46);
    var cut: [64 * 48]u32 = undefined;
    toRgbInto(f, &cut, 64, 48);
    try testing.expectEqualSlices(u32, whole[45 * 70 ..][0..64], cut[45 * 64 ..][0..64]);
    try testing.expectEqual(@as(u32, 0xff000000), cut[47 * 64]);
}

test "#985: every prefix and byte flips of a video's frames decode to something or fail, reading nothing outside" {
    const gpa = testing.allocator;
    const mkv = @import("mkv.zig");
    var demuxed = try mkv.parse(gpa, @embedFile("testdata/vp8/altref.webm"), .{});
    defer demuxed.deinit(gpa);
    const pk = demuxed.packets;
    var buf: [4096]u8 = undefined;
    var d: Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
    defer d.deinit();
    // The key frame, the hidden altref, an inter frame using it (split vectors among its macroblocks).
    for ([_]usize{ 0, 1, 2 }) |k| {
        const frame = pk[k].data;
        // Every length and byte through the headers, then every seventh (time).
        var trial: usize = 0;
        while (trial < 2 * frame.len) : (trial += if (trial % frame.len < 48) 1 else 7) {
            // The frames before it decoded as they are, so it meets the references it expects.
            d.reset();
            for (pk[0..k]) |p| _ = try d.decodeFrame(p.data);
            const cut = if (trial < frame.len) trial else frame.len;
            @memcpy(buf[0..cut], frame[0..cut]);
            if (trial >= frame.len) buf[trial - frame.len] ^= 0xa5;
            _ = d.decodeFrame(buf[0..cut]) catch continue;
            // What follows decodes on whatever it left.
            _ = d.decodeFrame(pk[k + 1].data) catch {};
        }
    }
}

test "#985: out of memory anywhere in a video leaves nothing behind" {
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            try decodeFixture(gpa, "parts", {}, struct {
                fn each(_: void, _: *const Yuv) !void {}
            }.each);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "#985: references: copies before refreshes, altref's first, golden's from the altref it left" {
    const base: FrameHeader = .{ .parts_n = 1, .q_index = 0, .q_deltas = @splat(0), .refresh_golden = false, .refresh_alt = false, .refresh_last = false };
    var refs: [4]u2 = .{ 0, 1, 2, 3 };
    updateRefs(&refs, &base, 0, true);
    try testing.expectEqual([4]u2{ 0, 0, 0, 0 }, refs);
    const Case = struct { fh: FrameHeader, want: [4]u2 };
    var cases = [_]Case{
        .{ .fh = base, .want = .{ 0, 1, 2, 3 } },
        .{ .fh = base, .want = .{ 0, 1, 2, 1 } }, // altref from last
        .{ .fh = base, .want = .{ 0, 1, 2, 2 } }, // altref from golden
        .{ .fh = base, .want = .{ 0, 1, 1, 3 } }, // golden from last
        .{ .fh = base, .want = .{ 0, 1, 3, 3 } }, // golden from altref
        .{ .fh = base, .want = .{ 0, 1, 2, 3 } }, // 3: nothing
        .{ .fh = base, .want = .{ 0, 1, 1, 1 } }, // altref from last, then golden from that altref
        .{ .fh = base, .want = .{ 0, 0, 0, 0 } }, // every refresh, after the copies
    };
    cases[1].fh.copy_alt = 1;
    cases[2].fh.copy_alt = 2;
    cases[3].fh.copy_golden = 1;
    cases[4].fh.copy_golden = 2;
    cases[5].fh.copy_golden = 3;
    cases[5].fh.copy_alt = 3;
    cases[6].fh.copy_alt = 1;
    cases[6].fh.copy_golden = 2;
    cases[7].fh.copy_alt = 1;
    cases[7].fh.copy_golden = 1;
    cases[7].fh.refresh_golden = true;
    cases[7].fh.refresh_alt = true;
    cases[7].fh.refresh_last = true;
    for (cases) |c| {
        refs = .{ 0, 1, 2, 3 };
        updateRefs(&refs, &c.fh, 0, false);
        try testing.expectEqual(c.want, refs);
    }
}

/// Test-only: a 1×1 frame from its first partition, its one token partition empty.
fn testFrame(gpa: std.mem.Allocator, key: bool, p0: []const u8) ![]u8 {
    var frame: std.ArrayList(u8) = .empty;
    errdefer frame.deinit(gpa);
    const tag: u32 = @as(u32, @intFromBool(!key)) | 0x10 | @as(u32, @intCast(p0.len)) << 5;
    try frame.appendSlice(gpa, &.{ @truncate(tag), @truncate(tag >> 8), @truncate(tag >> 16) });
    if (key) try frame.appendSlice(gpa, &.{ 0x9d, 0x01, 0x2a, 1, 0, 1, 0 });
    try frame.appendSlice(gpa, p0);
    return frame.toOwnedSlice(gpa);
}

/// Test-only: no token probability updated.
fn putNoCoeffUpdates(e: *TestEncoder, gpa: std.mem.Allocator) !void {
    for (tables.coeff_update_probs) |t| for (t) |b| for (b) |c| for (c) |p| try e.put(gpa, p, false);
}

test "#985: an inter frame keeps the segment map it doesn't update, and its intra modes read the probabilities it sent" {
    const gpa = testing.allocator;
    // A key frame: segment 1, a skipped DC macroblock.
    var k: TestEncoder = .{};
    defer k.out.deinit(gpa);
    try putUint(&k, gpa, 0, 2); // color space, clamping
    try k.put(gpa, 128, true); // segmentation
    try k.put(gpa, 128, true); // its map updated
    try k.put(gpa, 128, false); // its data not
    for (0..3) |_| try k.put(gpa, 128, false); // tree probabilities 255
    try k.put(gpa, 128, false); // normal filter
    try putUint(&k, gpa, 0, 6);
    try putUint(&k, gpa, 0, 3);
    try k.put(gpa, 128, false); // no deltas
    try putUint(&k, gpa, 0, 2); // 1 partition
    try putUint(&k, gpa, 10, 7);
    for (0..5) |_| try putInt(&k, gpa, null, 4);
    try k.put(gpa, 128, true); // refresh entropy probs
    try putNoCoeffUpdates(&k, gpa);
    try k.put(gpa, 128, true); // skip flags
    try putUint(&k, gpa, 1, 8);
    try k.put(gpa, 255, false); // segment 1
    try k.put(gpa, 255, true);
    try k.put(gpa, 1, true); // skipped
    for ([_][2]u8{ .{ 145, 1 }, .{ 156, 0 }, .{ 163, 0 }, .{ 142, 0 } }) |b| try k.put(gpa, b[0], b[1] != 0); // DC, DC
    try k.flush(gpa);
    const key = try testFrame(gpa, true, k.out.items);
    defer gpa.free(key);

    // An inter frame: segmentation on, its map not updated; luma mode probabilities sent; one intra
    // macroblock, V_PRED by them.
    var i: TestEncoder = .{};
    defer i.out.deinit(gpa);
    try i.put(gpa, 128, true); // segmentation
    try i.put(gpa, 128, false); // map kept
    try i.put(gpa, 128, false); // data kept
    try i.put(gpa, 128, false); // normal filter
    try putUint(&i, gpa, 0, 6);
    try putUint(&i, gpa, 0, 3);
    try i.put(gpa, 128, false); // no deltas
    try putUint(&i, gpa, 0, 2);
    try putUint(&i, gpa, 10, 7);
    for (0..5) |_| try putInt(&i, gpa, null, 4);
    for (0..2) |_| try i.put(gpa, 128, false); // golden, altref not refreshed
    for (0..2) |_| try putUint(&i, gpa, 0, 2); // nor copied
    for (0..2) |_| try i.put(gpa, 128, false); // sign biases
    try i.put(gpa, 128, true); // refresh entropy probs
    try i.put(gpa, 128, true); // refresh last
    try putNoCoeffUpdates(&i, gpa);
    try i.put(gpa, 128, true); // skip flags
    try putUint(&i, gpa, 1, 8);
    for (0..3) |_| try putUint(&i, gpa, 128, 8); // intra, last, golden probabilities
    try i.put(gpa, 128, true); // luma mode probabilities
    for ([_]u32{ 200, 10, 250, 128 }) |p| try putUint(&i, gpa, p, 8);
    try i.put(gpa, 128, false); // chroma's kept
    for (inter.mv_update_probs) |c| for (c) |p| try i.put(gpa, p, false);
    try i.put(gpa, 1, true); // skipped
    try i.put(gpa, 128, false); // intra
    for ([_][2]u8{ .{ 200, 1 }, .{ 10, 0 }, .{ 250, 0 }, .{ 162, 0 } }) |b| try i.put(gpa, b[0], b[1] != 0); // V, DC
    try i.flush(gpa);
    const next = try testFrame(gpa, false, i.out.items);
    defer gpa.free(next);

    var d: Decoder = .{ .gpa = gpa, .max_pixels = 1 << 20 };
    defer d.deinit();
    _ = (try d.decodeFrame(key)).?;
    try testing.expectEqual(@as(u8, 1), d.segmap[0]);
    const f = (try d.decodeFrame(next)).?;
    try testing.expectEqual(@as(u8, 1), d.segmap[0]);
    // V_PRED from the border above, 127 (DC with nothing around it would be 128, H or TM 129).
    try testing.expectEqual(@as(u8, 127), f.luma(0, 0));
    // The probabilities sent are kept for the next frame.
    try testing.expectEqual([4]u8{ 200, 10, 250, 128 }, d.probs.ymode);
}

test "#985: an inter frame's header: references, sign biases, probabilities, vector probability updates" {
    const gpa = testing.allocator;
    var e: TestEncoder = .{};
    defer e.out.deinit(gpa);
    try e.put(gpa, 128, false); // no segmentation
    try e.put(gpa, 128, false);
    try putUint(&e, gpa, 9, 6);
    try putUint(&e, gpa, 0, 3);
    try e.put(gpa, 128, false);
    try putUint(&e, gpa, 1, 2); // 2 partitions
    try putUint(&e, gpa, 30, 7);
    for (0..5) |_| try putInt(&e, gpa, null, 4);
    try e.put(gpa, 128, false); // golden not refreshed: copied from the altref
    try e.put(gpa, 128, false); // altref not refreshed: copied from the last
    try putUint(&e, gpa, 2, 2);
    try putUint(&e, gpa, 1, 2);
    try e.put(gpa, 128, true); // golden's sign bias
    try e.put(gpa, 128, false);
    try e.put(gpa, 128, false); // probabilities not kept
    try e.put(gpa, 128, false); // last not refreshed
    try putNoCoeffUpdates(&e, gpa);
    try e.put(gpa, 128, false); // no skip flags
    for ([_]u32{ 40, 50, 60 }) |p| try putUint(&e, gpa, p, 8);
    try e.put(gpa, 128, false);
    try e.put(gpa, 128, true); // chroma mode probabilities
    for ([_]u32{ 7, 8, 9 }) |p| try putUint(&e, gpa, p, 8);
    // Two vector probabilities updated: 0 is 1, 5 is 10.
    for (inter.mv_update_probs, 0..) |c, ci| for (c, 0..) |p, pi| {
        const here = ci == 1 and (pi == 3 or pi == 4);
        try e.put(gpa, p, here);
        if (here) try putUint(&e, gpa, if (pi == 3) 0 else 5, 7);
    };
    try e.flush(gpa);
    var bd = Bools.init(e.out.items);
    var h: Header = .{ .seg_quant = .{ 1, 2, 3, 4 } };
    var probs: Probs = .{};
    const before = probs;
    const fh = readHeader(&bd, &h, &probs, false);
    // An inter frame keeps the segments' data.
    try testing.expectEqual([4]i32{ 1, 2, 3, 4 }, h.seg_quant);
    try testing.expectEqual(2, fh.parts_n);
    try testing.expect(!fh.refresh_golden and !fh.refresh_alt and !fh.refresh_last);
    try testing.expectEqual(@as(u2, 2), fh.copy_golden);
    try testing.expectEqual(@as(u2, 1), fh.copy_alt);
    try testing.expectEqual([4]bool{ false, false, true, false }, fh.sign_bias);
    try testing.expectEqual(before.coeff, fh.saved.?.coeff);
    try testing.expectEqual(null, h.skip_prob);
    try testing.expectEqual([3]u8{ 40, 50, 60 }, .{ fh.prob_intra, fh.prob_last, fh.prob_gf });
    try testing.expectEqual(inter.default_ymode_probs, probs.ymode);
    try testing.expectEqual([3]u8{ 7, 8, 9 }, probs.uvmode);
    try testing.expectEqual(@as(u8, 1), probs.mv[1][3]);
    try testing.expectEqual(@as(u8, 10), probs.mv[1][4]);
    try testing.expectEqual(inter.default_mv_probs[0], probs.mv[0]);
}
