// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Turns a glyph outline into a coverage mask at a pixel size, using the
//! shared render Rasterizer.
//!
//! Font units (y up, origin at the pen position on the baseline) are
//! scaled by size / units_per_em, shifted right by a subpixel offset, and
//! flipped so y grows down. The canvas is the outline's exact pixel
//! bounds, measured from the outline itself rather than trusting the
//! font's stored bounding box.
//!
//! Light vertical autohinting (`hint`) stretches or squeezes the outline
//! vertically, never sideways, so the font's x-height lands on a whole
//! pixel; the baseline already is one. Lowercase tops and bottoms then
//! end on pixel edges instead of half-covered rows. This is the first
//! step of FreeType's light autohinter (its x-height scale adjustment,
//! rounding up from 3/8 of a pixel), without its blue zones or stem
//! snapping: advances, horizontal positions and widths stay exact.
//!
//! Spec: https://freetype.org/autohinting/hinter.html (FreeType's
//! autohinter; `af_latin_metrics_scale_dim` in its aflatin.c)

const std = @import("std");
const Font = @import("Font.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const FontStyle = @import("../render/DrawList.zig").FontStyle;

/// A glyph's coverage mask and where it goes relative to the pen.
pub const GlyphBitmap = struct {
    width: usize,
    height: usize,
    /// Pixels from the pen x to the mask's left edge.
    left: i32,
    /// Pixels from the baseline up to the mask's top edge.
    top: i32,
    /// width × height coverage values, row-major, top row first. Owned.
    /// Empty for a color glyph.
    coverage: []u8,
    /// A color glyph's pixels instead (emoji: `font/color.zig`), width ×
    /// height premultiplied ARGB, as a Bitmap's; drawn as they are, not
    /// in the text's color. Owned.
    color: ?[]u32 = null,

    /// Frees the coverage and pixels.
    pub fn deinit(g: *GlyphBitmap, gpa: std.mem.Allocator) void {
        gpa.free(g.coverage);
        if (g.color) |px| gpa.free(px);
    }
};

pub const Error = Font.Error || error{ OutOfMemory, GlyphTooLarge };

/// Largest canvas we rasterize, in pixels: far above any sane glyph, far
/// below what a hostile font or size could ask for.
pub const max_pixels = 4096 * 4096;

/// Rasterizes glyph `id` at `size_px` (pixels per em) shifted right by
/// `subpixel_x` (0..1), with its x-height snapped to the pixel grid when
/// `hint` is set and the font has one (`Font.x_height`). Returns null
/// for glyphs without ink (space). `r` is reused scratch; the result is
/// owned by the caller.
pub fn glyph(gpa: std.mem.Allocator, r: *Rasterizer, font: *const Font, id: u16, size_px: f32, subpixel_x: f32, hint: bool) Error!?GlyphBitmap {
    return glyphStyled(gpa, r, font, id, size_px, subpixel_x, hint, .{});
}

/// `glyph`, made bolder or slanted where `synthetic` asks: for a family
/// without a bold or italic face. Bold widens the ink by `boldStrength`
/// pixels to the right; italic slants it by `italic_slant` (x moves
/// right by that much per unit up), as FreeType's `FT_GlyphSlot_Embolden`
/// and `FT_GlyphSlot_Oblique` do.
pub fn glyphStyled(gpa: std.mem.Allocator, r: *Rasterizer, font: *const Font, id: u16, size_px: f32, subpixel_x: f32, hint: bool, synthetic: FontStyle) Error!?GlyphBitmap {
    const scale = size_px / @as(f32, @floatFromInt(font.units_per_em));
    const scale_y = scaleY(font, size_px, hint);
    const shear: f32 = if (synthetic.italic) italic_slant else 0;

    // Pass 1: exact bounds of the outline (control points included, so
    // curves always fit).
    var bounds: Bounds = .{ .shear = shear };
    try font.outline(gpa, id, &bounds);
    const c = try canvas(bounds, scale, scale_y, subpixel_x) orelse return null;
    // Bold widens the mask: the wider one must fit the limit too.
    if (synthetic.bold and !(@as(f32, @floatFromInt(c.width)) + @ceil(boldStrength(size_px)) <= max_pixels / @as(f32, @floatFromInt(c.height))))
        return error.GlyphTooLarge;

    // Pass 2: rasterize into a canvas exactly that size.
    try r.reset(gpa, c.width, c.height);
    var sink: Sink = .{ .r = r, .scale = scale, .scale_y = scale_y, .shear = shear, .dx = subpixel_x - @as(f32, @floatFromInt(c.left)), .top = @floatFromInt(c.top) };
    try font.outline(gpa, id, &sink);
    const coverage = try gpa.alloc(u8, c.width * c.height);
    r.coverage(coverage);
    const g: GlyphBitmap = .{ .width = c.width, .height = c.height, .left = c.left, .top = c.top, .coverage = coverage };
    return if (synthetic.bold) try embolden(gpa, g, boldStrength(size_px)) else g;
}

/// `g` widened `strength` pixels to the right: each pixel the darkest of
/// those up to `strength` to its left (the last one in part), as
/// FreeType's `FT_Bitmap_Embolden` does across. Frees `g`'s coverage.
/// The darkest of each run of pixels comes from runs doubling in length
/// (a sparse table, row by row in place), so the work grows with the
/// output's pixels times log2 of `strength`, not times `strength`.
// ponytail: widens across only, as stems carry a glyph's weight; thin
// horizontal bars ('e', 't') stay thin. Embolden the outline (offset
// along its normals, FT_Outline_EmboldenXY) if that shows.
fn embolden(gpa: std.mem.Allocator, g: GlyphBitmap, strength: f32) error{OutOfMemory}!GlyphBitmap {
    var src = g;
    defer src.deinit(gpa);
    const whole: usize = @intFromFloat(@floor(strength));
    const part = strength - @floor(strength);
    const width = g.width + @as(usize, @intFromFloat(@ceil(strength)));
    const out = try gpa.alloc(u8, width * g.height);
    // Each pixel: the darkest of the `run` pixels ending at it.
    const run = whole + 1;
    for (0..g.height) |y| {
        const row = g.coverage[y * g.width ..][0..g.width];
        const o = out[y * width ..][0..width];
        @memcpy(o[0..g.width], row);
        @memset(o[g.width..], 0);
        // Runs of `len` (a power of two), going right to left so each
        // step reads the last step's values.
        var len: usize = 1;
        while (len * 2 <= run) : (len *= 2) {
            var x = width;
            while (x > len) {
                x -= 1;
                o[x] = @max(o[x], o[x - len]);
            }
        }
        // Two runs of `len`, overlapping, cover `run`.
        const rest = run - len;
        if (rest > 0) {
            var x = width;
            while (x > rest) {
                x -= 1;
                o[x] = @max(o[x], o[x - rest]);
            }
        }
        // The pixel just past `whole`, in part.
        if (part > 0) for (o, 0..) |*v, x| {
            if (whole + 1 <= x and x - whole - 1 < g.width) {
                const m = @max(@as(f32, @floatFromInt(v.*)), part * @as(f32, @floatFromInt(row[x - whole - 1])));
                v.* = @intFromFloat(@round(m));
            }
        };
    }
    return .{ .width = width, .height = g.height, .left = g.left, .top = g.top, .coverage = out };
}

/// How far a synthetic italic leans: x moves right by this much per unit
/// up, tan 12°, FreeType's `FT_GlyphSlot_Oblique`.
pub const italic_slant: f32 = 0.2126;

/// How many pixels a synthetic bold widens a glyph's ink at `size_px`:
/// an em / 24, FreeType's `FT_GlyphSlot_Embolden`.
pub fn boldStrength(size_px: f32) f32 {
    return size_px / 24;
}

/// Pixels per font unit up `glyph` draws `font` at: `size_px` per em,
/// stretched so the x-height lands on a pixel when `hint` is set and the
/// font has one. Damage bounds use it too, so they reach hinted ink.
pub fn scaleY(font: *const Font, size_px: f32, hint: bool) f32 {
    const scale = size_px / @as(f32, @floatFromInt(font.units_per_em));
    return if (hint) if (font.x_height) |xh| hintedScale(xh, scale) else scale else scale;
}

/// The vertical scale that puts an x-height of `x_height` font units on
/// a whole pixel at `scale` pixels per unit: rounded up from 3/8 of a
/// pixel, as FreeType's light hinting does (a taller x-height reads
/// better than a squat one at small sizes). Below 2 px there is nothing
/// to snap (and the stretch would be large): `scale` unchanged.
// ponytail: one scale for the whole outline: cap height, ascenders and
// round letters' overshoots land where the stretch puts them, often off
// the grid. FreeType's blue zones (each zone snapped on its own, points
// between them interpolated) if those look soft next to the x-height.
fn hintedScale(x_height: f32, scale: f32) f32 {
    const px = x_height * scale;
    if (!(px >= 2)) return scale;
    return scale * @floor(px + 0.625) / px;
}

/// The x-height of `font` in font units, measured as the top of 'x'
/// (for fonts whose OS/2 table doesn't give one); null when it has no
/// 'x' or its outline can't be read.
pub fn measureXHeight(gpa: std.mem.Allocator, font: *const Font) ?f32 {
    const id = font.glyphIndex('x');
    if (id == 0) return null;
    var b: Bounds = .{};
    font.outline(gpa, id, &b) catch return null;
    return if (b.any and b.max_y > 0) b.max_y else null;
}

/// Where a glyph's canvas goes and how big it is, in whole pixels.
const Canvas = struct { width: usize, height: usize, left: i32, top: i32 };

/// Farthest a glyph's edge may lie from its pen and baseline, in pixels:
/// within it, a pen anywhere the glyph cache takes (±1e9) plus the edge
/// still fits an i32.
const max_offset = 1e8;

/// The canvas for outline `b` at `scale` font units to pixels across
/// (`scale_y` up), shifted right by `subpixel_x`; null when there's no
/// ink. Too many pixels, or an edge farther than `max_offset` (a hostile
/// font: a hairline far from the origin at a huge size), is
/// `GlyphTooLarge`.
fn canvas(b: Bounds, scale: f32, scale_y: f32, subpixel_x: f32) error{GlyphTooLarge}!?Canvas {
    if (!b.any) return null;
    const x0 = @floor(b.min_x * scale + subpixel_x);
    const x1 = @ceil(b.max_x * scale + subpixel_x);
    const y_top = @ceil(b.max_y * scale_y);
    const y_bottom = @floor(b.min_y * scale_y);
    for ([_]f32{ x0, x1, y_top, y_bottom }) |v| if (!(@abs(v) <= max_offset)) return error.GlyphTooLarge;
    const w = x1 - x0;
    const h = y_top - y_bottom;
    if (w <= 0 or h <= 0) return null;
    if (w * h > max_pixels) return error.GlyphTooLarge;
    return .{ .width = @intFromFloat(w), .height = @intFromFloat(h), .left = @intFromFloat(x0), .top = @intFromFloat(y_top) };
}

/// Outline sink that only measures.
const Bounds = struct {
    /// Units x moves per unit up (a synthetic italic).
    shear: f32 = 0,
    any: bool = false,
    min_x: f32 = 0,
    min_y: f32 = 0,
    max_x: f32 = 0,
    max_y: f32 = 0,

    fn add(b: *Bounds, q: Font.Point) void {
        const p: Font.Point = .{ .x = q.x + b.shear * q.y, .y = q.y };
        if (!b.any) {
            b.* = .{ .shear = b.shear, .any = true, .min_x = p.x, .min_y = p.y, .max_x = p.x, .max_y = p.y };
            return;
        }
        b.min_x = @min(b.min_x, p.x);
        b.min_y = @min(b.min_y, p.y);
        b.max_x = @max(b.max_x, p.x);
        b.max_y = @max(b.max_y, p.y);
    }
    pub fn moveTo(b: *Bounds, p: Font.Point) void {
        b.add(p);
    }
    pub fn lineTo(b: *Bounds, p: Font.Point) void {
        b.add(p);
    }
    pub fn quadTo(b: *Bounds, c: Font.Point, p: Font.Point) void {
        b.add(c);
        b.add(p);
    }
    pub fn close(_: *Bounds) void {}
};

/// Outline sink that maps font units to canvas pixels and feeds the
/// rasterizer.
const Sink = struct {
    r: *Rasterizer,
    scale: f32,
    scale_y: f32,
    /// Units x moves per unit up (a synthetic italic).
    shear: f32 = 0,
    dx: f32,
    top: f32,
    start: Rasterizer.Point = undefined,
    cur: Rasterizer.Point = undefined,

    fn map(s: *const Sink, p: Font.Point) Rasterizer.Point {
        return .{ .x = (p.x + s.shear * p.y) * s.scale + s.dx, .y = s.top - p.y * s.scale_y };
    }
    pub fn moveTo(s: *Sink, p: Font.Point) void {
        s.start = s.map(p);
        s.cur = s.start;
    }
    pub fn lineTo(s: *Sink, p: Font.Point) void {
        const q = s.map(p);
        s.r.line(s.cur, q);
        s.cur = q;
    }
    pub fn quadTo(s: *Sink, c: Font.Point, p: Font.Point) void {
        const q = s.map(p);
        s.r.quad(s.cur, s.map(c), q);
        s.cur = q;
    }
    pub fn close(s: *Sink) void {
        s.r.line(s.cur, s.start);
        s.cur = s.start;
    }
};

const testing = std.testing;
const TestFont = @import("test_font.zig").TestFont;

fn render(size: f32, glyph_id: u16, subpixel: f32) !?GlyphBitmap {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    return glyph(testing.allocator, &r, &f, glyph_id, size, subpixel, false);
}

test "a square glyph at 10 px fills one pixel on the baseline" {
    // Glyph 1 is 100 × 100 units; units per em is 1000.
    var g = (try render(10, 1, 0)).?;
    defer g.deinit(testing.allocator);
    try testing.expectEqual(1, g.width);
    try testing.expectEqual(1, g.height);
    try testing.expectEqual(0, g.left);
    try testing.expectEqual(1, g.top);
    try testing.expectEqualSlices(u8, &.{255}, g.coverage);
}

test "a subpixel offset spreads the glyph over two pixels" {
    var g = (try render(10, 1, 0.5)).?;
    defer g.deinit(testing.allocator);
    try testing.expectEqual(2, g.width);
    try testing.expectEqual(0, g.left);
    try testing.expectEqualSlices(u8, &.{ 128, 128 }, g.coverage);
}

test "curved glyph covers its exact area" {
    // Glyph 2: line (0,0)-(300,0), then a quad through control (150,400)
    // back to the start: a parabola 200 units high. Area = 2/3 × 300 ×
    // 200 = 40000 units² = 400 px² at 100 px. (At tiny sizes the curve's
    // flattening into a few lines dominates the area; the rasterizer's
    // own tests cover that.)
    var g = (try render(100, 2, 0)).?;
    defer g.deinit(testing.allocator);
    var total: f32 = 0;
    for (g.coverage) |c| total += @as(f32, @floatFromInt(c)) / 255.0;
    try testing.expectApproxEqRel(400.0, total, 0.01);
}

test "empty glyphs have no bitmap" {
    try testing.expectEqual(null, try render(10, 5, 0));
}

test "absurd sizes are refused instead of allocating huge canvases" {
    try testing.expectError(error.GlyphTooLarge, render(1e7, 1, 0));
}

test "a thin glyph far from the origin is refused too: its place must fit the pixel grid" {
    // A hairline at x = 1000 units, 3 units tall, units per em 16: a small
    // canvas, but at 6.7e7 px per em its left edge is past any i32.
    const far: Bounds = .{ .any = true, .min_x = 1000, .max_x = 1000, .min_y = 0, .max_y = 3 };
    try testing.expectError(error.GlyphTooLarge, canvas(far, 6.7e7 / 16.0, 6.7e7 / 16.0, 0.25));
    // The same at 10 px is an ordinary 1-pixel-wide canvas.
    const c = (try canvas(far, 10.0 / 16.0, 10.0 / 16.0, 0.25)).?;
    try testing.expectEqual(1, c.width);
    try testing.expectEqual(625, c.left);
}

/// Test-only: how much ink the top row of `g` holds against the row
/// below it, rounded to percent. A top edge on a whole pixel leaves the
/// top row about as dark as the next (or nearly empty, ink from a curve's
/// overshoot); an edge half way up a pixel, about half as dark.
fn topRowInk(g: GlyphBitmap) u32 {
    var sums: [2]u32 = .{ 0, 0 };
    for (&sums, 0..) |*sum, row| {
        for (g.coverage[row * g.width ..][0..g.width]) |v| sum.* += v;
    }
    return (200 * sums[0] + sums[1]) / (2 * sums[1]);
}

fn onGrid(top_row_ink: u32) bool {
    return top_row_ink <= 5 or top_row_ink >= 90;
}

test "hinted, 'x' at 11–14 px has its top edge on a whole pixel" {
    const sans = try Font.parse(@import("bundled.zig").sans);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const x = sans.glyphIndex('x');
    for ([_]f32{ 11, 12, 13, 14 }) |size| {
        var plain = (try glyph(testing.allocator, &r, &sans, x, size, 0, false)).?;
        defer plain.deinit(testing.allocator);
        var hinted = (try glyph(testing.allocator, &r, &sans, x, size, 0, true)).?;
        defer hinted.deinit(testing.allocator);
        // Unhinted: 1%, 56%, 10%, 66% (Inter's x-height at 11 px is
        // 6.005 px: on the grid already); hinted: 102–105%.
        try testing.expect(onGrid(topRowInk(hinted)));
        if (size != 11) try testing.expect(!onGrid(topRowInk(plain)));
    }
}

test "hinting a square half the x-height tall makes it one whole pixel at 11 px" {
    // The x-height is 2.2 px, snapped to 2; the 100-unit square is 1.1 px
    // tall unhinted: two rows, the top one 10% covered.
    const os2 = @import("test_font.zig").os2Table(200);
    var t: TestFont = .{ .os2 = &os2 };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var plain = (try glyph(testing.allocator, &r, &f, 1, 11, 0, false)).?;
    defer plain.deinit(testing.allocator);
    try testing.expectEqual(2, plain.height);
    var hinted = (try glyph(testing.allocator, &r, &f, 1, 11, 0, true)).?;
    defer hinted.deinit(testing.allocator);
    try testing.expectEqual(1, hinted.top);
    try testing.expectEqual(plain.width, hinted.width);
    try testing.expectEqual(plain.left, hinted.left);
    // One row, as covered as the unhinted square's full bottom row (1.1 px
    // wide: the second column 10%).
    try testing.expectEqual(1, hinted.height);
    try testing.expectEqualSlices(u8, plain.coverage[plain.width..], hinted.coverage);
}

test "a font without an x-height, or with a truncated OS/2 table, isn't hinted" {
    const os2 = @import("test_font.zig").os2Table(100);
    var plain_t: TestFont = .{};
    defer plain_t.deinit();
    const plain_f = try Font.parse(try plain_t.build(false));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var want = (try glyph(testing.allocator, &r, &plain_f, 1, 13, 0, false)).?;
    defer want.deinit(testing.allocator);
    for ([_]?[]const u8{ null, os2[0..60], os2[0..87] }) |table| {
        var t: TestFont = .{ .os2 = table };
        defer t.deinit();
        const f = try Font.parse(try t.build(false));
        // The test font has no 'x' to measure either.
        try testing.expectEqual(null, measureXHeight(testing.allocator, &f));
        var got = (try glyph(testing.allocator, &r, &f, 1, 13, 0, true)).?;
        defer got.deinit(testing.allocator);
        try testing.expectEqual(want.height, got.height);
        try testing.expectEqualSlices(u8, want.coverage, got.coverage);
    }
}

test "hinting off draws the same masks as a font with no x-height" {
    const sans = try Font.parse(@import("bundled.zig").sans);
    var bare = sans;
    bare.x_height = null;
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    for ("xHbo") |ch| for ([_]f32{ 11, 12, 13, 14 }) |size| {
        var a = (try glyph(testing.allocator, &r, &sans, sans.glyphIndex(ch), size, 0.25, false)).?;
        defer a.deinit(testing.allocator);
        var b = (try glyph(testing.allocator, &r, &bare, sans.glyphIndex(ch), size, 0.25, true)).?;
        defer b.deinit(testing.allocator);
        try testing.expectEqual(a.top, b.top);
        try testing.expectEqualSlices(u8, a.coverage, b.coverage);
    };
}

/// Test-only: total coverage of a mask, in pixels.
fn ink(g: GlyphBitmap) f32 {
    var total: f32 = 0;
    for (g.coverage) |c| total += @as(f32, @floatFromInt(c)) / 255.0;
    return total;
}

/// Test-only: the leftmost column with ink in row `row`.
fn firstInk(g: GlyphBitmap, row: usize) usize {
    for (g.coverage[row * g.width ..][0..g.width], 0..) |v, x| if (v > 64) return x;
    return g.width;
}

test "synthetic bold widens a glyph by an em / 24, to the right, and darkens it" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    // Glyph 1: a 100-unit square, 10 px at 100 px; bold widens it 100/24 px.
    var plain = (try glyphStyled(testing.allocator, &r, &f, 1, 100, 0, false, .{})).?;
    defer plain.deinit(testing.allocator);
    var bold = (try glyphStyled(testing.allocator, &r, &f, 1, 100, 0, false, .{ .bold = true })).?;
    defer bold.deinit(testing.allocator);
    try testing.expectEqual(plain.left, bold.left);
    try testing.expectEqual(plain.top, bold.top);
    try testing.expectEqual(plain.height, bold.height);
    try testing.expectEqual(plain.width + 5, bold.width);
    try testing.expectApproxEqAbs(ink(plain) + 10 * 100.0 / 24.0, ink(bold), 0.5);
}

test "a synthetic bold too wide to keep is refused before it's allocated" {
    var t: TestFont = .{};
    defer t.deinit();
    var f = try Font.parse(try t.build(false));
    f.units_per_em = 16384;
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    // The 100-unit square is a 2048-pixel square at this size, well within
    // the limit; bold widens it 13981 px: 32.8 million pixels.
    const size: f32 = 2048 * 163.84;
    var plain = (try glyphStyled(testing.allocator, &r, &f, 1, size, 0, false, .{})).?;
    plain.deinit(testing.allocator);
    try testing.expectError(error.GlyphTooLarge, glyphStyled(testing.allocator, &r, &f, 1, size, 0, false, .{ .bold = true }));
}

test "synthetic bold's work grows with the mask, not with its strength" {
    // One pixel widened a million: a million pixels out, not a million
    // pixels times a million steps.
    var coverage = [_]u8{200};
    const g: GlyphBitmap = .{ .width = 1, .height = 1, .left = 0, .top = 1, .coverage = try testing.allocator.dupe(u8, &coverage) };
    var bold = try embolden(testing.allocator, g, 1e6 + 0.5);
    defer bold.deinit(testing.allocator);
    try testing.expectEqual(1_000_002, bold.width);
    try testing.expectEqual(200, bold.coverage[0]);
    try testing.expectEqual(200, bold.coverage[1_000_000]);
    try testing.expectEqual(100, bold.coverage[1_000_001]); // the half pixel past
}

test "synthetic bold: each pixel the darkest of those within its strength, the last in part" {
    var prng = std.Random.DefaultPrng.init(499);
    const rand = prng.random();
    for (0..200) |_| {
        const w = rand.intRangeAtMost(usize, 1, 12);
        const h = rand.intRangeAtMost(usize, 1, 3);
        const strength = rand.float(f32) * 9;
        const src = try testing.allocator.alloc(u8, w * h);
        for (src) |*v| v.* = rand.int(u8);
        const g: GlyphBitmap = .{ .width = w, .height = h, .left = 0, .top = 0, .coverage = src };
        const whole: usize = @intFromFloat(@floor(strength));
        const part = strength - @floor(strength);
        const want_w = w + @as(usize, @intFromFloat(@ceil(strength)));
        const want = try testing.allocator.alloc(u8, want_w * h);
        defer testing.allocator.free(want);
        for (0..h) |y| for (0..want_w) |x| {
            var m: f32 = 0;
            for (0..whole + 1) |k| if (k <= x and x - k < w) {
                m = @max(m, @as(f32, @floatFromInt(src[y * w + x - k])));
            };
            if (whole + 1 <= x and x - whole - 1 < w) m = @max(m, part * @as(f32, @floatFromInt(src[y * w + x - whole - 1])));
            want[y * want_w + x] = @intFromFloat(@round(m));
        };
        var bold = try embolden(testing.allocator, g, strength);
        defer bold.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, want, bold.coverage);
    }
}

test "synthetic italic slants a glyph: its top leans right of its bottom, same height" {
    const mono = try Font.parse(@import("bundled.zig").mono);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const l = mono.glyphIndex('l');
    var plain = (try glyphStyled(testing.allocator, &r, &mono, l, 40, 0, false, .{})).?;
    defer plain.deinit(testing.allocator);
    var italic = (try glyphStyled(testing.allocator, &r, &mono, l, 40, 0, false, .{ .italic = true })).?;
    defer italic.deinit(testing.allocator);
    try testing.expectEqual(plain.height, italic.height);
    try testing.expectEqual(plain.top, italic.top);
    // 'l' is ~29 px tall at 40 px: its top ~6 px right of its bottom.
    const lean_plain = @as(i64, @intCast(firstInk(plain, 1))) - @as(i64, @intCast(firstInk(plain, plain.height - 2)));
    const lean = @as(i64, @intCast(firstInk(italic, 1))) + italic.left - (@as(i64, @intCast(firstInk(italic, italic.height - 2))) + italic.left);
    try testing.expect(lean - lean_plain >= 5 and lean - lean_plain <= 7);
    try testing.expectApproxEqRel(ink(plain), ink(italic), 0.03); // a shear keeps area
    // The canvas leans with it: nothing cut off. Inter's 'i' is a
    // composite whose first point is far up (the dot).
    const sans = try Font.parse(@import("bundled.zig").sans);
    const i = sans.glyphIndex('i');
    var up = (try glyphStyled(testing.allocator, &r, &sans, i, 30, 0, false, .{})).?;
    defer up.deinit(testing.allocator);
    var leaning = (try glyphStyled(testing.allocator, &r, &sans, i, 30, 0, false, .{ .italic = true })).?;
    defer leaning.deinit(testing.allocator);
    try testing.expect(leaning.width >= up.width + 4);
    try testing.expectApproxEqRel(ink(up), ink(leaning), 0.03);
}

test "without sxHeight, the x-height is measured from 'x'" {
    var sans = try Font.parse(@import("bundled.zig").sans);
    const said = sans.x_height.?;
    sans.x_height = null;
    try testing.expectApproxEqAbs(said, measureXHeight(testing.allocator, &sans).?, said * 0.02);
}
