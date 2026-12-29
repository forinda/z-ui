// SPDX-License-Identifier: MIT

//! BMP decoding: Windows and OS/2 bitmaps to premultiplied pixels; and
//! the device-independent bitmaps (DIBs) inside ICO and CUR files.
//!
//! Spec: Microsoft's BITMAPINFOHEADER, BITMAPV4HEADER and BITMAPV5HEADER
//! (https://learn.microsoft.com/en-us/windows/win32/gdi/bitmap-header-types),
//! BITMAPCOREHEADER for OS/2 1.x; browsers' behavior where the spec says
//! nothing (alpha in 32-bit files, pixels RLE skips).
//!
//! A BMP is a 14-byte file header (`BM`, where the pixels start), a DIB
//! header (12 to 124 bytes: size, bits per pixel, compression, masks,
//! a color space), a palette for 1, 2, 4 and 8 bits per pixel, and rows
//! of pixels, bottom row first unless the height is negative, each
//! padded to 4 bytes. 16- and 32-bit pixels are split by bit masks
//! (5-5-5 and 8-8-8 by default); RLE8 and RLE4 compress palette indices
//! in runs, with jumps over pixels left transparent. A 32-bit file's
//! alpha counts unless every pixel's is 0 (Chromium's and Firefox's
//! rule). A version 5 header can embed an ICC profile, which `icc`
//! applies when it reads it.
//!
//! Untrusted input: every offset, size and mask is checked; a malformed
//! file is an error, never a crash; the size is capped before pixel
//! memory is taken. Rows the file is too short for stay transparent.
// ponytail: JPEG and PNG compression inside BMP, OS/2 Huffman and RLE24,
// 64-bit pixels are Unsupported; calibrated color spaces (V4's
// endpoints and gammas) are read as sRGB.

const std = @import("std");
const png = @import("png.zig");
const icc = @import("icc.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a BMP couldn't be decoded.
pub const Error = error{
    /// Not a BMP, or a broken one: a bad header, size, mask or palette.
    Malformed,
    /// Valid, but uses what this decoder doesn't (JPEG or PNG inside,
    /// OS/2 Huffman or RLE24, 64-bit pixels).
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
};

const compression = struct {
    const rgb = 0;
    const rle8 = 1;
    const rle4 = 2;
    const bitfields = 3;
    const alphabitfields = 6;
};

/// Decodes a BMP file. The caller frees the result with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (bytes.len < 18 or !std.mem.eql(u8, bytes[0..2], "BM")) return error.Malformed;
    const off = std.mem.readInt(u32, bytes[10..14], .little);
    return decodeAt(gpa, bytes[14..], if (off >= 14) off - 14 else null, opts, false);
}

/// Decodes a DIB alone, no file header before it: its header, masks
/// and palette, then its pixels (#72: what the Windows clipboard's
/// `CF_DIB` holds). The caller frees the result with `Image.deinit`.
pub fn decodeDib(gpa: std.mem.Allocator, dib: []const u8, opts: Options) Error!Image {
    return decodeAt(gpa, dib, null, opts, false);
}

/// Decodes the DIB inside an ICO or CUR entry: its height counts the
/// AND mask's rows too, and the mask (1 bit a pixel, set: transparent)
/// follows the pixels, used when they have no alpha.
pub fn decodeIcon(gpa: std.mem.Allocator, dib: []const u8, opts: Options) Error!Image {
    return decodeAt(gpa, dib, null, opts, true);
}

/// A DIB header, as read.
const Header = struct {
    size: u32,
    width: u32,
    height: u32,
    top_down: bool,
    bpp: u16,
    comp: u32,
    colors: u32,
    masks: [4]u32 = .{ 0, 0, 0, 0 },
    /// Where the palette starts (after the header and any masks).
    palette_at: usize,
    /// Palette entries are 3 bytes (OS/2 1.x), else 4.
    entry: usize,
};

fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn le16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn readHeader(dib: []const u8, icon: bool) Error!Header {
    if (dib.len < 12) return error.Malformed;
    const size = le32(dib, 0);
    if (size > dib.len) return error.Malformed;
    var h: Header = undefined;
    h.size = size;
    h.masks = .{ 0, 0, 0, 0 };
    var raw_h: i64 = undefined;
    switch (size) {
        12 => {
            h.width = le16(dib, 4);
            raw_h = le16(dib, 6);
            if (le16(dib, 8) != 1) return error.Malformed;
            h.bpp = le16(dib, 10);
            h.comp = compression.rgb;
            h.colors = 0;
            h.entry = 3;
        },
        16, 40, 52, 56, 64, 108, 124 => {
            const w = std.mem.readInt(i32, dib[4..8], .little);
            if (w <= 0) return error.Malformed;
            h.width = @intCast(w);
            raw_h = std.mem.readInt(i32, dib[8..12], .little);
            if (le16(dib, 12) != 1) return error.Malformed;
            h.bpp = le16(dib, 14);
            h.comp = if (size >= 20) le32(dib, 16) else compression.rgb;
            h.colors = if (size >= 36) le32(dib, 32) else 0;
            h.entry = 4;
            // OS/2 2.x's 3 and 4 are Huffman and RLE24, not bit fields.
            if ((size == 16 or size == 64) and h.comp >= 3) return error.Unsupported;
        },
        else => return error.Malformed,
    }
    if (raw_h == 0 or raw_h == std.math.minInt(i32) or h.width == 0) return error.Malformed;
    h.top_down = raw_h < 0;
    const abs_h: u32 = @intCast(@abs(raw_h));
    if (icon) {
        // The XOR image and the AND mask, one above the other.
        if (h.top_down or abs_h % 2 != 0) return error.Malformed;
        h.height = abs_h / 2;
    } else h.height = abs_h;
    h.palette_at = size;
    switch (h.comp) {
        compression.rgb => switch (h.bpp) {
            1, 2, 4, 8, 24 => {},
            16 => h.masks = .{ 0x7c00, 0x3e0, 0x1f, 0 },
            32 => h.masks = .{ 0xff0000, 0xff00, 0xff, 0xff000000 },
            64 => return error.Unsupported,
            else => return error.Malformed,
        },
        compression.rle8 => if (h.bpp != 8 or h.top_down) return error.Malformed,
        compression.rle4 => if (h.bpp != 4 or h.top_down) return error.Malformed,
        compression.bitfields, compression.alphabitfields => {
            if (h.bpp != 16 and h.bpp != 32) return error.Malformed;
            const n: usize = if (h.comp == compression.alphabitfields) 4 else 3;
            if (size >= 40 + 4 * n) {
                // Masks in the header (version 2 and later).
                for (0..n) |k| h.masks[k] = le32(dib, 40 + 4 * k);
            } else {
                // After a 40-byte header.
                if (dib.len < size + 4 * n) return error.Malformed;
                for (0..n) |k| h.masks[k] = le32(dib, size + 4 * k);
                h.palette_at += 4 * n;
            }
            if (size >= 56) h.masks[3] = le32(dib, 52);
            for (h.masks) |m| if (m != 0 and !contiguous(m)) return error.Malformed;
        },
        4, 5 => return error.Unsupported,
        else => return error.Malformed,
    }
    return h;
}

fn contiguous(m: u32) bool {
    const v = m >> @intCast(@ctz(m));
    return v & (v +% 1) == 0;
}

/// A mask's field of `px` scaled to 8 bits (fields wider than 8: their
/// top 8 bits).
fn field(px: u32, m: u32) u8 {
    if (m == 0) return 0;
    const shift: u5 = @intCast(@ctz(m));
    const width: u6 = @popCount(m);
    const v = (px & m) >> shift;
    if (width >= 8) return @intCast(v >> @intCast(width - 8));
    const max = (@as(u32, 1) << @intCast(width)) - 1;
    return @intCast((v * 255 + max / 2) / max);
}

fn decodeAt(gpa: std.mem.Allocator, dib: []const u8, pixels_at: ?usize, opts: Options, icon: bool) Error!Image {
    const h = try readHeader(dib, icon);
    if (@as(u64, h.width) * h.height > opts.max_pixels) return error.TooLarge;
    const w: usize = h.width;
    const ht: usize = h.height;

    // The palette: as many entries as it says (all a depth has when 0),
    // at most 256, as many as fit before the pixels.
    var palette: [256]u32 = undefined;
    var pal_len: usize = 0;
    if (h.bpp <= 8) {
        const most: usize = @as(usize, 1) << @intCast(h.bpp);
        const want: usize = if (h.colors == 0 or h.colors > most) most else h.colors;
        const end = @min(dib.len, pixels_at orelse dib.len);
        while (pal_len < want and h.palette_at + (pal_len + 1) * h.entry <= end) : (pal_len += 1) {
            const e = dib[h.palette_at + pal_len * h.entry ..];
            palette[pal_len] = 0xff000000 | @as(u32, e[2]) << 16 | @as(u32, e[1]) << 8 | e[0];
        }
        if (pal_len == 0) return error.Malformed;
    }
    // Deeper than 8 bits a color table is optional, `biClrUsed` entries
    // long: the pixels come after it (#72 review: a DIB with no file
    // header to say where they start).
    const extra: usize = if (h.bpp > 8) std.math.mul(usize, h.colors, h.entry) catch return error.Malformed else 0;
    const data_at = pixels_at orelse (std.math.add(usize, h.palette_at + (if (h.bpp <= 8) pal_len * h.entry else 0), extra) catch return error.Malformed);
    if (data_at > dib.len) return error.Malformed;
    const data = dib[data_at..];

    const out = try gpa.alloc(u32, w * ht);
    errdefer gpa.free(out);
    @memset(out, 0);
    const stride: usize = ((w * h.bpp + 31) / 32) * 4;
    var uses_alpha = false;
    switch (h.comp) {
        compression.rle8, compression.rle4 => rle(data, h.comp == compression.rle4, w, ht, palette[0..pal_len], out),
        else => {
            var rows: usize = 0;
            for (0..ht) |row| {
                const at = row * stride;
                if (at + stride > data.len) break;
                rows += 1;
                const src = data[at..][0..stride];
                const y = if (h.top_down) row else ht - 1 - row;
                const dst = out[y * w ..][0..w];
                switch (h.bpp) {
                    1, 2, 4, 8 => for (dst, 0..) |*p, x| {
                        const bit = x * h.bpp;
                        const shift: u3 = @intCast(8 - h.bpp - bit % 8);
                        const i = (src[bit / 8] >> shift) & ((@as(u16, 1) << @intCast(h.bpp)) - 1);
                        // Past the palette: black, as browsers draw it.
                        p.* = if (i < pal_len) palette[i] else 0xff000000;
                    },
                    24 => for (dst, 0..) |*p, x| {
                        p.* = 0xff000000 | @as(u32, src[3 * x + 2]) << 16 | @as(u32, src[3 * x + 1]) << 8 | src[3 * x];
                    },
                    16, 32 => for (dst, 0..) |*p, x| {
                        const px: u32 = if (h.bpp == 16) le16(src, 2 * x) else le32(src, 4 * x);
                        const a: u8 = if (h.masks[3] == 0) 255 else field(px, h.masks[3]);
                        if (h.masks[3] != 0 and a != 0) uses_alpha = true;
                        p.* = @as(u32, a) << 24 | @as(u32, field(px, h.masks[0])) << 16 | @as(u32, field(px, h.masks[1])) << 8 | field(px, h.masks[2]);
                    },
                    else => unreachable,
                }
            }
            // Alpha that is 0 everywhere is no alpha: in the rows there
            // are (those a short file lacks stay transparent).
            if (h.masks[3] != 0 and !uses_alpha) for (0..rows) |row| {
                const y = if (h.top_down) row else ht - 1 - row;
                for (out[y * w ..][0..w]) |*p| p.* |= 0xff000000;
            };
        },
    }
    if (icon and !uses_alpha) andMask(data, ht * stride, w, ht, out);
    if (!icon) applyProfile(dib, h, out);
    for (out) |*p| p.* = Bitmap.pack(.{ .r = @truncate(p.* >> 16), .g = @truncate(p.* >> 8), .b = @truncate(p.*), .a = @truncate(p.* >> 24) });
    return .{ .width = h.width, .height = h.height, .pixels = out };
}

/// An icon's AND mask, after the pixels: a set bit is transparent.
fn andMask(data: []const u8, at: usize, w: usize, ht: usize, out: []u32) void {
    const stride = ((w + 31) / 32) * 4;
    for (0..ht) |row| {
        const start = at + row * stride;
        if (start + stride > data.len) return;
        const y = ht - 1 - row;
        for (0..w) |x| {
            if (data[start + x / 8] >> @intCast(7 - x % 8) & 1 != 0) out[y * w + x] = 0;
        }
    }
}

/// A version 5 header's embedded profile (`PROFILE_EMBEDDED`, 'MBED'),
/// applied to the straight pixels when `icc` reads it.
fn applyProfile(dib: []const u8, h: Header, out: []u32) void {
    if (h.size < 124 or le32(dib, 56) != 0x4d424544) return;
    const at = le32(dib, 112);
    const len = le32(dib, 116);
    if (@as(u64, at) + len > dib.len or len > icc.max_profile) return;
    const p = icc.parse(dib[at..][0..len]) catch return;
    if (p.gray) return;
    const t = icc.Transform.init(p);
    if (!t.identity) t.mapPixels(out);
}

/// RLE8 or RLE4 (`four`) indices into `out`, bottom row first; pixels
/// it jumps over or never reaches stay transparent.
fn rle(data: []const u8, four: bool, w: usize, ht: usize, palette: []const u32, out: []u32) void {
    const put = struct {
        fn f(o: []u32, pal: []const u32, ww: usize, hh: usize, x: usize, y: usize, i: u8) void {
            if (x >= ww or y >= hh) return;
            o[(hh - 1 - y) * ww + x] = if (i < pal.len) pal[i] else 0xff000000;
        }
    }.f;
    var x: usize = 0;
    var y: usize = 0;
    var i: usize = 0;
    while (i + 1 < data.len and y < ht) {
        const n = data[i];
        const v = data[i + 1];
        i += 2;
        if (n > 0) {
            // A run: one index (RLE8) or two alternating (RLE4).
            for (0..n) |k| put(out, palette, w, ht, x + k, y, if (!four) v else if (k % 2 == 0) v >> 4 else v & 0xf);
            x += n;
            continue;
        }
        switch (v) {
            0 => {
                x = 0;
                y += 1;
            },
            1 => return,
            2 => {
                if (i + 1 >= data.len) return;
                x += data[i];
                y += data[i + 1];
                i += 2;
            },
            else => {
                // Absolute: `v` indices as they are, padded to 2 bytes.
                const bytes: usize = if (four) (@as(usize, v) + 1) / 2 else v;
                if (i + bytes > data.len) return;
                for (0..v) |k| {
                    const b = data[i + if (four) k / 2 else k];
                    put(out, palette, w, ht, x + k, y, if (!four) b else if (k % 2 == 0) b >> 4 else b & 0xf);
                }
                x += v;
                i += bytes + bytes % 2;
            },
        }
    }
}

const testing = std.testing;
const test_icc = @import("test_icc.zig");

/// Pixels as straight RGBA bytes, for comparing with a reference PNG.
fn straight(p: u32) [4]u8 {
    const a: u32 = p >> 24;
    const un = struct {
        fn f(c: u32, aa: u32) u8 {
            return if (aa == 0) 0 else @intCast(@min(255, (c * 255 + aa / 2) / aa));
        }
    }.f;
    return .{ un(p >> 16 & 0xff, a), un(p >> 8 & 0xff, a), un(p & 0xff, a), @intCast(a) };
}

fn expectLike(want: Image, got: Image, tolerance: u8) !void {
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    for (want.pixels, got.pixels) |a, b| {
        const sa = straight(a);
        const sb = straight(b);
        try testing.expectEqual(sa[3], sb[3]);
        if (sa[3] == 0) continue;
        // Premultiplied both ways: a translucent pixel's channels can
        // differ by the rounding of each.
        const tol: i16 = tolerance + @as(i16, if (sa[3] < 255) 2 else 0);
        for (0..3) |k| if (@abs(@as(i16, sa[k]) - sb[k]) > tol) {
            std.debug.print("want {any} got {any}\n", .{ sa, sb });
            return error.TestExpectedEqual;
        };
    }
}

/// Compares with ffmpeg's decode. `bits`: a 16-bit file's red, green
/// and blue field widths; ffmpeg shifts such fields up (4 bits: 3 is
/// 48), browsers and this decoder scale them (3 is 51), so each field is
/// taken back from ffmpeg's value and scaled. 0: within 1.
fn checkFile(comptime name: []const u8, bits: [3]u4) !void {
    const img = try decode(testing.allocator, @embedFile("testdata/bmp/" ++ name ++ ".bmp"), .{});
    defer img.deinit(testing.allocator);
    const ref = try png.decode(testing.allocator, @embedFile("testdata/bmp/" ++ name ++ ".png"), .{});
    defer ref.deinit(testing.allocator);
    if (bits[0] != 0) for (ref.pixels) |*p| {
        var c = straight(p.*);
        for (0..3) |k| {
            const n = bits[k];
            const max = (@as(u32, 1) << n) - 1;
            const v: u32 = c[k] >> @intCast(8 - @as(u8, n));
            c[k] = @intCast((v * 255 + max / 2) / max);
        }
        p.* = pix(c);
    };
    try expectLike(ref, img, if (bits[0] != 0) 0 else 1);
}

test "ffmpeg's BMPs, every depth it writes, as ffmpeg decodes them" {
    inline for (.{ "bgra", "bgr24", "pal8", "bgr8", "rgb4_byte", "gray", "monob" }) |name| try checkFile(name, .{ 0, 0, 0 });
    try checkFile("rgb565le", .{ 5, 6, 5 });
    try checkFile("rgb555le", .{ 5, 5, 5 });
    try checkFile("rgb444le", .{ 4, 4, 4 });
}

/// A BMP file of a DIB header `hdr` (its size first), the bytes after it
/// (masks, palette) and the pixel rows.
fn file(gpa: std.mem.Allocator, hdr: []const u8, extra: []const u8, rows: []const u8) ![]u8 {
    const off = 14 + hdr.len + extra.len;
    const out = try gpa.alloc(u8, off + rows.len);
    @memcpy(out[0..2], "BM");
    std.mem.writeInt(u32, out[2..6], @intCast(out.len), .little);
    @memset(out[6..10], 0);
    std.mem.writeInt(u32, out[10..14], @intCast(off), .little);
    @memcpy(out[14..][0..hdr.len], hdr);
    @memcpy(out[14 + hdr.len ..][0..extra.len], extra);
    @memcpy(out[off..], rows);
    return out;
}

/// A 40-byte (or longer, zero-filled) info header.
fn info(buf: []u8, size: u32, w: i32, h: i32, bpp: u16, comp: u32, colors: u32) []u8 {
    @memset(buf[0..size], 0);
    std.mem.writeInt(u32, buf[0..4], size, .little);
    std.mem.writeInt(i32, buf[4..8], w, .little);
    std.mem.writeInt(i32, buf[8..12], h, .little);
    std.mem.writeInt(u16, buf[12..14], 1, .little);
    std.mem.writeInt(u16, buf[14..16], bpp, .little);
    std.mem.writeInt(u32, buf[16..20], comp, .little);
    std.mem.writeInt(u32, buf[32..36], colors, .little);
    return buf[0..size];
}

fn pix(rgba: [4]u8) u32 {
    return Bitmap.pack(.{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] });
}

test "top-down rows, 4-bit and 2-bit palettes, an OS/2 core header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    // 24-bit, 2×2, top row first: red green / blue white.
    const top = try file(a, info(&hb, 40, 2, -2, 24, 0, 0), "", "\x00\x00\xff\x00\xff\x00\x00\x00" ++ "\xff\x00\x00\xff\xff\xff\x00\x00");
    const t = try decode(a, top, .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 255, 0, 255 }), pix(.{ 0, 0, 255, 255 }), pix(.{ 255, 255, 255, 255 }) }, t.pixels);
    // 4-bit: indices 1, 0, 2 over a 3-color palette; bottom row first.
    const pal4 = "\x00\x00\x00\x00" ++ "\x00\x00\xff\x00" ++ "\xff\x00\x00\x00";
    const four = try decode(a, try file(a, info(&hb, 40, 3, 2, 4, 0, 3), pal4, "\x22\x20\x00\x00" ++ "\x10\x20\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 0, 0, 255 }), pix(.{ 0, 0, 255, 255 }), pix(.{ 0, 0, 255, 255 }), pix(.{ 0, 0, 255, 255 }), pix(.{ 0, 0, 255, 255 }) }, four.pixels);
    // 2-bit, index 3 past a 2-color palette: black.
    const two = try decode(a, try file(a, info(&hb, 40, 2, 1, 2, 0, 2), pal4[0..8], "\x70\x00\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 0, 0, 255 }) }, two.pixels);
    // OS/2 1.x: a 12-byte header, 3-byte palette entries.
    var core: [12]u8 = undefined;
    std.mem.writeInt(u32, core[0..4], 12, .little);
    std.mem.writeInt(u16, core[4..6], 2, .little);
    std.mem.writeInt(u16, core[6..8], 1, .little);
    std.mem.writeInt(u16, core[8..10], 1, .little);
    std.mem.writeInt(u16, core[10..12], 1, .little);
    const os2 = try decode(a, try file(a, &core, "\x00\xff\x00" ++ "\xff\x00\x00", "\x40\x00\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 0, 255, 0, 255 }), pix(.{ 0, 0, 255, 255 }) }, os2.pixels);
    // Planes must be 1.
    std.mem.writeInt(u16, core[8..10], 2, .little);
    try testing.expectError(error.Malformed, decode(a, try file(a, &core, "\x00\xff\x00" ++ "\xff\x00\x00", "\x40\x00\x00\x00"), .{}));
}

test "RLE8 and RLE4: runs, absolute runs, jumps (left transparent), line and file ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    const pal = "\x00\x00\xff\x00" ++ "\x00\xff\x00\x00" ++ "\xff\x00\x00\x00";
    const R = pix(.{ 255, 0, 0, 255 });
    const G = pix(.{ 0, 255, 0, 255 });
    const B = pix(.{ 0, 0, 255, 255 });
    // 4×3, bottom row first: row 0 two red then absolute G B; row 1 a
    // jump of 1 right and 1 up (to row 2, x 1), then one blue; end.
    const rle8 = "\x02\x00" ++ "\x00\x03\x01\x02\x00\x00" ++ "\x00\x00" ++ "\x00\x02\x01\x01" ++ "\x01\x02" ++ "\x00\x01";
    const img = try decode(a, try file(a, info(&hb, 40, 4, 3, 8, 1, 3), pal, rle8), .{});
    try testing.expectEqualSlices(u32, &.{ 0, B, 0, 0, 0, 0, 0, 0, R, R, G, B }, img.pixels);
    // RLE4: a run of 3 alternating 1, 2; absolute 0 2 1.
    const rle4 = "\x03\x12" ++ "\x00\x00" ++ "\x00\x03\x02\x10\x00\x00" ++ "\x00\x01";
    const img4 = try decode(a, try file(a, info(&hb, 40, 3, 2, 4, 2, 3), pal, rle4), .{});
    try testing.expectEqualSlices(u32, &.{ R, B, G, G, B, G }, img4.pixels);
    // Top-down RLE isn't allowed.
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 3, -2, 4, 2, 3), pal, rle4), .{}));
}

test "bit fields: after a 40-byte header, in a V5 header with alpha; alpha 0 everywhere is opaque" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    // 16-bit 5-6-5 masks after the header: pure green and white.
    var masks: [12]u8 = undefined;
    for ([_]u32{ 0xf800, 0x7e0, 0x1f }, 0..) |m, k| std.mem.writeInt(u32, masks[4 * k ..][0..4], m, .little);
    const g = try decode(a, try file(a, info(&hb, 40, 2, 1, 16, 3, 0), &masks, "\xe0\x07\xff\xff"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 0, 255, 0, 255 }), pix(.{ 255, 255, 255, 255 }) }, g.pixels);
    // V5, 32-bit, alpha in the top byte: half and none.
    const v5 = info(&hb, 124, 2, 1, 32, 3, 0);
    for ([_]u32{ 0xff0000, 0xff00, 0xff, 0xff000000 }, 0..) |m, k| std.mem.writeInt(u32, v5[40 + 4 * k ..][0..4], m, .little);
    const half = try decode(a, try file(a, v5, "", "\x00\x00\xff\x80\x00\xff\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 128 }), 0 }, half.pixels);
    const none = try decode(a, try file(a, v5, "", "\x00\x00\xff\x00\x00\xff\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 255, 0, 255 }) }, none.pixels);
    // A mask with a hole in it is malformed.
    std.mem.writeInt(u32, v5[40..44], 0xff00ff, .little);
    try testing.expectError(error.Malformed, decode(a, try file(a, v5, "", "\x00\x00\xff\x00\x00\xff\x00\x00"), .{}));
}

test "#72: a DIB without its file header (the Windows clipboard's CF_DIB) decodes as its file does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    var masks: [12]u8 = undefined;
    for ([_]u32{ 0xf800, 0x7e0, 0x1f }, 0..) |m, k| std.mem.writeInt(u32, masks[4 * k ..][0..4], m, .little);
    const head = info(&hb, 40, 2, 1, 16, 3, 0);
    const dib = try std.mem.concat(a, u8, &.{ head, &masks, "\xe0\x07\xff\xff" });
    const g = try decodeDib(a, dib, .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 0, 255, 0, 255 }), pix(.{ 255, 255, 255, 255 }) }, g.pixels);
    // 32 bits with no alpha anywhere, as screenshots come: opaque.
    const rgb = try std.mem.concat(a, u8, &.{ info(&hb, 40, 2, 1, 32, 0, 0), "\x00\x00\xff\x00\x00\xff\x00\x00" });
    const r = try decodeDib(a, rgb, .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 255, 0, 255 }) }, r.pixels);
    try testing.expectError(error.Malformed, decodeDib(a, rgb[0..10], .{}));
    // #72 review: a 24-bit DIB with a color table it doesn't need (two
    // entries, `biClrUsed`): its pixels after it.
    const table = try std.mem.concat(a, u8, &.{ info(&hb, 40, 2, 1, 24, 0, 2), "\x11\x22\x33\x00\x44\x55\x66\x00", "\x00\x00\xff\x00\xff\x00\x00\x00" });
    const tb = try decodeDib(a, table, .{});
    try testing.expectEqualSlices(u32, &.{ pix(.{ 255, 0, 0, 255 }), pix(.{ 0, 255, 0, 255 }) }, tb.pixels);
}

test "a V5 header's embedded ICC profile is applied" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const v5 = info(&hb, 124, 1, 1, 24, 0, 0);
    std.mem.writeInt(u32, v5[56..60], 0x4d424544, .little);
    // The profile after the pixels, its offset from the header's start.
    std.mem.writeInt(u32, v5[112..116], 124 + 4, .little);
    std.mem.writeInt(u32, v5[116..120], @intCast(prof.len), .little);
    const rows = try std.mem.concat(a, u8, &.{ "\x1e\x64\xc8\x00", prof });
    const img = try decode(a, try file(a, v5, "", rows), .{});
    // Adobe RGB (200, 100, 30): lcms's (227, 100, 13).
    const s = straight(img.pixels[0]);
    for ([3]u8{ 227, 100, 13 }, s[0..3]) |w, got| try testing.expect(@abs(@as(i16, w) - got) <= 1);
}

test "unsupported and malformed headers, size caps, short files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    try testing.expectError(error.Unsupported, decode(a, try file(a, info(&hb, 40, 1, 1, 24, 4, 0), "", "x"), .{}));
    try testing.expectError(error.Unsupported, decode(a, try file(a, info(&hb, 40, 1, 1, 64, 0, 0), "", "x"), .{}));
    try testing.expectError(error.Unsupported, decode(a, try file(a, info(&hb, 64, 1, 1, 24, 3, 0), "", "x"), .{}));
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 1, 1, 7, 0, 0), "", "x"), .{}));
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 0, 1, 24, 0, 0), "", "x"), .{}));
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 1, std.math.minInt(i32), 24, 0, 0), "", "x"), .{}));
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 41, 1, 1, 24, 0, 0), "", "x"), .{}));
    try testing.expectError(error.Malformed, decode(a, "BMxxxx", .{}));
    try testing.expectError(error.TooLarge, decode(a, try file(a, info(&hb, 40, 100000, 100000, 24, 0, 0), "", ""), .{}));
    // Rows the file stops before stay transparent.
    const short = try decode(a, try file(a, info(&hb, 40, 1, 2, 24, 0, 0), "", "\xff\x00\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ 0, pix(.{ 0, 0, 255, 255 }) }, short.pixels);
}

test "truncated and byte-flipped files never crash" {
    const seeds = [_][]const u8{ @embedFile("testdata/bmp/rgb565le.bmp"), @embedFile("testdata/bmp/pal8.bmp"), @embedFile("testdata/bmp/monob.bmp") };
    var buf: [2048]u8 = undefined;
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            if (decode(testing.allocator, seed[0..n], .{})) |img| img.deinit(testing.allocator) else |_| {}
        }
        for (0..@min(seed.len, 140)) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..seed.len], seed);
            buf[i] ^= x;
            if (decode(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        };
    }
}

test "headers: the signature, a size past the bytes, zero height, a 16-byte header, masks in a 52-byte header, alpha in a 56-byte one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    const ok = try file(a, info(&hb, 40, 1, 1, 24, 0, 0), "", "\x00\x00\xff\x00");
    ok[0] = 'X';
    try testing.expectError(error.Malformed, decode(a, ok, .{}));
    // A 40-byte header in 30 bytes.
    const short = try file(a, info(&hb, 40, 1, 1, 24, 0, 0), "", "");
    try testing.expectError(error.Malformed, decode(a, short[0 .. 14 + 30], .{}));
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 1, 0, 24, 0, 0), "", "x"), .{}));
    // 16 bytes (OS/2 2.x): no compression field; what follows is pixels.
    const os2 = info(&hb, 16, 1, 1, 24, 0, 0);
    const blue = try decode(a, try file(a, os2, "", "\xff\x01\x00\x00"), .{});
    try testing.expectEqual(pix(.{ 0, 1, 255, 255 }), blue.pixels[0]);
    // 52 bytes: three masks inside the header (5-6-5 green).
    const v2 = info(&hb, 52, 1, 1, 16, 3, 0);
    for ([_]u32{ 0xf800, 0x7e0, 0x1f }, 0..) |m, k| std.mem.writeInt(u32, v2[40 + 4 * k ..][0..4], m, .little);
    try testing.expectEqual(pix(.{ 0, 255, 0, 255 }), (try decode(a, try file(a, v2, "", "\xe0\x07\x00\x00"), .{})).pixels[0]);
    // 56 bytes: an alpha mask too.
    const v3 = info(&hb, 56, 1, 1, 32, 3, 0);
    for ([_]u32{ 0xff0000, 0xff00, 0xff, 0xff000000 }, 0..) |m, k| std.mem.writeInt(u32, v3[40 + 4 * k ..][0..4], m, .little);
    try testing.expectEqual(pix(.{ 255, 0, 0, 128 }), (try decode(a, try file(a, v3, "", "\x00\x00\xff\x80"), .{})).pixels[0]);
    // Bit fields are for 16 and 32 bits only.
    var masks: [12]u8 = @splat(0);
    std.mem.writeInt(u32, masks[0..4], 0xff0000, .little);
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 1, 1, 24, 3, 0), &masks, "\x00\x00\x00\x00"), .{}));
}

test "palettes: none at all, and a count past the depth's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 1, 1, 8, 0, 0), "", "\x00\x00\x00\x00"), .{}));
    // An icon's 1-bit palette says 5 colors: only 2 are read, the pixels
    // right after them.
    const hdr = info(&hb, 40, 1, 2, 1, 0, 5);
    const dib = try std.mem.concat(a, u8, &.{ hdr, "\x00\x00\x00\x00\xff\xff\xff\x00", "\x80\x00\x00\x00", "\x00\x00\x00\x00" });
    try testing.expectEqual(pix(.{ 255, 255, 255, 255 }), (try decodeIcon(a, dib, .{})).pixels[0]);
}

test "icons: top-down refused, masks after the header before the pixels, the AND mask unused when there's alpha" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    var masks: [16]u8 = undefined;
    for ([_]u32{ 0xff0000, 0xff00, 0xff, 0xff000000 }, 0..) |m, k| std.mem.writeInt(u32, masks[4 * k ..][0..4], m, .little);
    // One pixel, half transparent; its AND bit set.
    const set_and = "\x80\x00\x00\x00";
    const dib = try std.mem.concat(a, u8, &.{ info(&hb, 40, 1, 2, 32, 6, 0), &masks, "\x33\x22\x11\x80", set_and });
    try testing.expectEqual(pix(.{ 0x11, 0x22, 0x33, 0x80 }), (try decodeIcon(a, dib, .{})).pixels[0]);
    const down = try std.mem.concat(a, u8, &.{ info(&hb, 40, 1, -2, 32, 6, 0), &masks, "\x33\x22\x11\x80", set_and });
    try testing.expectError(error.Malformed, decodeIcon(a, down, .{}));
}

test "embedded profiles: only when the header says so, and only inside the header's bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    var pbuf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&pbuf);
    const rows = try std.mem.concat(a, u8, &.{ "\x1e\x64\xc8\x00", prof });
    const plain = pix(.{ 200, 100, 30, 255 });
    // Linked ('LINK'), not embedded: not applied.
    const v5 = info(&hb, 124, 1, 1, 24, 0, 0);
    std.mem.writeInt(u32, v5[56..60], 0x4c494e4b, .little);
    std.mem.writeInt(u32, v5[112..116], 124 + 4, .little);
    std.mem.writeInt(u32, v5[116..120], @intCast(prof.len), .little);
    try testing.expectEqual(plain, (try decode(a, try file(a, v5, "", rows), .{})).pixels[0]);
    // Embedded, but past the file's end: not applied.
    std.mem.writeInt(u32, v5[56..60], 0x4d424544, .little);
    std.mem.writeInt(u32, v5[112..116], 1 << 20, .little);
    try testing.expectEqual(plain, (try decode(a, try file(a, v5, "", rows), .{})).pixels[0]);
}

test "an RLE4 absolute run of 255 pixels, the longest, decodes without overflow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    const pal = "\x00\x00\xff\x00" ++ "\x00\xff\x00\x00";
    const R = pix(.{ 255, 0, 0, 255 });
    const G = pix(.{ 0, 255, 0, 255 });
    // 255 indices in 128 bytes (0 1 0 1 ... 0), already even: no pad.
    const run = try a.alloc(u8, 132);
    @memset(run, 0x01);
    @memcpy(run[0..2], "\x00\xff");
    @memcpy(run[130..], "\x00\x01");
    const img = try decode(a, try file(a, info(&hb, 40, 255, 1, 4, 2, 2), pal, run), .{});
    for (img.pixels, 0..) |p, x| try testing.expectEqual(if (x % 2 == 0) R else G, p);
}

test "a 32-bit file cut short: the rows it lacks stay transparent though its alpha is all 0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    // 1×2, bottom up, one row given: blue with alpha 0.
    const img = try decode(a, try file(a, info(&hb, 40, 1, 2, 32, 0, 0), "", "\xff\x00\x00\x00"), .{});
    try testing.expectEqualSlices(u32, &.{ 0, pix(.{ 0, 0, 255, 255 }) }, img.pixels);
}

test "RLE: past the palette, a jump across and up, an odd RLE4 absolute run, the end of the bitmap, top-down RLE8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hb: [124]u8 = undefined;
    const pal = "\x00\x00\xff\x00" ++ "\x00\xff\x00\x00" ++ "\xff\x00\x00\x00";
    const R = pix(.{ 255, 0, 0, 255 });
    const G = pix(.{ 0, 255, 0, 255 });
    const B = pix(.{ 0, 0, 255, 255 });
    const K = pix(.{ 0, 0, 0, 255 });
    // 3×3: index 9 (black), a jump 1 right and 2 up, one red; end; then
    // a run the end leaves out.
    const rle8 = "\x01\x09" ++ "\x00\x02\x01\x02" ++ "\x01\x00" ++ "\x00\x01" ++ "\x03\x01";
    const img = try decode(a, try file(a, info(&hb, 40, 3, 3, 8, 1, 3), pal, rle8), .{});
    try testing.expectEqualSlices(u32, &.{ 0, 0, R, 0, 0, 0, K, 0, 0 }, img.pixels);
    try testing.expectError(error.Malformed, decode(a, try file(a, info(&hb, 40, 3, -3, 8, 1, 3), pal, rle8), .{}));
    // RLE4, 5 wide: absolute 0 1 2 0 0 (3 bytes, padded to 4: the pad
    // byte would read as an end), then a run.
    const rle4 = "\x00\x05\x01\x20\x00\x01" ++ "\x00\x00" ++ "\x05\x22" ++ "\x00\x01";
    const img4 = try decode(a, try file(a, info(&hb, 40, 5, 2, 4, 2, 3), pal, rle4), .{});
    try testing.expectEqualSlices(u32, &.{ B, B, B, B, B, R, G, B, R, R }, img4.pixels);
    // The end of the bitmap: what follows isn't drawn.
    const ended = try decode(a, try file(a, info(&hb, 40, 2, 1, 8, 1, 3), pal, "\x01\x00" ++ "\x00\x01" ++ "\x01\x01"), .{});
    try testing.expectEqualSlices(u32, &.{ R, 0 }, ended.pixels);
}
