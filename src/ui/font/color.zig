// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Color glyphs: emoji drawn in color rather than as one outline.
//!
//! Two of OpenType's ways are read here:
//!
//! - CBDT/CBLC (Google's, Noto Color Emoji): a PNG per glyph, in strikes
//!   of one pixel size each. CBLC indexes them: per strike, ranges of
//!   glyphs, each range found in CBDT by offsets (index formats 1, 3, 4)
//!   or as images of one size (2, 5). CBDT holds each image with its
//!   metrics (image formats 17, 18) or bare (19, metrics in the index).
//!   `bitmap` finds a glyph's PNG in the strike nearest a size; the glyph
//!   cache decodes it (`media/png.zig`) and scales it into the glyph's
//!   box.
//! - COLR version 0 with CPAL (Microsoft's, Twemoji COLR, Segoe UI
//!   Emoji): a glyph is a stack of other glyphs' outlines, each filled
//!   with a color from the palette; entry 0xFFFF is the text's color.
//!   `layers` finds a glyph's stack, `paletteColor` a layer's color.
//!
//! Both are untrusted: every offset and count is checked against the
//! table's bytes; anything that doesn't fit makes the glyph not a color
//! one (null), never a read out of bounds.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/cbdt,
//! .../cblc, .../eblc (the index formats CBLC shares), .../colr, .../cpal
// ponytail: COLRv1 (gradients, transforms, compositing: #406) and sbix
// (Apple's PNGs) aren't read: such glyphs draw as their outlines, if any.
// A v1 table's v0 records still are.

const std = @import("std");
const Color = @import("../render/color.zig").Color;

/// A bitmap glyph's metrics, in its strike's pixels (horizontal: what
/// CBDT's small and big glyph metrics share).
pub const Metrics = struct {
    width: u8,
    height: u8,
    /// Pen to the image's left edge.
    bearing_x: i8,
    /// Baseline up to the image's top edge.
    bearing_y: i8,
    advance: u8,
};

/// A glyph's image in one strike.
pub const Bitmap = struct {
    /// The strike's size: pixels per em the image is drawn for, down
    /// (ppemY: the strike is picked by it) and across (ppemX, the same
    /// in most fonts).
    ppem: u8,
    ppem_x: u8,
    metrics: Metrics,
    /// The PNG file, borrowed from the font's CBDT table.
    png: []const u8,
};

/// The image of `glyph` in the strike nearest `ppem` that has it: the
/// smallest at least that size, else the largest; null when no strike
/// has it or its entry doesn't fit the tables. Borrows `cbdt`.
pub fn bitmap(cblc: []const u8, cbdt: []const u8, glyph: u16, ppem: f32) ?Bitmap {
    const count = be(u32, cblc, 4) orelse return null;
    // Records that fit the table, at most `max_strikes` of them.
    const strikes = @min(count, max_strikes, (cblc.len -| 8) / 48);
    var best: ?Bitmap = null;
    for (0..strikes) |i| {
        const size = cblc[8 + 48 * i ..][0..48];
        const first = be(u16, size, 40).?;
        const last = be(u16, size, 42).?;
        if (glyph < first or glyph > last) continue;
        const strike_ppem = size[45]; // ppemY: the strike's height in pixels
        // The smallest strike at least `ppem`, else the largest.
        if (best) |b| {
            const fits = @as(f32, @floatFromInt(strike_ppem)) >= ppem;
            const best_fits = @as(f32, @floatFromInt(b.ppem)) >= ppem;
            const better = if (fits and best_fits) strike_ppem < b.ppem else if (fits != best_fits) fits else strike_ppem > b.ppem;
            if (!better) continue;
        }
        // Its index, only as long as the record says (a short one
        // doesn't read on into the next strike's).
        const at = be(u32, size, 0).?;
        const len = be(u32, size, 4).?;
        if (at > cblc.len or len > cblc.len - at) continue;
        const found = inStrike(cblc[at..][0..len], be(u32, size, 8).?, cbdt, glyph) orelse continue;
        best = .{ .ppem = strike_ppem, .ppem_x = size[44], .metrics = found.metrics, .png = found.png };
    }
    return best;
}

/// Most strikes `bitmap` looks through, and index subtables a strike:
/// real fonts have a few of each.
const max_strikes = 64;
const max_subtables = 4096;

/// What a strike's index gives for a glyph.
const Found = struct { metrics: Metrics, png: []const u8 };

/// `glyph` in a strike's index subtable array of `count` records.
fn inStrike(array: []const u8, count: u32, cbdt: []const u8, glyph: u16) ?Found {
    const records = @min(count, max_subtables, array.len / 8);
    for (0..records) |i| {
        const first = be(u16, array, 8 * i).?;
        const last = be(u16, array, 8 * i + 2).?;
        if (glyph < first or glyph > last) continue;
        const table = sub(array, be(u32, array, 8 * i + 4).?) orelse return null;
        return inSubtable(table, first, last, cbdt, glyph);
    }
    return null;
}

/// `glyph` (first..last) in one index subtable: where its image is in
/// CBDT, then the image read.
fn inSubtable(t: []const u8, first: u16, last: u16, cbdt: []const u8, glyph: u16) ?Found {
    const index_format = be(u16, t, 0) orelse return null;
    const image_format = be(u16, t, 2) orelse return null;
    const data_at = be(u32, t, 4) orelse return null;
    const k: usize = glyph - first;
    // Where the image is, from `data_at`, and how long; metrics the
    // index holds for all its images (formats 2 and 5).
    var start: u64 = 0;
    var end: u64 = 0;
    var shared: ?Metrics = null;
    switch (index_format) {
        1, 3 => {
            const wide = index_format == 1;
            const step: usize = if (wide) 4 else 2;
            // last - first + 2 offsets: the one after `glyph` ends it.
            if (8 + step * (@as(usize, last - first) + 2) > t.len) return null;
            start = if (wide) be(u32, t, 8 + 4 * k).? else be(u16, t, 8 + 2 * k).?;
            end = if (wide) be(u32, t, 12 + 4 * k).? else be(u16, t, 10 + 2 * k).?;
        },
        2 => {
            const image_size = be(u32, t, 8) orelse return null;
            shared = bigMetrics(t, 12) orelse return null;
            start = @as(u64, image_size) * k;
            end = start + image_size;
        },
        4 => {
            const n = be(u32, t, 8) orelse return null;
            // n + 1 (glyph, offset) pairs, sorted by glyph.
            if (n >= 0xffff or 12 + 4 * (@as(usize, n) + 1) > t.len) return null;
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = be(u16, t, 12 + 4 * mid).?;
                if (g == glyph) {
                    start = be(u16, t, 14 + 4 * mid).?;
                    end = be(u16, t, 18 + 4 * mid).?;
                    break;
                }
                if (g < glyph) lo = mid + 1 else hi = mid;
            } else return null;
        },
        5 => {
            const image_size = be(u32, t, 8) orelse return null;
            shared = bigMetrics(t, 12) orelse return null;
            const n = be(u32, t, 20) orelse return null;
            if (n > 0xffff or 24 + 2 * @as(usize, n) > t.len) return null;
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = be(u16, t, 24 + 2 * mid).?;
                if (g == glyph) {
                    start = @as(u64, image_size) * mid;
                    end = start + image_size;
                    break;
                }
                if (g < glyph) lo = mid + 1 else hi = mid;
            } else return null;
        },
        else => return null,
    }
    if (end < start or data_at + end > cbdt.len) return null;
    const image = cbdt[@intCast(data_at + start)..@intCast(data_at + end)];
    // The image: metrics (unless the index has them), the PNG's length,
    // the PNG.
    const metrics, const at: usize = switch (image_format) {
        17 => .{ smallMetrics(image) orelse return null, 5 },
        18 => .{ bigMetrics(image, 0) orelse return null, 8 },
        19 => .{ shared orelse return null, 0 },
        else => return null,
    };
    const png_len = be(u32, image, at) orelse return null;
    if (png_len > image.len - at - 4) return null;
    return .{ .metrics = metrics, .png = image[at + 4 ..][0..png_len] };
}

/// SmallGlyphMetrics: height, width, bearingX, bearingY, advance.
fn smallMetrics(b: []const u8) ?Metrics {
    if (b.len < 5) return null;
    return .{ .height = b[0], .width = b[1], .bearing_x = @bitCast(b[2]), .bearing_y = @bitCast(b[3]), .advance = b[4] };
}

/// BigGlyphMetrics at `at`: the horizontal half (the vertical is left).
fn bigMetrics(b: []const u8, at: usize) ?Metrics {
    if (at > b.len or b.len - at < 8) return null;
    return smallMetrics(b[at..][0..5]);
}

/// A COLR layer: a glyph's outline filled with a palette entry.
pub const Layer = struct {
    glyph: u16,
    /// CPAL entry, or `foreground`.
    palette: u16,
};

/// The palette entry that means the text's own color.
pub const foreground: u16 = 0xFFFF;

/// Most layers a glyph is drawn with; real emoji use a few dozen.
pub const max_layers = 256;

/// A base glyph's layers, bottom first.
pub const Layers = struct {
    /// The layer records, 4 bytes each, checked to fit.
    records: []const u8,

    /// How many layers.
    pub fn len(l: Layers) usize {
        return l.records.len / 4;
    }

    /// Layer `i` (< `len`).
    pub fn at(l: Layers, i: usize) Layer {
        const r = l.records[4 * i ..][0..4];
        return .{ .glyph = std.mem.readInt(u16, r[0..2], .big), .palette = std.mem.readInt(u16, r[2..4], .big) };
    }
};

/// `glyph`'s layers in a COLR table (its version 0 records), or null when
/// it has none, has more than `max_layers`, or they don't fit the table.
pub fn layers(colr: []const u8, glyph: u16) ?Layers {
    const count = be(u16, colr, 2) orelse return null;
    const bases = sub(colr, be(u32, colr, 4) orelse return null) orelse return null;
    const records = sub(colr, be(u32, colr, 8) orelse return null) orelse return null;
    const layer_count = be(u16, colr, 12) orelse return null;
    // Base glyph records, 6 bytes each, sorted by glyph.
    var lo: usize = 0;
    var hi: usize = @min(count, bases.len / 6);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const g = be(u16, bases, 6 * mid).?;
        if (g < glyph) {
            lo = mid + 1;
        } else if (g > glyph) {
            hi = mid;
        } else {
            const first = be(u16, bases, 6 * mid + 2).?;
            const n = be(u16, bases, 6 * mid + 4).?;
            if (n == 0 or n > max_layers or @as(usize, first) + n > layer_count or 4 * (@as(usize, first) + n) > records.len) return null;
            return .{ .records = records[4 * @as(usize, first) ..][0 .. 4 * @as(usize, n)] };
        }
    }
    return null;
}

/// Palette 0's entry `index` in a CPAL table, straight sRGB; null for
/// `foreground`, a missing table, or an entry past the palette (drawn in
/// the text's color, as FreeType does).
pub fn paletteColor(cpal: ?[]const u8, index: u16) ?Color {
    const t = cpal orelse return null;
    if (index == foreground) return null;
    const entries = be(u16, t, 2) orelse return null;
    const palettes = be(u16, t, 4) orelse return null;
    const records = be(u16, t, 6) orelse return null;
    const array = be(u32, t, 8) orelse return null;
    const first = be(u16, t, 12) orelse return null;
    if (palettes == 0 or index >= entries) return null;
    const k = @as(usize, first) + index;
    if (k >= records) return null;
    const at = @as(u64, array) + 4 * @as(u64, k);
    if (at + 4 > t.len) return null;
    const bgra = t[@intCast(at)..][0..4];
    return .{ .r = bgra[2], .g = bgra[1], .b = bgra[0], .a = bgra[3] };
}

/// `bytes` from `off` on, or null past its end.
fn sub(bytes: []const u8, off: u32) ?[]const u8 {
    return if (off <= bytes.len) bytes[off..] else null;
}

fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;
const test_font = @import("test_font.zig");

test "a COLR glyph's layers come bottom first, with their palette entries" {
    const colr = try test_font.colrTable(testing.allocator, &.{
        .{ .glyph = 3, .layers = &.{ .{ .glyph = 1, .palette = 0 }, .{ .glyph = 2, .palette = foreground } } },
        .{ .glyph = 5, .layers = &.{.{ .glyph = 6, .palette = 1 }} },
    });
    defer testing.allocator.free(colr);
    const l = layers(colr, 3).?;
    try testing.expectEqual(2, l.len());
    try testing.expectEqual(Layer{ .glyph = 1, .palette = 0 }, l.at(0));
    try testing.expectEqual(Layer{ .glyph = 2, .palette = foreground }, l.at(1));
    try testing.expectEqual(Layer{ .glyph = 6, .palette = 1 }, layers(colr, 5).?.at(0));
    try testing.expectEqual(null, layers(colr, 4));
    try testing.expectEqual(null, layers(colr, 0));
    try testing.expectEqual(null, layers(colr, 9));
}

test "palette colors come from palette 0; 0xFFFF and entries past it are the text's" {
    const cpal = try test_font.cpalTable(testing.allocator, 2, &.{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 128 }, .{ 9, 9, 9, 9 }, .{ 9, 9, 9, 9 } });
    defer testing.allocator.free(cpal);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0, .a = 255 }, paletteColor(cpal, 0).?);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255, .a = 128 }, paletteColor(cpal, 1).?);
    try testing.expectEqual(null, paletteColor(cpal, 2)); // past palette 0's entries
    try testing.expectEqual(null, paletteColor(cpal, foreground));
    try testing.expectEqual(null, paletteColor(null, 0));
}

fn pngOf(comptime byte: u8) []const u8 {
    return &[_]u8{ 0x89, 'P', 'N', 'G', byte };
}

test "a bitmap glyph is found through every index format, with its metrics" {
    const glyphs = [_]test_font.BitmapGlyph{
        .{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11, .png = pngOf(1) },
        .{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11, .png = pngOf(2) },
        .{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11, .png = pngOf(3) },
    };
    for ([_]test_font.Indexing{ .offsets32, .fixed, .offsets16, .sparse, .fixed_sparse }) |indexing| for ([_]bool{ false, true }) |big| {
        const t = try test_font.bitmapTables(testing.allocator, 20, 4, &glyphs, indexing, big);
        defer testing.allocator.free(t.cblc);
        defer testing.allocator.free(t.cbdt);
        for (0..3) |i| {
            const b = bitmap(t.cblc, t.cbdt, @intCast(4 + i), 16).?;
            try testing.expectEqual(20, b.ppem);
            try testing.expectEqualSlices(u8, glyphs[i].png, b.png);
            try testing.expectEqual(Metrics{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11 }, b.metrics);
        }
        try testing.expectEqual(null, bitmap(t.cblc, t.cbdt, 3, 16));
        try testing.expectEqual(null, bitmap(t.cblc, t.cbdt, 7, 16));
    };
}

test "the strike picked is the smallest at least the size, else the largest" {
    const one = [_]test_font.BitmapGlyph{.{ .width = 4, .height = 4, .bearing_y = 4, .advance = 4, .png = pngOf(1) }};
    const a = try test_font.bitmapTables(testing.allocator, 20, 1, &one, .offsets32, false);
    defer testing.allocator.free(a.cblc);
    defer testing.allocator.free(a.cbdt);
    const b = try test_font.bitmapTables(testing.allocator, 40, 1, &one, .offsets32, false);
    defer testing.allocator.free(b.cblc);
    defer testing.allocator.free(b.cbdt);
    // Two strikes in one CBLC, both pointing into one CBDT: b's strike
    // record appended to a's, its index moved past a's.
    const cblc = try twoStrikes(a.cblc, b.cblc);
    defer testing.allocator.free(cblc);
    try testing.expectEqual(20, bitmap(cblc, a.cbdt, 1, 12).?.ppem);
    try testing.expectEqual(20, bitmap(cblc, a.cbdt, 1, 20).?.ppem);
    try testing.expectEqual(40, bitmap(cblc, a.cbdt, 1, 21).?.ppem);
    try testing.expectEqual(40, bitmap(cblc, a.cbdt, 1, 400).?.ppem);
}

/// Test helper: a CBLC with `x`'s strike then `y`'s (each one strike, as
/// `bitmapTables` builds them, their images at the same CBDT offsets).
/// Caller frees with `testing.allocator`.
pub fn twoStrikes(x: []const u8, y: []const u8) ![]u8 {
    const index_x = x[56..];
    const index_y = y[56..];
    const out = try testing.allocator.alloc(u8, 8 + 96 + index_x.len + index_y.len);
    @memcpy(out[0..8], x[0..8]);
    std.mem.writeInt(u32, out[4..8], 2, .big);
    @memcpy(out[8..56], x[8..56]);
    @memcpy(out[56..104], y[8..56]);
    std.mem.writeInt(u32, out[8..12], 104, .big);
    std.mem.writeInt(u32, out[56..60], @intCast(104 + index_x.len), .big);
    @memcpy(out[104..][0..index_x.len], index_x);
    @memcpy(out[104 + index_x.len ..], index_y);
    return out;
}

test "a strike's index is read only as far as its record declares" {
    const one = [_]test_font.BitmapGlyph{.{ .width = 4, .height = 4, .bearing_y = 4, .advance = 4, .png = pngOf(1) }};
    const a = try test_font.bitmapTables(testing.allocator, 20, 1, &one, .offsets32, false);
    defer testing.allocator.free(a.cblc);
    defer testing.allocator.free(a.cbdt);
    const b = try test_font.bitmapTables(testing.allocator, 40, 1, &one, .offsets32, false);
    defer testing.allocator.free(b.cblc);
    defer testing.allocator.free(b.cbdt);
    const cblc = try twoStrikes(a.cblc, b.cblc);
    defer testing.allocator.free(cblc);
    // The first strike says its index is 4 bytes: too short for its
    // one record, whatever follows it.
    std.mem.writeInt(u32, cblc[12..16], 4, .big);
    try testing.expectEqual(40, bitmap(cblc, a.cbdt, 1, 12).?.ppem);
}

test "every truncated or damaged color table reads safely" {
    const gpa = testing.allocator;
    const colr = try test_font.colrTable(gpa, &.{
        .{ .glyph = 3, .layers = &.{ .{ .glyph = 1, .palette = 0 }, .{ .glyph = 2, .palette = foreground } } },
        .{ .glyph = 5, .layers = &.{.{ .glyph = 6, .palette = 1 }} },
    });
    defer gpa.free(colr);
    const cpal = try test_font.cpalTable(gpa, 2, &.{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 128 } });
    defer gpa.free(cpal);
    const glyphs = [_]test_font.BitmapGlyph{
        .{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11, .png = pngOf(1) },
        .{ .width = 10, .height = 12, .bearing_x = 1, .bearing_y = 9, .advance = 11, .png = pngOf(2) },
    };
    var prng: std.Random.DefaultPrng = .init(405);
    const random = prng.random();
    for ([_]test_font.Indexing{ .offsets32, .fixed, .offsets16, .sparse, .fixed_sparse }) |indexing| {
        const t = try test_font.bitmapTables(gpa, 20, 4, &glyphs, indexing, false);
        defer gpa.free(t.cblc);
        defer gpa.free(t.cbdt);
        for (0..t.cblc.len) |n| for (3..7) |g| {
            if (bitmap(t.cblc[0..n], t.cbdt, @intCast(g), 16)) |b| try expectInside(b.png, t.cbdt);
        };
        for (0..t.cbdt.len) |n| for (3..7) |g| {
            if (bitmap(t.cblc, t.cbdt[0..n], @intCast(g), 16)) |b| try expectInside(b.png, t.cbdt[0..n]);
        };
        // Bytes flipped at random, many times over.
        const cblc = try gpa.dupe(u8, t.cblc);
        defer gpa.free(cblc);
        const cbdt = try gpa.dupe(u8, t.cbdt);
        defer gpa.free(cbdt);
        for (0..2000) |_| {
            @memcpy(cblc, t.cblc);
            @memcpy(cbdt, t.cbdt);
            for (0..3) |_| {
                const which = if (random.boolean()) cblc else cbdt;
                which[random.uintLessThan(usize, which.len)] = random.int(u8);
            }
            for (0..8) |g| if (bitmap(cblc, cbdt, @intCast(g), random.float(f32) * 64)) |b| try expectInside(b.png, cbdt);
        }
    }
    for (0..colr.len) |n| for (0..8) |g| {
        if (layers(colr[0..n], @intCast(g))) |l| {
            for (0..l.len()) |i| _ = l.at(i);
        }
    };
    for (0..cpal.len) |n| for (0..4) |i| {
        _ = paletteColor(cpal[0..n], @intCast(i));
    };
    const colr2 = try gpa.dupe(u8, colr);
    defer gpa.free(colr2);
    const cpal2 = try gpa.dupe(u8, cpal);
    defer gpa.free(cpal2);
    for (0..2000) |_| {
        @memcpy(colr2, colr);
        @memcpy(cpal2, cpal);
        colr2[random.uintLessThan(usize, colr2.len)] = random.int(u8);
        cpal2[random.uintLessThan(usize, cpal2.len)] = random.int(u8);
        for (0..8) |g| if (layers(colr2, @intCast(g))) |l| {
            try testing.expect(l.len() <= max_layers);
            for (0..l.len()) |i| {
                _ = paletteColor(cpal2, l.at(i).palette);
            }
        };
    }
}

/// Test helper: `part` is a slice of `whole`'s memory.
fn expectInside(part: []const u8, whole: []const u8) !void {
    try testing.expect(@intFromPtr(part.ptr) >= @intFromPtr(whole.ptr));
    try testing.expect(@intFromPtr(part.ptr) + part.len <= @intFromPtr(whole.ptr) + whole.len);
}

test "a glyph with more layers than the cap isn't a color glyph" {
    var many: [max_layers + 1]test_font.ColrLayer = undefined;
    for (&many) |*l| l.* = .{ .glyph = 1, .palette = 0 };
    const colr = try test_font.colrTable(testing.allocator, &.{ .{ .glyph = 3, .layers = &many }, .{ .glyph = 4, .layers = many[0..max_layers] } });
    defer testing.allocator.free(colr);
    try testing.expectEqual(null, layers(colr, 3));
    try testing.expectEqual(max_layers, layers(colr, 4).?.len());
}
