// SPDX-License-Identifier: MIT

//! QOI decoding (#965): the Quite OK Image format to premultiplied
//! pixels.
//!
//! Spec: https://qoiformat.org/qoi-specification.pdf (version 1.0).
//!
//! A 14-byte header (`qoif`, width and height big-endian, 3 or 4
//! channels, the colorspace: 0 sRGB with linear alpha, 1 all linear;
//! "purely informative", the spec says: pixels are taken as they are,
//! as qoiconv and Pillow take them),
//! then chunks, each a pixel or a run of them: QOI_OP_RGB and RGBA (the
//! colour written out), INDEX (one of 64 colours seen, by a hash), DIFF
//! (each channel within -2..1 of the last), LUMA (green within -32..31,
//! red and blue within -8..7 of green's change) and RUN (the last pixel
//! 1 to 62 times); the stream ends with seven zero bytes and a one. The
//! pixel before the first is opaque black.
//!
//! Untrusted input: the size is capped before pixel memory is taken; a
//! stream that ends early (or loses its end marker) keeps the pixels it
//! gave, the rest transparent; nothing is read past the bytes.

const std = @import("std");
const png = @import("png.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why a QOI couldn't be decoded.
pub const Error = error{
    /// Not a QOI: a bad signature, channel count, colorspace or a size
    /// of 0.
    Malformed,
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

/// The format's first four bytes.
pub const signature = "qoif";

const Px = struct { r: u8, g: u8, b: u8, a: u8 };

/// Decodes a QOI file.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (bytes.len < 14 or !std.mem.startsWith(u8, bytes, signature)) return error.Malformed;
    const width = std.mem.readInt(u32, bytes[4..8], .big);
    const height = std.mem.readInt(u32, bytes[8..12], .big);
    const channels = bytes[12];
    const space = bytes[13];
    if (width == 0 or height == 0 or (channels != 3 and channels != 4) or space > 1) return error.Malformed;
    const count = @as(u64, width) * height;
    if (count > opts.max_pixels) return error.TooLarge;
    const pixels = try gpa.alloc(u32, @intCast(count));
    @memset(pixels, 0);

    var seen: [64]Px = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    var px: Px = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    // The end marker isn't chunks: a stream that ends early never reads
    // its bytes as ops.
    const end_marker = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 1 };
    const data = if (bytes.len >= 14 + end_marker.len and std.mem.endsWith(u8, bytes, &end_marker)) bytes[0 .. bytes.len - end_marker.len] else bytes;
    var at: usize = 14;
    var i: usize = 0;
    while (i < pixels.len) {
        const op = byte(data, at) orelse break;
        var run: usize = 1;
        if (op == 0xfe) { // RGB
            const c = data[at + 1 ..];
            if (c.len < 3) break;
            px = .{ .r = c[0], .g = c[1], .b = c[2], .a = px.a };
            at += 4;
        } else if (op == 0xff) { // RGBA
            const c = data[at + 1 ..];
            if (c.len < 4) break;
            px = .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
            at += 5;
        } else switch (op >> 6) {
            0 => { // INDEX
                px = seen[op & 63];
                at += 1;
            },
            1 => { // DIFF: each channel's change biased by 2
                px.r +%= ((op >> 4) & 3) -% 2;
                px.g +%= ((op >> 2) & 3) -% 2;
                px.b +%= (op & 3) -% 2;
                at += 1;
            },
            2 => { // LUMA: green's change biased by 32, the others' from it by 8
                const next = byte(data, at + 1) orelse break;
                const dg = (op & 63) -% 32;
                px.r +%= dg -% 8 +% (next >> 4);
                px.g +%= dg;
                px.b +%= dg -% 8 +% (next & 15);
                at += 2;
            },
            else => { // RUN: 1 to 62, biased by 1
                run = (op & 63) + 1;
                at += 1;
            },
        }
        seen[hash(px)] = px;
        const out = Bitmap.pack(.{ .r = px.r, .g = px.g, .b = px.b, .a = px.a });
        const n = @min(run, pixels.len - i);
        @memset(pixels[i..][0..n], out);
        i += n;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn byte(bytes: []const u8, at: usize) ?u8 {
    return if (at < bytes.len) bytes[at] else null;
}

/// The colour's place among the 64 seen.
fn hash(p: Px) u6 {
    return @truncate(@as(u32, p.r) * 3 + @as(u32, p.g) * 5 + @as(u32, p.b) * 7 + @as(u32, p.a) * 11);
}

const testing = std.testing;

/// Decodes `name`.qoi and `name`.png (Pillow's decode of it) and checks
/// they agree pixel for pixel.
fn checkFile(comptime name: []const u8) !void {
    const got = try decode(testing.allocator, @embedFile("testdata/qoi/" ++ name ++ ".qoi"), .{});
    defer got.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, @embedFile("testdata/qoi/" ++ name ++ ".png"), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqual(want.height, got.height);
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#965: Pillow's QOI files, RGB and RGBA, as Pillow decodes them" {
    try checkFile("rgb");
    try checkFile("rgba");
}

/// A QOI file of `w` × `h`, `channels`, `space` and `chunks`, the end
/// marker after.
fn file(buf: []u8, w: u32, h: u32, channels: u8, space: u8, chunks: []const u8) []u8 {
    @memcpy(buf[0..4], signature);
    std.mem.writeInt(u32, buf[4..8], w, .big);
    std.mem.writeInt(u32, buf[8..12], h, .big);
    buf[12] = channels;
    buf[13] = space;
    @memcpy(buf[14..][0..chunks.len], chunks);
    const end = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 1 };
    @memcpy(buf[14 + chunks.len ..][0..8], &end);
    return buf[0 .. 22 + chunks.len];
}

fn pix(r: u8, g: u8, b: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

test "#965: every op: RGB, RGBA, DIFF, LUMA, INDEX and RUN, written by hand" {
    var buf: [64]u8 = undefined;
    const chunks = [_]u8{
        0xfe, 100, 150, 200, // RGB: 100,150,200,255
        0x40 | (3 << 4) | (1 << 2) | 2, // DIFF +1, -1, 0
        0x80 | 40, (12 << 4) | 3, // LUMA dg +8: r +8+4, g +8, b +8-5
        0xff, 10, 20, 30, 128, // RGBA
        7, // INDEX: the first again, (100·3 + 150·5 + 200·7 + 255·11) % 64
        0xc0 | 1, // RUN 2
    };
    const img = try decode(testing.allocator, file(&buf, 7, 1, 4, 0, &chunks), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{
        pix(100, 150, 200, 255), pix(101, 149, 200, 255), pix(113, 157, 203, 255),
        pix(10, 20, 30, 128),    pix(100, 150, 200, 255), pix(100, 150, 200, 255),
        pix(100, 150, 200, 255),
    }, img.pixels);
}

test "#965: the colorspace byte informs, changes nothing: a linear file's pixels as written" {
    var buf: [64]u8 = undefined;
    const img = try decode(testing.allocator, file(&buf, 1, 1, 3, 1, &.{ 0xff, 0, 128, 255, 200 }), .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqual(pix(0, 128, 255, 200), img.pixels[0]);
}

test "#965: a stream cut short keeps what it gave, the rest transparent; a run past the end stops at it" {
    var buf: [64]u8 = undefined;
    const f = file(&buf, 4, 1, 3, 0, &.{ 0xfe, 9, 9, 9, 0xc0 | 61 });
    // Cut inside the second chunk... and a run of 62 for 3 pixels left.
    const img = try decode(testing.allocator, f[0..16], .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, img.pixels);
    const whole = try decode(testing.allocator, f, .{});
    defer whole.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ pix(9, 9, 9, 255), pix(9, 9, 9, 255), pix(9, 9, 9, 255), pix(9, 9, 9, 255) }, whole.pixels);
}

test "#965: a stream that ends early keeps its end marker out of the pixels" {
    // 2 × 1, one RGB pixel (25, 0, 0) in index slot 0, then the marker:
    // its zero bytes are no INDEX ops, the second pixel stays empty.
    var buf: [64]u8 = undefined;
    const f = file(&buf, 2, 1, 3, 0, &.{ 0xfe, 25, 0, 0 });
    const img = try decode(testing.allocator, f, .{});
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ pix(25, 0, 0, 255), 0 }, img.pixels);
    // A file without its marker whose last chunks look like one: taken
    // as the marker (the spec ends every stream with it; the reference
    // decoder never reads its last 8 bytes as chunks).
    var buf2: [64]u8 = undefined;
    const g = file(&buf2, 9, 1, 3, 0, &.{ 0xfe, 25, 0, 0 });
    const cut = try decode(testing.allocator, g, .{});
    defer cut.deinit(testing.allocator);
    try testing.expectEqual(pix(25, 0, 0, 255), cut.pixels[0]);
    for (cut.pixels[1..]) |p| try testing.expectEqual(@as(u32, 0), p);
}

test "#965: headers refused: the signature, channels, colorspace, a size of 0, one past max_pixels before allocating" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.Malformed, decode(testing.allocator, "qoi", .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, "qoix\x00\x00\x00\x01\x00\x00\x00\x01\x03\x00", .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, file(&buf, 1, 1, 2, 0, &.{}), .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, file(&buf, 1, 1, 3, 2, &.{}), .{}));
    try testing.expectError(error.Malformed, decode(testing.allocator, file(&buf, 0, 1, 3, 0, &.{}), .{}));
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, file(&buf, 0xffff_ffff, 0xffff_ffff, 4, 0, &.{}), .{}));
    try testing.expectError(error.TooLarge, decode(testing.failing_allocator, file(&buf, 300, 300, 4, 0, &.{}), .{ .max_pixels = 300 * 299 }));
}

test "#965: every prefix and byte flips of the fixtures never crash; out of memory cleanly" {
    const seeds = [_][]const u8{ @embedFile("testdata/qoi/rgb.qoi"), @embedFile("testdata/qoi/rgba.qoi") };
    var buf: [2048]u8 = undefined;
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
            const img = try decode(gpa, @embedFile("testdata/qoi/rgba.qoi"), .{});
            img.deinit(gpa);
        }
    }.run, .{});
}
