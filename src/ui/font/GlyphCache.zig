// SPDX-License-Identifier: MIT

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
const Color = @import("../render/color.zig").Color;
const Bitmap = @import("../render/Bitmap.zig");
const DrawList = @import("../render/DrawList.zig");
const software = @import("../render/software.zig");
const media_png = @import("../media/png.zig");
const color = @import("color.zig");
const colr_v1 = @import("colr.zig");
const path = @import("../render/path.zig");

const log = std.log.scoped(.font);
const GlyphCache = @This();

/// Index of a font added with `addFont`.
pub const FontId = u16;

gpa: std.mem.Allocator,
/// Fonts by id. Each still borrows its file data from the caller.
fonts: std.ArrayList(Font) = .empty,
map: std.AutoHashMapUnmanaged(Key, ?raster.GlyphBitmap) = .empty,
/// Loaded fonts' fallbacks borrowing a font (review of #1026): how many
/// by its id. `zui.fonts` refuses to unload one still borrowed.
borrows: std.AutoHashMapUnmanaged(FontId, u16) = .empty,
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
    /// The text's color (straight RGBA, above bit 32 set) for a glyph of
    /// COLR layers, whose 0xFFFF entry is drawn in it; 0 for others.
    fg: u64 = 0,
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
    c.borrows.deinit(c.gpa);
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

/// #1026: takes font `id` out (a font loaded at run time, about to be
/// freed): every mask goes (they're made again as drawn), and every slot
/// reading its bytes (it, slots a font dropped earlier pointed at it,
/// its variable instances) now holds a font on other bytes, so a draw
/// list still naming one never reads freed memory. Ids aren't reused.
/// `error.LastFont` when no font on other bytes is registered.
///
/// Fonts are matched by where their bytes start (`Font.data.ptr`), not
/// by the allocation holding them: before freeing, the caller makes sure
/// no other font registered starts elsewhere in that allocation (one
/// from a subslice of it is neither moved nor kept from being the
/// replacement). One allocation per font, as `zui.fonts` makes, holds.
///
/// Only for bytes about to be freed: every font registered on them is
/// moved, so a font on bytes something else still reads (the bundled
/// fonts, embedded and shared by every face set; another live font's)
/// is never dropped. Those need no dropping: their bytes stay, and
/// `clear` alone frees the masks.
// ponytail: clears every font's masks, not only its; unloading is rare.
pub fn dropFont(c: *GlyphCache, id: FontId) error{LastFont}!void {
    if (id >= c.fonts.items.len) return;
    const victim = c.fonts.items[id].data.ptr;
    const other: usize = for (c.fonts.items, 0..) |f, k| {
        if (f.data.ptr != victim) break k;
    } else return error.LastFont;
    c.clear();
    const keep = c.fonts.items[other];
    for (c.fonts.items) |*f| if (f.data.ptr == victim) {
        f.* = keep;
    };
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
    return c.getPainted(font, glyph, size_px, pen_x, synthetic, .{ .r = 0, .g = 0, .b = 0 });
}

/// `getStyled` for a glyph command drawn in `fg`: a color glyph
/// (`Font.isColorGlyph`) comes as an image (`GlyphBitmap.color`), its
/// COLR layers in their palette's colors and `fg` for the text's; a CBDT
/// image decoded and scaled into the glyph's box. Color glyphs aren't
/// made bold or slanted. Other glyphs are as `getStyled` gives them
/// (that is `getPainted` in black).
pub fn getPainted(c: *GlyphCache, font: FontId, glyph: u16, size_px: f32, pen_x: f32, synthetic_in: FontStyle, fg: Color) raster.Error!?Placed {
    var synthetic = synthetic_in;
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
    // A font with color glyphs: whether this is one (a lookup or two in
    // its tables), and the text's color where its layers may use it.
    var fg_key: u64 = 0;
    var is_color = false;
    if (font < c.fonts.items.len and c.fonts.items[font].hasColor()) {
        const f = &c.fonts.items[font];
        const layered = f.colorPaint(glyph) or f.colorLayers(glyph) != null;
        is_color = layered or f.colorBitmap(glyph, 0) != null;
        if (is_color) synthetic = .{};
        if (layered) fg_key = 1 << 32 | @as(u64, fg.r) << 24 | @as(u64, fg.g) << 16 | @as(u64, fg.b) << 8 | fg.a;
    }
    const key: Key = .{ .font = font, .glyph = glyph, .size = size_64, .quarter = quarter, .hinted = hinted, .synthetic = synthetic, .fg = fg_key };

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
    const subpixel = @as(f32, @floatFromInt(quarter)) / 4;
    const drawn = if (is_color)
        c.colorGlyph(&c.fonts.items[font], glyph, drawn_px, subpixel, hinted, fg)
    else
        raster.glyphStyled(c.gpa, &c.rasterizer.?, &c.fonts.items[font], glyph, drawn_px, subpixel, hinted, synthetic);
    var bitmap = drawn catch |err| switch (err) {
        error.InvalidFont, error.Unsupported, error.GlyphTooLarge => blk: {
            log.warn("glyph {d} of font {d}: {s}; drawn as nothing", .{ glyph, font, @errorName(err) });
            break :blk null;
        },
        else => |e| return e,
    };
    errdefer if (bitmap) |*b| b.deinit(c.gpa);
    const size = if (bitmap) |b| b.coverage.len + 4 * (if (b.color) |px| px.len else 0) else 0;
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

/// Most pixels a color bitmap glyph's PNG may have, checked from its
/// header before any are decoded: strikes are at most 255 px a side.
pub const max_bitmap_pixels = 512 * 512;

/// A CBDT image's box at `size_px` from a pen at `x`, y down from the
/// baseline: its strike's metrics scaled each way by that way's ppem.
/// Damage bounds take it from here too (`damage.zig`).
pub fn bitmapRect(b: color.Bitmap, size_px: f32, x: f32) DrawList.Rect {
    const ky = size_px / @as(f32, @floatFromInt(@max(1, b.ppem)));
    const kx = size_px / @as(f32, @floatFromInt(@max(1, b.ppem_x)));
    const m = b.metrics;
    return .{
        .x = x + @as(f32, @floatFromInt(m.bearing_x)) * kx,
        .y = -@as(f32, @floatFromInt(m.bearing_y)) * ky,
        .w = @as(f32, @floatFromInt(m.width)) * kx,
        .h = @as(f32, @floatFromInt(m.height)) * ky,
    };
}

/// Most pixels a COLR glyph's layer masks may hold together: work and
/// memory bounded however many layers cover the same box.
pub const max_layer_pixels = 4 * raster.max_pixels;

/// A color glyph drawn into an image: its COLR layers composited bottom
/// first (each a mask from its outline, filled with its palette color or
/// `fg`), or its CBDT image decoded and scaled into its box.
fn colorGlyph(c: *GlyphCache, f: *const Font, glyph: u16, size_px: f32, subpixel_x: f32, hinted: bool, fg: Color) raster.Error!?raster.GlyphBitmap {
    const gpa = c.gpa;
    if (f.colorPaint(glyph)) return c.paintedGlyph(f, glyph, size_px, subpixel_x, fg);
    if (f.colorLayers(glyph)) |layers| {
        var masks: std.ArrayList(raster.GlyphBitmap) = .empty;
        defer {
            for (masks.items) |*m| m.deinit(gpa);
            masks.deinit(gpa);
        }
        var colors: std.ArrayList(Color) = .empty;
        defer colors.deinit(gpa);
        // The layers' box, in pixels: left and right of the pen, top and
        // bottom up from the baseline.
        var x0: i32 = std.math.maxInt(i32);
        var x1: i32 = std.math.minInt(i32);
        var y1: i32 = std.math.minInt(i32);
        var y0: i32 = std.math.maxInt(i32);
        // The layers' masks, kept until composited: at most
        // `max_layer_pixels` together (and one layer past it).
        var held: usize = 0;
        for (0..layers.len()) |i| {
            const layer = layers.at(i);
            try masks.ensureUnusedCapacity(gpa, 1);
            const m = try raster.glyph(gpa, &c.rasterizer.?, f, layer.glyph, size_px, subpixel_x, hinted) orelse continue;
            masks.appendAssumeCapacity(m);
            held += m.width * m.height;
            if (held > max_layer_pixels) return error.GlyphTooLarge;
            try colors.append(gpa, color.paletteColor(f.tables.cpal, layer.palette) orelse fg);
            x0 = @min(x0, m.left);
            x1 = @max(x1, m.left + @as(i32, @intCast(m.width)));
            y1 = @max(y1, m.top);
            y0 = @min(y0, m.top - @as(i32, @intCast(m.height)));
        }
        if (masks.items.len == 0) return null;
        const w: usize = @intCast(@as(i64, x1) - x0);
        const h: usize = @intCast(@as(i64, y1) - y0);
        if (w * h > raster.max_pixels) return error.GlyphTooLarge;
        const px = try gpa.alloc(u32, w * h);
        errdefer gpa.free(px);
        @memset(px, 0);
        var image: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
        for (masks.items, colors.items) |m, col| image.blendMask(m.left - x0, y1 - m.top, m.width, m.height, m.coverage, col);
        return .{ .width = w, .height = h, .left = x0, .top = y1, .coverage = try gpa.alloc(u8, 0), .color = px };
    }
    const b = f.colorBitmap(glyph, size_px) orelse return null;
    const png = media_png.decode(gpa, b.png, .{ .max_pixels = max_bitmap_pixels }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFont,
    };
    defer png.deinit(gpa);
    // The image's box at this size, from the pen, y down from the baseline.
    const rect = bitmapRect(b, size_px, subpixel_x);
    const left = @floor(rect.x);
    const top = @floor(rect.y);
    const w_f = @ceil(rect.x + rect.w) - left;
    const h_f = @ceil(rect.y + rect.h) - top;
    if (!(w_f >= 1 and h_f >= 1)) return null;
    if (w_f * h_f > raster.max_pixels) return error.GlyphTooLarge;
    const w: usize = @intFromFloat(w_f);
    const h: usize = @intFromFloat(h_f);
    const px = try gpa.alloc(u32, w * h);
    errdefer gpa.free(px);
    @memset(px, 0);
    var image: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
    // Scaled as any image is drawn: in linear light, averaged when
    // shrunk past 2× (Noto's 109 px strike drawn at 14 px).
    const cmd: DrawList.Command = .{ .image = .{ .bounds = .{ .x = rect.x - left, .y = rect.y - top, .w = rect.w, .h = rect.h }, .pixel_width = png.width, .pixel_height = png.height, .pixels = png.pixels } };
    software.render(gpa, &.{cmd}, &image, &c.rasterizer.?, c) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFont,
    };
    return .{ .width = w, .height = h, .left = @intFromFloat(left), .top = @intFromFloat(-top), .coverage = try gpa.alloc(u8, 0), .color = px };
}

/// A COLRv1 glyph: its paint graph as draw commands (`colr.draw`),
/// rendered into an image as big as what they fill.
fn paintedGlyph(c: *GlyphCache, f: *const Font, glyph: u16, size_px: f32, subpixel_x: f32, fg: Color) raster.Error!?raster.GlyphBitmap {
    const gpa = c.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const k = size_px / @as(f32, @floatFromInt(f.units_per_em));
    var list: DrawList = .{};
    _ = colr_v1.draw(a, f, glyph, .{ .a = k, .d = -k, .e = subpixel_x }, fg, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidFont => return error.InvalidFont,
    };
    // What the fills cover, in pixels from the pen and baseline: each
    // within the groups around it (`path.bounds` reaches a pixel past a
    // fill; fills aren't stroked, so that pixel is taken back).
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    var within: [colr_v1.max_depth + 1]DrawList.Rect = undefined;
    var depth: usize = 0;
    // What the renderer will touch, fills and groups' layers together: at
    // most `max_layer_pixels`, as COLR v0's layers.
    var work: f32 = 0;
    for (list.commands.items) |cmd| switch (cmd) {
        .push_group => |g| {
            if (depth == within.len) return error.InvalidFont;
            var r = fillBounds(g.clip.?);
            if (depth > 0) r = meet(r, within[depth - 1]);
            within[depth] = r;
            depth += 1;
            if (r.w > 0 and r.h > 0) work += r.w * r.h;
            if (!(work <= max_layer_pixels)) return error.GlyphTooLarge;
        },
        .pop_group => depth -= 1,
        .path => |p| {
            var r = fillBounds(p);
            if (depth > 0) r = meet(r, within[depth - 1]);
            if (!(r.w > 0 and r.h > 0)) continue;
            work += r.w * r.h;
            if (!(work <= max_layer_pixels)) return error.GlyphTooLarge;
            x0 = @min(x0, r.x);
            y0 = @min(y0, r.y);
            x1 = @max(x1, r.x + r.w);
            y1 = @max(y1, r.y + r.h);
        },
        else => {},
    };
    if (!(x1 > x0 and y1 > y0)) return null;
    // Within reach of a pen (a glyph moved a world away is no glyph).
    const reach: f32 = 1 << 20;
    if (!(x0 >= -reach and y0 >= -reach and x1 <= reach and y1 <= reach)) return error.GlyphTooLarge;
    const left = @floor(x0);
    const top = @floor(y0);
    const w_f = @ceil(x1) - left;
    const h_f = @ceil(y1) - top;
    if (!(w_f * h_f <= raster.max_pixels)) return error.GlyphTooLarge;
    const w: usize = @intFromFloat(w_f);
    const h: usize = @intFromFloat(h_f);
    const moved = try a.alloc(DrawList.Command, list.commands.items.len);
    for (moved, list.commands.items) |*m, cmd| m.* = DrawList.translated(cmd, -left, -top);
    const px = try gpa.alloc(u32, w * h);
    errdefer gpa.free(px);
    @memset(px, 0);
    var image: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
    software.render(gpa, moved, &image, &c.rasterizer.?, c) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFont,
    };
    return .{ .width = w, .height = h, .left = @intFromFloat(left), .top = @intFromFloat(-top), .coverage = try gpa.alloc(u8, 0), .color = px };
}

/// Where a fill draws, in pixels (`path.bounds` less its stroke's pixel),
/// or nothing.
fn fillBounds(p: path.Path) DrawList.Rect {
    const r = path.bounds(p) orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 };
}

/// Where two rects meet (empty: no width or height).
fn meet(a: DrawList.Rect, b: DrawList.Rect) DrawList.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @min(a.x + a.w, b.x + b.w) - x, .h = @min(a.y + a.h, b.y + b.h) - y };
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
    testing.log_level = .err; // its warnings are expected (#606)
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    var c, const id = try testCache(&t, 1 << 20);
    defer c.deinit();
    // Glyph 2 runs an arithmetic operator (error.Unsupported).
    try testing.expectEqual(null, try c.get(id, 2, 10, 0));
    try testing.expect((try c.get(id, 1, 10, 0)) != null);
}

test "a position or size that isn't a finite number draws nothing" {
    testing.log_level = .err; // its warnings are expected (#606)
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
    testing.log_level = .err; // its warnings are expected (#606)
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

const black: Color = .{ .r = 0, .g = 0, .b = 0 };

/// Test helper: the color pixel at (`x`, `y`) up from the baseline.
fn colorAt(p: Placed, pen: i32, x: i32, y_up: i32) u32 {
    const g = p.mask;
    const col = x - (p.x - pen);
    const row = g.top - 1 - y_up;
    return g.color.?[@as(usize, @intCast(row)) * g.width + @as(usize, @intCast(col))];
}

test "a COLR glyph is its layers, each in its palette color; 0xFFFF is the text's color" {
    const data = try @import("test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(data));
    const blue: Color = .{ .r = 0, .g = 0, .b = 255 };
    // At 100 px: the square is 10 × 10 px, the triangle 30 × 40.
    const p = (try c.getPainted(id, 5, 100, 0, .{}, blue)).?;
    try testing.expectEqual(0, p.mask.coverage.len);
    try testing.expectEqual(0xffff0000, colorAt(p, 0, 5, 5)); // the square, on top
    try testing.expectEqual(0xff0000ff, colorAt(p, 0, 15, 10)); // the triangle below it
    try testing.expectEqual(0, colorAt(p, 0, 29, 39)); // outside both
    // Another text color is another entry; the same is a hit.
    const green = (try c.getPainted(id, 5, 100, 0, .{}, .{ .r = 0, .g = 255, .b = 0 })).?;
    try testing.expectEqual(0xff00ff00, colorAt(green, 0, 15, 10));
    _ = try c.getPainted(id, 5, 100, 0, .{}, blue);
    try testing.expectEqual(2, c.misses);
    try testing.expectEqual(1, c.hits);
}

test "a CBDT glyph is its PNG scaled into its box; the text's color doesn't change it" {
    const data = try @import("test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(data));
    // 4 px at 4 ppem drawn at 8: 8 × 8 px from the pen, on the baseline.
    const p = (try c.getPainted(id, 3, 8, 10, .{}, .{ .r = 255, .g = 0, .b = 0 })).?;
    try testing.expectEqual(10, p.x);
    try testing.expectEqual(8, p.mask.width);
    try testing.expectEqual(8, p.mask.height);
    try testing.expectEqual(8, p.mask.top);
    const green = @import("../render/Bitmap.zig").pack(.{ .r = 0, .g = 255, .b = 0, .a = 128 });
    for (p.mask.color.?) |px| try testing.expectEqual(green, px);
    // Bytes: the image's.
    try testing.expectEqual(4 * 64, c.bytes);
    _ = try c.getPainted(id, 3, 8, 10, .{}, .{ .r = 0, .g = 0, .b = 255 });
    try testing.expectEqual(1, c.hits);
}

test "a CBDT strike wider or narrower than it is tall scales each way by its own size" {
    const gpa = testing.allocator;
    const test_font = @import("test_font.zig");
    var px: [20 * 20]u32 = @splat(0xff00ff00);
    const png = try @import("../render/png.zig").encode(gpa, .{ .pixels = &px, .width = 20, .height = 20, .stride = 20 });
    defer gpa.free(png);
    const b = try test_font.bitmapTables(gpa, 20, 3, &.{.{ .width = 20, .height = 20, .bearing_y = 20, .advance = 20, .png = png }}, .offsets32, false);
    defer gpa.free(b.cblc);
    defer gpa.free(b.cbdt);
    b.cblc[8 + 44] = 10; // ppemX: 10 px an em across, 20 down
    var t: TestFont = .{ .extra = &.{ .{ .tag = "CBLC", .data = b.cblc }, .{ .tag = "CBDT", .data = b.cbdt } } };
    defer t.deinit();
    var c = GlyphCache.init(gpa, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(try t.build(true)));
    const p = (try c.getPainted(id, 3, 20, 0, .{}, black)).?;
    try testing.expectEqual(40, p.mask.width);
    try testing.expectEqual(20, p.mask.height);
}

test "a bitmap glyph's PNG bigger than the cap isn't decoded: it draws nothing" {
    testing.log_level = .err; // its warnings are expected (#606)
    const gpa = testing.allocator;
    const test_font = @import("test_font.zig");
    // A whole PNG one row past the cap (it decodes with a higher one).
    const w = 512;
    const h = 513;
    comptime std.debug.assert(w * (h - 1) == 512 * 512);
    const px = try gpa.alloc(u32, w * h);
    defer gpa.free(px);
    @memset(px, 0xff00ff00);
    const png = try @import("../render/png.zig").encode(gpa, .{ .pixels = px, .width = w, .height = h, .stride = w });
    defer gpa.free(png);
    const decoded = try media_png.decode(gpa, png, .{ .max_pixels = w * h });
    decoded.deinit(gpa);
    // Its box drawn at 8 px from a 4 ppem strike: 510 × 510 px, well
    // under what a glyph may be.
    const b = try test_font.bitmapTables(gpa, 4, 3, &.{.{ .width = 255, .height = 255, .bearing_y = 4, .advance = 4, .png = png }}, .offsets32, false);
    defer gpa.free(b.cblc);
    defer gpa.free(b.cbdt);
    var t: TestFont = .{ .extra = &.{ .{ .tag = "CBLC", .data = b.cblc }, .{ .tag = "CBDT", .data = b.cbdt } } };
    defer t.deinit();
    var c = GlyphCache.init(gpa, 16 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(try t.build(true)));
    try testing.expectEqual(null, try c.getPainted(id, 3, 8, 0, .{}, black));
    try testing.expect((try c.getPainted(id, 1, 8, 0, .{}, black)) != null);
}

test "a COLR glyph of many big layers is too much work: it draws nothing; the frame goes on" {
    testing.log_level = .err; // its warnings are expected (#606)
    const gpa = testing.allocator;
    const test_font = @import("test_font.zig");
    // 256 layers of the square (0.1 em): at 5200 px each is 520 × 520
    // px, their union far under a glyph's most, their sum far over.
    var layers: [256]test_font.ColrLayer = @splat(.{ .glyph = 1, .palette = 0xffff });
    const colr = try test_font.colrTable(gpa, &.{.{ .glyph = 5, .layers = &layers }});
    defer gpa.free(colr);
    var t: TestFont = .{ .extra = &.{.{ .tag = "COLR", .data = colr }} };
    defer t.deinit();
    var c = GlyphCache.init(gpa, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(try t.build(false)));
    try testing.expectEqual(null, try c.getPainted(id, 5, 5200, 0, .{}, black));
    // A few such layers are fine.
    const few = try test_font.colrTable(gpa, &.{.{ .glyph = 5, .layers = layers[0..4] }});
    defer gpa.free(few);
    var t2: TestFont = .{ .extra = &.{.{ .tag = "COLR", .data = few }} };
    defer t2.deinit();
    const id2 = try c.addFont(try Font.parse(try t2.build(false)));
    try testing.expect((try c.getPainted(id2, 5, 5200, 0, .{}, black)) != null);
}

test "color glyphs fail cleanly on every allocation" {
    const data = try @import("test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    const font = try Font.parse(data);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, fnt: Font) !void {
            var c = GlyphCache.init(gpa, 1 << 20);
            defer c.deinit();
            const id = try c.addFont(fnt);
            _ = try c.getPainted(id, 5, 40, 0, .{}, black);
            _ = try c.getPainted(id, 3, 8, 0, .{}, black);
        }
    }.f, .{font});
}

test "COLRv1: a paint graph drawn as its glyphs clip its fills: solid, layers, moved, a gradient" {
    const data = try @import("test_font.zig").colrV1Font(testing.allocator);
    defer testing.allocator.free(data);
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(data));
    try testing.expect(c.fonts.items[id].isColorGlyph(5));
    const white: Color = .{ .r = 255, .g = 255, .b = 255 };
    // At 100 px: the square is 10 × 10 px, the triangle 30 × 40.
    const solid = (try c.getPainted(id, 5, 100, 0, .{}, white)).?;
    try testing.expectEqual(0xffff0000, colorAt(solid, 0, 5, 5));
    try testing.expectEqual(10, solid.mask.width);
    const layers = (try c.getPainted(id, 7, 100, 0, .{}, white)).?;
    try testing.expectEqual(0xffff0000, colorAt(layers, 0, 5, 5));
    try testing.expectEqual(0xffffffff, colorAt(layers, 0, 15, 10));
    const moved = (try c.getPainted(id, 8, 100, 0, .{}, white)).?;
    try testing.expectEqual(10, moved.x);
    try testing.expectEqual(0xffff0000, colorAt(moved, 0, 15, 5));
    const ramp = (try c.getPainted(id, 9, 100, 0, .{}, white)).?;
    const left = colorAt(ramp, 0, 0, 5);
    const right = colorAt(ramp, 0, 9, 5);
    try testing.expect(left >> 16 & 0xff > 200 and left & 0xff < 40);
    try testing.expect(right & 0xff > 200 and right >> 16 & 0xff < 40);
}

test "COLRv1: an outline in an outline clips to both; a clip box cuts what a transform grows" {
    const data = try @import("test_font.zig").colrV1Font(testing.allocator);
    defer testing.allocator.free(data);
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(data));
    // The square inside the triangle: blue where both are, nothing where
    // only the triangle is.
    const both = (try c.getPainted(id, 11, 100, 0, .{}, black)).?;
    try testing.expectEqual(0xff0000ff, colorAt(both, 0, 5, 5));
    try testing.expect(both.mask.width <= 10);
    // Scaled 1.5× to -7.5..7.5 px, the clip box keeping -5 and on.
    const grown_glyph = (try c.getPainted(id, 13, 100, 0, .{}, black)).?;
    try testing.expectEqual(-5, grown_glyph.x);
    try testing.expectEqual(13, grown_glyph.mask.width);
    try testing.expectEqual(0xffff0000, colorAt(grown_glyph, 0, -3, -3));
    try testing.expectEqual(0xffff0000, colorAt(grown_glyph, 0, 6, 6));
}

test "COLRv1: a glyph moved a world away, or fills over too many pixels together, draws nothing" {
    testing.log_level = .err; // its warnings are expected (#606)
    const gpa = testing.allocator;
    const tf = @import("test_font.zig");
    const red: tf.Paint = .{ .solid = .{ .palette = 0 } };
    const square: tf.Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    // Shrunk twice, moved, grown twice: 1,000 px wide, 5·10^9 px away.
    const small: tf.Paint = .{ .scale = .{ .sx = 0.00012, .sy = 0.00012, .paint = &.{ .scale = .{ .sx = 0.001, .sy = 0.001, .paint = &square } } } };
    const far: tf.Paint = .{ .transform = .{ .m = .{ 30000, 0, 0, 30000, 0, 0 }, .paint = &.{ .transform = .{ .m = .{ 30000, 0, 0, 30000, 0, 0 }, .paint = &.{ .translate = .{ .dx = 55, .dy = 0, .paint = &small } } } } } };
    // 200 layers of the square grown to 1,000 px a side.
    const big: tf.Paint = .{ .transform = .{ .m = .{ 100, 0, 0, 100, 0, 0 }, .paint = &square } };
    var layers: [200]tf.Paint = @splat(big);
    const table = try tf.colrV1Table(gpa, &.{ .{ .glyph = 5, .paint = far }, .{ .glyph = 7, .paint = .{ .layers = .{ .first = 0, .count = 200 } } } }, &layers);
    defer gpa.free(table);
    const cpal = try tf.cpalTable(gpa, 1, &.{.{ 255, 0, 0, 255 }});
    defer gpa.free(cpal);
    var t: TestFont = .{ .extra = &.{ .{ .tag = "COLR", .data = table }, .{ .tag = "CPAL", .data = cpal } } };
    defer t.deinit();
    var c = GlyphCache.init(gpa, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(try t.build(true)));
    try testing.expectEqual(null, try c.getPainted(id, 5, 100, 0, .{}, black));
    try testing.expectEqual(null, try c.getPainted(id, 7, 100, 0, .{}, black));
}

test "COLRv1: a glyph painting itself, or layers fanning out past the budget, is drawn as nothing" {
    testing.log_level = .err; // its warnings are expected (#606)
    const data = try @import("test_font.zig").colrV1Font(testing.allocator);
    defer testing.allocator.free(data);
    var c = GlyphCache.init(testing.allocator, 1 << 20);
    defer c.deinit();
    const id = try c.addFont(try Font.parse(data));
    try testing.expectEqual(null, try c.getPainted(id, 10, 100, 0, .{}, black));
    try testing.expectEqual(null, try c.getPainted(id, 12, 100, 0, .{}, black));
}
