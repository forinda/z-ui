// SPDX-License-Identifier: MIT

//! Image XObjects (and inline images): samples to pixels. Components of
//! 1 to 16 bits through the image's color space and Decode array, JPEG
//! (DCTDecode) and JPEG 2000 (JPXDecode) through zui's decoders, scans
//! (CCITTFaxDecode, JBIG2Decode) through `ccitt.zig` and `jbig2.zig`
//! into 1-bit samples, stencil masks
//! painted in the fill color, and transparency from a soft mask (SMask),
//! a stencil (Mask) or a range of colors (Mask array).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 8.9 Images, 11.6.5.3 Soft-mask images
//! (SMaskInData), 7.4.6, 7.4.7, 7.4.9 (JPXDecode: the color space and
//! bits from the file unless the dictionary names a space; an Indexed
//! space takes component 0's values as they are, as pdfium does).
//!
//! Untrusted input: the size is capped before anything is allocated,
//! and short data leaves the missing samples at zero.
//! ponytail: CMYK JPEGs aren't decoded; a soft mask's Matte is ignored;
//! a JPX image can't be a stencil (ImageMask) and takes no color key.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const colorspace = @import("colorspace.zig");
const jpeg = @import("../jpeg.zig");
const ccitt = @import("ccitt.zig");
const filters = @import("filters.zig");
const jbig2 = @import("jbig2.zig");
const jpeg2000 = @import("../jpeg2000/jpeg2000.zig");
const Bitmap = @import("../../render/Bitmap.zig");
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
    const last = try lastFilter(file, s);
    if (last != null and std.mem.eql(u8, last.?, "JPXDecode")) {
        const img = try jpxImage(file, a, s, w, h, resources, opts, alpha_only) orelse return null;
        if (!alpha_only) try transparency(file, a, d, resources, fill, opts, img.pixels, img.width, img.height, null);
        return img;
    }
    const stencil = !alpha_only and try flag(file, d, "ImageMask");
    const bpc: u8 = if (stencil) 1 else switch (@as(i64, @intFromFloat(std.math.clamp(try num(file, d, "BitsPerComponent") orelse 8, 0, 64)))) {
        1, 2, 4, 8, 16 => |b| @intCast(b),
        else => return null,
    };
    const space: colorspace.Space = if (stencil) .gray else if (alpha_only) .gray else try colorspace.parse(file, a, d.get("ColorSpace") orelse .{ .name = "DeviceGray" }, resources) orelse return null;
    if (space == .pattern) return null;
    const n = space.components();
    const row = (@as(u64, w) * n * bpc + 7) / 8;
    // A PNG predictor adds a tag byte to each row. A scan's coded data
    // can be bigger than its samples, never past a byte a pixel and a
    // line's EOL and padding (fax's worst, single-pixel runs, is under
    // 5 bits a pixel), plus `scan_slack`; JBIG2's segment headers too
    // (`jbig2_slack`).
    const limit: usize = if (last != null and isScan(last.?))
        @intCast(@min(@as(u64, file.page_left), @as(u64, w) * h + 4 * @as(u64, h) + scan_slack + @as(u64, if (std.mem.eql(u8, last.?, "JBIG2Decode")) jbig2_slack else 0)))
    else
        @intCast((row + 1) * h + 64);
    const decoded = file.decode(a, s, limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // A scan's codec gives 1-bit samples, read as any others; they're
    // page memory too.
    var data = decoded.data;
    var codec = decoded.image;
    if (codec) |img| if (isScan(img.name)) {
        if (bpc != 1 or n != 1) return null;
        // Coded data straight from the file isn't held by `decode`.
        if (data.len > limit) return null;
        data = try scan(file, a, img, data, w, h) orelse return null;
        codec = null;
    } else if (!std.mem.eql(u8, img.name, "DCTDecode")) return null;
    // Pixels are page memory: held to what's left of its budget before
    // they're allocated, and charged.
    var pixels: []u32 = undefined;
    if (codec) |_| {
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
        try samples(file, d, data, w, h, n, bpc, space, stencil, fill, alpha_only, pixels);
    }
    if (alpha_only or stencil) return .{ .width = w, .height = h, .pixels = pixels };
    // ponytail: a color key on a JPEG isn't applied; it would compare
    // the decoded samples, which the JPEG decoder doesn't give.
    try transparency(file, a, d, resources, fill, opts, pixels, w, h, if (codec == null) .{ .data = data, .n = n, .bpc = bpc } else null);
    return .{ .width = w, .height = h, .pixels = pixels };
}

/// An image's samples as a color key compares them.
const Keyed = struct { data: []const u8, n: usize, bpc: u8 };

/// Transparency: a soft mask, else a stencil or (with `keyed`) a color
/// key.
fn transparency(file: *File, a: std.mem.Allocator, d: Dict, resources: ?Dict, fill: Color, opts: Options, pixels: []u32, w: u32, h: u32, keyed: ?Keyed) File.Error!void {
    if (d.get("SMask")) |sm| {
        const ms = try file.resolve(sm);
        if (ms == .stream) if (try decodeAs(file, a, ms.stream, resources, fill, opts, true)) |mask| applyAlpha(pixels, w, h, mask, false);
    } else if (d.get("Mask")) |m| switch (try file.resolve(m)) {
        // A stencil (an image mask, so it has no mask of its own):
        // painted samples (alpha 255) are where the image shows.
        .stream => |ms| if (try flag(file, ms.dict, "ImageMask")) {
            if (try decodeAs(file, a, ms, resources, .{ .r = 0, .g = 0, .b = 0 }, opts, false)) |mk| applyAlpha(pixels, w, h, mk, true);
        },
        .array => |keys| if (keyed) |k| try colorKey(file, d, k.data, w, h, k.n, k.bpc, keys, pixels),
        else => {},
    };
}

/// `s`'s last filter's canonical name.
fn lastFilter(file: *File, s: syntax.Stream) File.Error!?[]const u8 {
    const names = if (s.dict.get("Filter")) |x| try file.resolve(x) else return null;
    const last = switch (names) {
        .name => names,
        .array => |arr| if (arr.len == 0) return null else try file.resolve(arr[arr.len - 1]),
        else => return null,
    };
    if (last != .name) return null;
    return filters.canonical(last.name);
}

/// A JPXDecode image (§7.4.9): its own size, its colors through the
/// dictionary's space when it names one (an Indexed one taking
/// component 0's values as they are), else the file's own; its opacity
/// only as SMaskInData asks and no SMask is there (§11.6.5.3). A soft
/// mask (`alpha_only`) takes its first channel. Null when it doesn't
/// decode or is past the page's budget.
fn jpxImage(file: *File, a: std.mem.Allocator, s: syntax.Stream, w: u32, h: u32, resources: ?Dict, opts: Options, alpha_only: bool) File.Error!?Image {
    const d = s.dict;
    if (!alpha_only and try flag(file, d, "ImageMask")) return null;
    const space: ?colorspace.Space = if (alpha_only) null else if (d.get("ColorSpace")) |cs| try colorspace.parse(file, a, cs, resources) orelse return null else null;
    if (space != null and space.? == .pattern) return null;
    // Coded data straight from the file isn't held by `decode`: a
    // lossless RGBA image's bytes may pass a byte a sample, of the
    // dictionary's size or the codestream's where that's larger (it's
    // the one drawn), held to `max_pixels`.
    const limitOf = struct {
        fn f(page_left: usize, area: u64) usize {
            return @intCast(@min(@as(u64, page_left), area *| 8 +| scan_slack));
        }
    }.f;
    const decoded = file.decode(a, s, limitOf(file.page_left, @max(@as(u64, w) * h, opts.max_pixels))) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const own = @min(jpeg2000.imageArea(decoded.data) orelse 0, opts.max_pixels);
    if (decoded.data.len > limitOf(file.page_left, @max(@as(u64, w) * h, own))) return null;
    var raw = jpeg2000.decodeRaw(a, decoded.data, .{ .max_pixels = @min(opts.max_pixels, file.page_left / 4), .read_colour = space == null }, &file.page_left) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const count = @as(usize, raw.width) * raw.height;
    if (count > file.page_left / 4) return null;
    file.page_left -= count * 4;
    if (alpha_only) {
        const pixels = try a.alloc(u32, count);
        const ch = raw.colour_channels[0];
        for (pixels, 0..) |*p, i| p.* = jpeg2000.to8(raw.value(ch, @intCast(i % raw.width), @intCast(i / raw.width)), raw.bitsOf(ch));
        return .{ .width = raw.width, .height = raw.height, .pixels = pixels };
    }
    const in_data: u2 = if (d.get("SMask") != null) 0 else @intFromFloat(std.math.clamp(try num(file, d, "SMaskInData") orelse 0, 0, 2));
    // A PDF space wider than the file's colours (DeviceCMYK over four
    // components) takes the components themselves: the one the file
    // would call opacity is a colour then.
    const direct = space != null and space.? != .indexed and raw.colour_channels.len < space.?.components();
    const opacity = if (raw.opacity) |o| (if (direct and o.column == null and o.component < space.?.components()) null else o) else null;
    raw.opacity = null;
    var pixels: []u32 = undefined;
    if (space) |sp| {
        pixels = try a.alloc(u32, count);
        try jpxSamples(file, a, &raw, sp, pixels) orelse return null;
    } else {
        const img = jpeg2000.toPixels(a, &raw) catch return error.OutOfMemory;
        pixels = img.pixels;
    }
    // ponytail: SMaskInData 2's colours are taken as blended over black
    // (kept, held to the opacity), not unblended from the Matte. A
    // channel `cdef` calls premultiplied (type 2) is kept so under 1 too,
    // as the decoder keeps it.
    if (opacity) |o| if (in_data != 0) for (pixels, 0..) |*p, i| {
        const al: u32 = jpeg2000.to8(raw.value(o, @intCast(i % raw.width), @intCast(i / raw.width)), raw.bitsOf(o));
        p.* = if (in_data == 1 and o.kind != .premultiplied)
            Bitmap.pack(.{ .r = @truncate(p.* >> 16), .g = @truncate(p.* >> 8), .b = @truncate(p.*), .a = @intCast(al) })
        else
            al << 24 | @min(p.* >> 16 & 0xff, al) << 16 | @min(p.* >> 8 & 0xff, al) << 8 | @min(p.* & 0xff, al);
    };
    return .{ .width = raw.width, .height = raw.height, .pixels = pixels };
}

/// `raw`'s channels through a PDF space: packed as 16-bit samples
/// scaled to their full range (an Indexed space's 8-bit indexes as they
/// are), read by `samples` with no Decode array. Null when the image has
/// fewer channels than the space.
/// ponytail: the values go to the PDF space as coded: a `colr` sYCC
/// file isn't made RGB first (PDF names the space, not the file).
fn jpxSamples(file: *File, a: std.mem.Allocator, raw: *const jpeg2000.Raw, space: colorspace.Space, pixels: []u32) File.Error!?void {
    const n = space.components();
    const indexed = space == .indexed;
    var chans: [colorspace.max_components]jpeg2000.Channel = undefined;
    if (indexed) {
        chans[0] = .{ .component = 0 };
    } else if (raw.colour_channels.len >= n) {
        @memcpy(chans[0..n], raw.colour_channels[0..n]);
    } else if (raw.components.len >= n) {
        for (chans[0..n], 0..) |*c, k| c.* = .{ .component = @intCast(k) };
    } else return null;
    const bpc: u8 = if (indexed) 8 else 16;
    const count = @as(usize, raw.width) * raw.height;
    const bytes = count * n * bpc / 8;
    if (bytes > file.page_left) return null;
    file.page_left -= bytes;
    const data = try a.alloc(u8, bytes);
    for (0..count) |i| for (chans[0..n], 0..) |ch, k| {
        const v = raw.value(ch, @intCast(i % raw.width), @intCast(i / raw.width));
        const at = i * n + k;
        if (indexed) {
            data[at] = @intCast(@min(v, 255));
        } else {
            const max = (@as(u64, 1) << raw.bitsOf(ch)) - 1;
            const wide: u16 = @intCast((@min(v, max) * 65535 + max / 2) / max);
            std.mem.writeInt(u16, data[2 * at ..][0..2], wide, .big);
        }
    };
    try samples(file, .{}, data, raw.width, raw.height, n, bpc, space, false, .{ .r = 0, .g = 0, .b = 0 }, false, pixels);
}

fn isScan(name: []const u8) bool {
    return std.mem.eql(u8, name, "CCITTFaxDecode") or std.mem.eql(u8, name, "JBIG2Decode");
}

/// A CCITTFaxDecode or JBIG2Decode image's samples: `w` × `h` 1-bit
/// samples, rows padded to a byte, 0 black (unless `BlackIs1`), charged
/// to the page. Null for scans that can't be read.
fn scan(file: *File, a: std.mem.Allocator, img: filters.Filter, data: []const u8, w: u32, h: u32) File.Error!?[]u8 {
    const p = img.parms;
    const fax = std.mem.eql(u8, img.name, "CCITTFaxDecode");
    const got = if (fax) blk: {
        // `Columns` is 1728 by the spec, but an image whose Width says
        // otherwise is drawn from its Width (as pdfium does): a page of
        // garbage helps no one.
        const columns = try num(file, p, "Columns") orelse @as(f64, @floatFromInt(w));
        break :blk ccitt.decode(a, data, .{
            .k = @intFromFloat(std.math.clamp(try num(file, p, "K") orelse 0, -1, 1 << 20)),
            .columns = @intFromFloat(std.math.clamp(columns, 0, ccitt.max_columns + 1)),
            .byte_align = try flag(file, p, "EncodedByteAlign"),
            .end_of_line = try flag(file, p, "EndOfLine"),
            .black_is_1 = try flag(file, p, "BlackIs1"),
        }, w, h, &file.page_left);
    } else blk: {
        var globals: []const u8 = "";
        if (p.get("JBIG2Globals")) |g| switch (try file.resolve(g)) {
            // A globals stream with an image filter of its own is
            // nonsense: its bytes are read as they are, held to the
            // same size (`decode` doesn't hold what it leaves coded).
            .stream => |gs| {
                const max = @min(file.page_left, jbig2.max_globals);
                globals = (file.decode(a, gs, max) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                }).data;
                if (globals.len > max) return null;
            },
            else => {},
        };
        break :blk jbig2.decode(a, globals, data, w, h, &file.page_left);
    };
    return got catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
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
/// alpha into the premultiplied pixels, every channel by it alone.
/// `stencil`: the mask's own alpha; else its low byte (gray).
fn applyAlpha(pixels: []u32, w: u32, h: u32, mask: Image, stencil: bool) void {
    for (0..h) |y| for (0..w) |x| {
        const mx = x * mask.width / w;
        const my = y * mask.height / h;
        const m = mask.pixels[my * mask.width + mx];
        const alpha: u32 = if (stencil) m >> 24 else m & 0xff;
        pixels[y * w + x] = scaled(pixels[y * w + x], alpha);
    };
}

/// Each of `p`'s four bytes times `a` / 255.
fn scaled(p: u32, a: u32) u32 {
    var out: u32 = 0;
    for ([_]u5{ 0, 8, 16, 24 }) |sh| out |= (p >> sh & 0xff) * a / 255 << sh;
    return out;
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

const test_ccitt = @import("test_ccitt.zig");
const test_jbig2 = @import("test_jbig2.zig");

test "CCITT fax images: Group 4 and Group 3 samples, BlackIs1, a stencil, Columns from the Width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "#..#", ".##." };
    const g4 = try test_ccitt.encode(a, &rows, .{});
    const k, const w = .{ 0xff000000, 0xffffffff };
    const want = [_]u32{ k, w, w, k, w, k, k, w };
    const plain = (try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 4 >>", g4)}, red)).?;
    try testing.expectEqualSlices(u32, &want, plain.pixels);
    const g3 = try test_ccitt.encode(a, &rows, .{ .k = 2, .eol = true, .byte_align = true });
    const mixed = (try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCF /DecodeParms << /K 2 /EncodedByteAlign true /EndOfLine true >>", g3)}, red)).?;
    try testing.expectEqualSlices(u32, &want, mixed.pixels);
    const inverted = (try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /BlackIs1 true >>", g4)}, red)).?;
    try testing.expectEqualSlices(u32, &.{ w, k, k, w, k, w, w, k }, inverted.pixels);
    // A stencil: black (0) samples painted.
    const stencil = (try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ImageMask true /Filter /CCITTFaxDecode /DecodeParms << /K -1 >>", g4)}, red)).?;
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0, 0, 0xffff0000, 0, 0xffff0000, 0xffff0000, 0 }, stencil.pixels);
    // Not 1 bit of gray: not drawn.
    try testing.expectEqual(null, try testImage(&arena, &.{try imageStream(a, "/Width 4 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /CCITTFaxDecode /DecodeParms << /K -1 >>", g4)}, red));
}

test "JBIG2 images: the page from the globals, the region from the image; #911: a dictionary in the globals, a text region of its symbols" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g: test_jbig2.Stream = .{ .gpa = a };
    try g.page(3, 2, 0);
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.region(.{ .rows = &.{ "#.#", ".#." }, .tpgdon = true });
    const k, const w = .{ 0xff000000, 0xffffffff };
    const img = (try testImage(&arena, &.{
        try imageStream(a, "/Width 3 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 3 0 R >>", s.out.items),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ g.out.items.len, g.out.items }),
    }, red)).?;
    try testing.expectEqualSlices(u32, &.{ k, w, k, w, k, w }, img.pixels);
    // The symbols in the globals (segment 0), placed by the image's
    // text region (the page segment 1, the region 2).
    var gd: test_jbig2.Stream = .{ .gpa = a };
    const sym = [_]test_jbig2.Symbol{ .{ .rows = &.{ "#.", ".#" } }, .{ .rows = &.{ "#", "#" } } };
    try gd.dictionary(.{ .classes = &.{.{ .height = 2, .symbols = &sym }} }, &.{});
    var t: test_jbig2.Stream = .{ .gpa = a, .number = 1 };
    try t.page(3, 2, 0);
    const syms = [_]jbig2.Bitmap{ try test_jbig2.bitmapOf(a, sym[0].rows), try test_jbig2.bitmapOf(a, sym[1].rows) };
    const items = [_]test_jbig2.Item{ .{ .id = 1, .s = 0 }, .{ .id = 0, .s = 1 } };
    try t.textRegion(.{ .w = 3, .h = 2, .strips = &.{.{ .t = 0, .items = &items }}, .symbols = &syms }, &.{0});
    const text = (try testImage(&arena, &.{
        try imageStream(a, "/Width 3 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 3 0 R >>", t.out.items),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ gd.out.items.len, gd.out.items }),
    }, red)).?;
    try testing.expectEqualSlices(u32, &.{ k, k, w, k, w, k }, text.pixels);
}

test "#920 review: a JBIG2 image of many small regions isn't refused for its segments' headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(16, 16, 0);
    for (0..200) |i| try s.region(.{ .rows = &.{"#"}, .x = @intCast(i % 16), .y = @intCast(i / 16), .mmr = true });
    try testing.expect(s.out.items.len > 16 * 16 + 4 * 16 + scan_slack);
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 16 /Height 16 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode", s.out.items)}, red)).?;
    try testing.expectEqual(0xff000000, img.pixels[0]);
    try testing.expectEqual(0xffffffff, img.pixels[255]);
}

/// Bytes a scan's coded data may have past a byte a pixel (`decode`).
const scan_slack = 4096;

/// What JBIG2's segments may add to their coded data: a header, region
/// information and flags (about 30 bytes), with room, for each region
/// the decoder reads.
// ponytail: other segments (end of stripe, page information) and long
// referred-to lists share it; a byte count per segment kind if real
// files pass it.
const jbig2_slack = jbig2.max_regions * 64;

test "a scan under another filter may inflate past its samples' size: coded data can be bigger" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "#..##..#", ".##..##." };
    // 200 bytes of fill before the first EOL: the coded lines are far
    // bigger than the 2 × 1 bytes they decode to.
    var fax: std.ArrayList(u8) = .empty;
    try fax.appendNTimes(a, 0, 200);
    try fax.appendSlice(a, try test_ccitt.encode(a, &rows, .{ .k = 0, .eol = true }));
    const len: u16 = @intCast(fax.items.len);
    var z: std.ArrayList(u8) = .empty;
    try z.appendSlice(a, &.{ 0x78, 0x01, 1, @truncate(len), @intCast(len >> 8), @truncate(~len), @intCast(~len >> 8) });
    try z.appendSlice(a, fax.items);
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(fax.items), .big);
    try z.appendSlice(a, &adler);
    const k, const w = .{ 0xff000000, 0xffffffff };
    const img = (try testImage(&arena, &.{try imageStream(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter [/FlateDecode /CCITTFaxDecode] /DecodeParms [null << /K 0 /Columns 8 >>]", z.items)}, red)).?;
    try testing.expectEqualSlices(u32, &.{ k, w, w, k, k, w, w, k, w, k, k, w, w, k, k, w }, img.pixels);
}

test "a scan's coded data is held to about a byte a pixel: a stream inflating past it isn't drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "#..##..#", ".##..##." };
    for ([_]usize{ scan_slack, scan_slack + 64 }) |fill| {
        var fax: std.ArrayList(u8) = .empty;
        try fax.appendNTimes(a, 0, fill);
        try fax.appendSlice(a, try test_ccitt.encode(a, &rows, .{ .k = 0, .eol = true }));
        const len: u16 = @intCast(fax.items.len);
        var z: std.ArrayList(u8) = .empty;
        try z.appendSlice(a, &.{ 0x78, 0x01, 1, @truncate(len), @intCast(len >> 8), @truncate(~len), @intCast(~len >> 8) });
        try z.appendSlice(a, fax.items);
        var adler: [4]u8 = undefined;
        std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(fax.items), .big);
        try z.appendSlice(a, &adler);
        const img = try testImage(&arena, &.{try imageStream(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter [/FlateDecode /CCITTFaxDecode] /DecodeParms [null << /K 0 /Columns 8 >>]", z.items)}, red);
        // 8 × 2 + 4 × 2 + scan_slack: the first fits, the second not.
        try testing.expectEqual(fill == scan_slack, img != null);
    }
}

test "#920 review: a scan's coded data straight in the file is held to the same size as one under another filter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "#..##..#", ".##..##." };
    for ([_]usize{ scan_slack, scan_slack + 64 }) |fill| {
        var fax: std.ArrayList(u8) = .empty;
        try fax.appendNTimes(a, 0, fill);
        try fax.appendSlice(a, try test_ccitt.encode(a, &rows, .{ .k = 0, .eol = true }));
        const img = try testImage(&arena, &.{try imageStream(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K 0 /Columns 8 >>", fax.items)}, red);
        try testing.expectEqual(fill == scan_slack, img != null);
    }
}

test "JBIG2 globals are held to a small fixed size, whatever the page's budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.region(.{ .rows = &.{ "#.#", ".#." } });
    // The page, then an extension segment padding the globals to
    // `jbig2.max_globals` bytes and one past.
    for ([_]usize{ jbig2.max_globals, jbig2.max_globals + 1 }) |size| {
        var g: test_jbig2.Stream = .{ .gpa = a };
        try g.page(3, 2, 0);
        const pad = try a.alloc(u8, size - g.out.items.len - 11);
        @memset(pad, 0);
        try g.segment(62, pad, null);
        const img = try testImage(&arena, &.{
            try imageStream(a, "/Width 3 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 3 0 R >>", s.out.items),
            try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ g.out.items.len, g.out.items }),
        }, red);
        try testing.expectEqual(size == jbig2.max_globals, img != null);
    }
}

test "#920 review: JBIG2 globals behind an image filter of their own are held to the same size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.region(.{ .rows = &.{ "#.#", ".#." } });
    for ([_]usize{ jbig2.max_globals, jbig2.max_globals + 1 }) |size| {
        var g: test_jbig2.Stream = .{ .gpa = a };
        try g.page(3, 2, 0);
        const pad = try a.alloc(u8, size - g.out.items.len - 11);
        @memset(pad, 0);
        try g.segment(62, pad, null);
        const img = try testImage(&arena, &.{
            try imageStream(a, "/Width 3 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 3 0 R >>", s.out.items),
            try std.fmt.allocPrint(a, "<< /Length {d} /Filter /DCTDecode >>\nstream\n{s}\nendstream", .{ g.out.items.len, g.out.items }),
        }, red);
        try testing.expectEqual(size == jbig2.max_globals, img != null);
    }
}

test "a scan's samples are charged to the page, and one past its budget isn't drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const black: [64]u8 = @splat('#');
    const rows: [64][]const u8 = @splat(&black);
    const all = [_][]const u8{
        "<< /Type /Catalog /Pages 99 0 R >>",
        try imageStream(a, "/Width 64 /Height 64 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 >>", try test_ccitt.encode(a, &rows, .{})),
    };
    var file = try File.open(a, try test_pdf.build(a, .{ .objects = &all }), .{});
    const st = (try file.resolve(.{ .ref = .{ .num = 2, .gen = 0 } })).stream;
    file.beginPage(1000);
    try testing.expectEqual(null, try decode(&file, a, st, null, red, .{}));
    file.beginPage(1 << 20);
    _ = (try decode(&file, a, st, null, red, .{})).?;
    // The samples (8 bytes a row), the line buffers, then the pixels.
    try testing.expectEqual((1 << 20) - 64 * 8 - 2 * 66 * 4 - 64 * 64 * 4, file.page_left);
}

const jpx_rgb = @embedFile("../testdata/jpeg2000/rgb.jp2");
const jpx_rgba = @embedFile("../testdata/jpeg2000/rgba.jp2");
const jpx_pclr = @embedFile("../testdata/jpeg2000/pclr.jp2");
const jpx_gray = @embedFile("../testdata/jpeg2000/gray_r1.j2k");

/// A JPX image's dictionary entries with `extra` after them.
fn jpxStream(a: std.mem.Allocator, bytes: []const u8, w: u32, h: u32, extra: []const u8) ![]const u8 {
    return imageStream(a, try std.fmt.allocPrint(a, "/Width {d} /Height {d} /Filter /JPXDecode {s}", .{ w, h, extra }), bytes);
}

test "#800: a JPX image in a PDF space, or the file's own, is the decoder's; BitsPerComponent and Decode are not read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try jpeg2000.decode(a, jpx_rgb, .{});
    for ([_][]const u8{ "/ColorSpace /DeviceRGB", "", "/ColorSpace /DeviceRGB /BitsPerComponent 3 /Decode [1 0 1 0 1 0]" }) |extra| {
        const got = (try testImage(&arena, &.{try jpxStream(a, jpx_rgb, 64, 48, extra)}, red)).?;
        try testing.expectEqualSlices(u32, want.pixels, got.pixels);
    }
    const gray = try jpeg2000.decode(a, jpx_gray, .{});
    const got = (try testImage(&arena, &.{try jpxStream(a, jpx_gray, 32, 24, "")}, red)).?;
    try testing.expectEqualSlices(u32, gray.pixels, got.pixels);
    // Another size than the dictionary's: the codestream's own.
    const other = (try testImage(&arena, &.{try jpxStream(a, jpx_rgb, 60, 40, "")}, red)).?;
    try testing.expectEqual(64, other.width);
    try testing.expectEqual(48, other.height);
    // A stencil mask can't be JPX; broken data draws nothing.
    try testing.expectEqual(null, try testImage(&arena, &.{try jpxStream(a, jpx_rgb, 64, 48, "/ImageMask true")}, red));
    try testing.expectEqual(null, try testImage(&arena, &.{try jpxStream(a, jpx_rgb[0..200], 64, 48, "/ColorSpace /DeviceRGB")}, red));
}

test "#800: an Indexed space takes component 0's raw values, the file's palette not applied" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: usize = 1 << 24;
    const raw = try jpeg2000.decodeRaw(a, jpx_pclr, .{}, &budget);
    try testing.expect(raw.palette != null);
    // Entry i is (i * 8, 255 - i * 8, 0).
    var hex: std.ArrayList(u8) = .empty;
    for (0..32) |i| try hex.print(a, "{x:0>2}{x:0>2}00", .{ i * 8, 255 - i * 8 });
    const space = try std.fmt.allocPrint(a, "/ColorSpace [/Indexed /DeviceRGB 31 <{s}>]", .{hex.items});
    const got = (try testImage(&arena, &.{try jpxStream(a, jpx_pclr, raw.width, raw.height, space)}, red)).?;
    for (got.pixels, raw.components[0].samples) |p, s| {
        const i: u32 = @min(s, 31);
        try testing.expectEqual(0xff000000 | (i * 8) << 16 | (255 - i * 8) << 8, p);
    }
}

test "#800: SMaskInData 1 is the file's opacity, 2 its premultiplied opacity; an SMask wins; 0 or none is opaque" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with_alpha = try jpeg2000.decode(a, jpx_rgba, .{});
    const one = (try testImage(&arena, &.{try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 1")}, red)).?;
    try testing.expectEqualSlices(u32, with_alpha.pixels, one.pixels);
    const opaque_ = (try testImage(&arena, &.{try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 0")}, red)).?;
    const none = (try testImage(&arena, &.{try jpxStream(a, jpx_rgba, 40, 32, "")}, red)).?;
    try testing.expectEqualSlices(u32, opaque_.pixels, none.pixels);
    // Premultiplied: the colours as stored (each at most its alpha).
    const two = (try testImage(&arena, &.{try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 2")}, red)).?;
    var translucent = false;
    for (opaque_.pixels, with_alpha.pixels, two.pixels) |p, w, t| {
        try testing.expectEqual(0xff, p >> 24);
        translucent = translucent or w >> 24 != 0xff;
        const al = w >> 24;
        try testing.expectEqual(al, t >> 24);
        for ([_]u5{ 0, 8, 16 }) |sh| try testing.expectEqual(@min(p >> sh & 0xff, al), t >> sh & 0xff);
    }
    try testing.expect(translucent);
    // An SMask of all-opaque gray beats the data's opacity.
    const all = [_][]const u8{
        try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 1 /SMask 3 0 R"),
        try imageStream(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\xff"),
    };
    const masked = (try testImage(&arena, &all, red)).?;
    try testing.expectEqualSlices(u32, opaque_.pixels, masked.pixels);
}

test "#800: a JPX image is held to the page's budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_][]const u8{ "<< /Type /Catalog /Pages 99 0 R >>", try jpxStream(a, jpx_rgb, 64, 48, "") };
    var file = try File.open(a, try test_pdf.build(a, .{ .objects = &all }), .{});
    const s = (try file.resolve(.{ .ref = .{ .num = 2, .gen = 0 } })).stream;
    file.beginPage(1000);
    try testing.expectEqual(null, try decode(&file, a, s, null, red, .{}));
    file.beginPage(1 << 24);
    _ = (try decode(&file, a, s, null, red, .{})).?;
    // The decoder's own memory, and the pixels on top.
    var budget: usize = 1 << 24;
    _ = try jpeg2000.decodeRaw(a, jpx_rgb, .{}, &budget);
    try testing.expect(file.page_left <= budget - 64 * 48 * 4);
}

test "#800 review: in a DeviceCMYK image the fourth component is K, never the SMaskInData opacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = @embedFile("../testdata/jpeg2000/rgba.j2k");
    const img = (try testImage(&arena, &.{try jpxStream(a, file, 40, 32, "/ColorSpace /DeviceCMYK /SMaskInData 1")}, red)).?;
    for (img.pixels) |p| try testing.expectEqual(0xff, p >> 24);
}

test "#922 review: a stencil Mask over SMaskInData 1 multiplies by the mask alone: an opaque one changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = (try testImage(&arena, &.{try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 1")}, red)).?;
    const all = [_][]const u8{
        try jpxStream(a, jpx_rgba, 40, 32, "/SMaskInData 1 /Mask 3 0 R"),
        try imageStream(a, "/Width 1 /Height 1 /ImageMask true", "\x00"),
    };
    const masked = (try testImage(&arena, &all, red)).?;
    try testing.expectEqualSlices(u32, one.pixels, masked.pixels);
}

test "#922 review: a PDF ColorSpace overrides the file's CMYK colr, which alone isn't drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = @embedFile("../testdata/jpeg2000/rgba.j2k");
    const cmyk = try jpeg2000.jp2(a, cs, &.{try jpeg2000.testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x0c")}, "jp2 ", 0);
    const want = (try testImage(&arena, &.{try jpxStream(a, cs, 40, 32, "/ColorSpace /DeviceCMYK")}, red)).?;
    const got = (try testImage(&arena, &.{try jpxStream(a, cmyk, 40, 32, "/ColorSpace /DeviceCMYK")}, red)).?;
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
    try testing.expectEqual(null, try testImage(&arena, &.{try jpxStream(a, cmyk, 40, 32, "")}, red));
}

test "#922 review: cdef's premultiplied opacity under SMaskInData 1 keeps its colours as stored, as the decoder does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = @embedFile("../testdata/jpeg2000/rgba.j2k");
    const srgb = try jpeg2000.testBox(a, "colr", "\x01\x00\x00\x00\x00\x00\x10");
    const cdef = try jpeg2000.testBox(a, "cdef", "\x00\x04" ++ "\x00\x00\x00\x00\x00\x01" ++ "\x00\x01\x00\x00\x00\x02" ++ "\x00\x02\x00\x00\x00\x03" ++ "\x00\x03\x00\x02\x00\x00");
    const file = try jpeg2000.jp2(a, cs, &.{ srgb, cdef }, "jp2 ", 0);
    const want = try jpeg2000.decode(a, file, .{});
    const got = (try testImage(&arena, &.{try jpxStream(a, file, 40, 32, "/SMaskInData 1")}, red)).?;
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#800 review: a JPX image bigger than its dictionary says may take the bytes its own size needs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 8,385 bytes of a 64 x 48 image, the dictionary saying 1 x 1.
    const got = (try testImage(&arena, &.{try jpxStream(a, jpx_rgb, 1, 1, "")}, red)).?;
    try testing.expectEqual(64, got.width);
}

test "#800 review: a JPX image past the page's budget is refused before its coefficients are allocated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_][]const u8{ "<< /Type /Catalog /Pages 99 0 R >>", try jpxStream(a, jpx_rgb, 64, 48, "") };
    var file = try File.open(a, try test_pdf.build(a, .{ .objects = &all }), .{});
    const s = (try file.resolve(.{ .ref = .{ .num = 2, .gen = 0 } })).stream;
    // What a decode that fits allocates (arena blocks and all).
    var whole = std.testing.FailingAllocator.init(testing.allocator, .{});
    var page_ok: std.heap.ArenaAllocator = .init(whole.allocator());
    defer page_ok.deinit();
    file.beginPage(1 << 24);
    _ = (try decode(&file, page_ok.allocator(), s, null, red, .{})).?;
    // Room for the records, not for 3 x 64 x 48 coefficients of 4 bytes:
    // refused having allocated a fraction of it.
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var page: std.heap.ArenaAllocator = .init(counting.allocator());
    defer page.deinit();
    file.beginPage(30_000);
    try testing.expectEqual(null, try decode(&file, page.allocator(), s, null, red, .{}));
    try testing.expect(counting.allocated_bytes * 2 < whole.allocated_bytes);
}
