// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! PNG for golden images: write a Bitmap as a PNG, read it back.
//!
//! Spec: PNG (Third Edition), https://www.w3.org/TR/png-3/; zlib, RFC 1950;
//! DEFLATE stored blocks, RFC 1951 §3.2.4.
//!
//! A PNG is an 8-byte signature followed by chunks (length, type, data,
//! CRC-32). IHDR gives the size and pixel format, IDAT chunks hold the
//! zlib-compressed rows, IEND ends the file. Each row starts with a filter
//! byte. We write 8-bit RGBA (color type 6), straight (not premultiplied)
//! alpha as PNG requires, filter 0 (none) and DEFLATE "stored" blocks:
//! no compression, so no compressor to write. Any image viewer opens it.
//!
//! The reader is untrusted-input safe: every length is checked and a
//! malformed file returns an error.

const std = @import("std");
const Bitmap = @import("Bitmap.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge } || std.mem.Allocator.Error;

/// A decoded image, pixels in Bitmap layout: premultiplied 0xAARRGGBB,
/// rows `width` apart.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn deinit(img: Image, gpa: std.mem.Allocator) void {
        gpa.free(img.pixels);
    }

    /// The pixels as a Bitmap sharing the same memory.
    pub fn bitmap(img: Image) Bitmap {
        return .{ .pixels = img.pixels, .width = @intCast(img.width), .height = @intCast(img.height), .stride = img.width };
    }
};

const signature = "\x89PNG\r\n\x1a\n";

/// Largest image `decode` accepts, in pixels (64 Mi: 8192 × 8192).
const max_pixels = 1 << 26;

/// Most bytes one DEFLATE stored block holds.
const max_stored = 65535;

/// Size of the file `encode` writes for a w × h image.
fn encodedLen(w: usize, h: usize) usize {
    return signature.len + (12 + 13) + (12 + zlibLen(h * (1 + 4 * w))) + 12;
}

/// zlib header, one 5-byte header per stored block, data, Adler-32.
fn zlibLen(raw_len: usize) usize {
    return 2 + (raw_len + max_stored - 1) / max_stored * 5 + raw_len + 4;
}

/// Largest file `encode` writes (and `decode` reads): a 1-pixel-wide
/// image has the most filter bytes per pixel.
pub const max_encoded_len = encodedLen(1, max_pixels);

/// Encodes `b` as a PNG file. Caller owns the returned bytes. PNG has no
/// empty images, and images over `max_pixels` would not decode, so both
/// are refused.
pub fn encode(gpa: std.mem.Allocator, b: Bitmap) Error![]u8 {
    if (b.width <= 0 or b.height <= 0) return error.Unsupported;
    const w: usize = @intCast(b.width);
    const h: usize = @intCast(b.height);
    if (w * h > max_pixels) return error.TooLarge;
    const raw_len = h * (1 + 4 * w);
    const zlib_len = zlibLen(raw_len);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, encodedLen(w, h));
    out.appendSliceAssumeCapacity(signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8 bits, RGBA, deflate, filter set 0, no interlace
    chunk(&out, "IHDR", &ihdr);

    // IDAT: a zlib stream of stored blocks over the filtered rows.
    const idat_start = out.items.len;
    appendU32(&out, @intCast(zlib_len));
    out.appendSliceAssumeCapacity("IDAT");
    out.appendSliceAssumeCapacity(&.{ 0x78, 0x01 }); // deflate, 32K window, no dictionary
    var adler: std.hash.Adler32 = .{};
    var left = raw_len;
    var in_block: usize = 0; // bytes still to write in the current block
    for (0..h) |y| {
        const row = b.pixels[y * b.stride ..][0..w];
        // One filter byte (0: none), then RGBA per pixel.
        var buf: [1 + 4 * 64]u8 = undefined;
        buf[0] = 0;
        var n: usize = 1;
        var x: usize = 0;
        while (true) {
            while (x < w and n + 4 <= buf.len) : (x += 1) {
                buf[n..][0..4].* = toStraight(row[x]);
                n += 4;
            }
            var piece: []const u8 = buf[0..n];
            while (piece.len > 0) {
                if (in_block == 0) {
                    in_block = @min(left, max_stored);
                    left -= in_block;
                    out.appendAssumeCapacity(@intFromBool(left == 0)); // BFINAL, BTYPE 00
                    appendU16le(&out, @intCast(in_block));
                    appendU16le(&out, ~@as(u16, @intCast(in_block)));
                }
                const take = @min(piece.len, in_block);
                out.appendSliceAssumeCapacity(piece[0..take]);
                adler.update(piece[0..take]);
                in_block -= take;
                piece = piece[take..];
            }
            if (x == w) break;
            n = 0;
        }
    }
    appendU32(&out, adler.adler);
    appendU32(&out, std.hash.Crc32.hash(out.items[idat_start + 4 ..]));

    chunk(&out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) void {
    appendU32(out, @intCast(data.len));
    const start = out.items.len;
    out.appendSliceAssumeCapacity(kind);
    out.appendSliceAssumeCapacity(data);
    appendU32(out, std.hash.Crc32.hash(out.items[start..]));
}

fn appendU32(out: *std.ArrayList(u8), v: u32) void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    out.appendSliceAssumeCapacity(&b);
}

fn appendU16le(out: *std.ArrayList(u8), v: u16) void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    out.appendSliceAssumeCapacity(&b);
}

/// Decodes a PNG written by `encode`. Caller frees with `Image.deinit`.
///
/// ponytail: reads only what `encode` writes: 8-bit RGBA, no interlace,
/// filter 0 on every row and stored (uncompressed) DEFLATE blocks. A
/// golden re-saved by another tool is `error.Unsupported`; teach `inflate`
/// Huffman blocks and `unfilter` the other four filters if that matters.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], signature)) return error.Malformed;

    var width: u32 = 0;
    var height: u32 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var pos: usize = signature.len;
    var first = true;
    while (true) {
        if (bytes.len - pos < 12) return error.Malformed;
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (len > bytes.len - pos - 12) return error.Malformed;
        const kind = bytes[pos + 4 ..][0..4];
        const data = bytes[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, bytes[pos + 8 + len ..][0..4], .big);
        if (crc != std.hash.Crc32.hash(bytes[pos + 4 .. pos + 8 + len])) return error.Malformed;
        pos += 12 + len;

        if (first != std.mem.eql(u8, kind, "IHDR")) return error.Malformed;
        if (first) {
            first = false;
            if (len != 13) return error.Malformed;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            if (width == 0 or height == 0 or width > 1 << 31 or height > 1 << 31) return error.Malformed;
            if (@as(u64, width) * height > max_pixels) return error.TooLarge;
            if (data[10] != 0 or data[11] != 0) return error.Malformed; // compression, filter method
            if (data[8] != 8 or data[9] != 6 or data[12] != 0) return error.Unsupported;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        } else if (kind[0] & 0x20 == 0) {
            return error.Unsupported; // unknown critical chunk
        }
    }

    const w: usize = width;
    const h: usize = height;
    const raw = try gpa.alloc(u8, h * (1 + 4 * w));
    defer gpa.free(raw);
    try inflateStored(idat.items, raw);

    const pixels = try gpa.alloc(u32, w * h);
    errdefer gpa.free(pixels);
    for (0..h) |y| {
        const row = raw[y * (1 + 4 * w) ..][0 .. 1 + 4 * w];
        if (row[0] != 0) return error.Unsupported;
        for (0..w) |x| pixels[y * w + x] = toPremultiplied(row[1 + 4 * x ..][0..4].*);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// Unpacks a zlib stream (RFC 1950) of stored DEFLATE blocks into `out`,
/// which must come out exactly full.
fn inflateStored(z: []const u8, out: []u8) Error!void {
    if (z.len < 2) return error.Malformed;
    const cmf = z[0];
    const flg = z[1];
    if (cmf & 0x0f != 8 or cmf >> 4 > 7 or (@as(u16, cmf) << 8 | flg) % 31 != 0) return error.Malformed;
    if (flg & 0x20 != 0) return error.Unsupported; // preset dictionary
    var pos: usize = 2;
    var n: usize = 0;
    while (true) {
        if (pos >= z.len) return error.Malformed;
        const head = z[pos];
        if ((head >> 1) & 3 != 0) return error.Unsupported; // compressed block
        if (z.len - pos < 5) return error.Malformed;
        const len = std.mem.readInt(u16, z[pos + 1 ..][0..2], .little);
        const nlen = std.mem.readInt(u16, z[pos + 3 ..][0..2], .little);
        if (len != ~nlen) return error.Malformed;
        pos += 5;
        if (z.len - pos < len or out.len - n < len) return error.Malformed;
        @memcpy(out[n..][0..len], z[pos..][0..len]);
        n += len;
        pos += len;
        if (head & 1 != 0) break;
    }
    if (n != out.len or z.len - pos != 4) return error.Malformed;
    if (std.mem.readInt(u32, z[pos..][0..4], .big) != std.hash.Adler32.hash(out)) return error.Malformed;
}

/// Premultiplied ARGB to straight RGBA bytes.
fn toStraight(p: u32) [4]u8 {
    const a: u32 = p >> 24;
    if (a == 0) return .{ 0, 0, 0, 0 };
    const un = struct {
        fn f(v: u32, alpha: u32) u8 {
            return @intCast(@min(255, ((v & 0xff) * 255 + alpha / 2) / alpha));
        }
    }.f;
    return .{ un(p >> 16, a), un(p >> 8, a), un(p, a), @intCast(a) };
}

/// Straight RGBA bytes to premultiplied ARGB.
fn toPremultiplied(rgba: [4]u8) u32 {
    return Bitmap.pack(.{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] });
}

const testing = std.testing;

/// A 3×2 bitmap with opaque, translucent and transparent pixels.
fn sample(px: *[6]u32) Bitmap {
    px.* = .{ 0xff112233, 0x80400000, 0x00000000, 0xffffffff, 0x01010101, 0xc0102030 };
    return .{ .pixels = px, .width = 3, .height = 2, .stride = 3 };
}

test "premultiplied pixels survive the trip through straight alpha" {
    for (0..256) |a| for (0..a + 1) |v| {
        const c: u32 = @intCast(v);
        const p: u32 = @as(u32, @intCast(a)) << 24 | c << 16 | c << 8 | c;
        try testing.expectEqual(p, toPremultiplied(toStraight(p)));
    };
}

test "straight alpha is what PNG stores" {
    try testing.expectEqual([4]u8{ 0xff, 0, 0, 0x80 }, toStraight(0x80800000));
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, toStraight(0));
}

test "encode writes signature, IHDR and IEND" {
    var px: [6]u32 = undefined;
    const png = try encode(testing.allocator, sample(&px));
    defer testing.allocator.free(png);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x0dIHDR" ++ "\x00\x00\x00\x03\x00\x00\x00\x02\x08\x06\x00\x00\x00", png[8..29]);
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00IEND\xae\x42\x60\x82", png[png.len - 12 ..]);
}

test "encode then decode gives the same pixels" {
    var px: [6]u32 = undefined;
    const png = try encode(testing.allocator, sample(&px));
    defer testing.allocator.free(png);
    const img = try decode(testing.allocator, png);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(3, img.width);
    try testing.expectEqual(2, img.height);
    try testing.expectEqualSlices(u32, &px, img.pixels);
}

test "encode reads only the bitmap's view, not the rest of each row" {
    var px: [8]u32 = .{ 1, 2, 0xdeadbeef, 0xdeadbeef, 3, 4, 0xdeadbeef, 0xdeadbeef };
    for (&px) |*p| p.* |= 0xff000000;
    const b: Bitmap = .{ .pixels = &px, .width = 2, .height = 2, .stride = 4 };
    const png = try encode(testing.allocator, b);
    defer testing.allocator.free(png);
    const img = try decode(testing.allocator, png);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ px[0], px[1], px[4], px[5] }, img.pixels);
}

test "images bigger than one stored block round-trip" {
    // One stored block holds 65535 bytes; 200×100 RGBA rows need two.
    const pixels = try testing.allocator.alloc(u32, 200 * 100);
    defer testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = 0xff000000 | (@as(u32, @truncate(i *% 2654435761)) & 0xffffff);
    const png = try encode(testing.allocator, .{ .pixels = pixels, .width = 200, .height = 100, .stride = 200 });
    defer testing.allocator.free(png);
    const img = try decode(testing.allocator, png);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, pixels, img.pixels);
}

test "every truncated file is an error" {
    var px: [6]u32 = undefined;
    const png = try encode(testing.allocator, sample(&px));
    defer testing.allocator.free(png);
    for (0..png.len) |n| {
        if (decode(testing.allocator, png[0..n])) |img| {
            img.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "a flipped byte anywhere is caught" {
    var px: [6]u32 = undefined;
    const png = try encode(testing.allocator, sample(&px));
    defer testing.allocator.free(png);
    for (0..png.len) |i| {
        png[i] ^= 0x01;
        defer png[i] ^= 0x01;
        if (decode(testing.allocator, png)) |img| {
            img.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "compressed or non-RGBA files are unsupported" {
    var px: [6]u32 = undefined;
    const png = try encode(testing.allocator, sample(&px));
    defer testing.allocator.free(png);
    // Same file claiming color type 2 (RGB), CRC fixed up.
    png[8 + 8 + 9] = 2;
    std.mem.writeInt(u32, png[29..33], std.hash.Crc32.hash(png[12..29]), .big);
    try testing.expectError(error.Unsupported, decode(testing.allocator, png));
}

test "empty bitmaps cannot be encoded" {
    var px: [1]u32 = .{0};
    try testing.expectError(error.Unsupported, encode(testing.allocator, .{ .pixels = &px, .width = 0, .height = 1, .stride = 1 }));
    try testing.expectError(error.Unsupported, encode(testing.allocator, .{ .pixels = &px, .width = 1, .height = 0, .stride = 1 }));
}

test "encode refuses images decode would refuse" {
    // Checked before any pixel is read, so no pixels are needed.
    const b: Bitmap = .{ .pixels = &.{}, .width = 1 << 12, .height = (max_pixels >> 12) + 1, .stride = 1 << 12 };
    try testing.expectError(error.TooLarge, encode(testing.allocator, b));
}

test "the largest encodable file fits max_encoded_len" {
    try testing.expect(encodedLen(1, max_pixels) <= max_encoded_len);
    try testing.expect(encodedLen(max_pixels, 1) <= max_encoded_len);
}
