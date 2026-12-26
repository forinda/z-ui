// SPDX-License-Identifier: MIT

//! Netpbm decoding (#967): PBM, PGM, PPM (P1 to P6) and PAM (P7) to
//! premultiplied pixels.
//!
//! Spec: https://netpbm.sourceforge.net/doc/pbm.html, pgm.html, ppm.html
//! and pam.html.
//!
//! P1 to P6: the magic, then the width, the height and (but for PBM) the
//! maxval as decimal numbers between white space and `#` comments, one
//! white space character, then the raster. P1, P2, P3 write samples as
//! decimal numbers (a plain PBM's digits need no space between them);
//! P4 packs a bitmap's rows, most significant bit first, each padded to
//! a byte, 1 black; P5 and P6 write a sample in a byte, or two
//! big-endian when the maxval is past 255. P7 (PAM) names its header's
//! fields on lines (`WIDTH`, `HEIGHT`, `DEPTH`, `MAXVAL`, `TUPLTYPE`,
//! then `ENDHDR`) over a raster as P5 and P6's, `DEPTH` samples a pixel.
//! Samples are scaled from 0..maxval to 0..255, rounded.
//!
//! Untrusted input: every number is bounded, the size is capped before
//! pixel memory is taken, a sample past the maxval is `Malformed` (as
//! Netpbm's own reader refuses it); a raster cut short keeps the rows it
//! gave, the rest transparent. Only a file's first image is read.
// ponytail: PAM tuple types other than gray, black and white and RGB
// (with or without alpha), and depths past 4, are Unsupported.

const std = @import("std");
const png = @import("png.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a Netpbm file couldn't be decoded.
pub const Error = error{
    /// Not one, or a broken one: a bad header, a maxval of 0 or past
    /// 65535, a sample past its maxval.
    Malformed,
    /// A PAM of a tuple type or depth this decoder doesn't draw.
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

/// Whether `bytes` start as a Netpbm file: `P1` to `P6` and white space
/// or a comment, `P7` and a newline.
pub fn sniff(bytes: []const u8) bool {
    if (bytes.len < 3 or bytes[0] != 'P') return false;
    return switch (bytes[1]) {
        '1'...'6' => isSpace(bytes[2]) or bytes[2] == '#',
        '7' => bytes[2] == '\n',
        else => false,
    };
}

/// What the samples of a pixel are.
const Layout = enum { gray, gray_alpha, rgb, rgb_alpha };

const Header = struct {
    width: u32,
    height: u32,
    maxval: u32,
    layout: Layout,
    /// Where the raster starts.
    raster: usize,
};

/// Decodes a Netpbm file's first image.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!sniff(bytes)) return error.Malformed;
    const magic = bytes[1];
    var r: Reader = .{ .bytes = bytes, .at = 2 };
    const h: Header = if (magic == '7') try pamHeader(&r) else try header(&r, magic);
    if (@as(u64, h.width) * h.height > opts.max_pixels) return error.TooLarge;
    const pixels = try gpa.alloc(u32, @as(usize, h.width) * h.height);
    @memset(pixels, 0);
    errdefer gpa.free(pixels);
    r.at = h.raster;
    switch (magic) {
        '1' => try plainBits(&r, pixels),
        '4' => packedBits(bytes[h.raster..], h.width, pixels),
        '2', '3' => try plain(&r, h, pixels),
        else => try binary(bytes[h.raster..], h, pixels),
    }
    return .{ .width = h.width, .height = h.height, .pixels = pixels };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// Reads decimal numbers between white space and comments.
const Reader = struct {
    bytes: []const u8,
    at: usize,

    /// Steps over white space and `#` comments (to the line's end).
    fn skip(r: *Reader) void {
        while (r.at < r.bytes.len) {
            const c = r.bytes[r.at];
            if (c == '#') {
                while (r.at < r.bytes.len and r.bytes[r.at] != '\n' and r.bytes[r.at] != '\r') r.at += 1;
            } else if (isSpace(c)) {
                r.at += 1;
            } else return;
        }
    }

    /// The next number, at most `limit`; null at the end of the bytes.
    fn number(r: *Reader, limit: u32) Error!?u32 {
        r.skip();
        if (r.at == r.bytes.len) return null;
        var v: u64 = 0;
        var digits: usize = 0;
        while (r.at < r.bytes.len and std.ascii.isDigit(r.bytes[r.at])) : (r.at += 1) {
            v = v * 10 + (r.bytes[r.at] - '0');
            digits += 1;
            if (v > limit) return error.Malformed;
        }
        if (digits == 0) return error.Malformed;
        return @intCast(v);
    }

    /// A header's number: the bytes ending before it is malformed.
    fn field(r: *Reader, limit: u32) Error!u32 {
        return try r.number(limit) orelse error.Malformed;
    }
};

/// The most a side may say (larger is past any budget).
const max_side = 1 << 24;

/// P1 to P6's header, up to the one white space character before the
/// raster.
fn header(r: *Reader, magic: u8) Error!Header {
    const width = try r.field(max_side);
    const height = try r.field(max_side);
    const bits = magic == '1' or magic == '4';
    const maxval: u32 = if (bits) 1 else try r.field(65535);
    if (width == 0 or height == 0 or maxval == 0) return error.Malformed;
    // A comment may come first (Netpbm: before the white space that
    // delimits the raster), then one white space character ends the
    // header (plain rasters skip on).
    if (r.at < r.bytes.len and r.bytes[r.at] == '#') {
        while (r.at < r.bytes.len and r.bytes[r.at] != '\n' and r.bytes[r.at] != '\r') r.at += 1;
    }
    if (r.at < r.bytes.len and !isSpace(r.bytes[r.at])) return error.Malformed;
    const layout: Layout = if (magic == '3' or magic == '6') .rgb else .gray;
    return .{ .width = width, .height = height, .maxval = maxval, .layout = layout, .raster = @min(r.at + 1, r.bytes.len) };
}

/// PAM's header: `KEY value` lines up to `ENDHDR`.
fn pamHeader(r: *Reader) Error!Header {
    var width: ?u32 = null;
    var height: ?u32 = null;
    var depth: ?u32 = null;
    var maxval: ?u32 = null;
    var tupltype: ?Layout = null;
    var named = false;
    r.at = 3;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, r.bytes, r.at, '\n') orelse return error.Malformed;
        const line = std.mem.trim(u8, r.bytes[r.at..end], " \t\r");
        r.at = end + 1;
        if (line.len == 0 or line[0] == '#') continue;
        const key_end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        const key = line[0..key_end];
        const value = std.mem.trim(u8, line[key_end..], " \t");
        if (std.mem.eql(u8, key, "ENDHDR")) break;
        if (std.mem.eql(u8, key, "TUPLTYPE")) {
            // Repeated, the values join; a known one stands alone.
            tupltype = if (named) null else layoutOf(value);
            named = true;
            continue;
        }
        var nr: Reader = .{ .bytes = value, .at = 0 };
        const n = try nr.field(max_side);
        if (nr.at != value.len) return error.Malformed;
        const slot = if (std.mem.eql(u8, key, "WIDTH"))
            &width
        else if (std.mem.eql(u8, key, "HEIGHT"))
            &height
        else if (std.mem.eql(u8, key, "DEPTH"))
            &depth
        else if (std.mem.eql(u8, key, "MAXVAL"))
            &maxval
        else
            return error.Malformed;
        if (slot.* != null) return error.Malformed;
        slot.* = n;
    }
    const w = width orelse return error.Malformed;
    const h = height orelse return error.Malformed;
    const d = depth orelse return error.Malformed;
    const m = maxval orelse return error.Malformed;
    if (w == 0 or h == 0 or d == 0 or m == 0 or m > 65535) return error.Malformed;
    const by_depth: Layout = switch (d) {
        1 => .gray,
        2 => .gray_alpha,
        3 => .rgb,
        4 => .rgb_alpha,
        else => return error.Unsupported,
    };
    if (named) {
        const t = tupltype orelse return error.Unsupported;
        if (t != by_depth) return error.Malformed;
    }
    return .{ .width = w, .height = h, .maxval = m, .layout = by_depth, .raster = r.at };
}

fn layoutOf(name: []const u8) ?Layout {
    const names = .{
        .{ "BLACKANDWHITE", Layout.gray },             .{ "GRAYSCALE", Layout.gray },             .{ "RGB", Layout.rgb },
        .{ "BLACKANDWHITE_ALPHA", Layout.gray_alpha }, .{ "GRAYSCALE_ALPHA", Layout.gray_alpha }, .{ "RGB_ALPHA", Layout.rgb_alpha },
    };
    inline for (names) |n| if (std.mem.eql(u8, name, n[0])) return n[1];
    return null;
}

fn channels(l: Layout) usize {
    return switch (l) {
        .gray => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgb_alpha => 4,
    };
}

/// A sample scaled to 0..255, rounded.
fn scale(v: u32, maxval: u32) u8 {
    return @intCast((v * 255 + maxval / 2) / maxval);
}

fn pixel(s: []const u32, h: Header) u32 {
    const m = h.maxval;
    return switch (h.layout) {
        .gray => gray(scale(s[0], m), 255),
        .gray_alpha => gray(scale(s[0], m), scale(s[1], m)),
        .rgb => Bitmap.pack(.{ .r = scale(s[0], m), .g = scale(s[1], m), .b = scale(s[2], m), .a = 255 }),
        .rgb_alpha => Bitmap.pack(.{ .r = scale(s[0], m), .g = scale(s[1], m), .b = scale(s[2], m), .a = scale(s[3], m) }),
    };
}

fn gray(v: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = v, .g = v, .b = v, .a = a });
}

/// P1: digits, 1 black, white space optional.
fn plainBits(r: *Reader, pixels: []u32) Error!void {
    for (pixels) |*p| {
        r.skip();
        if (r.at == r.bytes.len) return;
        const c = r.bytes[r.at];
        if (c != '0' and c != '1') return error.Malformed;
        r.at += 1;
        p.* = if (c == '1') gray(0, 255) else gray(255, 255);
    }
}

/// P4: rows of bits, most significant first, each padded to a byte.
fn packedBits(raster: []const u8, width: u32, pixels: []u32) void {
    const row_bytes = (@as(usize, width) + 7) / 8;
    const rows = @min(pixels.len / width, raster.len / row_bytes);
    for (0..rows) |y| for (0..width) |x| {
        const bit = raster[y * row_bytes + x / 8] >> @intCast(7 - x % 8) & 1;
        pixels[y * width + x] = if (bit == 1) gray(0, 255) else gray(255, 255);
    };
}

/// P2 and P3: decimal samples; a pixel cut short isn't drawn.
fn plain(r: *Reader, h: Header, pixels: []u32) Error!void {
    var s: [4]u32 = undefined;
    const n = channels(h.layout);
    for (pixels) |*p| {
        for (s[0..n]) |*v| v.* = try r.number(h.maxval) orelse return;
        p.* = pixel(&s, h);
    }
}

/// P5, P6 and P7: a byte a sample, two past a maxval of 255; whole rows
/// only.
fn binary(raster: []const u8, h: Header, pixels: []u32) Error!void {
    const wide = h.maxval > 255;
    const n = channels(h.layout);
    const size: usize = if (wide) 2 else 1;
    const row_bytes = @as(usize, h.width) * n * size;
    const rows = @min(pixels.len / h.width, raster.len / row_bytes);
    var s: [4]u32 = undefined;
    for (0..rows * h.width) |i| {
        const at = raster[i * n * size ..];
        for (s[0..n], 0..) |*v, c| {
            v.* = if (wide) std.mem.readInt(u16, at[c * 2 ..][0..2], .big) else at[c];
            if (v.* > h.maxval) return error.Malformed;
        }
        pixels[i] = pixel(&s, h);
    }
}

const testing = std.testing;

/// Decodes `name` and its `.png` (Pillow's decode) and checks they agree.
fn checkFile(comptime name: []const u8) !void {
    const got = try decode(testing.allocator, @embedFile("testdata/pnm/" ++ name), .{});
    defer got.deinit(testing.allocator);
    const png_name = comptime blk: {
        var n: [name.len]u8 = name[0..name.len].*;
        for (&n) |*c| if (c.* == '.') {
            c.* = '_';
        };
        break :blk n ++ ".png";
    };
    const want = try png.decode(testing.allocator, @embedFile("testdata/pnm/" ++ png_name), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#967: Pillow's PBM, PGM and PPM files, binary and plain, 16-bit and odd maxvals, as Pillow decodes them" {
    inline for (.{ "rgb.ppm", "gray.pgm", "bits.pbm", "gray16.pgm", "plain.ppm", "plain.pgm", "plain.pbm" }) |n| try checkFile(n);
}

fn pix(r: u8, g: u8, b: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

test "#967: PAM: each tuple type, with alpha, 16 bits, comments; BLACKANDWHITE's 1 is white" {
    const gpa = testing.allocator;
    {
        const img = try decode(gpa, "P7\n# hi\nWIDTH 2\nHEIGHT 1\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n\x10\x20\x30\xff\x10\x20\x30\x80", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ pix(16, 32, 48, 255), pix(16, 32, 48, 128) }, img.pixels);
    }
    {
        const img = try decode(gpa, "P7\nWIDTH 2\nHEIGHT 1\nDEPTH 1\nMAXVAL 1\nTUPLTYPE BLACKANDWHITE\nENDHDR\n\x00\x01", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ pix(0, 0, 0, 255), pix(255, 255, 255, 255) }, img.pixels);
    }
    {
        const img = try decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 2\nMAXVAL 65535\nTUPLTYPE GRAYSCALE_ALPHA\nENDHDR\n\x80\x00\xff\xff", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{pix(128, 128, 128, 255)}, img.pixels);
    }
    {
        // No tuple type: by depth.
        const img = try decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 3\nMAXVAL 255\nENDHDR\n\x01\x02\x03", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{pix(1, 2, 3, 255)}, img.pixels);
    }
    try testing.expectError(error.Unsupported, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\nTUPLTYPE CMYK\nENDHDR\n\x01", .{}));
    try testing.expectError(error.Unsupported, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 5\nMAXVAL 255\nENDHDR\n\x01\x01\x01\x01\x01", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 3\nMAXVAL 255\nTUPLTYPE GRAYSCALE\nENDHDR\n\x01\x01\x01", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P7\nWIDTH 1\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\nENDHDR\n\x01", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\n", .{}));
    // TUPLTYPE twice: the values join into a type nobody knows.
    try testing.expectError(error.Unsupported, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\nTUPLTYPE GRAYSCALE\nTUPLTYPE GRAYSCALE\nENDHDR\n\x01", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P7\nWIDTH 1x\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\nENDHDR\n\x01", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nSIZE 1\nMAXVAL 255\nENDHDR\n\x01", .{}));
}

test "#967: hostile headers: huge numbers, maxval 0 or past 65535, a size past max_pixels refused before allocating" {
    const fail = testing.failing_allocator;
    try testing.expectError(error.Malformed, decode(fail, "P6 99999999999999999999 1 255\n", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 1 1 0\n\x00", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 1 1 65536\n\x00\x00", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 0 1 255\n", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 1 1 255x", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 1 1", .{}));
    try testing.expectError(error.Malformed, decode(fail, "P5 a 1 255\n", .{}));
    try testing.expectError(error.TooLarge, decode(fail, "P6 16777216 16777216 255\n", .{}));
    try testing.expectError(error.TooLarge, decode(fail, "P6 300 300 255\n", .{ .max_pixels = 300 * 299 }));
    try testing.expect(!sniff("P8\n"));
    try testing.expect(!sniff("P7 "));
    try testing.expect(!sniff("P6x"));
    try testing.expect(sniff("P6#c\n"));
}

test "#967: a comment right after the last header number, before the raster's one white space character" {
    const gpa = testing.allocator;
    const img = try decode(gpa, "P5 1 1 255#comment\n\x7f", .{});
    defer img.deinit(gpa);
    try testing.expectEqual(@as(u32, 0xff7f7f7f), img.pixels[0]);
    // The delimiter is one character: a space after it is a sample.
    const sp = try decode(gpa, "P5 1 1 255#c\n ", .{});
    defer sp.deinit(gpa);
    try testing.expectEqual(@as(u32, 0xff202020), sp.pixels[0]);
}

test "#967: samples past maxval Malformed, plain and binary; a raster cut short keeps its rows, the rest transparent" {
    const gpa = testing.allocator;
    try testing.expectError(error.Malformed, decode(gpa, "P2 1 1 10\n11\n", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P5 1 1 10\n\x0b", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P5 1 1 1000\n\x03\xe9", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P1 2 1\n1 2\n", .{}));
    try testing.expectError(error.Malformed, decode(gpa, "P3 1 1 255\n1 x 3\n", .{}));
    {
        const img = try decode(gpa, "P5 2 2 255\n\x10\x20\x30", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ pix(16, 16, 16, 255), pix(32, 32, 32, 255), 0, 0 }, img.pixels);
    }
    {
        const img = try decode(gpa, "P3 2 1 255\n1 2 3 4 5", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{ pix(1, 2, 3, 255), 0 }, img.pixels);
    }
    {
        // A P4 of 9 columns: two bytes a row, the second's low bits padding.
        const img = try decode(gpa, "P4 9 2\n\x80\x80\x7f\x00", .{});
        defer img.deinit(gpa);
        const b = pix(0, 0, 0, 255);
        const w = pix(255, 255, 255, 255);
        try testing.expectEqualSlices(u32, &.{ b, w, w, w, w, w, w, w, b, w, b, b, b, b, b, b, b, w }, img.pixels);
    }
    {
        // A maxval of 256 takes two bytes a sample.
        const img = try decode(gpa, "P5 1 1 256\n\x01\x00", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{pix(255, 255, 255, 255)}, img.pixels);
    }
    {
        // Only the first image of a file.
        const img = try decode(gpa, "P5 1 1 255\n\x07P5 1 1 255\n\x08", .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{pix(7, 7, 7, 255)}, img.pixels);
    }
}

test "#967: every prefix and byte flips of the fixtures never crash; out of memory cleanly" {
    const seeds = [_][]const u8{
        @embedFile("testdata/pnm/rgb.ppm"),   @embedFile("testdata/pnm/gray16.pgm"), @embedFile("testdata/pnm/bits.pbm"),
        @embedFile("testdata/pnm/plain.ppm"), @embedFile("testdata/pnm/plain.pbm"),  "P7\nWIDTH 2\nHEIGHT 1\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n\x10\x20\x30\xff\x10\x20\x30\x80",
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
            const img = try decode(gpa, @embedFile("testdata/pnm/plain.ppm"), .{});
            img.deinit(gpa);
        }
    }.run, .{});
}
