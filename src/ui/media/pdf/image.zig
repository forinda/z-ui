// SPDX-License-Identifier: MIT

//! Image XObjects (and inline images): samples to pixels. Components of
//! 1 to 16 bits through the image's color space and Decode array, JPEG
//! (DCTDecode) through zui's decoder, stencil masks painted in the fill
//! color, and transparency from a soft mask (SMask), a stencil (Mask) or
//! a range of colors (Mask array).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 8.9 Images, 11.6.5.3 Soft-mask images.
//!
//! Untrusted input: the size is capped before anything is allocated,
//! and short data leaves the missing samples at zero.
//! ponytail: JPXDecode (JPEG 2000), JBIG2Decode and CCITTFaxDecode
//! images aren't decoded (they're left out), nor CMYK JPEGs; a soft
//! mask's Matte is ignored.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const colorspace = @import("colorspace.zig");
const jpeg = @import("../jpeg.zig");
const icc = @import("../icc.zig");
const Color = @import("../../render/color.zig").Color;
const test_pdf = @import("test_pdf.zig");
const test_icc = @import("../test_icc.zig");
const testing = std.testing;

const Dict = syntax.Dict;

/// Decoded pixels: premultiplied 0xAARRGGBB, rows `width` apart, top row
/// first (the image's first row is its top).
pub const Image = struct { width: u32, height: u32, pixels: []u32 };

/// How much `decode` takes on.
pub const Options = struct {
    /// The most pixels an image (or its mask) may have.
    max_pixels: u64 = 1 << 26,
};

fn num(file: *File, d: Dict, key: []const u8) File.Error!?f64 {
    const v = (try file.resolve(d.get(key) orelse return null)).number() orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

fn flag(file: *File, d: Dict, key: []const u8) File.Error!bool {
    const v = try file.resolve(d.get(key) orelse return false);
    return v == .boolean and v.boolean;
}

/// Decodes the image `s` into pixels allocated with `a`. `resources`
/// names its color space if it's named; `fill` is a stencil mask's
/// color. Null when it can't be drawn.
pub fn decode(file: *File, a: std.mem.Allocator, s: syntax.Stream, resources: ?Dict, fill: Color, opts: Options) File.Error!?Image {
    return decodeAs(file, a, s, resources, fill, opts, false);
}

/// `alpha_only`: a soft mask: its gray values as alpha (in the blue
/// byte), and no mask of its own.
fn decodeAs(file: *File, a: std.mem.Allocator, s: syntax.Stream, resources: ?Dict, fill: Color, opts: Options, alpha_only: bool) File.Error!?Image {
    const d = s.dict;
    const wf = try num(file, d, "Width") orelse return null;
    const hf = try num(file, d, "Height") orelse return null;
    if (wf < 1 or hf < 1 or wf > 1 << 20 or hf > 1 << 20 or wf * hf > @as(f64, @floatFromInt(opts.max_pixels))) return null;
    const w: u32 = @intFromFloat(wf);
    const h: u32 = @intFromFloat(hf);
    const stencil = !alpha_only and try flag(file, d, "ImageMask");
    const bpc: u8 = if (stencil) 1 else switch (@as(i64, @intFromFloat(std.math.clamp(try num(file, d, "BitsPerComponent") orelse 8, 0, 64)))) {
        1, 2, 4, 8, 16 => |b| @intCast(b),
        else => return null,
    };
    const space: colorspace.Space = if (stencil) .gray else if (alpha_only) .gray else try colorspace.parse(file, a, d.get("ColorSpace") orelse .{ .name = "DeviceGray" }, resources) orelse return null;
    if (space == .pattern) return null;
    const n = space.components();
    const row = (@as(u64, w) * n * bpc + 7) / 8;
    // A PNG predictor adds a tag byte to each row.
    const decoded = file.decode(a, s, @intCast((row + 1) * h + 64)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // Pixels are page memory: held to what's left of its budget before
    // they're allocated, and charged.
    var pixels: []u32 = undefined;
    if (decoded.image) |img| {
        if (!std.mem.eql(u8, img.name, "DCTDecode")) return null;
        // Placed as stored: Exif orientation isn't part of PDF's image
        // model, and the color space is the PDF's, not an embedded
        // profile's.
        const j = jpeg.decode(a, decoded.data, .{ .max_pixels = @min(opts.max_pixels, file.page_left / 4), .orient = false, .profile = false }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        file.page_left -|= j.pixels.len * 4;
        if (j.width != w or j.height != h) return .{ .width = j.width, .height = j.height, .pixels = j.pixels };
        pixels = j.pixels;
        if (n == 1) {
            // Gray: through the Decode array (the decoder's gray is in
            // each channel).
            const dec = (try decodeArray(file, d, 1, space, 255))[0];
            if (dec[0] != 0 or dec[1] != 1) for (pixels) |*p| {
                const v = dec[0] + @as(f32, @floatFromInt(p.* & 0xff)) / 255 * (dec[1] - dec[0]);
                const g: u32 = byteOf(v);
                p.* = 0xff000000 | g << 16 | g << 8 | g;
            };
        }
        if (space == .profiled and !alpha_only) space.profiled.mapPixels(pixels);
        if (alpha_only) for (pixels) |*p| {
            p.* &= 0xff;
        };
    } else {
        const count = @as(usize, w) * h;
        if (count > file.page_left / 4) return null;
        file.page_left -= count * 4;
        pixels = try a.alloc(u32, count);
        try samples(file, d, decoded.data, w, h, n, bpc, space, stencil, fill, alpha_only, pixels);
    }
    if (alpha_only or stencil) return .{ .width = w, .height = h, .pixels = pixels };

    // Transparency: a soft mask, else a stencil or a color key.
    if (d.get("SMask")) |sm| {
        const ms = try file.resolve(sm);
        if (ms == .stream) if (try decodeAs(file, a, ms.stream, resources, fill, opts, true)) |mask| applyAlpha(pixels, w, h, mask, false);
    } else if (d.get("Mask")) |m| switch (try file.resolve(m)) {
        // A stencil (an image mask, so it has no mask of its own):
        // painted samples (alpha 255) are where the image shows.
        .stream => |ms| if (try flag(file, ms.dict, "ImageMask")) {
            if (try decodeAs(file, a, ms, resources, .{ .r = 0, .g = 0, .b = 0 }, opts, false)) |mk| applyAlpha(pixels, w, h, mk, true);
        },
        // ponytail: a color key on a JPEG isn't applied; it would compare
        // the decoded samples, which the JPEG decoder doesn't give.
        .array => |keys| if (decoded.image == null) try colorKey(file, d, decoded.data, w, h, n, bpc, keys, pixels),
        else => {},
    };
    return .{ .width = w, .height = h, .pixels = pixels };
}

/// The sample at bit `at`, `bits` wide; 0 past the end.
fn read(data: []const u8, at: u64, bits: u8) u32 {
    if (bits == 8) return if (at / 8 < data.len) data[@intCast(at / 8)] else 0;
    if (bits == 16) {
        const i = at / 8;
        return if (i + 1 < data.len) @as(u32, data[@intCast(i)]) << 8 | data[@intCast(i + 1)] else 0;
    }
    const i = at / 8;
    if (i >= data.len) return 0;
    const shift: u3 = @intCast(8 - bits - at % 8);
    return (data[@intCast(i)] >> shift) & ((@as(u32, 1) << @intCast(bits)) - 1);
}

/// The Decode array: each component's [min, max], by default the
/// space's own (indices 0 to `maxv`, Lab's L* 0–100 and a*, b* ranges,
/// else 0–1).
fn decodeArray(file: *File, d: Dict, n: usize, space: colorspace.Space, maxv: f32) File.Error![colorspace.max_components][2]f32 {
    var dec: [colorspace.max_components][2]f32 = @splat(.{ 0, 1 });
    switch (space) {
        .indexed => dec[0] = .{ 0, maxv },
        .lab => |l| dec[0..3].* = .{ .{ 0, 100 }, .{ l.range[0], l.range[1] }, .{ l.range[2], l.range[3] } },
        else => {},
    }
    const arr = try file.resolve(d.get("Decode") orelse .null);
    if (arr == .array and arr.array.len >= 2 * n) for (0..n) |k| {
        for (0..2) |j| if ((try file.resolve(arr.array[2 * k + j])).number()) |v| if (std.math.isFinite(v)) {
            dec[k][j] = @floatCast(v);
        };
    };
    return dec;
}

fn samples(file: *File, d: Dict, data: []const u8, w: u32, h: u32, n: usize, bpc: u8, space: colorspace.Space, stencil: bool, fill: Color, alpha_only: bool, pixels: []u32) File.Error!void {
    const maxv: f32 = @floatFromInt((@as(u32, 1) << @intCast(bpc)) - 1);
    const dec = try decodeArray(file, d, n, space, maxv);
    // One component of at most 8 bits: a table of every value's pixel.
    var table: ?[256]u32 = null;
    if (n == 1 and bpc <= 8) {
        var t: [256]u32 = undefined;
        for (0..@as(usize, 1) << @intCast(bpc)) |v| {
            const x = dec[0][0] + @as(f32, @floatFromInt(v)) * (dec[0][1] - dec[0][0]) / maxv;
            t[v] = if (stencil) (if (x < 0.5) argb(fill, 255) else 0) else if (alpha_only) byteOf(x) else argb(space.color(&.{x}), 255);
        }
        table = t;
    }
    const row_bits = ((@as(u64, w) * n * bpc + 7) / 8) * 8;
    for (0..h) |y| for (0..w) |x| {
        const at = y * row_bits + x * n * bpc;
        if (table) |t| {
            pixels[y * w + x] = t[read(data, at, bpc)];
            continue;
        }
        var c: [colorspace.max_components]f32 = undefined;
        for (0..n) |k| {
            const v: f32 = @floatFromInt(read(data, at + k * bpc, bpc));
            c[k] = dec[k][0] + v * (dec[k][1] - dec[k][0]) / maxv;
        }
        pixels[y * w + x] = if (alpha_only) byteOf(c[0]) else argb(space.color(c[0..n]), 255);
    };
}

fn byteOf(x: f32) u32 {
    return @intFromFloat(@round(std.math.clamp(if (std.math.isFinite(x)) x else 0, 0, 1) * 255));
}

fn argb(c: Color, a: u32) u32 {
    return a << 24 | @as(u32, c.r) << 16 | @as(u32, c.g) << 8 | c.b;
}

/// Scales `mask` over the image (nearest sample) and multiplies its
/// alpha in. `stencil`: the mask's own alpha; else its low byte (gray).
fn applyAlpha(pixels: []u32, w: u32, h: u32, mask: Image, stencil: bool) void {
    for (0..h) |y| for (0..w) |x| {
        const mx = x * mask.width / w;
        const my = y * mask.height / h;
        const m = mask.pixels[my * mask.width + mx];
        const alpha: u32 = if (stencil) m >> 24 else m & 0xff;
        const p = pixels[y * w + x];
        pixels[y * w + x] = premultiply(p, alpha * (p >> 24) / 255);
    };
}

fn premultiply(p: u32, a: u32) u32 {
    const r = (p >> 16 & 0xff) * a / 255;
    const g = (p >> 8 & 0xff) * a / 255;
    const b = (p & 0xff) * a / 255;
    return a << 24 | r << 16 | g << 8 | b;
}

/// Pixels whose raw components all fall in the key ranges are cut out.
fn colorKey(file: *File, d: Dict, data: []const u8, w: u32, h: u32, n: usize, bpc: u8, keys: []const syntax.Object, pixels: []u32) File.Error!void {
    _ = d;
    if (keys.len < 2 * n) return;
    var ranges: [colorspace.max_components][2]f64 = undefined;
    for (0..n) |k| for (0..2) |j| {
        ranges[k][j] = (try file.resolve(keys[2 * k + j])).number() orelse return;
    };
    const row_bits = ((@as(u64, w) * n * bpc + 7) / 8) * 8;
    for (0..h) |y| for (0..w) |x| {
        const at = y * row_bits + x * n * bpc;
        const inside = for (0..n) |k| {
            const v: f64 = @floatFromInt(read(data, at + k * bpc, bpc));
            if (v < ranges[k][0] or v > ranges[k][1]) break false;
        } else true;
        if (inside) pixels[y * w + x] = 0;
    };
}

fn testImage(arena: *std.heap.ArenaAllocator, objects: []const []const u8, fill: Color) !?Image {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    const file = try a.create(File);
    file.* = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    const s = try file.resolve(.{ .ref = .{ .num = 2, .gen = 0 } });
    if (s != .stream) return error.TestNoStream;
    return decode(file, a, s.stream, null, fill, .{});
}

fn imageStream(a: std.mem.Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Image {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

const red: Color = .{ .r = 255, .g = 0, .b = 0 };

test "RGB, gray and indexed samples, with Decode arrays" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rgb = (try testImage(&arena, &.{try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\x00\x00\x00\xff\x00")}, red)).?;
    try testing.expectEqual(2, rgb.width);
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff00ff00 }, rgb.pixels);
    const gray = (try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1", "\xa0\x50")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xffffffff, 0xff000000, 0xffffffff, 0xff000000, 0xff000000, 0xffffffff, 0xff000000, 0xffffffff }, gray.pixels);
    const inv = (try testImage(&arena, &.{try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 1 /Decode [1 0]", "\x80")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0xffffffff }, inv.pixels);
    const idx = (try testImage(&arena, &.{try imageStream(a, "/Width 3 /Height 1 /ColorSpace [/Indexed /DeviceRGB 2 <0000ffff000000ff00>] /BitsPerComponent 2", "\x18")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xff0000ff, 0xffff0000, 0xff00ff00 }, idx.pixels);
    const deep = (try testImage(&arena, &.{try imageStream(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 16", "\xff\xff")}, red)).?;
    try testing.expectEqualSlices(u32, &.{0xffffffff}, deep.pixels);
}

test "stencil masks, soft masks and color key masks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stencil = (try testImage(&arena, &.{try imageStream(a, "/Width 2 /Height 1 /ImageMask true", "\x40")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0 }, stencil.pixels);
    const soft = (try testImage(&arena, &.{
        try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 3 0 R", "\xff\x00\x00\x00\xff\x00"),
        try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\xff\x80"),
    }, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0x80008000 }, soft.pixels);
    const keyed = (try testImage(&arena, &.{try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Mask [250 255 0 0 0 0]", "\xff\x00\x00\x00\xff\x00")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0, 0xff00ff00 }, keyed.pixels);
    const masked = (try testImage(&arena, &.{
        try imageStream(a, "/Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Mask 3 0 R", "\xff\x00\x00\x00\xff\x00"),
        try imageStream(a, "/Width 1 /Height 1 /ImageMask true", "\x80"),
    }, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, masked.pixels); // 1: masked out, stretched over both
}

test "JPEG through zui's decoder; other image codecs left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @embedFile("../testdata/jpeg/g444.jpg");
    const want = try jpeg.decode(a, bytes, .{});
    const got = (try testImage(&arena, &.{try imageStream(a, try std.fmt.allocPrint(a, "/Width {d} /Height {d} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode", .{ want.width, want.height }), bytes)}, red)).?;
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
    try testing.expectEqual(null, try testImage(&arena, &.{try imageStream(a, "/Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /JPXDecode", "xx")}, red));
}

test "a JPEG's colors are its PDF color space's: an ICCBased profile applies, the file's own doesn't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @embedFile("../testdata/jpeg/g444.jpg");
    const want = try jpeg.decode(a, bytes, .{});
    var buf: [1024]u8 = undefined;
    const prof = test_icc.adobeRgb(&buf);
    // The profile in an APP2 segment after SOI.
    var seg: [2 + 2 + 14]u8 = undefined;
    seg[0..2].* = .{ 0xff, 0xe2 };
    std.mem.writeInt(u16, seg[2..4], @intCast(2 + 14 + prof.len), .big);
    @memcpy(seg[4..16], "ICC_PROFILE\x00");
    seg[16..18].* = .{ 1, 1 };
    const tagged = try std.mem.concat(a, u8, &.{ bytes[0..2], &seg, prof, bytes[2..] });
    const dims = try std.fmt.allocPrint(a, "/Width {d} /Height {d} /BitsPerComponent 8 /Filter /DCTDecode", .{ want.width, want.height });
    const plain = (try testImage(&arena, &.{try imageStream(a, try std.fmt.allocPrint(a, "{s} /ColorSpace /DeviceRGB", .{dims}), tagged)}, red)).?;
    try testing.expectEqualSlices(u32, want.pixels, plain.pixels);
    const t = icc.Transform.init(try icc.parse(prof));
    const mapped = try a.dupe(u32, want.pixels);
    t.mapPixels(mapped);
    const got = (try testImage(&arena, &.{
        try imageStream(a, try std.fmt.allocPrint(a, "{s} /ColorSpace [/ICCBased 3 0 R]", .{dims}), bytes),
        try std.fmt.allocPrint(a, "<< /N 3 /Length {d} >>\nstream\n{s}\nendstream", .{ prof.len, prof }),
    }, red)).?;
    try testing.expectEqualSlices(u32, mapped, got.pixels);
}

test "too big, too short, nonsense: null or zeros, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(null, try testImage(&arena, &.{try imageStream(a, "/Width 100000 /Height 100000 /ColorSpace /DeviceGray /BitsPerComponent 8", "")}, red));
    const short = (try testImage(&arena, &.{try imageStream(a, "/Width 2 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8", "\xff")}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xffffffff, 0xff000000, 0xff000000, 0xff000000 }, short.pixels);
    var prng: std.Random.DefaultPrng = .init(2396);
    const r = prng.random();
    const seeds = [_][]const u8{
        "/Width 3 /Height 2 /ColorSpace [/Indexed /DeviceRGB 1 <ff00000000ff>] /BitsPerComponent 4 /Decode [0 15] /SMask 3 0 R",
        "/Width 2 /Height 3 /ImageMask true /Decode [1 0]",
        "/Width 2 /Height 2 /ColorSpace /DeviceCMYK /BitsPerComponent 2 /Mask [0 1 0 1 0 1 0 1]",
    };
    for (0..2000) |k| {
        _ = arena.reset(.retain_capacity);
        const aa = arena.allocator();
        const dict = try aa.dupe(u8, seeds[k % seeds.len]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| dict[r.uintLessThan(usize, dict.len)] = "<>[]/ 0189-.Rtf"[r.uintLessThan(usize, 15)];
        var data: [16]u8 = undefined;
        r.bytes(&data);
        _ = testImage(&arena, &.{
            try imageStream(aa, dict, data[0..r.uintLessThan(usize, 17)]),
            try imageStream(aa, "/Width 5 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x01\x02"),
        }, red) catch {};
    }
}

test "a mask that masks itself; a color key on a JPEG leaves its pixels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try testImage(&arena, &.{try imageStream(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask 2 0 R", "A")}, red);
    const bytes = @embedFile("../testdata/jpeg/g444.jpg");
    const want = try jpeg.decode(a, bytes, .{});
    // ponytail'd: a color key on a JPEG isn't applied (it would need the samples).
    const got = (try testImage(&arena, &.{try imageStream(a, try std.fmt.allocPrint(a, "/Width {d} /Height {d} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Mask [0 255 0 255 0 255]", .{ want.width, want.height }), bytes)}, red)).?;
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "review of #369: pixels are held to the page's budget before they're allocated; other codecs allocate nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gray = try a.alloc(u8, 100 * 100);
    @memset(gray, 0x80);
    const all = [_][]const u8{
        "<< /Type /Catalog /Pages 99 0 R >>",
        try imageStream(a, "/Width 100 /Height 100 /ColorSpace /DeviceGray /BitsPerComponent 8", gray),
        try imageStream(a, "/Width 1000 /Height 1000 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /JPXDecode", "not really"),
    };
    var file = try File.open(a, try test_pdf.build(a, .{ .objects = &all }), .{});
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var page: std.heap.ArenaAllocator = .init(counting.allocator());
    defer page.deinit();
    const raw = (try file.resolve(.{ .ref = .{ .num = 2, .gen = 0 } })).stream;
    const jpx = (try file.resolve(.{ .ref = .{ .num = 3, .gen = 0 } })).stream;

    file.beginPage(1000);
    try testing.expectEqual(null, try decode(&file, page.allocator(), raw, null, red, .{}));
    try testing.expect(counting.allocated_bytes < 1000);
    file.beginPage(1 << 20);
    try testing.expectEqual(null, try decode(&file, page.allocator(), jpx, null, red, .{}));
    try testing.expect(counting.allocated_bytes < 1 << 16);
    const img = (try decode(&file, page.allocator(), raw, null, red, .{})).?;
    try testing.expectEqual(100 * 100, img.pixels.len);
    try testing.expectEqual((1 << 20) - 100 * 100 * 4, file.page_left); // charged as allocated
}

const test_jpeg = @import("../test_jpeg.zig");

/// A gray 24×16 JPEG: blocks of gray 0, 40, 80 over 120, 160, 200;
/// `prefix` put after SOI.
fn grayJpeg(prefix: []const u8) ![]u8 {
    var c: [6 * 64]i16 = @splat(0);
    for (0..6) |b| c[b * 64] = 8 * (@as(i16, @intCast(b)) * 40 - 128);
    return test_jpeg.encode(testing.allocator, .{ .width = 24, .height = 16, .comps = &.{.{ .id = 1 }}, .qt = &.{@splat(1)}, .coefs = &.{&c}, .prefix = prefix });
}

test "review of #369: a JPEG is placed as stored; its Exif orientation isn't PDF's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [64]u8 = undefined;
    const bytes = try grayJpeg(test_jpeg.exif(&buf, 6, false));
    defer testing.allocator.free(bytes);
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 24 /Height 16 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode", bytes)}, red)).?;
    try testing.expectEqual(24, img.width);
    try testing.expectEqual(0xff000000, img.pixels[0]); // block 0, top left
}

test "review of #369: a gray JPEG takes its Decode array" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try grayJpeg("");
    defer testing.allocator.free(bytes);
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 24 /Height 16 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode /Decode [1 0]", bytes)}, red)).?;
    try testing.expectEqual(0xffffffff, img.pixels[0]); // black, inverted
    try testing.expectEqual(0xff373737, img.pixels[16 * 24 - 1]); // 200 inverted
}

test "review of #369: a Lab image's samples span its Range by default" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 1 /Height 1 /ColorSpace [/Lab << /WhitePoint [0.9505 1 1.089] /Range [0 100 0 100] >>] /BitsPerComponent 8", "\xff\x00\x00")}, red)).?;
    try testing.expectEqual(0xffffffff, img.pixels[0]); // L 100, a 0, b 0: white
}

test "review of #369: a PNG predictor's row tags fit in what an image may inflate to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 1×100 gray, each row a None tag and its sample, in a stored zlib block.
    var raw: [200]u8 = undefined;
    for (0..100) |y| raw[2 * y ..][0..2].* = .{ 0, 0xff };
    var z: std.ArrayList(u8) = .empty;
    try z.appendSlice(a, &.{ 0x78, 0x01, 1, 200, 0, 55, 255 });
    try z.appendSlice(a, &raw);
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(&raw), .big);
    try z.appendSlice(a, &adler);
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 1 /Height 100 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode /DecodeParms << /Predictor 15 /Columns 1 >>", z.items)}, red)).?;
    try testing.expectEqual(0xffffffff, img.pixels[99]);
}
