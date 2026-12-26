// SPDX-License-Identifier: MIT

//! JPEG decoding: baseline and progressive JPEG files to pixels.
//!
//! Spec: ITU-T T.81 (JPEG), https://www.w3.org/Graphics/JPEG/itu-t81.pdf;
//! JFIF 1.02 (ITU-T T.871) for YCbCr; Exif 2.32 (CIPA DC-008) for the
//! orientation. The IDCT and color conversion follow libjpeg's
//! (jidctint.c, jdcolor.c), so pixels come out as other viewers show them.
//!
//! A JPEG is markers (0xFF and a code) with segments: quantization tables
//! (DQT), Huffman tables (DHT), the frame (SOF: size, components and
//! their sampling), then scans (SOS) of entropy-coded data. Each
//! component is cut into 8×8 blocks of DCT coefficients; a baseline file
//! has one scan carrying them all, a progressive one many, each with a
//! band of coefficients (`ss`..`se`) or one more bit of them (`ah`,
//! `al`). Here every scan's coefficients are gathered first; at the end
//! they're dequantized, turned back into samples (the IDCT), the chroma
//! scaled up to full size and YCbCr made RGB. Restart markers (DRI,
//! RSTn) reset the coding every so many MCUs. An Exif APP1 segment can
//! say the picture was taken turned (`Options.orient`); APP2 segments
//! can hold an ICC profile in numbered chunks (ICC.1 B.4), which `icc`
//! makes the colors sRGB through (`Options.profile`).
//!
//! Untrusted input: every length, table and code is checked; a malformed
//! file is an error, never a crash, and the size is capped before any
//! pixel memory is taken. Where entropy data runs out, the rest of the
//! scan is left as it was (gray, if nothing came before), as libjpeg
//! does, and costs nothing.
// ponytail: arithmetic coding, 12-bit and lossless JPEG, and CMYK files
// are Unsupported. Every coefficient is kept until the end (2 bytes per
// sample), even for baseline files that could be drawn as they're read.

const std = @import("std");
const png = @import("png.zig");
const icc = @import("icc.zig");
const testing = std.testing;
const enc = @import("test_jpeg.zig");
const test_icc = @import("test_icc.zig");

/// Why a JPEG couldn't be decoded.
pub const Error = error{
    /// Not a JPEG, or one broken: a bad segment, table, frame, scan or
    /// code.
    Malformed,
    /// Valid, but uses what this decoder doesn't: arithmetic coding,
    /// 12-bit or lossless, a frame of 2 or 4 components (CMYK), sampling
    /// that isn't a whole multiple, a height given later (DNL).
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image (opaque), the same as a PNG's.
pub const Image = png.Image;

/// How much `decode` takes on, and what it does with the picture.
pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
    /// The most scans a file may have; real progressive files have about
    /// ten. A scan with data goes over its whole component, so a small
    /// file of very many could take long.
    max_scans: u32 = 100,
    /// Turn or mirror the picture as its Exif orientation says (the
    /// result's size is then turned too).
    orient: bool = true,
    /// Make the colors sRGB through an embedded ICC profile (APP2), if
    /// `icc` reads it.
    profile: bool = true,
};

/// The bytes every JPEG starts with (SOI).
pub const signature = "\xff\xd8";

/// Where coefficient `k` of zigzag order sits in a block, row by row.
const natural = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// A Huffman table (T.81 C, F.2.2.3): codes up to 9 bits looked up at
/// once, longer ones by length.
const Huffman = struct {
    /// By the next 9 bits: the code's length << 8 | its value; 0 when
    /// the code is longer.
    fast: [512]u16 = @splat(0),
    /// The largest code of each length (-1 for none), and where its
    /// values start in `vals` less its smallest code.
    maxcode: [17]i32 = @splat(-1),
    offset: [17]i32 = @splat(0),
    vals: [256]u8 = undefined,

    fn init(counts: *const [16]u8, vals: []const u8) error{Malformed}!Huffman {
        var t: Huffman = .{};
        @memcpy(t.vals[0..vals.len], vals);
        var code: u32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            const n = counts[len - 1];
            if (n > 0) {
                t.offset[len] = @as(i32, @intCast(k)) - @as(i32, @intCast(code));
                for (0..n) |_| {
                    // Each code must fit its length (libjpeg allows the
                    // all-ones code, which T.81's encoder leaves unused).
                    if (code >= @as(u32, 1) << @intCast(len)) return error.Malformed;
                    if (len <= 9) {
                        const shift: u4 = @intCast(9 - len);
                        const first = code << shift;
                        for (first..first + (@as(u32, 1) << shift)) |i| t.fast[i] = @intCast(len << 8 | vals[k]);
                    }
                    code += 1;
                    k += 1;
                }
                t.maxcode[len] = @intCast(code - 1);
            }
            code <<= 1;
        }
        return t;
    }
};

/// Entropy-coded data, bit by bit: stuffed zero bytes taken out, a
/// marker or the end read as zeros from then on.
const Reader = struct {
    data: []const u8,
    pos: usize,
    acc: u64 = 0,
    n: u7 = 0,
    /// At a marker or the end: only zeros come.
    stopped: bool = false,
    /// How many of the last bits in `acc` are those zeros.
    fake: u7 = 0,
    /// Bits past the data were used: the scan has nothing more to say
    /// (until a restart marker).
    starved: bool = false,

    fn fill(r: *Reader) void {
        while (r.n <= 56) {
            var b: u8 = 0;
            if (!r.stopped) {
                if (r.pos >= r.data.len) {
                    r.stopped = true;
                } else {
                    b = r.data[r.pos];
                    if (b != 0xff) {
                        r.pos += 1;
                    } else if (r.pos + 1 < r.data.len and r.data[r.pos + 1] == 0) {
                        r.pos += 2;
                    } else {
                        r.stopped = true;
                        b = 0;
                    }
                }
            }
            if (r.stopped) r.fake += 8;
            r.acc |= @as(u64, b) << @intCast(56 - r.n);
            r.n += 8;
        }
    }

    fn bits(r: *Reader, s: u5) u32 {
        if (s == 0) return 0;
        r.fill();
        const v: u32 = @intCast(r.acc >> @intCast(64 - @as(u7, s)));
        r.consume(s);
        return v;
    }

    fn consume(r: *Reader, s: u7) void {
        if (s > r.n - r.fake) r.starved = true;
        r.acc <<= @intCast(s);
        r.n -= s;
        r.fake = @min(r.fake, r.n);
    }

    /// The next `s` bits as a signed value (T.81 F.2.2.1, EXTEND).
    fn value(r: *Reader, s: u5) i32 {
        const v: i32 = @intCast(r.bits(s));
        if (s == 0) return 0;
        return if (v < @as(i32, 1) << (s - 1)) v - (@as(i32, 1) << s) + 1 else v;
    }

    fn symbol(r: *Reader, t: *const Huffman) error{Malformed}!u8 {
        r.fill();
        const f = t.fast[@intCast(r.acc >> 55)];
        if (f != 0) {
            r.consume(@intCast(f >> 8));
            return @truncate(f);
        }
        for (10..17) |len| {
            const code: i32 = @intCast(r.acc >> @intCast(64 - len));
            if (code <= t.maxcode[len]) {
                r.consume(@intCast(len));
                const i = t.offset[len] + code;
                if (i < 0 or i > 255) return error.Malformed;
                return t.vals[@intCast(i)];
            }
        }
        return error.Malformed;
    }

    /// At a restart: the bits left dropped, the RSTn marker taken (bytes
    /// before it skipped). False at another marker or the end: no more
    /// data for this scan.
    fn restart(r: *Reader) bool {
        r.acc = 0;
        r.n = 0;
        r.fake = 0;
        while (r.pos + 1 < r.data.len) : (r.pos += 1) {
            if (r.data[r.pos] != 0xff) continue;
            const m = r.data[r.pos + 1];
            if (m == 0 or m == 0xff) continue;
            if (m >= 0xd0 and m <= 0xd7) {
                r.pos += 2;
                r.stopped = false;
                r.starved = false;
                return true;
            }
            break;
        }
        r.stopped = true;
        return false;
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    tq: u8,
    /// Its quantization table, taken at its first scan.
    q: ?[64]u16 = null,
    /// Blocks stored (padded to whole MCUs), and holding the image.
    bw: usize = 0,
    bh: usize = 0,
    cw: usize = 0,
    ch: usize = 0,
    /// Its samples' size, before scaling up.
    pw: usize = 0,
    ph: usize = 0,
    /// Coefficients, zigzag order, 64 a block, `bw` blocks a row.
    coefs: []i16 = &.{},
};

const Decoder = struct {
    gpa: std.mem.Allocator,
    data: []const u8,
    opts: Options,
    qt: [4]?[64]u16 = @splat(null),
    dc: [4]?Huffman = @splat(null),
    ac: [4]?Huffman = @splat(null),
    restart: u16 = 0,
    width: usize = 0,
    height: usize = 0,
    comps: [3]Component = undefined,
    ncomps: usize = 0,
    progressive: bool = false,
    mcux: usize = 0,
    mcuy: usize = 0,
    scans: u32 = 0,
    /// Blocks gone through in all scans (for tests: the work done).
    visited: u64 = 0,
    orientation: u8 = 1,
    /// Adobe APP14's color transform: 0 means the components are RGB.
    adobe: ?u8 = null,
    /// An ICC profile's APP2 chunks (by number less 1), borrowed from
    /// the file, and how many it said there are (0: none seen).
    icc_parts: [255]?[]const u8 = @splat(null),
    icc_count: u8 = 0,

    /// An APP2 segment: an ICC profile's chunk, kept if it's one of the
    /// same count as the first, numbered 1 to it, and new.
    fn iccChunk(d: *Decoder, seg: []const u8) void {
        if (seg.len < 14 or !std.mem.eql(u8, seg[0..12], "ICC_PROFILE\x00")) return;
        const seq = seg[12];
        const count = seg[13];
        if (seq == 0 or count == 0 or seq > count) return;
        if (d.icc_count == 0) d.icc_count = count;
        if (count != d.icc_count or d.icc_parts[seq - 1] != null) return;
        d.icc_parts[seq - 1] = seg[14..];
    }

    /// The profile from every chunk in order, or null when one is
    /// missing or they're past `icc.max_profile`.
    fn iccProfile(d: *const Decoder) error{OutOfMemory}!?[]u8 {
        if (d.icc_count == 0) return null;
        var len: usize = 0;
        for (d.icc_parts[0..d.icc_count]) |part| len += (part orelse return null).len;
        if (len > icc.max_profile) return null;
        const out = try d.gpa.alloc(u8, len);
        var at: usize = 0;
        for (d.icc_parts[0..d.icc_count]) |part| {
            @memcpy(out[at..][0..part.?.len], part.?);
            at += part.?.len;
        }
        return out;
    }

    fn deinit(d: *Decoder) void {
        for (d.comps[0..d.ncomps]) |c| d.gpa.free(c.coefs);
    }

    fn frame(d: *Decoder, seg: []const u8, code: u8) Error!void {
        if (d.ncomps > 0) return error.Malformed;
        if (seg.len < 6) return error.Malformed;
        if (seg[0] != 8) return error.Unsupported;
        const h = std.mem.readInt(u16, seg[1..3], .big);
        const w = std.mem.readInt(u16, seg[3..5], .big);
        const n = seg[5];
        if (w == 0 or n == 0 or seg.len != 6 + 3 * @as(usize, n)) return error.Malformed;
        if (h == 0) return error.Unsupported; // DNL
        if (n != 1 and n != 3) return error.Unsupported;
        if (@as(u64, w) * h > d.opts.max_pixels) return error.TooLarge;
        d.width = w;
        d.height = h;
        d.progressive = code == 0xc2;
        var hmax: usize = 1;
        var vmax: usize = 1;
        for (0..n) |i| {
            const c = seg[6 + 3 * i ..][0..3];
            const ch = c[1] >> 4;
            const cv = c[1] & 15;
            if (ch < 1 or ch > 4 or cv < 1 or cv > 4 or c[2] > 3) return error.Malformed;
            for (d.comps[0..i]) |o| if (o.id == c[0]) return error.Malformed;
            d.comps[i] = .{ .id = c[0], .h = ch, .v = cv, .tq = c[2] };
            hmax = @max(hmax, ch);
            vmax = @max(vmax, cv);
        }
        d.mcux = (w + 8 * hmax - 1) / (8 * hmax);
        d.mcuy = (h + 8 * vmax - 1) / (8 * vmax);
        for (d.comps[0..n]) |*c| {
            if (hmax % c.h != 0 or vmax % c.v != 0) return error.Unsupported;
            c.pw = (w * c.h + hmax - 1) / hmax;
            c.ph = (h * c.v + vmax - 1) / vmax;
            c.cw = (c.pw + 7) / 8;
            c.ch = (c.ph + 7) / 8;
            c.bw = d.mcux * c.h;
            c.bh = d.mcuy * c.v;
        }
        for (d.comps[0..n]) |*c| {
            c.coefs = try d.gpa.alloc(i16, c.bw * c.bh * 64);
            @memset(c.coefs, 0);
            d.ncomps += 1;
        }
    }

    fn tables(d: *Decoder, seg: []const u8) Error!void {
        var p: usize = 0;
        while (p < seg.len) {
            const tc = seg[p] >> 4;
            const th = seg[p] & 15;
            if (tc > 1 or th > 3 or seg.len - p < 17) return error.Malformed;
            const counts = seg[p + 1 ..][0..16];
            var total: usize = 0;
            for (counts) |c| total += c;
            if (total > 256 or seg.len - p - 17 < total) return error.Malformed;
            const t = try Huffman.init(counts, seg[p + 17 ..][0..total]);
            if (tc == 0) d.dc[th] = t else d.ac[th] = t;
            p += 17 + total;
        }
    }

    fn quant(d: *Decoder, seg: []const u8) Error!void {
        var p: usize = 0;
        while (p < seg.len) {
            const pq = seg[p] >> 4;
            const tq = seg[p] & 15;
            if (pq > 1 or tq > 3) return error.Malformed;
            const size: usize = if (pq == 1) 128 else 64;
            if (seg.len - p - 1 < size) return error.Malformed;
            var t: [64]u16 = undefined;
            for (&t, 0..) |*q, i| q.* = if (pq == 1) std.mem.readInt(u16, seg[p + 1 + 2 * i ..][0..2], .big) else seg[p + 1 + i];
            d.qt[tq] = t;
            p += 1 + size;
        }
    }

    /// Exif's orientation (IFD0 tag 0x0112), if the segment has it.
    fn exif(d: *Decoder, seg: []const u8) void {
        if (seg.len < 14 or !std.mem.eql(u8, seg[0..6], "Exif\x00\x00")) return;
        const tiff = seg[6..];
        const e: std.builtin.Endian = if (std.mem.eql(u8, tiff[0..4], "II\x2a\x00")) .little else if (std.mem.eql(u8, tiff[0..4], "MM\x00\x2a")) .big else return;
        const ifd = std.mem.readInt(u32, tiff[4..8], e);
        if (ifd > tiff.len or tiff.len - ifd < 2) return;
        const count = std.mem.readInt(u16, tiff[ifd..][0..2], e);
        for (0..count) |i| {
            const at = ifd + 2 + 12 * i;
            if (at + 12 > tiff.len) return;
            const entry = tiff[at..][0..12];
            if (std.mem.readInt(u16, entry[0..2], e) != 0x0112) continue;
            if (std.mem.readInt(u16, entry[2..4], e) != 3) return;
            const o = std.mem.readInt(u16, entry[8..10], e);
            if (o >= 1 and o <= 8) d.orientation = @intCast(o);
            return;
        }
    }

    /// Decodes a scan's entropy data, from `pos`; returns where it ended.
    fn scan(d: *Decoder, seg: []const u8, pos: usize) Error!usize {
        if (d.ncomps == 0 or seg.len < 1) return error.Malformed;
        d.scans += 1;
        if (d.scans > d.opts.max_scans) return error.Malformed;
        const n = seg[0];
        if (n < 1 or n > d.ncomps or seg.len != 4 + 2 * @as(usize, n)) return error.Malformed;
        var in: [3]*Component = undefined;
        var dc: [3]?*const Huffman = undefined;
        var ac: [3]?*const Huffman = undefined;
        for (0..n) |i| {
            const id = seg[1 + 2 * i];
            const td = seg[2 + 2 * i] >> 4;
            const ta = seg[2 + 2 * i] & 15;
            if (td > 3 or ta > 3) return error.Malformed;
            const c = for (d.comps[0..d.ncomps]) |*c| {
                if (c.id == id) break c;
            } else return error.Malformed;
            for (in[0..i]) |o| if (o == c) return error.Malformed;
            in[i] = c;
            dc[i] = if (d.dc[td]) |*t| t else null;
            ac[i] = if (d.ac[ta]) |*t| t else null;
            if (c.q == null) c.q = d.qt[c.tq] orelse return error.Malformed;
        }
        var ss = seg[1 + 2 * n];
        var se = seg[2 + 2 * n];
        var ah = seg[3 + 2 * n] >> 4;
        var al = seg[3 + 2 * n] & 15;
        if (!d.progressive) {
            ss = 0;
            se = 63;
            ah = 0;
            al = 0;
        } else {
            if (ss > se or se > 63 or ah > 13 or al > 13) return error.Malformed;
            if ((ss == 0) != (se == 0)) return error.Malformed;
            if (ss > 0 and n != 1) return error.Malformed;
        }
        // The tables the scan codes with.
        for (0..n) |i| {
            if ((ss == 0 and ah == 0) and dc[i] == null) return error.Malformed;
            if (se > 0 and ac[i] == null) return error.Malformed;
        }
        var blocks: usize = 0;
        for (in[0..n]) |c| blocks += @as(usize, c.h) * c.v;
        if (n > 1 and blocks > 10) return error.Malformed;

        var r: Reader = .{ .data = d.data, .pos = pos };
        var pred: [3]i32 = @splat(0);
        var eobrun: u32 = 0;
        const one = n == 1;
        const mx = if (one) in[0].cw else d.mcux;
        const my = if (one) in[0].ch else d.mcuy;
        var count: usize = 0;
        scan: for (0..my) |y| for (0..mx) |x| {
            if (d.restart > 0 and count == d.restart) {
                if (!r.restart()) break :scan;
                pred = @splat(0);
                eobrun = 0;
                count = 0;
            }
            count += 1;
            // Out of data: the rest stays zero (as libjpeg leaves it),
            // up to the next restart marker if there may be one.
            if (r.starved) {
                if (d.restart == 0) break :scan;
                continue;
            }
            for (in[0..n], 0..) |c, i| {
                const bh: usize = if (one) 1 else c.v;
                const bw: usize = if (one) 1 else c.h;
                for (0..bh) |by| for (0..bw) |bx| {
                    const row = if (one) y else y * c.v + by;
                    const col = if (one) x else x * c.h + bx;
                    const blk = c.coefs[(row * c.bw + col) * 64 ..][0..64];
                    d.visited += 1;
                    // A block read into the padding past the data's end
                    // is put back as it was: only real bits count.
                    const was = blk.*;
                    const was_pred = pred[i];
                    defer if (r.starved) {
                        blk.* = was;
                        pred[i] = was_pred;
                    };
                    if (!d.progressive) {
                        try dcFirst(&r, dc[i].?, &pred[i], blk, 0);
                        var none: u32 = 0;
                        try acFirst(&r, ac[i].?, blk, 1, 63, 0, &none, true);
                    } else if (ss == 0) {
                        if (ah == 0) {
                            try dcFirst(&r, dc[i].?, &pred[i], blk, al);
                        } else if (r.bits(1) != 0) blk[0] = sat(@as(i32, blk[0]) | @as(i32, 1) << @intCast(al));
                    } else if (ah == 0) {
                        try acFirst(&r, ac[i].?, blk, ss, se, al, &eobrun, false);
                    } else try acRefine(&r, ac[i].?, blk, ss, se, al, &eobrun);
                };
            }
        };
        return r.pos;
    }
};

fn sat(v: i32) i16 {
    return @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16)));
}

fn dcFirst(r: *Reader, t: *const Huffman, pred: *i32, blk: *[64]i16, al: u8) Error!void {
    const s = try r.symbol(t);
    if (s > 15) return error.Malformed;
    pred.* = std.math.clamp(pred.* + r.value(@intCast(s)), -(1 << 16), 1 << 16);
    blk[0] = sat(pred.* << @intCast(al));
}

/// A first scan's AC band (or a baseline block's AC): runs of zeros and
/// values, an EOB run ending this block and maybe more.
/// In a baseline (`sequential`) block any other zero-size symbol than ZRL
/// ends just the block, with no extra bits.
fn acFirst(r: *Reader, t: *const Huffman, blk: *[64]i16, ss: u8, se: u8, al: u8, eobrun: *u32, sequential: bool) Error!void {
    if (eobrun.* > 0) {
        eobrun.* -= 1;
        return;
    }
    var k: usize = ss;
    while (k <= se) {
        const rs = try r.symbol(t);
        const run = rs >> 4;
        const s: u5 = @intCast(rs & 15);
        if (s != 0) {
            k += run;
            if (k > se) return error.Malformed;
            blk[k] = sat(r.value(s) << @intCast(al));
            k += 1;
        } else if (run == 15) {
            k += 16;
        } else if (sequential) {
            return;
        } else {
            eobrun.* = (@as(u32, 1) << @intCast(run)) - 1 + r.bits(@intCast(run));
            return;
        }
    }
}

/// A refinement scan's AC band (libjpeg's decode_mcu_AC_refine): one
/// more bit of each coefficient already nonzero, and those that become
/// nonzero now.
fn acRefine(r: *Reader, t: *const Huffman, blk: *[64]i16, ss: u8, se: u8, al: u8, eobrun: *u32) Error!void {
    const p1: i32 = @as(i32, 1) << @intCast(al);
    var k: usize = ss;
    if (eobrun.* == 0) {
        while (k <= se) : (k += 1) {
            const rs = try r.symbol(t);
            var run: i32 = rs >> 4;
            const s = rs & 15;
            var v: i32 = 0;
            if (s != 0) {
                if (s != 1) return error.Malformed;
                v = if (r.bits(1) != 0) p1 else -p1;
            } else if (run != 15) {
                eobrun.* = (@as(u32, 1) << @intCast(run)) + r.bits(@intCast(run));
                break;
            }
            // Past `run` coefficients still zero, refining those that
            // aren't on the way.
            while (k <= se) : (k += 1) {
                if (blk[k] != 0) {
                    refine(r, &blk[k], p1);
                } else {
                    run -= 1;
                    if (run < 0) break;
                }
            }
            if (v != 0) {
                if (k > se) return error.Malformed;
                blk[k] = sat(v);
            }
        }
    }
    if (eobrun.* > 0) {
        while (k <= se) : (k += 1) if (blk[k] != 0) refine(r, &blk[k], p1);
        eobrun.* -= 1;
    }
}

fn refine(r: *Reader, c: *i16, p1: i32) void {
    if (r.bits(1) == 0) return;
    const v: i32 = c.*;
    if (v & p1 != 0) return;
    c.* = sat(if (v >= 0) v + p1 else v - p1);
}

/// Turns a block of coefficients back into samples: libjpeg's islow
/// integer IDCT (jidctint.c, after Loeffler, Ligtenberg and Moschytz),
/// so pixels match libjpeg's.
fn idct(c: *const [64]i16, q: *const [64]u16, out: []u8, stride: usize) void {
    var in: [64]i32 = undefined;
    for (0..64) |k| in[natural[k]] = @as(i32, c[k]) *% q[k];
    var ws: [64]i32 = undefined;
    for (0..8) |col| {
        var zero = true;
        for (1..8) |row| zero = zero and in[row * 8 + col] == 0;
        if (zero) {
            for (0..8) |row| ws[row * 8 + col] = in[col] *% 4;
            continue;
        }
        var v: [8]i32 = undefined;
        for (0..8) |row| v[row] = in[row * 8 + col];
        const o = idct1(v);
        for (0..8) |row| ws[row * 8 + col] = descale(o[row], 11);
    }
    for (0..8) |row| {
        const o = idct1(ws[row * 8 ..][0..8].*);
        for (0..8) |col| out[row * stride + col] = @intCast(std.math.clamp(descale(o[col], 18) +% 128, 0, 255));
    }
}

fn descale(x: i32, comptime n: u5) i32 {
    return (x +% (1 << (n - 1))) >> n;
}

/// One 8-point IDCT, scaled up by 2^13 (CONST_BITS).
fn idct1(x: [8]i32) [8]i32 {
    const f0298 = 2446;
    const f0390 = 3196;
    const f0541 = 4433;
    const f0765 = 6270;
    const f0899 = 7373;
    const f1175 = 9633;
    const f1501 = 12299;
    const f1847 = 15137;
    const f1961 = 16069;
    const f2053 = 16819;
    const f2562 = 20995;
    const f3072 = 25172;
    // Even part.
    const z1 = (x[2] +% x[6]) *% f0541;
    const e2 = z1 +% x[6] *% -f1847;
    const e3 = z1 +% x[2] *% f0765;
    const e0 = (x[0] +% x[4]) *% 8192;
    const e1 = (x[0] -% x[4]) *% 8192;
    const t10 = e0 +% e3;
    const t13 = e0 -% e3;
    const t11 = e1 +% e2;
    const t12 = e1 -% e2;
    // Odd part.
    var o0 = x[7];
    var o1 = x[5];
    var o2 = x[3];
    var o3 = x[1];
    var a1 = o0 +% o3;
    var a2 = o1 +% o2;
    var a3 = o0 +% o2;
    var a4 = o1 +% o3;
    const a5 = (a3 +% a4) *% f1175;
    o0 *%= f0298;
    o1 *%= f2053;
    o2 *%= f3072;
    o3 *%= f1501;
    a1 *%= -f0899;
    a2 *%= -f2562;
    a3 *%= -f1961;
    a4 *%= -f0390;
    a3 +%= a5;
    a4 +%= a5;
    o0 +%= a1 +% a3;
    o1 +%= a2 +% a4;
    o2 +%= a2 +% a3;
    o3 +%= a1 +% a4;
    return .{ t10 +% o3, t11 +% o2, t12 +% o1, t13 +% o0, t13 -% o0, t12 -% o1, t11 -% o2, t10 -% o3 };
}

/// Decodes a JPEG file. The caller frees the result with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var visited: u64 = 0;
    return decodeCounting(gpa, bytes, opts, &visited);
}

/// `decode`, counting the blocks its scans went through in `visited`.
fn decodeCounting(gpa: std.mem.Allocator, bytes: []const u8, opts: Options, visited: *u64) Error!Image {
    if (bytes.len < 2 or !std.mem.eql(u8, bytes[0..2], signature)) return error.Malformed;
    var d: Decoder = .{ .gpa = gpa, .data = bytes, .opts = opts };
    defer d.deinit();
    defer visited.* = d.visited;
    var pos: usize = 2;
    while (true) {
        // The next marker, past fill bytes and anything left of a scan.
        while (pos + 1 < bytes.len and !(bytes[pos] == 0xff and bytes[pos + 1] != 0 and bytes[pos + 1] != 0xff and (bytes[pos + 1] < 0xd0 or bytes[pos + 1] > 0xd7))) pos += 1;
        if (pos + 1 >= bytes.len) break;
        const code = bytes[pos + 1];
        pos += 2;
        if (code == 0xd9) break;
        if (code == 0xd8) return error.Malformed;
        if (code == 0x01) continue;
        if (bytes.len - pos < 2) return error.Malformed;
        const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (len < 2 or bytes.len - pos < len) return error.Malformed;
        const seg = bytes[pos + 2 .. pos + len];
        pos += len;
        switch (code) {
            0xc0, 0xc1, 0xc2 => try d.frame(seg, code),
            0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.Unsupported,
            0xc4 => try d.tables(seg),
            0xdb => try d.quant(seg),
            0xdd => {
                if (seg.len != 2) return error.Malformed;
                d.restart = std.mem.readInt(u16, seg[0..2], .big);
            },
            0xda => pos = try d.scan(seg, pos),
            0xe1 => d.exif(seg),
            0xe2 => d.iccChunk(seg),
            0xee => if (seg.len >= 12 and std.mem.eql(u8, seg[0..5], "Adobe")) {
                d.adobe = seg[11];
            },
            else => {},
        }
    }
    if (d.scans == 0) return error.Malformed;
    return finish(&d);
}

fn finish(d: *Decoder) Error!Image {
    const gpa = d.gpa;
    // Samples per component, from the coefficients.
    var planes: [3][]u8 = undefined;
    var made: usize = 0;
    defer for (planes[0..made]) |p| gpa.free(p);
    for (d.comps[0..d.ncomps], 0..) |c, i| {
        const stride = c.bw * 8;
        planes[i] = try gpa.alloc(u8, stride * c.bh * 8);
        made += 1;
        const q = c.q orelse {
            // A component no scan reached: mid gray.
            @memset(planes[i], 128);
            continue;
        };
        for (0..c.ch) |by| for (0..c.cw) |bx| {
            idct(c.coefs[(by * c.bw + bx) * 64 ..][0..64], &q, planes[i][by * 8 * stride + bx * 8 ..], stride);
        };
    }
    const w = d.width;
    const h = d.height;
    const pixels = try gpa.alloc(u32, w * h);
    errdefer gpa.free(pixels);
    const rgb = d.ncomps == 3 and (d.adobe == 0 or (d.adobe == null and d.comps[0].id == 'R' and d.comps[1].id == 'G' and d.comps[2].id == 'B'));
    var rows: [3][]u8 = undefined;
    var rows_made: usize = 0;
    defer for (rows[0..rows_made]) |row| gpa.free(row);
    for (0..d.ncomps) |i| {
        rows[i] = try gpa.alloc(u8, w);
        rows_made += 1;
    }
    var hmax: usize = 1;
    var vmax: usize = 1;
    for (d.comps[0..d.ncomps]) |c| {
        hmax = @max(hmax, c.h);
        vmax = @max(vmax, c.v);
    }
    for (0..h) |y| {
        for (d.comps[0..d.ncomps], 0..) |c, i| upsample(planes[i], c.bw * 8, c.pw, c.ph, hmax / c.h, vmax / c.v, y, rows[i]);
        const out = pixels[y * w ..][0..w];
        for (out, 0..) |*p, x| {
            if (d.ncomps == 1) {
                const g: u32 = rows[0][x];
                p.* = 0xff000000 | g << 16 | g << 8 | g;
            } else if (rgb) {
                p.* = 0xff000000 | @as(u32, rows[0][x]) << 16 | @as(u32, rows[1][x]) << 8 | rows[2][x];
            } else p.* = ycc(rows[0][x], rows[1][x], rows[2][x]);
        }
    }
    if (d.opts.profile) if (try d.iccProfile()) |bytes| {
        defer gpa.free(bytes);
        // A profile for the file's color space, or none (gray for one
        // component, RGB for three).
        const p = icc.parse(bytes) catch null;
        if (p != null and p.?.channels() == d.ncomps) {
            const t = icc.Transform.init(p.?);
            if (!t.identity) t.mapPixels(pixels);
        }
    };
    return reorient(gpa, .{ .width = @intCast(w), .height = @intCast(h), .pixels = pixels }, if (d.opts.orient) d.orientation else 1);
}

/// Row `y` of a component's samples at full size: each output pixel from
/// the samples around its center (scaled `rx` across, `ry` down),
/// weighted by distance (libjpeg's "fancy" scaling for 2×).
fn upsample(plane: []const u8, stride: usize, pw: usize, ph: usize, rx: usize, ry: usize, y: usize, out: []u8) void {
    if (rx == 1 and ry == 1) {
        @memcpy(out, plane[y * stride ..][0..out.len]);
        return;
    }
    const vy = axis(y, ry, ph);
    const dx = 2 * rx;
    const total = vy.den * dx;
    const r0 = plane[vy.i0 * stride ..];
    const r1 = plane[vy.i1 * stride ..];
    for (out, 0..) |*o, x| {
        const vx = axis(x, rx, pw);
        const top = @as(usize, r0[vx.i0]) * (dx - vx.f) + @as(usize, r0[vx.i1]) * vx.f;
        const bottom = @as(usize, r1[vx.i0]) * (dx - vx.f) + @as(usize, r1[vx.i1]) * vx.f;
        o.* = @intCast((top * (vy.den - vy.f) + bottom * vy.f + total / 2) / total);
    }
}

/// Which two samples output position `x` falls between, scaled by `r`
/// from `n` samples, and how far along (`f` of `den`).
fn axis(x: usize, r: usize, n: usize) struct { i0: usize, i1: usize, f: usize, den: usize } {
    const den = 2 * r;
    const num: isize = @as(isize, @intCast(2 * x + 1)) - @as(isize, @intCast(r));
    const i: isize = @divFloor(num, @as(isize, @intCast(den)));
    const f: usize = @intCast(num - i * @as(isize, @intCast(den)));
    const last: isize = @intCast(n - 1);
    return .{ .i0 = @intCast(std.math.clamp(i, 0, last)), .i1 = @intCast(std.math.clamp(i + 1, 0, last)), .f = f, .den = den };
}

/// YCbCr to an opaque pixel, as JFIF defines it, in libjpeg's fixed
/// point (jdcolor.c).
fn ycc(y: u8, cb: u8, cr: u8) u32 {
    const Y: i32 = y;
    const b: i32 = @as(i32, cb) - 128;
    const r: i32 = @as(i32, cr) - 128;
    const R = Y + ((91881 * r + 32768) >> 16);
    const G = Y + ((-22554 * b + 32768 - 46802 * r) >> 16);
    const B = Y + ((116130 * b + 32768) >> 16);
    const c = struct {
        fn f(v: i32) u32 {
            return @intCast(std.math.clamp(v, 0, 255));
        }
    }.f;
    return 0xff000000 | c(R) << 16 | c(G) << 8 | c(B);
}

/// The picture as shown: turned and mirrored by Exif orientation `o`
/// (1 as stored, 2 mirrored, 3 turned half, 4 flipped, 5 transposed,
/// 6 turned right, 7 transversed, 8 turned left). Frees `img` once it
/// has made another; on an error `img` is still the caller's.
pub fn reorient(gpa: std.mem.Allocator, img: Image, o: u8) Error!Image {
    if (o <= 1 or o > 8) return img;
    const w: usize = img.width;
    const h: usize = img.height;
    const turned = o >= 5;
    const ow = if (turned) h else w;
    const oh = if (turned) w else h;
    const out = try gpa.alloc(u32, w * h);
    defer img.deinit(gpa);
    for (0..oh) |y| for (0..ow) |x| {
        const s: [2]usize = switch (o) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ y, h - 1 - x },
            7 => .{ w - 1 - y, h - 1 - x },
            else => .{ w - 1 - y, x },
        };
        out[y * ow + x] = img.pixels[s[1] * w + s[0]];
    };
    return .{ .width = @intCast(ow), .height = @intCast(oh), .pixels = out };
}

test "a gray block's DC alone gives its exact gray" {
    var c: [2 * 64]i16 = @splat(0);
    c[0] = 8 * (50 - 128);
    c[64] = 8 * (200 - 128);
    const bytes = try enc.encode(testing.allocator, .{ .width = 16, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c} });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(16, img.width);
    try testing.expectEqual(8, img.height);
    try testing.expectEqual(0xff323232, img.pixels[0]);
    try testing.expectEqual(0xff323232, img.pixels[7 * 16 + 7]);
    try testing.expectEqual(0xffc8c8c8, img.pixels[8]);
    try testing.expectEqual(0xffc8c8c8, img.pixels[7 * 16 + 15]);
}

test "YCbCr to RGB as JFIF says: a red, a gray" {
    // Y 76, Cb 85, Cr 255: red; then Y 128 with no color: gray.
    var y: [2 * 64]i16 = @splat(0);
    var cb: [2 * 64]i16 = @splat(0);
    var cr: [2 * 64]i16 = @splat(0);
    y[0] = 8 * (76 - 128);
    cb[0] = 8 * (85 - 128);
    cr[0] = 8 * (255 - 128);
    const bytes = try enc.encode(testing.allocator, .{ .width = 16, .height = 8, .comps = &.{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } }, .qt = &.{@splat(1)}, .coefs = &.{ &y, &cb, &cr } });
    defer testing.allocator.free(bytes);
    const img = try decode(testing.allocator, bytes, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(0xfffe0000, img.pixels[0]);
    try testing.expectEqual(0xff808080, img.pixels[8]);
}

/// Random coefficients for each component of `o`, mostly small, a few
/// big enough to fill every bit a progression sends.
fn randomCoefs(r: std.Random, o: enc.Options, out: [][]i16) !void {
    for (o.comps, 0..) |_, i| {
        const g = enc.grid(o, i);
        out[i] = try testing.allocator.alloc(i16, g.w * g.h * 64);
        for (out[i], 0..) |*v, k| v.* = if (k % 64 == 0)
            r.intRangeAtMost(i16, -120, 120)
        else switch (r.uintLessThan(u8, 10)) {
            0...5 => 0,
            6, 7 => r.intRangeAtMost(i16, -3, 3),
            8 => r.intRangeAtMost(i16, -40, 40),
            else => if (k % 64 < 3) r.intRangeAtMost(i16, -300, 300) else 0,
        };
    }
}

fn decodeEqual(a: []const u8, b: []const u8) !void {
    const ia = try decode(testing.allocator, a, .{});
    defer ia.deinit(testing.allocator);
    const ib = try decode(testing.allocator, b, .{});
    defer ib.deinit(testing.allocator);
    try testing.expectEqual(ia.width, ib.width);
    try testing.expectEqual(ia.height, ib.height);
    try testing.expectEqualSlices(u32, ia.pixels, ib.pixels);
}

test "progressive and baseline files of the same coefficients decode the same, with and without restarts" {
    var prng: std.Random.DefaultPrng = .init(235);
    const r = prng.random();
    const layouts = [_][]const enc.Comp{
        &.{.{ .id = 1 }},
        &.{ .{ .id = 1 }, .{ .id = 2, .tq = 1 }, .{ .id = 3, .tq = 1 } },
        &.{ .{ .id = 1, .h = 2 }, .{ .id = 2, .tq = 1 }, .{ .id = 3, .tq = 1 } },
        &.{ .{ .id = 1, .h = 2, .v = 2 }, .{ .id = 2, .tq = 1 }, .{ .id = 3, .tq = 1 } },
        &.{ .{ .id = 1, .h = 1, .v = 2 }, .{ .id = 2, .h = 1, .v = 2 }, .{ .id = 3, .h = 1, .v = 2 } },
    };
    var qt: [2][64]u16 = undefined;
    for (&qt) |*t| for (t) |*q| {
        q.* = r.intRangeAtMost(u16, 1, 12);
    };
    for (layouts) |comps| for ([_][2]u16{ .{ 37, 23 }, .{ 8, 8 }, .{ 1, 1 }, .{ 50, 9 } }) |size| {
        var coefs: [3][]i16 = undefined;
        const base: enc.Options = .{ .width = size[0], .height = size[1], .comps = comps, .qt = &qt, .coefs = undefined };
        try randomCoefs(r, base, coefs[0..comps.len]);
        defer for (coefs[0..comps.len]) |c| testing.allocator.free(c);
        var o = base;
        o.coefs = coefs[0..comps.len];
        const baseline = try enc.encode(testing.allocator, o);
        defer testing.allocator.free(baseline);
        for ([_]u16{ 0, 1, 3 }) |restart| for ([_]bool{ false, true }) |progressive| {
            var p = o;
            p.restart = restart;
            p.scans = if (progressive) enc.simpleProgression(comps.len) else null;
            p.qt16 = restart == 3;
            const other = try enc.encode(testing.allocator, p);
            defer testing.allocator.free(other);
            decodeEqual(baseline, other) catch |err| {
                std.debug.print("{d} comps, {d}x{d}, restart {d}, progressive {}\n", .{ comps.len, size[0], size[1], restart, progressive });
                return err;
            };
        };
    };
}

/// Decodes `name` (made by ffmpeg) and compares it with its reference
/// decoding (by zune-jpeg, through gdk-pixbuf's glycin loader): they may
/// differ by rounding where chroma is scaled up.
fn expectNear(comptime name: []const u8, max_mean: f32, max_diff: u8) !void {
    const img = try decode(testing.allocator, @embedFile("testdata/jpeg/" ++ name ++ ".jpg"), .{});
    defer img.deinit(testing.allocator);
    const ref = try png.decode(testing.allocator, @embedFile("testdata/jpeg/" ++ name ++ ".png"), .{});
    defer ref.deinit(testing.allocator);
    try testing.expectEqual(ref.width, img.width);
    try testing.expectEqual(ref.height, img.height);
    var sum: u64 = 0;
    var worst: u8 = 0;
    for (img.pixels, ref.pixels) |a, b| for (0..3) |ch| {
        const sa: u8 = @truncate(a >> @intCast(ch * 8));
        const sb: u8 = @truncate(b >> @intCast(ch * 8));
        const d = if (sa > sb) sa - sb else sb - sa;
        sum += d;
        worst = @max(worst, d);
    };
    const mean = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(img.pixels.len * 3));
    if (mean > max_mean or worst > max_diff) {
        std.debug.print("{s}: mean {d:.3}, worst {d}\n", .{ name, mean, worst });
        return error.TestExpectedApproxEqAbs;
    }
}

test "files from another encoder decode as its decoder shows them" {
    try expectNear("g444", 0.1, 2);
    try expectNear("pattern", 0.1, 2);
    try expectNear("g422", 0.3, 2);
    try expectNear("g420", 0.3, 2);
}

test "Exif orientation: the picture turned or mirrored to how it was taken" {
    // 24×16 stored: blocks of gray 0, 1, 2 over 3, 4, 5 (times 40).
    var c: [6 * 64]i16 = @splat(0);
    for (0..6) |b| c[b * 64] = 8 * (@as(i16, @intCast(b)) * 40 - 128);
    const gray = struct {
        fn of(img: png.Image, x: usize, y: usize) u32 {
            return (img.pixels[y * img.width + x] & 0xff) / 40;
        }
    }.of;
    // The stored block at each displayed corner: top left, top right,
    // bottom left, bottom right.
    const want = [8][4]u32{
        .{ 0, 2, 3, 5 }, .{ 2, 0, 5, 3 }, .{ 5, 3, 2, 0 }, .{ 3, 5, 0, 2 },
        .{ 0, 3, 2, 5 }, .{ 3, 0, 5, 2 }, .{ 5, 2, 3, 0 }, .{ 2, 5, 0, 3 },
    };
    var buf: [64]u8 = undefined;
    for (1..9) |o| for ([_]bool{ false, true }) |big| {
        const bytes = try enc.encode(testing.allocator, .{ .width = 24, .height = 16, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c}, .prefix = enc.exif(&buf, @intCast(o), big) });
        defer testing.allocator.free(bytes);
        const img = try decode(testing.allocator, bytes, .{});
        defer img.deinit(testing.allocator);
        const turned = o >= 5;
        try testing.expectEqual(@as(u32, if (turned) 16 else 24), img.width);
        try testing.expectEqual(@as(u32, if (turned) 24 else 16), img.height);
        const w = img.width - 1;
        const h = img.height - 1;
        try testing.expectEqual(want[o - 1], [4]u32{ gray(img, 0, 0), gray(img, w, 0), gray(img, 0, h), gray(img, w, h) });
        // Not turned when asked not to.
        const plain = try decode(testing.allocator, bytes, .{ .orient = false });
        defer plain.deinit(testing.allocator);
        try testing.expectEqual(24, plain.width);
    };
}

/// An APP2 segment holding chunk `seq` of `count` of an ICC profile.
fn iccSegment(buf: []u8, seq: u8, count: u8, data: []const u8) []const u8 {
    const len = 2 + 14 + data.len;
    buf[0] = 0xff;
    buf[1] = 0xe2;
    std.mem.writeInt(u16, buf[2..4], @intCast(len), .big);
    @memcpy(buf[4..16], "ICC_PROFILE\x00");
    buf[16] = seq;
    buf[17] = count;
    @memcpy(buf[18..][0..data.len], data);
    return buf[0 .. 2 + len];
}

/// A 16×8 color JPEG of two flat blocks, with `prefix` after SOI.
fn colorJpeg(prefix: []const u8) ![]u8 {
    var y: [2 * 64]i16 = @splat(0);
    var cb: [2 * 64]i16 = @splat(0);
    var cr: [2 * 64]i16 = @splat(0);
    y[0] = 8 * 40;
    y[64] = -8 * 60;
    cb[0] = -8 * 30;
    cr[64] = 8 * 50;
    return enc.encode(testing.allocator, .{ .width = 16, .height = 8, .comps = &.{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } }, .qt = &.{@splat(1)}, .coefs = &.{ &y, &cb, &cr }, .prefix = prefix });
}

test "an ICC profile in APP2 chunks, in any order, makes the colors sRGB" {
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const t = icc.Transform.init(try icc.parse(prof));
    const plain_bytes = try colorJpeg("");
    defer testing.allocator.free(plain_bytes);
    const plain = try decode(testing.allocator, plain_bytes, .{});
    defer plain.deinit(testing.allocator);
    var want: [16 * 8]u32 = undefined;
    @memcpy(&want, plain.pixels);
    t.mapPixels(&want);
    try testing.expect(!std.mem.eql(u32, &want, plain.pixels));

    var a: [1200]u8 = undefined;
    var b: [1200]u8 = undefined;
    var c: [1200]u8 = undefined;
    const half = prof.len / 2;
    // One chunk; two given second first.
    const one = iccSegment(&c, 1, 1, prof);
    const split = try std.mem.concat(testing.allocator, u8, &.{ iccSegment(&a, 2, 2, prof[half..]), iccSegment(&b, 1, 2, prof[0..half]) });
    defer testing.allocator.free(split);
    for ([_][]const u8{ one, split }) |prefix| {
        const bytes = try colorJpeg(prefix);
        defer testing.allocator.free(bytes);
        const img = try decode(testing.allocator, bytes, .{});
        defer img.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, &want, img.pixels);
        // Not applied when asked not to (a PDF's color space says).
        const raw = try decode(testing.allocator, bytes, .{ .profile = false });
        defer raw.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, plain.pixels, raw.pixels);
    }
}

test "an ICC profile missing a chunk, or for another color space, is ignored" {
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const plain_bytes = try colorJpeg("");
    defer testing.allocator.free(plain_bytes);
    const plain = try decode(testing.allocator, plain_bytes, .{});
    defer plain.deinit(testing.allocator);
    var a: [1200]u8 = undefined;
    var b: [1200]u8 = undefined;
    var gbuf: [1024]u8 = undefined;
    const half = prof.len / 2;
    const missing = try std.mem.concat(testing.allocator, u8, &.{ iccSegment(&a, 1, 3, prof[0..half]), iccSegment(&b, 2, 3, prof[half..]) });
    defer testing.allocator.free(missing);
    const gray = iccSegment(&gbuf, 1, 1, test_icc.gray(&pbuf, 1.0));
    for ([_][]const u8{ missing, gray }) |prefix| {
        const bytes = try colorJpeg(prefix);
        defer testing.allocator.free(bytes);
        const img = try decode(testing.allocator, bytes, .{});
        defer img.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, plain.pixels, img.pixels);
    }
}

test "malformed and unsupported files are errors" {
    const al = testing.allocator;
    var c: [64]i16 = @splat(0);
    const good = try enc.encode(al, .{ .width = 8, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c} });
    defer al.free(good);
    try testing.expectError(error.Malformed, decode(al, "", .{}));
    try testing.expectError(error.Malformed, decode(al, "\xff\xd8\xff\xd9", .{}));
    try testing.expectError(error.Malformed, decode(al, "GIF89a", .{}));
    const sof = std.mem.indexOf(u8, good, "\xff\xc0").?;
    var bad = try al.dupe(u8, good);
    defer al.free(bad);
    // Arithmetic coding, lossless, 12-bit: unsupported.
    for ([_]u8{ 0xc3, 0xc9, 0xca, 0xcb }) |m| {
        bad[sof + 1] = m;
        try testing.expectError(error.Unsupported, decode(al, bad, .{}));
    }
    bad[sof + 1] = 0xc0;
    bad[sof + 4] = 12;
    try testing.expectError(error.Unsupported, decode(al, bad, .{}));
    bad[sof + 4] = 8;
    // A width of 0, a sampling factor of 0 or 5, a table past 3.
    @memcpy(bad, good);
    bad[sof + 8] = 0;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    @memcpy(bad, good);
    bad[sof + 11] = 0x01;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    bad[sof + 11] = 0x51;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    @memcpy(bad, good);
    bad[sof + 12] = 4;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    // A scan of a component the frame doesn't have.
    @memcpy(bad, good);
    const sos = std.mem.indexOf(u8, good, "\xff\xda").?;
    bad[sos + 5] = 9;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
    // Bigger than allowed.
    try testing.expectError(error.TooLarge, decode(al, good, .{ .max_pixels = 63 }));
}

test "a run past the end of a block is an error" {
    // The last coefficient alone: three runs of 16 zeros (0xF0), then 14
    // zeros and a 1 (0xE1), landing on 63.
    var c: [64]i16 = @splat(0);
    c[63] = 1;
    const al = testing.allocator;
    const bytes = try enc.encode(al, .{ .width = 8, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c} });
    defer al.free(bytes);
    (try decode(al, bytes, .{})).deinit(al);
    // Its AC table made to say 15 zeros (0xF1): the 1 lands on 64.
    const dht = std.mem.lastIndexOf(u8, bytes, "\xff\xc4").?;
    const bad = try al.dupe(u8, bytes);
    defer al.free(bad);
    const at = std.mem.indexOfScalarPos(u8, bad, dht + 21, 0xe1).?;
    bad[at] = 0xf1;
    try testing.expectError(error.Malformed, decode(al, bad, .{}));
}

test "every prefix and thousands of mutations: an image or an error, never a crash" {
    const al = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(2350);
    const r = prng.random();
    const comps = [_]enc.Comp{ .{ .id = 1, .h = 2, .v = 2 }, .{ .id = 2 }, .{ .id = 3 } };
    var coefs: [3][]i16 = undefined;
    const base: enc.Options = .{ .width = 19, .height = 17, .comps = &comps, .qt = &.{@splat(3)}, .coefs = undefined };
    try randomCoefs(r, base, &coefs);
    defer for (coefs) |c| al.free(c);
    var o = base;
    o.coefs = &coefs;
    var p = o;
    p.scans = enc.simpleProgression(3);
    p.restart = 2;
    const seeds = [_][]const u8{
        try enc.encode(al, o),
        try enc.encode(al, p),
        @embedFile("testdata/jpeg/g420.jpg"),
    };
    defer for (seeds[0..2]) |s| al.free(s);
    for (seeds) |s| for (0..s.len) |n| {
        if (decode(al, s[0..n], .{})) |img| img.deinit(al) else |_| {}
    };
    var work: [8192]u8 = undefined;
    for (0..3000) |_| {
        const seed = seeds[r.uintLessThan(usize, seeds.len)];
        @memcpy(work[0..seed.len], seed);
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const at = r.uintLessThan(usize, seed.len);
            if (r.boolean()) {
                work[at] ^= @as(u8, 1) << r.int(u3);
            } else work[at] = r.int(u8);
        }
        if (decode(al, work[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(al) else |_| {}
    }
}

test "fuzz: any bytes decode or fail" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) anyerror!void {
            var in: [4096]u8 = undefined;
            const n = smith.slice(&in);
            if (decode(testing.allocator, in[0..n], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        }
    }.one, .{});
}

test "too many scans is an error, not hours of work" {
    const al = testing.allocator;
    var c: [64]i16 = @splat(0);
    const scans: [20]enc.Scan = @splat(.{ .comps = &.{0}, .ss = 0, .se = 0 });
    const bytes = try enc.encode(al, .{ .width = 8, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c}, .scans = &scans });
    defer al.free(bytes);
    try testing.expectError(error.Malformed, decode(al, bytes, .{ .max_scans = 10 }));
    (try decode(al, bytes, .{})).deinit(al);
}

test "out of memory anywhere is an error, nothing leaked or freed twice" {
    var c: [6 * 64]i16 = @splat(0);
    for (0..6) |b| c[b * 64] = @intCast(b * 100);
    c[1] = 5;
    var buf: [64]u8 = undefined;
    const bytes = try enc.encode(testing.allocator, .{ .width = 24, .height = 16, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c}, .prefix = enc.exif(&buf, 6, false), .scans = enc.simpleProgression(1) });
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(al: std.mem.Allocator, b: []const u8) !void {
            (try decode(al, b, .{})).deinit(al);
        }
    }.one, .{bytes});
}

test "a complete Huffman table (every code of a length used) is read, as libjpeg does" {
    var counts: [16]u8 = @splat(0);
    counts[0] = 2;
    const t = try Huffman.init(&counts, &.{ 7, 9 });
    var r: Reader = .{ .data = "\x40", .pos = 0 }; // 0, 1, then zeros
    try testing.expectEqual(7, try r.symbol(&t));
    try testing.expectEqual(9, try r.symbol(&t));
    try testing.expectEqual(7, try r.symbol(&t));
}

test "scans past the end of the data stop at once: many empty scans cost nothing" {
    // 4096×4096, one component: 262,144 blocks. 999 refinement scans
    // with no data at all.
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    const al = testing.allocator;
    try f.appendSlice(al, "\xff\xd8\xff\xdb\x00\x43\x00");
    try f.appendNTimes(al, 1, 64);
    try f.appendSlice(al, "\xff\xc2\x00\x0b\x08\x10\x00\x10\x00\x01\x01\x11\x00");
    // One-symbol tables: AC 0xE0 (an EOB run), DC 0.
    for ([_][2]u8{ .{ 0x10, 0xe0 }, .{ 0x00, 0x00 } }) |t| {
        try f.appendSlice(al, "\xff\xc4\x00\x14");
        try f.appendSlice(al, &.{ t[0], 1 });
        try f.appendNTimes(al, 0, 15);
        try f.append(al, t[1]);
    }
    try f.appendSlice(al, "\xff\xda\x00\x08\x01\x01\x00\x00\x00\x01");
    for (0..999) |_| try f.appendSlice(al, "\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x10");
    try f.appendSlice(al, "\xff\xd9");
    var visited: u64 = 0;
    (try decodeCounting(al, f.items, .{ .max_scans = 1000 }, &visited)).deinit(al);
    try testing.expect(visited <= 1000);
}

test "in a baseline file, a zero-size symbol other than ZRL ends just its block" {
    // Two blocks, each one AC value then EOB (0x00); the table's EOB
    // made 0x10 instead: libjpeg still reads it as this block's end.
    var c: [2 * 64]i16 = @splat(0);
    c[1] = 3;
    c[64 + 1] = 3;
    const al = testing.allocator;
    const bytes = try enc.encode(al, .{ .width = 16, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c} });
    defer al.free(bytes);
    const bad = try al.dupe(u8, bytes);
    defer al.free(bad);
    const dht = std.mem.lastIndexOf(u8, bad, "\xff\xc4").?;
    bad[std.mem.indexOfScalarPos(u8, bad, dht + 21, 0x00).?] = 0x10;
    try decodeEqual(bytes, bad);
}

test "review of #369: coefficients from padding past the data's end aren't kept" {
    // Eight blocks whose DC steps by ±1 (×64): every DC code is category
    // 1, so the padding's zero bits would read as a step of -1.
    var c: [8 * 64]i16 = @splat(0);
    for (0..8) |b| c[b * 64] = @intCast(b % 2);
    var qt: [64]u16 = @splat(1);
    qt[0] = 64;
    const bytes = try enc.encode(testing.allocator, .{ .width = 64, .height = 8, .comps = &.{.{ .id = 1 }}, .qt = &.{qt}, .coefs = &.{&c} });
    defer testing.allocator.free(bytes);
    const sos = std.mem.indexOf(u8, bytes, &.{ 0xff, 0xda }).?;
    const data = sos + 2 + std.mem.readInt(u16, bytes[sos + 2 ..][0..2], .big);
    const cut = try std.mem.concat(testing.allocator, u8, &.{ bytes[0 .. data + 1], &.{ 0xff, 0xd9 } });
    defer testing.allocator.free(cut);
    const img = try decode(testing.allocator, cut, .{});
    defer img.deinit(testing.allocator);
    for (0..8) |b| {
        const v = img.pixels[4 * 64 + b * 8 + 4] & 0xff;
        const want: u32 = if (b % 2 == 1) 136 else 128;
        try testing.expect(v == want or v == 128);
    }
}
