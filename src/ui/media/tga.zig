// SPDX-License-Identifier: MIT

//! TGA decoding (#966): Truevision Targa images to premultiplied pixels.
//!
//! Spec: Truevision TGA File Format Specification, version 2.0 (1989).
//!
//! An 18-byte header (the id's length, whether there's a colour map, the
//! image type, the map's first index, length and entry size, the size,
//! the bits a pixel, a descriptor: its low four bits the alpha
//! ("attribute") bits, bit 4 right to left, bit 5 top to bottom), the
//! id, the colour map, then the pixels: colour-mapped (types 1 and 9),
//! true colour (2 and 10: 15 and 16 bits 5-5-5 with an attribute bit,
//! 24 BGR, 32 BGRA) or gray (3 and 11: 8 bits, 16 with alpha), the
//! types past 8 run-length encoded (a packet's high bit a run of one
//! pixel, else that many pixels as they are). A 2.0 file ends in a
//! 26-byte footer naming its extension area, whose attributes type says
//! what the alpha bits are (none, alpha, premultiplied alpha).
//!
//! TGA has no magic number: a file is known by its footer, or by a
//! strict look at its header when its name ends in `.tga`
//! (`media.sniffNamed`), never by its content alone.
//!
//! Untrusted input: every field is checked, the size capped before
//! pixel memory is taken; pixels a file is too short for stay
//! transparent, a run past the last pixel ends there. Run-length
//! packets crossing a row's end are read across it, as the 1.0 spec
//! allowed and readers do.
// ponytail: interleaved rows (descriptor bits 6-7) and 1-bit gray are
// Unsupported; the extension area's gamma, key colour and the postage
// stamp are not read.

const std = @import("std");
const png = @import("png.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a TGA couldn't be decoded.
pub const Error = error{
    /// Not a TGA, or a broken one: a bad type, depth, map or size.
    Malformed,
    /// Valid, but uses what this decoder doesn't (interleaved rows,
    /// 1-bit gray).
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

/// A TGA 2.0 file's last 18 bytes.
pub const footer_signature = "TRUEVISION-XFILE.\x00";
const footer_len = 26;
const extension_len = 495;

/// Whether `bytes` end in a TGA 2.0 footer.
pub fn hasFooter(bytes: []const u8) bool {
    return bytes.len >= 18 + footer_len and std.mem.endsWith(u8, bytes, footer_signature);
}

/// Whether `bytes` start with a header `decode` takes: for a file with
/// no footer, read only by its name.
pub fn headerOk(bytes: []const u8) bool {
    _ = parse(bytes) catch return false;
    return true;
}

const Alpha = enum { none, straight, premultiplied };

const Header = struct {
    image_type: u8,
    width: u32,
    height: u32,
    depth: u8,
    map_first: u16,
    map_len: u16,
    map_bits: u8,
    /// Where the map starts, and the pixels.
    map_at: usize,
    data_at: usize,
    top_down: bool,
    right_to_left: bool,
    alpha_bits: u8,
};

fn bytesOf(bits: u8) usize {
    return (@as(usize, bits) + 7) / 8;
}

fn parse(bytes: []const u8) Error!Header {
    if (bytes.len < 18) return error.Malformed;
    const map_type = bytes[1];
    const image_type = bytes[2];
    const map_len = std.mem.readInt(u16, bytes[5..7], .little);
    const map_bits = bytes[7];
    const depth = bytes[16];
    const desc = bytes[17];
    const h: Header = .{
        .image_type = image_type,
        .width = std.mem.readInt(u16, bytes[12..14], .little),
        .height = std.mem.readInt(u16, bytes[14..16], .little),
        .depth = depth,
        .map_first = std.mem.readInt(u16, bytes[3..5], .little),
        .map_len = map_len,
        .map_bits = map_bits,
        .map_at = 18 + @as(usize, bytes[0]),
        .data_at = 18 + @as(usize, bytes[0]) + (if (map_type == 1) @as(usize, map_len) * bytesOf(map_bits) else 0),
        .top_down = desc & 0x20 != 0,
        .right_to_left = desc & 0x10 != 0,
        .alpha_bits = desc & 0x0f,
    };
    if (map_type > 1 or h.width == 0 or h.height == 0) return error.Malformed;
    if (map_type == 1 and !(map_bits == 15 or map_bits == 16 or map_bits == 24 or map_bits == 32)) return error.Malformed;
    const depth_ok = switch (image_type & 7) {
        1 => map_type == 1 and map_len > 0 and (depth == 8 or depth == 16),
        2 => depth == 15 or depth == 16 or depth == 24 or depth == 32,
        3 => depth == 8 or depth == 16 or depth == 1,
        else => false,
    };
    const known = switch (image_type) {
        1, 2, 3, 9, 10, 11 => true,
        else => false,
    };
    if (!known or !depth_ok) return error.Malformed;
    if (h.data_at > bytes.len) return error.Malformed;
    if (desc & 0xc0 != 0 or depth == 1) return error.Unsupported;
    return h;
}

/// What the alpha bits are: the extension area's attributes type when
/// there is one, else the descriptor's attribute bits.
fn alphaOf(bytes: []const u8, h: Header) Alpha {
    if (extensionAt(bytes, h)) |ext| return switch (bytes[ext + 494]) {
        3 => .straight,
        4 => .premultiplied,
        else => .none,
    };
    return if (h.alpha_bits > 0) .straight else .none;
}

/// Where the footer's extension area is, when it names one that fits
/// between the pixels' start and the footer and says its own length.
fn extensionAt(bytes: []const u8, h: Header) ?usize {
    if (!hasFooter(bytes)) return null;
    const ext = std.mem.readInt(u32, bytes[bytes.len - footer_len ..][0..4], .little);
    if (ext >= h.data_at and ext <= bytes.len - footer_len and bytes.len - footer_len - ext >= extension_len and
        std.mem.readInt(u16, bytes[ext..][0..2], .little) == extension_len) return ext;
    return null;
}

/// A colour of `bits` bits from `raw`, gray or not, as a pixel.
fn colorOf(raw: []const u8, bits: u8, is_gray: bool, alpha: Alpha) u32 {
    var r: u8 = 0;
    var g: u8 = 0;
    var b: u8 = 0;
    var a: u8 = 255;
    if (is_gray) {
        r = raw[0];
        g = r;
        b = r;
        if (bits == 16 and alpha != .none) a = raw[1];
    } else switch (bits) {
        15, 16 => {
            const p = std.mem.readInt(u16, raw[0..2], .little);
            r = five(p >> 10);
            g = five(p >> 5);
            b = five(p);
            if (bits == 16 and alpha != .none) a = if (p & 0x8000 != 0) 255 else 0;
        },
        24, 32 => {
            b = raw[0];
            g = raw[1];
            r = raw[2];
            if (bits == 32 and alpha != .none) a = raw[3];
        },
        else => unreachable,
    }
    if (alpha == .premultiplied and a != 255) {
        // Stored premultiplied: kept so, held within the alpha.
        return @as(u32, a) << 24 | @as(u32, @min(r, a)) << 16 | @as(u32, @min(g, a)) << 8 | @min(b, a);
    }
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

/// Five bits scaled to eight, rounded.
fn five(v: u16) u8 {
    return @intCast(((v & 31) * 255 + 15) / 31);
}

/// Decodes a TGA file.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    const h = try parse(bytes);
    const count = @as(u64, h.width) * h.height;
    if (count > opts.max_pixels) return error.TooLarge;
    const alpha = alphaOf(bytes, h);
    const kind = h.image_type & 7;

    var map: []u32 = &.{};
    defer gpa.free(map);
    if (kind == 1) {
        map = try gpa.alloc(u32, h.map_len);
        const size = bytesOf(h.map_bits);
        for (map, 0..) |*m, i| m.* = colorOf(bytes[h.map_at + i * size ..][0..size], h.map_bits, false, alpha);
    }

    const pixels = try gpa.alloc(u32, @intCast(count));
    @memset(pixels, 0);
    const size = bytesOf(h.depth);
    var data = bytes[h.data_at..];
    // An extension area's and a footer's bytes aren't pixels.
    if (extensionAt(bytes, h)) |ext| {
        data = bytes[h.data_at..ext];
    } else if (hasFooter(bytes)) data = data[0..data.len -| footer_len];
    var at: usize = 0;
    var i: usize = 0;
    while (i < pixels.len) {
        var run: usize = 1;
        var raw_count: usize = 1;
        if (h.image_type & 8 != 0) {
            if (at >= data.len) break;
            const packet = data[at];
            at += 1;
            if (packet & 0x80 != 0) run = (packet & 0x7f) + 1 else raw_count = (packet & 0x7f) + 1;
        }
        var k: usize = 0;
        while (k < raw_count and i < pixels.len) : (k += 1) {
            if (data.len - at < size) return finish(pixels, h);
            const p = pixelOf(data[at..][0..size], h, kind, map, alpha);
            at += size;
            const n = @min(run, pixels.len - i);
            for (i..i + n) |j| pixels[place(j, h)] = p;
            i += n;
        }
    }
    return finish(pixels, h);
}

fn finish(pixels: []u32, h: Header) Image {
    return .{ .width = h.width, .height = h.height, .pixels = pixels };
}

fn pixelOf(raw: []const u8, h: Header, kind: u8, map: []const u32, alpha: Alpha) u32 {
    if (kind != 1) return colorOf(raw, h.depth, kind == 3, alpha);
    const index: usize = if (h.depth == 8) raw[0] else std.mem.readInt(u16, raw[0..2], .little);
    // An index before the map's first, or past its end: left transparent.
    if (index < h.map_first or index - h.map_first >= map.len) return 0;
    return map[index - h.map_first];
}

/// Where the `n`th pixel in the file's order goes, rows top first.
fn place(n: usize, h: Header) usize {
    const w: usize = h.width;
    const row = n / w;
    const col = n % w;
    const y = if (h.top_down) row else h.height - 1 - row;
    const x = if (h.right_to_left) w - 1 - col else col;
    return y * w + x;
}

const testing = std.testing;

/// Decodes `name`.tga and `name`.png (Pillow's decode of it) and checks
/// they agree pixel for pixel.
fn checkFile(comptime name: []const u8) !void {
    const got = try decode(testing.allocator, @embedFile("testdata/tga/" ++ name ++ ".tga"), .{});
    defer got.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, @embedFile("testdata/tga/" ++ name ++ ".png"), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#966: Pillow's TGA files, every type it writes, plain and run-length, as Pillow decodes them" {
    inline for (.{ "rgba32", "rgb24", "gray8", "gray_alpha16", "pal8" }) |n| {
        try checkFile(n);
        try checkFile(n ++ "_rle");
    }
    // Hand-written: a 5-5-5 colour map, rows top down and right to left,
    // an old file without a footer.
    try checkFile("cmap16");
    try checkFile("topright24");
    try checkFile("old24");
}

fn pix(r: u8, g: u8, b: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

test "#966: 16 bits: 5-5-5 rounded, the attribute bit opaque when set (the spec's way, not Pillow's inverted one)" {
    const img = try decode(testing.allocator, @embedFile("testdata/tga/bgra16.tga"), .{});
    defer img.deinit(testing.allocator);
    // Bottom row first in the file: its second four pixels are the top's.
    try testing.expectEqualSlices(u32, &.{
        pix(132, 132, 132, 255), 0,                 pix(255, 0, 255, 255), pix(66, 66, 66, 255),
        pix(255, 0, 0, 0),       pix(0, 255, 0, 0), pix(0, 0, 255, 0),     pix(255, 255, 255, 0),
    }, img.pixels);
}

/// A TGA of 1 × 1 32-bit pixel `bgra` with `alpha_bits` and, when
/// `attributes` is set, an extension area saying so.
fn withExtension(buf: []u8, bgra: [4]u8, alpha_bits: u8, attributes: ?u8) []u8 {
    @memset(buf[0..18], 0);
    buf[2] = 2;
    buf[12] = 1;
    buf[14] = 1;
    buf[16] = 32;
    buf[17] = alpha_bits;
    @memcpy(buf[18..22], &bgra);
    var len: usize = 22;
    var ext: u32 = 0;
    if (attributes) |t| {
        ext = @intCast(len);
        @memset(buf[len..][0..extension_len], 0);
        std.mem.writeInt(u16, buf[len..][0..2], extension_len, .little);
        buf[len + 494] = t;
        len += extension_len;
    }
    std.mem.writeInt(u32, buf[len..][0..4], ext, .little);
    std.mem.writeInt(u32, buf[len + 4 ..][0..4], 0, .little);
    @memcpy(buf[len + 8 ..][0..18], footer_signature);
    return buf[0 .. len + footer_len];
}

test "#966: alpha by the attribute bits, the extension area's attributes type over them" {
    var buf: [600]u8 = undefined;
    const cases = .{
        .{ 8, null, pix(30, 20, 10, 128) }, // the attribute bits
        .{ 0, null, pix(30, 20, 10, 255) }, // none: opaque
        .{ 8, 0, pix(30, 20, 10, 255) }, // the area says none
        .{ 0, 3, pix(30, 20, 10, 128) }, // the area says alpha
        .{ 8, 4, @as(u32, 128) << 24 | 30 << 16 | 20 << 8 | 10 }, // premultiplied: as stored
    };
    inline for (cases) |c| {
        const img = try decode(testing.allocator, withExtension(&buf, .{ 10, 20, 30, 128 }, c[0], c[1]), .{});
        defer img.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, c[2]), img.pixels[0]);
    }
    // Premultiplied channels past the alpha held to it.
    const img = try decode(testing.allocator, withExtension(&buf, .{ 200, 210, 220, 128 }, 8, 4), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0x80808080), img.pixels[0]);
}

test "#966: a footer's bytes are never pixels: a file cut short with its footer kept" {
    var buf: [64]u8 = undefined;
    // One 32-bit pixel of four, then the footer.
    const f = withExtension(&buf, .{ 1, 2, 3, 255 }, 8, null);
    f[12] = 4;
    const img = try decode(testing.allocator, f, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ pix(3, 2, 1, 255), 0, 0, 0 }, img.pixels);
}

test "#966: an extension area's bytes are never pixels either: a file cut short with its extension and footer kept" {
    var buf: [600]u8 = undefined;
    const f = withExtension(&buf, .{ 1, 2, 3, 255 }, 8, 0);
    f[12] = 2; // two pixels wide: the second's bytes are cut off
    const img = try decode(testing.allocator, f, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), img.pixels[1]);
}

test "#966: run-length: runs across a row's end, a run past the last pixel stops there, a cut-short file keeps what came" {
    var file: [64]u8 = undefined;
    @memset(file[0..18], 0);
    file[2] = 11; // gray, run-length
    file[12] = 3;
    file[14] = 2;
    file[16] = 8;
    file[17] = 0x20;
    // A run of 4 (across the first row's end), a raw packet of 1, a run of 100.
    const packets = [_]u8{ 0x83, 50, 0x00, 70, 0xe3, 90 };
    @memcpy(file[18..][0..packets.len], &packets);
    const img = try decode(testing.allocator, file[0 .. 18 + packets.len], .{});
    defer img.deinit(testing.allocator);
    const a = pix(50, 50, 50, 255);
    try testing.expectEqualSlices(u32, &.{ a, a, a, a, pix(70, 70, 70, 255), pix(90, 90, 90, 255) }, img.pixels);
    const cut = try decode(testing.allocator, file[0 .. 18 + 3], .{});
    defer cut.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ a, a, a, a, 0, 0 }, cut.pixels);
}

test "#966: colour-map indexes before the first or past the end left transparent; headers refused" {
    var file: [64]u8 = undefined;
    @memset(file[0..18], 0);
    file[1] = 1;
    file[2] = 1;
    std.mem.writeInt(u16, file[3..5], 2, .little); // first index 2
    std.mem.writeInt(u16, file[5..7], 1, .little);
    file[7] = 24;
    file[12] = 3;
    file[14] = 1;
    file[16] = 8;
    file[17] = 0x20;
    @memcpy(file[18..24], &[_]u8{ 1, 2, 3, 0, 2, 3 });
    const img = try decode(testing.allocator, file[0..24], .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, pix(3, 2, 1, 255), 0 }, img.pixels);

    var bad = file;
    bad[2] = 4; // no such type
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[7] = 20; // a map entry of 20 bits
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[1] = 0; // a colour-mapped image with no map
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[1] = 2;
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[16] = 24; // 24-bit indexes
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[12] = 0; // no width
    try testing.expectError(error.Malformed, decode(testing.allocator, bad[0..24], .{}));
    bad = file;
    bad[17] = 0x60; // interleaved
    try testing.expectError(error.Unsupported, decode(testing.allocator, bad[0..24], .{}));
    // The map past the file's end.
    try testing.expectError(error.Malformed, decode(testing.allocator, file[0..20], .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, file[0..17], .{}));
    bad = file;
    bad[12] = 0xff;
    bad[13] = 0xff;
    bad[14] = 0xff;
    bad[15] = 0xff;
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, bad[0..24], .{}));
    try testing.expect(headerOk(file[0..24]));
    try testing.expect(!headerOk(bad[0..17]));
    try testing.expect(hasFooter(@embedFile("testdata/tga/rgb24.tga")));
    try testing.expect(!hasFooter(@embedFile("testdata/tga/old24.tga")));
}

test "#966: every prefix and byte flips of the fixtures never crash; out of memory cleanly" {
    const seeds = [_][]const u8{
        @embedFile("testdata/tga/rgba32_rle.tga"), @embedFile("testdata/tga/pal8.tga"),   @embedFile("testdata/tga/pal8_rle.tga"),
        @embedFile("testdata/tga/bgra16.tga"),     @embedFile("testdata/tga/cmap16.tga"), @embedFile("testdata/tga/gray_alpha16_rle.tga"),
    };
    var buf: [1024]u8 = undefined;
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            if (decode(testing.allocator, seed[0..n], .{})) |img| img.deinit(testing.allocator) else |_| {}
        }
        for (0..seed.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..seed.len], seed);
            buf[i] ^= x;
            if (decode(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        };
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const img = try decode(gpa, @embedFile("testdata/tga/pal8_rle.tga"), .{});
            img.deinit(gpa);
        }
    }.run, .{});
}
