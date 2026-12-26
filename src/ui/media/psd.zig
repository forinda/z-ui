// SPDX-License-Identifier: MIT

//! PSD decoding (#968): Adobe Photoshop's .psd and .psb, the merged
//! image (the composite Photoshop keeps beside the layers), to
//! premultiplied pixels. Layers aren't read.
//!
//! Spec: Adobe Photoshop File Formats Specification
//! (https://www.adobe.com/devnet-apps/photoshop/fileformatashtml/):
//! a 26-byte header (`8BPS`, version 1 for PSD or 2 for PSB, channels,
//! height, width, depth, colour mode), the colour mode data (an indexed
//! image's 768-byte palette), the image resources (`8BIM` blocks: 1039
//! an ICC profile, 1057 the version info whose `hasRealMergedData` byte
//! is 0 when the file was saved without "Maximize Compatibility"), the
//! layer and mask information (skipped by its length; a negative layer
//! count says the merged image's first extra channel is its
//! transparency), then the image data: planar, each channel's rows raw
//! or PackBits (each row's length in a table first: 2 bytes a row, 4 in
//! a PSB). Lengths in a PSB's layer section are 8 bytes.
//!
//! Colour modes: bitmap (1 bit, 1 is black), grayscale, indexed, RGB and
//! CMYK (stored inverted: 255 no ink; to RGB naively, as Pillow) at 8 and
//! 16 bits; grayscale and RGB at 32 (floats in linear light, tone-mapped
//! by `tonemap.zig`). A merged image with transparency is stored
//! composited over white (Photoshop's, as ImageMagick reads it): the
//! white is taken back out. An ICC profile through `icc` for grayscale
//! and RGB at 8 and 16 bits.
//!
//! Untrusted input: every section's length checked against the file,
//! the size capped before memory is taken, a row's PackBits held to the
//! row; a file cut short keeps the rows every channel gave, the rest
//! transparent.
//!
//! ponytail: ZIP compression, Lab, multichannel and duotone modes, and a
//! 32-bit CMYK `Unsupported`; an indexed image's transparency index
//! (resource 1047) not read; an alpha channel without a negative layer
//! count taken as a spot or mask channel and left out.

const std = @import("std");
const png = @import("png.zig");
const icc = @import("icc.zig");
const tonemap = @import("tonemap.zig");

/// Why a PSD couldn't be decoded.
pub const Error = error{
    /// Not a PSD, or one whose sections don't hold together.
    Malformed,
    /// A mode, depth or compression not read (see the file's notes).
    Unsupported,
    /// Saved without "Maximize Compatibility": no merged image to show.
    NoComposite,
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

/// Whether `bytes` start as a PSD or PSB: `8BPS` and version 1 or 2.
pub fn isPsd(bytes: []const u8) bool {
    return bytes.len >= 6 and std.mem.eql(u8, bytes[0..4], "8BPS") and bytes[4] == 0 and (bytes[5] == 1 or bytes[5] == 2);
}

const Mode = enum(u16) { bitmap = 0, gray = 1, indexed = 2, rgb = 3, cmyk = 4, _ };

/// Reads big-endian numbers within the bytes.
const Reader = struct {
    b: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.b.len - r.at) return error.Malformed;
        defer r.at += n;
        return r.b[r.at..][0..n];
    }
    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
    /// A section's length, 4 bytes (8 in a PSB's layer section).
    fn len(r: *Reader, wide: bool) Error!usize {
        const v: u64 = if (wide) try r.int(u64) else try r.int(u32);
        if (v > r.b.len - r.at) return error.Malformed;
        return @intCast(v);
    }
};

/// The layer count of 16 and 32 bits' layer info, kept in a tagged block
/// (`Lr16`, `Lr32`, or `Layr`) after the empty layer info and the global
/// layer mask; null when there's none or it doesn't read.
fn taggedLayerCount(lm: *Reader, info: usize, psb: bool) ?i16 {
    _ = lm.take(info) catch return null;
    _ = lm.take(lm.len(false) catch return null) catch return null; // the global layer mask
    while (lm.b.len - lm.at >= 12) {
        const sig = lm.take(4) catch return null;
        if (!std.mem.eql(u8, sig, "8BIM") and !std.mem.eql(u8, sig, "8B64")) return null;
        const key = lm.take(4) catch return null;
        const layers = std.mem.eql(u8, key, "Lr16") or std.mem.eql(u8, key, "Lr32") or std.mem.eql(u8, key, "Layr");
        // PSB's keys with 8-byte lengths (Adobe's file formats spec).
        var wide = false;
        if (psb) for ([_]*const [4]u8{ "LMsk", "Lr16", "Lr32", "Layr", "Mt16", "Mt32", "Mtrn", "Alph", "FMsk", "lnk2", "FEid", "FXid", "PxSD" }) |k| {
            if (std.mem.eql(u8, key, k)) wide = true;
        };
        const data = lm.take(lm.len(wide) catch return null) catch return null;
        if (layers) return if (data.len >= 2) std.mem.readInt(i16, data[0..2], .big) else null;
    }
    return null;
}

/// Decodes a PSD's merged image.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!isPsd(bytes) or bytes.len < 26) return error.Malformed;
    var r: Reader = .{ .b = bytes, .at = 6 };
    const psb = bytes[5] == 2;
    if (!std.mem.allEqual(u8, try r.take(6), 0)) return error.Malformed;
    const channels = try r.int(u16);
    const height = try r.int(u32);
    const width = try r.int(u32);
    const depth = try r.int(u16);
    const mode: Mode = @fromBackingInt(@intCast(try r.int(u16)));
    const max_side: u32 = if (psb) 300000 else 30000;
    if (channels == 0 or channels > 56 or width == 0 or height == 0 or width > max_side or height > max_side) return error.Malformed;
    const colours: u16 = switch (mode) {
        .bitmap, .gray, .indexed => 1,
        .rgb => 3,
        .cmyk => 4,
        _ => return error.Unsupported,
    };
    switch (depth) {
        1 => if (mode != .bitmap) return error.Malformed,
        8 => if (mode == .bitmap) return error.Malformed,
        16 => if (mode == .bitmap or mode == .indexed) return error.Malformed,
        32 => if (mode != .gray and mode != .rgb) return error.Unsupported,
        else => return error.Malformed,
    }
    if (channels < colours) return error.Malformed;
    const count = @as(u64, width) * height;
    if (count > opts.max_pixels) return error.TooLarge;

    // The colour mode data.
    const mode_data = try r.take(try r.len(false));
    if (mode == .indexed and mode_data.len < 768) return error.Malformed;
    // The image resources.
    var profile: ?[]const u8 = null;
    {
        var res: Reader = .{ .b = try r.take(try r.len(false)) };
        while (res.b.len - res.at >= 12) {
            _ = try res.take(4); // 8BIM and the others
            const id = try res.int(u16);
            const name = try res.int(u8);
            _ = try res.take(name + @as(usize, @intFromBool(name % 2 == 0)));
            const data = try res.take(try res.len(false));
            if (data.len % 2 == 1 and res.at < res.b.len) res.at += 1;
            if (id == 1039) profile = data;
            if (id == 1057 and data.len >= 5 and data[4] == 0) return error.NoComposite;
        }
    }
    // The layer and mask information: only whether the merged image has
    // transparency.
    var alpha = false;
    {
        var lm: Reader = .{ .b = try r.take(try r.len(psb)) };
        if (lm.b.len >= @as(usize, if (psb) 10 else 6)) {
            const info = try lm.len(psb);
            const n: ?i16 = if (info >= 2) try lm.int(i16) else taggedLayerCount(&lm, info, psb);
            if (n) |c| alpha = c < 0 and channels > colours and depth >= 8;
        }
    }
    // The image data.
    const compression = try r.int(u16);
    const row_bytes = (@as(usize, width) * depth + 7) / 8;
    const planes: usize = colours + @intFromBool(alpha);
    const offsets = try gpa.alloc(usize, planes * height);
    defer gpa.free(offsets);
    var lengths: ?[]const u8 = null;
    switch (compression) {
        0 => for (0..planes) |c| for (0..height) |y| {
            offsets[c * height + y] = r.at + (c * height + y) * row_bytes;
        },
        1 => {
            const entry: usize = if (psb) 4 else 2;
            // Every channel's lengths (extra channels' too) come first.
            const table_len = std.math.mul(usize, @as(usize, channels) * height, entry) catch return error.Malformed;
            // A table cut short finds no row: nothing decoded, all transparent.
            const table = r.take(table_len) catch "";
            lengths = table;
            var at = r.at;
            for (0..planes) |c| for (0..height) |y| {
                const k = c * height + y;
                offsets[k] = at;
                if ((k + 1) * entry > table.len) {
                    // Past the table: unknown, so missing.
                    offsets[k] = bytes.len;
                    continue;
                }
                at +|= if (psb) std.mem.readInt(u32, table[k * 4 ..][0..4], .big) else std.mem.readInt(u16, table[k * 2 ..][0..2], .big);
            };
        },
        2, 3 => return error.Unsupported,
        else => return error.Malformed,
    }

    const pixels = try gpa.alloc(u32, @intCast(count));
    errdefer gpa.free(pixels);
    @memset(pixels, 0);
    const rows = try gpa.alloc(u8, planes * row_bytes);
    defer gpa.free(rows);

    var xf: ?icc.Transform = null;
    if (profile) |p| if ((mode == .rgb or mode == .gray) and depth != 32) {
        if (icc.parse(p)) |prof| {
            if (prof.gray == (mode == .gray)) {
                const t = icc.Transform.init(prof);
                if (!t.identity) xf = t;
            }
        } else |_| {}
    };

    var done: usize = 0; // rows every plane gave
    rows: for (0..height) |y| {
        for (0..planes) |c| {
            const dst = rows[c * row_bytes ..][0..row_bytes];
            const at = offsets[c * height + y];
            if (lengths) |t| {
                const entry: usize = if (psb) 4 else 2;
                const k = c * height + y;
                if ((k + 1) * entry > t.len) break :rows;
                const n: usize = if (psb) std.mem.readInt(u32, t[k * 4 ..][0..4], .big) else std.mem.readInt(u16, t[k * 2 ..][0..2], .big);
                if (at > bytes.len or n > bytes.len - at) break :rows;
                try packbits(bytes[at..][0..n], dst);
            } else {
                if (at > bytes.len or row_bytes > bytes.len - at) break :rows;
                @memcpy(dst, bytes[at..][0..row_bytes]);
            }
        }
        const out = pixels[y * width ..][0..width];
        for (out, 0..) |*o, x| o.* = pixel(mode, depth, rows, row_bytes, x, alpha, mode_data);
        done = y + 1;
    }
    if (depth != 32) {
        if (xf) |t| t.mapPixels(pixels[0 .. done * width]);
        for (pixels[0 .. done * width]) |*p| p.* = premultiply(p.*);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// One row's PackBits into `dst`, which it must fill exactly: a count n
/// under 128 is n + 1 bytes as they are, over 128 the next byte 257 − n
/// times, 128 nothing.
fn packbits(src: []const u8, dst: []u8) Error!void {
    var i: usize = 0;
    var o: usize = 0;
    while (o < dst.len) {
        if (i >= src.len) return error.Malformed;
        const n = src[i];
        i += 1;
        if (n < 128) {
            const k = @as(usize, n) + 1;
            if (k > src.len - i or k > dst.len - o) return error.Malformed;
            @memcpy(dst[o..][0..k], src[i..][0..k]);
            i += k;
            o += k;
        } else if (n > 128) {
            const k = 257 - @as(usize, n);
            if (i >= src.len or k > dst.len - o) return error.Malformed;
            @memset(dst[o..][0..k], src[i]);
            i += 1;
            o += k;
        }
    }
}

/// A sample of plane `c` at `x`, 8 bits (16 rounded down to 8).
fn sample8(rows: []const u8, row_bytes: usize, depth: u16, c: usize, x: usize) u8 {
    const row = rows[c * row_bytes ..];
    return switch (depth) {
        8 => row[x],
        16 => @intCast((@as(u32, std.mem.readInt(u16, row[2 * x ..][0..2], .big)) * 255 + 32767) / 65535),
        else => unreachable,
    };
}

fn sampleF(rows: []const u8, row_bytes: usize, c: usize, x: usize) f32 {
    return @bitCast(std.mem.readInt(u32, rows[c * row_bytes + 4 * x ..][0..4], .big));
}

/// A pixel as straight 0xAARRGGBB (premultiplied for 32 bits).
fn pixel(mode: Mode, depth: u16, rows: []const u8, rb: usize, x: usize, alpha: bool, palette: []const u8) u32 {
    if (depth == 32) {
        const n: usize = if (mode == .gray) 1 else 3;
        var c: [3]f32 = undefined;
        for (0..3) |k| c[k] = sampleF(rows, rb, if (n == 1) 0 else k, x);
        var a: f32 = 1;
        if (alpha) {
            a = std.math.clamp(sampleF(rows, rb, n, x), 0, 1);
            if (!(a > 0)) return 0;
            for (&c) |*v| v.* = (v.* - (1 - a)) / a; // the white taken out
        }
        return tonemap.pixel(c[0], c[1], c[2], a);
    }
    var rgb: [3]u8 = undefined;
    switch (mode) {
        .bitmap => {
            const set = rows[x / 8] & (@as(u8, 0x80) >> @intCast(x % 8)) != 0;
            rgb = if (set) .{ 0, 0, 0 } else .{ 255, 255, 255 };
        },
        .gray => rgb = @splat(sample8(rows, rb, depth, 0, x)),
        .indexed => {
            const i = rows[x];
            rgb = .{ palette[i], palette[256 + @as(usize, i)], palette[512 + @as(usize, i)] };
        },
        .rgb => for (&rgb, 0..) |*v, k| {
            v.* = sample8(rows, rb, depth, k, x);
        },
        .cmyk => {
            const nk: u32 = sample8(rows, rb, depth, 3, x);
            for (&rgb, 0..) |*v, k| {
                const ink = 255 - @as(u32, sample8(rows, rb, depth, k, x));
                v.* = @intCast(nk - mulDiv255(ink, nk));
            }
        },
        _ => unreachable,
    }
    var a: u32 = 255;
    if (alpha) {
        a = sample8(rows, rb, depth, if (mode == .cmyk) 4 else if (mode == .rgb) 3 else 1, x);
        if (a == 0) return 0;
        // Composited over white: c = s·a + 255·(1 − a); straight s from
        // c, in its premultiplied form c − (255 − a), held within a.
        for (&rgb) |*v| {
            const pm = @min(@as(u32, v.*) -| (255 - a), a);
            v.* = @intCast((pm * 255 + a / 2) / a);
        }
    }
    return a << 24 | @as(u32, rgb[0]) << 16 | @as(u32, rgb[1]) << 8 | rgb[2];
}

/// a·b/255 rounded, without a division (Pillow's MULDIV255).
fn mulDiv255(a: u32, b: u32) u32 {
    const t = a * b + 128;
    return ((t >> 8) + t) >> 8;
}

fn premultiply(p: u32) u32 {
    const a = p >> 24;
    if (a == 255) return p;
    const m = struct {
        fn of(c: u32, al: u32) u32 {
            return ((c & 0xff) * al + 127) / 255;
        }
    }.of;
    return a << 24 | m(p >> 16, a) << 16 | m(p >> 8, a) << 8 | m(p, a);
}

// --- Tests --------------------------------------------------------------

const testing = std.testing;

fn fixture(comptime name: []const u8) []const u8 {
    return @embedFile("testdata/psd/" ++ name ++ ".psd");
}

fn expectReference(comptime name: []const u8, tolerance: u8) !void {
    const want = @embedFile("testdata/psd/" ++ name ++ ".rgba");
    const img = try decode(testing.allocator, fixture(name), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(want.len / 4, img.pixels.len);
    for (img.pixels, 0..) |p, i| {
        const w = want[4 * i ..][0..4];
        const exp = premultiply(@as(u32, w[3]) << 24 | @as(u32, w[0]) << 16 | @as(u32, w[1]) << 8 | w[2]);
        for (0..4) |k| {
            const a: u8 = @truncate(exp >> @intCast(8 * k));
            const b: u8 = @truncate(p >> @intCast(8 * k));
            if (@max(a, b) - @min(a, b) > tolerance) {
                std.debug.print("{s}: pixel {d} want {x} got {x}\n", .{ name, i, exp, p });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "psd (#968): raw and PackBits RGB, grayscale, indexed and CMYK read as Pillow reads them; bitmap and 16 bits as ffmpeg" {
    try expectReference("rgb_raw", 0);
    try expectReference("rgb_rle", 0);
    try expectReference("gray", 0);
    try expectReference("indexed", 0);
    try expectReference("cmyk", 0);
    try expectReference("bitmap", 0);
    // ffmpeg's 16 to 8 bits rounds otherwise.
    try expectReference("gray16", 1);
    try expectReference("rgb16", 1);
}

test "psd (#968): a PSB with layers is its merged image; a merged image with transparency has the white taken out" {
    const gpa = testing.allocator;
    const a = try decode(gpa, fixture("psb"), .{});
    defer a.deinit(gpa);
    const b = try decode(gpa, fixture("rgb_rle"), .{});
    defer b.deinit(gpa);
    try testing.expectEqualSlices(u32, b.pixels, a.pixels);
    // Pillow keeps the stored (matted) colours, straight: unmatte them.
    const want = @embedFile("testdata/psd/rgba.rgba");
    const img = try decode(gpa, fixture("rgba"), .{});
    defer img.deinit(gpa);
    for (img.pixels, 0..) |p, i| {
        const w = want[4 * i ..][0..4];
        const al: u32 = w[3];
        var exp: u32 = al << 24;
        for (0..3) |k| {
            const pm = @min(@as(u32, w[k]) -| (255 - al), al);
            const s = if (al == 0) 0 else (pm * 255 + al / 2) / al;
            exp |= ((s * al + 127) / 255) << @intCast(16 - 8 * k);
        }
        if (al == 0) exp = 0;
        try testing.expectEqual(exp, p);
    }
}

test "psd (#968): without a composite NoComposite; ZIP and Lab Unsupported; lying lengths Malformed or cut short" {
    const gpa = testing.allocator;
    try testing.expectError(error.NoComposite, decode(gpa, fixture("no_composite"), .{}));
    const f = fixture("rgb_raw");
    {
        const c = try gpa.dupe(u8, f);
        defer gpa.free(c);
        std.mem.writeInt(u16, c[24..26], 9, .big); // Lab
        try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
    }
    {
        // The compression after the three sections' lengths.
        const c = try gpa.dupe(u8, f);
        defer gpa.free(c);
        var at: usize = 26;
        for (0..3) |_| at += 4 + std.mem.readInt(u32, c[at..][0..4], .big);
        std.mem.writeInt(u16, c[at..][0..2], 2, .big);
        try testing.expectError(error.Unsupported, decode(gpa, c, .{}));
        // A resource section longer than the file.
        std.mem.writeInt(u32, c[30..34], 0x7fffffff, .big);
        try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    }
    {
        // A PackBits row running past its row.
        const c = try gpa.dupe(u8, fixture("rgb_rle"));
        defer gpa.free(c);
        var at: usize = 26;
        for (0..3) |_| at += 4 + std.mem.readInt(u32, c[at..][0..4], .big);
        const data = at + 2 + 3 * 7 * 2;
        c[data] = 0x80 + 1; // a run of 128 bytes
        try testing.expectError(error.Malformed, decode(gpa, c, .{}));
    }
    try testing.expectError(error.TooLarge, decode(gpa, f, .{ .max_pixels = 90 }));
    {
        // Cut in the last plane's third row: two whole rows kept.
        const full = try decode(gpa, f, .{});
        defer full.deinit(gpa);
        const cut = try decode(gpa, f[0 .. f.len - 13 * 5 + 3], .{});
        defer cut.deinit(gpa);
        try testing.expectEqualSlices(u32, full.pixels[0 .. 13 * 2], cut.pixels[0 .. 13 * 2]);
        for (cut.pixels[13 * 2 ..]) |p| try testing.expectEqual(@as(u32, 0), p);
    }
    try testing.expect(isPsd(f) and !isPsd("8BPS\x00\x03") and !isPsd("8BP"));
}

test "psd (#968): 32-bit floats tone-mapped; an ICC profile applied" {
    const gpa = testing.allocator;
    // A 2 x 1 RGB float image: (0, 0.18, 4) and (1, 1, 1).
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("8BPS\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x00\x03\x00\x00\x00\x01\x00\x00\x00\x02\x00\x20\x00\x03");
    try w.writeAll("\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x00");
    for ([_][2]f32{ .{ 0, 1 }, .{ 0.18, 1 }, .{ 4, 1 } }) |plane| for (plane) |v| try w.writeInt(u32, @bitCast(v), .big);
    const img = try decode(gpa, w.buffered(), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(tonemap.pixel(0, 0.18, 4, 1), img.pixels[0]);
    try testing.expectEqual(tonemap.pixel(1, 1, 1, 1), img.pixels[1]);

    // An Adobe RGB-like profile moves a mid colour.
    var pbuf: [1024]u8 = undefined;
    const prof = @import("test_icc.zig").adobeRgb(&pbuf);
    var fbuf: [2048]u8 = undefined;
    var fw: std.Io.Writer = .fixed(&fbuf);
    try fw.writeAll("8BPS\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x00\x03\x00\x00\x00\x01\x00\x00\x00\x01\x00\x08\x00\x03\x00\x00\x00\x00");
    const pad: usize = prof.len % 2;
    try fw.writeInt(u32, @intCast(12 + prof.len + pad), .big);
    try fw.writeAll("8BIM\x04\x0f\x00\x00");
    try fw.writeInt(u32, @intCast(prof.len), .big);
    try fw.writeAll(prof);
    if (pad == 1) try fw.writeByte(0);
    try fw.writeAll("\x00\x00\x00\x00\x00\x00" ++ "\x40\x80\xc0");
    const g = try decode(gpa, fw.buffered(), .{});
    defer g.deinit(gpa);
    try testing.expect(g.pixels[0] != 0xff4080c0 and g.pixels[0] >> 24 == 0xff);
}

test "psd (#968): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "rgb_rle", "rgba", "psb", "cmyk", "rgb16", "bitmap", "indexed" }) |name| {
        const file = fixture(name);
        for (0..file.len) |n| {
            if (decode(gpa, file[0..n], .{})) |img| img.deinit(gpa) else |_| {}
        }
        const copy = try gpa.dupe(u8, file);
        defer gpa.free(copy);
        var prng: std.Random.DefaultPrng = .init(968);
        for (0..1500) |_| {
            const i = prng.random().uintLessThan(usize, copy.len);
            const old = copy[i];
            copy[i] ^= @as(u8, 1) << prng.random().int(u3);
            if (decode(gpa, copy, .{ .max_pixels = 1 << 16 })) |img| img.deinit(gpa) else |_| {}
            copy[i] = old;
        }
        try testing.checkAllAllocationFailures(gpa, struct {
            fn f(a: std.mem.Allocator, b: []const u8) !void {
                const img = try decode(a, b, .{});
                img.deinit(a);
            }
        }.f, .{file});
    }
}

/// A test PSD of one row: `resources`' bytes, a layer section of one
/// count, then raw planes.
fn build(buf: []u8, comptime mode: Mode, depth: u16, channels: u16, width: u32, resources: []const u8, layer_count: ?i16, planes: []const u8) []u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("8BPS\x00\x01\x00\x00\x00\x00\x00\x00") catch unreachable;
    w.writeInt(u16, channels, .big) catch unreachable;
    w.writeInt(u32, 1, .big) catch unreachable;
    w.writeInt(u32, width, .big) catch unreachable;
    w.writeInt(u16, depth, .big) catch unreachable;
    w.writeInt(u16, @backingInt(mode), .big) catch unreachable;
    w.writeInt(u32, 0, .big) catch unreachable;
    w.writeInt(u32, @intCast(resources.len), .big) catch unreachable;
    w.writeAll(resources) catch unreachable;
    if (layer_count) |n| {
        w.writeInt(u32, 10, .big) catch unreachable;
        w.writeInt(u32, 2, .big) catch unreachable;
        w.writeInt(i16, n, .big) catch unreachable;
        w.writeInt(u32, 0, .big) catch unreachable;
    } else w.writeInt(u32, 0, .big) catch unreachable;
    w.writeInt(u16, 0, .big) catch unreachable;
    w.writeAll(planes) catch unreachable;
    return w.buffered();
}

test "psd (#968): PackBits' 128 is no bytes; 16 bits rounded to 8; CMYK's products rounded" {
    var dst: [3]u8 = undefined;
    try packbits(&.{ 128, 0xff, 7, 128, 0, 8 }, &dst);
    try testing.expectEqualSlices(u8, &.{ 7, 7, 8 }, &dst);
    var buf: [256]u8 = undefined;
    const g = try decode(testing.allocator, build(&buf, .gray, 16, 1, 1, "", null, "\xff\x00"), .{});
    defer g.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xfffefefe), g.pixels[0]); // 0xff00 is 254.5: 254
    for (0..256) |a| for (0..256) |b| {
        const exact = (@as(u32, @intCast(a)) * @as(u32, @intCast(b)) * 2 + 255) / 510;
        try testing.expectEqual(exact, mulDiv255(@intCast(a), @intCast(b)));
    };
}

test "psd (#968): an extra channel is transparency only with a negative layer count; too few channels Malformed; odd resources padded" {
    const gpa = testing.allocator;
    var buf: [256]u8 = undefined;
    // RGB and a fourth channel of 0: a spot channel with 0 or 1 layer.
    for ([_]?i16{ null, 0, 1 }) |n| {
        const img = try decode(gpa, build(&buf, .rgb, 8, 4, 1, "", n, "\x10\x20\x30\x00"), .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 0xff102030), img.pixels[0]);
    }
    {
        const img = try decode(gpa, build(&buf, .rgb, 8, 4, 1, "", -1, "\x10\x20\x30\x00"), .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 0), img.pixels[0]);
    }
    try testing.expectError(error.Malformed, decode(gpa, build(&buf, .rgb, 8, 2, 1, "", null, "\x10\x20"), .{}));
    // A resource of 3 bytes (padded to 4), then the version info saying
    // there's no composite.
    const res = "8BIM\x03\xe8\x00\x00\x00\x00\x00\x03abc\x00" ++
        "8BIM\x04\x21\x00\x00\x00\x00\x00\x05\x00\x00\x00\x01\x00\x00";
    try testing.expectError(error.NoComposite, decode(gpa, build(&buf, .gray, 8, 1, 1, res, null, "\x10"), .{}));
}

test "psd (#968 review): 16 and 32 bits' layer info in its Lr16 or Lr32 block says the merged image has transparency" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "Lr16", "Lr32", "Layr" }) |key| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll("8BPS\x00\x01\x00\x00\x00\x00\x00\x00");
        try w.writeInt(u16, 2, .big); // gray and one more
        try w.writeInt(u32, 1, .big);
        try w.writeInt(u32, 1, .big);
        try w.writeInt(u16, 16, .big);
        try w.writeInt(u16, @backingInt(Mode.gray), .big);
        try w.writeInt(u32, 0, .big); // colour mode data
        try w.writeInt(u32, 0, .big); // resources
        try w.writeInt(u32, 22, .big); // layer and mask information
        try w.writeInt(u32, 0, .big); // its layer info: empty
        try w.writeInt(u32, 0, .big); // the global layer mask
        try w.writeAll("8BIM");
        try w.writeAll(key);
        try w.writeInt(u32, 2, .big);
        try w.writeInt(i16, -1, .big);
        try w.writeInt(u16, 0, .big); // raw
        try w.writeAll("\x80\x00\x00\x00"); // gray, then alpha 0
        const img = try decode(gpa, w.buffered(), .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 0), img.pixels[0]);
    }
}

test "psd (#968 review): a PackBits count table cut short decodes no rows" {
    const gpa = testing.allocator;
    var buf: [256]u8 = undefined;
    // One gray pixel and a spot channel: four bytes of table, two there.
    var b = build(&buf, .gray, 8, 2, 1, "", null, "");
    b[b.len - 1] = 1; // PackBits
    var more: [256]u8 = undefined;
    @memcpy(more[0..b.len], b);
    @memcpy(more[b.len..][0..2], "\x00\x02");
    const img = try decode(gpa, more[0 .. b.len + 2], .{});
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), img.pixels[0]);
}
