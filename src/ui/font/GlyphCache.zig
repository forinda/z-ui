// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Rasterized glyphs, kept so each one is drawn once instead of every
//! frame.
//!
//! A glyph is cached per (font, glyph, size, subpixel position, hinted,
//! synthetic bold and italic),
//! and drawn at the size its key holds (1/64 px).
//! Pen positions are quantized to quarter pixels: four variants per glyph
//! and size keep text spacing smooth without rasterizing every fraction.

const std = @import("std");
const Font = @import("Font.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const raster = @import("rasterize.zig");
const TextContrast = @import("../render/TextContrast.zig");
const FontStyle = @import("../render/DrawList.zig").FontStyle;

const log = std.log.scoped(.font);
const GlyphCache = @This();

/// Index of a font added with `addFont`.
pub const FontId = u16;

gpa: std.mem.Allocator,
/// Fonts by id. Each still borrows its file data from the caller.
fonts: std.ArrayList(Font) = .empty,
map: std.AutoHashMapUnmanaged(Key, ?raster.GlyphBitmap) = .empty,
/// Scratch canvas shared by all rasterizations.
rasterizer: ?Rasterizer = null,
/// Bytes of coverage held, and the most we hold before clearing.
bytes: usize = 0,
budget: usize,
/// The last mask bigger than the whole budget: returned, not cached,
/// freed by the next `get`.
oversize: ?raster.GlyphBitmap = null,
hits: u64 = 0,
misses: u64 = 0,
/// Times the cache was cleared (`clear`, or over budget): masks looked
/// up before one are gone.
clears: u64 = 0,
/// The coverage tables the renderer draws these glyphs through, so dark
/// text on light weighs as much as light on dark. Set to
/// `TextContrast.init(...)` to tune, `.off` for plain linear light;
/// a change repaints the whole window at `Ui.run`'s next frame.
contrast: TextContrast = .default,
/// Glyphs at sizes up to this many pixels get light vertical autohinting
/// (`rasterize.zig`): the font's x-height snapped to a whole pixel, so
/// small lowercase text has crisp tops instead of half-covered rows.
/// Nothing moves sideways: advances, positions and widths are the same
/// either way. 0 turns it off. Above 20 px stems and bowls span several
/// pixels, so a soft top row matters less, while the stretch (up to
/// 5% at 20 px, against x-height rounding of 6–7% at 12 px) starts to
/// show as letters out of proportion with unhinted larger text. A
/// change repaints the whole window at `Ui.run`'s next frame.
hint_max_px: f32 = 20,
/// A glyph with a size or position out of range was asked for and
/// logged; later ones aren't, so a bad frame doesn't flood the log.
warned_bad_number: bool = false,

/// Largest size `get` takes, in pixels: 2^24, which f32 holds exactly
/// and a `Key` holds in 1/64 px with room to spare. Sizes below it can
/// still be too large to rasterize (`GlyphTooLarge`).
const max_size: f32 = 1 << 24;
/// Farthest pen position `get` takes, in pixels either way, as the
/// renderer clamps the rest of a frame's positions.
const max_pen: f32 = 1e9;

const Key = struct {
    font: FontId,
    glyph: u16,
    /// Size in 1/64 px.
    size: u32,
    /// Subpixel x offset in quarter pixels, 0..3.
    quarter: u2,
    /// Drawn with its x-height snapped (`hint_max_px`).
    hinted: bool,
    synthetic: FontStyle,
};

/// A cached mask and the pixel column its left edge goes at.
pub const Placed = struct {
    /// Valid until the next `get` (which may evict).
    mask: *const raster.GlyphBitmap,
    x: i32,
};

/// An empty cache holding at most `budget_bytes` of masks.
pub fn init(gpa: std.mem.Allocator, budget_bytes: usize) GlyphCache {
    return .{ .gpa = gpa, .budget = budget_bytes };
}

/// Frees the masks and fonts.
pub fn deinit(c: *GlyphCache) void {
    c.clear();
    c.map.deinit(c.gpa);
    c.fonts.deinit(c.gpa);
    if (c.rasterizer) |*r| r.deinit(c.gpa);
}

/// Adds `font` to the cache: its id for `text.Face`. A font without an
/// x-height in its OS/2 table gets one measured from its 'x', for
/// hinting.
pub fn addFont(c: *GlyphCache, font: Font) error{OutOfMemory}!FontId {
    var f = font;
    if (f.x_height == null) f.x_height = raster.measureXHeight(c.gpa, &f);
    try c.fonts.append(c.gpa, f);
    return @intCast(c.fonts.items.len - 1);
}

/// Number of cached glyphs (including ones without ink).
pub fn count(c: *const GlyphCache) usize {
    return c.map.count();
}

/// The glyph's mask at `size_px` for a pen at `pen_x` pixels, or null for
/// glyphs without ink. Rasterizes on first use. A size or position that
/// isn't a finite number in range (a NaN from a hand-made rect), or a
/// glyph too large to rasterize, draws nothing: one bad glyph never fails
/// a frame.
pub fn get(c: *GlyphCache, font: FontId, glyph: u16, size_px: f32, pen_x: f32) raster.Error!?Placed {
    return c.getStyled(font, glyph, size_px, pen_x, .{});
}

/// `get`, made bold or slanted as `synthetic` asks (a glyph command's
/// `synthetic`: its family has no such face; `rasterize.glyphStyled`).
/// Each style is cached on its own.
pub fn getStyled(c: *GlyphCache, font: FontId, glyph: u16, size_px: f32, pen_x: f32, synthetic: FontStyle) raster.Error!?Placed {
    if (!(size_px > 0 and size_px <= max_size and @abs(pen_x) <= max_pen)) {
        if (!c.warned_bad_number) log.warn("glyph {d} of font {d} at {d} px, pen {d}: not a size and position; drawn as nothing", .{ glyph, font, size_px, pen_x });
        c.warned_bad_number = true;
        return null;
    }
    // Quarter-pixel subpixel position; .9 rounds up onto the next pixel.
    const quarters: i64 = @intFromFloat(@round(pen_x * 4));
    const whole: i32 = @intCast(@divFloor(quarters, 4));
    const quarter: u2 = @intCast(@mod(quarters, 4));
    // Drawn at the size the key holds, so two sizes sharing a key never
    // snap their x-heights to different pixels.
    const size_64: u32 = @intFromFloat(@round(size_px * 64));
    const drawn_px: f32 = @as(f32, @floatFromInt(size_64)) / 64;
    const hinted = drawn_px <= c.hint_max_px;
    const key: Key = .{ .font = font, .glyph = glyph, .size = size_64, .quarter = quarter, .hinted = hinted, .synthetic = synthetic };

    if (c.map.getPtr(key)) |entry| {
        c.hits += 1;
        return if (entry.*) |*g| .{ .mask = g, .x = whole + g.left } else null;
    }
    c.misses += 1;
    c.dropOversize();

    if (c.rasterizer == null) c.rasterizer = try Rasterizer.init(c.gpa, 1, 1);
    // A glyph the font can't give us (malformed, or an operator we don't
    // run) has no ink, and is cached so: one bad glyph doesn't stop the
    // rest of a frame from drawing.
    var bitmap = raster.glyphStyled(c.gpa, &c.rasterizer.?, &c.fonts.items[font], glyph, drawn_px, @as(f32, @floatFromInt(quarter)) / 4, hinted, synthetic) catch |err| switch (err) {
        error.InvalidFont, error.Unsupported, error.GlyphTooLarge => blk: {
            log.warn("glyph {d} of font {d}: {s}; drawn as nothing", .{ glyph, font, @errorName(err) });
            break :blk null;
        },
        else => |e| return e,
    };
    errdefer if (bitmap) |*b| b.deinit(c.gpa);
    const size = if (bitmap) |b| b.coverage.len else 0;
    // ponytail: clears everything when full; a re-fill costs one frame of
    // rasterizing. Switch to LRU eviction if profiles show thrashing.
    log.debug("rasterized glyph {d} of font {d} at {d:.2} px ({d} bytes)", .{ glyph, font, drawn_px, size });
    if (size > c.budget) {
        c.oversize = bitmap;
        return .{ .mask = &c.oversize.?, .x = whole + c.oversize.?.left };
    }
    if (c.bytes + size > c.budget) {
        log.debug("over budget ({d} + {d} of {d} bytes): clearing {d} glyphs", .{ c.bytes, size, c.budget, c.map.count() });
        c.clear();
    }
    const entry = try c.map.getOrPut(c.gpa, key);
    entry.value_ptr.* = bitmap;
    c.bytes += size;
    return if (entry.value_ptr.*) |*g| .{ .mask = g, .x = whole + g.left } else null;
}

fn dropOversize(c: *GlyphCache) void {
    if (c.oversize) |*g| g.deinit(c.gpa);
    c.oversize = null;
}

/// Drops every cached glyph (fonts stay).
pub fn clear(c: *GlyphCache) void {
    c.dropOversize();
    var it = c.map.valueIterator();
    while (it.next()) |v| if (v.*) |*g| g.deinit(c.gpa);
    c.map.clearRetainingCapacity();
    c.bytes = 0;
    c.clears += 1;
}

const testing = std.testing;
const TestFont = @import("test_font.zig").TestFont;

fn testCache(t: *TestFont, budget: usize) !struct { GlyphCache, FontId } {
    var c = GlyphCache.init(testing.allocator, budget);
    const id = try c.addFont(try Font.parse(try t.build(false)));
    return .{ c, id };
}

test "a repeated request is a hit" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    const a = (try c.get(id, 1, 10, 3.0)).?;
    try testing.expectEqual(3, a.x);
    try testing.expectEqualSlices(u8, &.{255}, a.mask.coverage);
    _ = try c.get(id, 1, 10, 3.0);
    try testing.expectEqual(1, c.misses);
    try testing.expectEqual(1, c.hits);
}

test "pen positions in the same quarter pixel share an entry" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    _ = try c.get(id, 1, 10, 1.49);
    _ = try c.get(id, 1, 10, 1.51); // both round to 1.5
    try testing.expectEqual(1, c.misses);
    _ = try c.get(id, 1, 10, 1.25);
    try testing.expectEqual(2, c.misses);
}

test "a pen just below the next pixel rounds onto it" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    const a = (try c.get(id, 1, 10, 2.9)).?; // quarter 4 = next pixel, offset 0
    try testing.expectEqual(3, a.x);
    try testing.expectEqualSlices(u8, &.{255}, a.mask.coverage);
}

test "glyphs without ink are cached as null" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    try testing.expectEqual(null, try c.get(id, 5, 10, 0));
    try testing.expectEqual(null, try c.get(id, 5, 10, 0));
    try testing.expectEqual(1, c.hits);
}

test "sizes and fonts are separate entries" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    const id2 = try c.addFont(c.fonts.items[id]);
    _ = try c.get(id, 1, 10, 0);
    _ = try c.get(id, 1, 20, 0);
    _ = try c.get(id2, 1, 10, 0);
    try testing.expectEqual(3, c.misses);
}

test "a synthetic style is an entry of its own, drawn in that style" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    const plain = (try c.getStyled(id, 1, 100, 0, .{})).?.mask.width;
    const bold = (try c.getStyled(id, 1, 100, 0, .{ .bold = true })).?.mask.width;
    _ = try c.getStyled(id, 1, 100, 0, .{ .italic = true });
    _ = try c.getStyled(id, 1, 100, 0, .{ .bold = true, .italic = true });
    try testing.expectEqual(4, c.misses);
    try testing.expect(bold > plain);
    _ = try c.getStyled(id, 1, 100, 0, .{ .bold = true });
    try testing.expectEqual(1, c.hits);
}

test "a mask bigger than the budget is drawn, not cached: bytes stay within it" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 64);
    defer c.deinit();
    _ = try c.get(id, 1, 10, 0);
    const big = (try c.get(id, 2, 50, 0)).?; // a few hundred bytes
    try testing.expect(big.mask.coverage.len > 64);
    try testing.expect(c.bytes <= 64);
    try testing.expectEqual(1, c.count()); // the small one stays
    const again = (try c.get(id, 2, 50, 0)).?; // rasterized again, the old one freed
    try testing.expect(again.mask.coverage.len > 64);
    try testing.expect(c.bytes <= 64);
}

test "going over budget clears the cache and keeps working" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 64); // tiny budget
    defer c.deinit();
    _ = try c.get(id, 2, 50, 0); // a few hundred bytes: over budget
    const a = (try c.get(id, 1, 10, 0)).?;
    try testing.expectEqualSlices(u8, &.{255}, a.mask.coverage);
    try testing.expect(c.bytes <= 64);
    try testing.expectEqual(1, c.count());
}

test "a glyph the font can't draw has no ink; others still draw" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    // Glyph 2 runs an arithmetic operator (error.Unsupported).
    try testing.expectEqual(null, try c.get(id, 2, 10, 0));
    try testing.expect((try c.get(id, 1, 10, 0)) != null);
}

test "a position or size that isn't a finite number draws nothing" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_][2]f32{ .{ 10, nan }, .{ nan, 0 }, .{ inf, 0 }, .{ 10, -inf }, .{ 10, 1e30 }, .{ -10, 0 }, .{ max_size * 2, 0 } }) |sp| {
        try testing.expectEqual(null, try c.get(id, 1, sp[0], sp[1]));
    }
    try testing.expect((try c.get(id, 1, 10, 0)) != null);
}

test "a glyph too large to rasterize draws nothing; the frame goes on" {
    var t: TestFont = .{};
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    try testing.expectEqual(null, try c.get(id, 1, 1e7, 0));
    // The largest size taken is still converted safely, then too large.
    try testing.expectEqual(null, try c.get(id, 1, max_size, 0));
    try testing.expect((try c.get(id, 1, 10, 0)) != null);
}

test "hinting is part of the key: turning it off never serves a hinted mask" {
    const os2 = @import("test_font.zig").os2Table(200);
    var t: TestFont = .{ .os2 = &os2 };
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    // Glyph 1 is a square half the x-height tall: 1.1 px at 11 px, 1 px
    // with the x-height (2.2 px) snapped.
    try testing.expectEqual(1, (try c.get(id, 1, 11, 0)).?.mask.height);
    c.hint_max_px = 0;
    try testing.expectEqual(2, (try c.get(id, 1, 11, 0)).?.mask.height);
    c.hint_max_px = 20;
    try testing.expectEqual(1, (try c.get(id, 1, 11, 0)).?.mask.height);
    try testing.expectEqual(2, c.misses);
    // Above the threshold: not hinted.
    c.hint_max_px = 10;
    try testing.expectEqual(2, (try c.get(id, 1, 11, 0)).?.mask.height);
}

test "two sizes with one key give one mask whichever comes first: hinted at the key's size" {
    const os2 = @import("test_font.zig").os2Table(500);
    var t: TestFont = .{ .os2 = &os2 };
    defer t.deinit();
    // Both are 816/64 px; their x-heights (6.3745 and 6.3755 px) would
    // snap to 6 and 7 px.
    const sizes = [2]f32{ 12.7490234375, 12.7509765625 };
    var masks: [2][]u8 = undefined;
    for (0..2) |first| {
        var c, const id = try testCache(&t, 1 << 20);
        defer c.deinit();
        _ = try c.get(id, 1, sizes[first], 0);
        const other = (try c.get(id, 1, sizes[1 - first], 0)).?;
        try testing.expectEqual(1, c.hits);
        masks[first] = try testing.allocator.dupe(u8, other.mask.coverage);
    }
    defer for (masks) |m| testing.allocator.free(m);
    try testing.expectEqualSlices(u8, masks[0], masks[1]);
}

test "hinting moves nothing sideways: masks' columns and places stay" {
    var hinted = GlyphCache.init(testing.allocator, 1 << 20);
    defer hinted.deinit();
    var plain = GlyphCache.init(testing.allocator, 1 << 20);
    defer plain.deinit();
    plain.hint_max_px = 0;
    const sans = try Font.parse(@import("bundled.zig").sans);
    const h = try hinted.addFont(sans);
    const p = try plain.addFont(sans);
    for ([_]f32{ 11, 12, 13, 14 }) |size| for (0x21..0x7f) |ch| for ([_]f32{ 3, 3.25, 3.5, 3.75 }) |pen| {
        const g = sans.glyphIndex(@intCast(ch));
        const a = (try hinted.get(h, g, size, pen)).?;
        const b = (try plain.get(p, g, size, pen)).?;
        try testing.expectEqual(b.x, a.x);
        try testing.expectEqual(b.mask.left, a.mask.left);
        try testing.expectEqual(b.mask.width, a.mask.width);
    };
}

test "a font added without sxHeight gets its x-height measured from 'x'" {
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    var sans = try Font.parse(@import("bundled.zig").sans);
    sans.x_height = null;
    const id = try c.addFont(sans);
    try testing.expect(c.fonts.items[id].x_height != null);
}
