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

const std = @import("std");
const Font = @import("Font.zig");
const Rasterizer = @import("../render/Rasterizer.zig");

/// A glyph's coverage mask and where it goes relative to the pen.
pub const GlyphBitmap = struct {
    width: usize,
    height: usize,
    /// Pixels from the pen x to the mask's left edge.
    left: i32,
    /// Pixels from the baseline up to the mask's top edge.
    top: i32,
    /// width × height coverage values, row-major, top row first. Owned.
    coverage: []u8,

    pub fn deinit(g: *GlyphBitmap, gpa: std.mem.Allocator) void {
        gpa.free(g.coverage);
    }
};

pub const Error = Font.Error || error{ OutOfMemory, GlyphTooLarge };

/// Largest canvas we rasterize, in pixels: far above any sane glyph, far
/// below what a hostile font or size could ask for.
const max_pixels = 4096 * 4096;

/// Rasterizes glyph `id` at `size_px` (pixels per em) shifted right by
/// `subpixel_x` (0..1). Returns null for glyphs without ink (space).
/// `r` is reused scratch; the result is owned by the caller.
pub fn glyph(gpa: std.mem.Allocator, r: *Rasterizer, font: *const Font, id: u16, size_px: f32, subpixel_x: f32) Error!?GlyphBitmap {
    const scale = size_px / @as(f32, @floatFromInt(font.units_per_em));

    // Pass 1: exact bounds of the outline (control points included, so
    // curves always fit).
    var bounds: Bounds = .{};
    try font.outline(gpa, id, &bounds);
    const c = try canvas(bounds, scale, subpixel_x) orelse return null;

    // Pass 2: rasterize into a canvas exactly that size.
    try r.reset(gpa, c.width, c.height);
    var sink: Sink = .{ .r = r, .scale = scale, .dx = subpixel_x - @as(f32, @floatFromInt(c.left)), .top = @floatFromInt(c.top) };
    try font.outline(gpa, id, &sink);
    const coverage = try gpa.alloc(u8, c.width * c.height);
    r.coverage(coverage);
    return .{ .width = c.width, .height = c.height, .left = c.left, .top = c.top, .coverage = coverage };
}

/// Where a glyph's canvas goes and how big it is, in whole pixels.
const Canvas = struct { width: usize, height: usize, left: i32, top: i32 };

/// Farthest a glyph's edge may lie from its pen and baseline, in pixels:
/// within it, a pen anywhere the glyph cache takes (±1e9) plus the edge
/// still fits an i32.
const max_offset = 1e8;

/// The canvas for outline `b` at `scale` font units to pixels, shifted
/// right by `subpixel_x`; null when there's no ink. Too many pixels, or an
/// edge farther than `max_offset` (a hostile font: a hairline far from the
/// origin at a huge size), is `GlyphTooLarge`.
fn canvas(b: Bounds, scale: f32, subpixel_x: f32) error{GlyphTooLarge}!?Canvas {
    if (!b.any) return null;
    const x0 = @floor(b.min_x * scale + subpixel_x);
    const x1 = @ceil(b.max_x * scale + subpixel_x);
    const y_top = @ceil(b.max_y * scale);
    const y_bottom = @floor(b.min_y * scale);
    for ([_]f32{ x0, x1, y_top, y_bottom }) |v| if (!(@abs(v) <= max_offset)) return error.GlyphTooLarge;
    const w = x1 - x0;
    const h = y_top - y_bottom;
    if (w <= 0 or h <= 0) return null;
    if (w * h > max_pixels) return error.GlyphTooLarge;
    return .{ .width = @intFromFloat(w), .height = @intFromFloat(h), .left = @intFromFloat(x0), .top = @intFromFloat(y_top) };
}

/// Outline sink that only measures.
const Bounds = struct {
    any: bool = false,
    min_x: f32 = 0,
    min_y: f32 = 0,
    max_x: f32 = 0,
    max_y: f32 = 0,

    fn add(b: *Bounds, p: Font.Point) void {
        if (!b.any) {
            b.* = .{ .any = true, .min_x = p.x, .min_y = p.y, .max_x = p.x, .max_y = p.y };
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
    dx: f32,
    top: f32,
    start: Rasterizer.Point = undefined,
    cur: Rasterizer.Point = undefined,

    fn map(s: *const Sink, p: Font.Point) Rasterizer.Point {
        return .{ .x = p.x * s.scale + s.dx, .y = s.top - p.y * s.scale };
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
    return glyph(testing.allocator, &r, &f, glyph_id, size, subpixel);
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
    try testing.expectError(error.GlyphTooLarge, canvas(far, 6.7e7 / 16.0, 0.25));
    // The same at 10 px is an ordinary 1-pixel-wide canvas.
    const c = (try canvas(far, 10.0 / 16.0, 0.25)).?;
    try testing.expectEqual(1, c.width);
    try testing.expectEqual(625, c.left);
}
