// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Anti-aliased coverage rasterizer for closed outlines (shapes, glyphs).
//!
//! Signed-area accumulation: each edge adds, for every pixel cell it
//! crosses, the area it covers to its right and the change in winding
//! (+1 going down, -1 going up). A running sum along each row then gives
//! each pixel's exact covered fraction. No supersampling; quadratic
//! curves are flattened into short lines first.
//!
//! The same rasterizer draws rounded rectangles and font glyphs, so both
//! get identical edge quality.
//!
//! Background: Raph Levien, "Inside the fastest font renderer in the
//! world" (font-rs), https://medium.com/@raphlinus/inside-the-fastest-font-renderer-in-the-world-75ae5270c445

const std = @import("std");
const Bitmap = @import("Bitmap.zig");
const Color = @import("color.zig").Color;

const Rasterizer = @This();

/// A point in pixels.
pub const Point = struct { x: f32, y: f32 };

width: usize,
height: usize,
/// Per-pixel area and winding deltas, row-major, plus slack: an edge at
/// the right border writes one past the row, which is the next row's
/// start. That is harmless because the running sum continues across rows
/// and every closed outline sums to zero on each row.
acc: []f32,

/// A rasterizer for paths within `width` × `height` pixels.
pub fn init(gpa: std.mem.Allocator, width: usize, height: usize) error{OutOfMemory}!Rasterizer {
    const acc = try gpa.alloc(f32, width * height + 2);
    @memset(acc, 0);
    return .{ .width = width, .height = height, .acc = acc };
}

/// Frees the coverage buffers.
pub fn deinit(r: *Rasterizer, gpa: std.mem.Allocator) void {
    gpa.free(r.acc);
}

/// Clears and resizes the canvas for the next outline, reusing memory.
pub fn reset(r: *Rasterizer, gpa: std.mem.Allocator, width: usize, height: usize) error{OutOfMemory}!void {
    const need = width * height + 2;
    if (need > r.acc.len) r.acc = try gpa.realloc(r.acc, need);
    r.width = width;
    r.height = height;
    @memset(r.acc[0..need], 0);
}

/// Adds a straight edge. Outlines must be closed (end where they start),
/// in canvas pixel coordinates. Parts outside the canvas are clipped.
pub fn line(r: *Rasterizer, from: Point, to: Point) void {
    if (from.y == to.y) return; // horizontal edges change no winding
    const w: f32 = @floatFromInt(r.width);
    const h: f32 = @floatFromInt(r.height);
    // Walk downwards; dir remembers the original direction.
    const dir: f32, const p0: Point, const p1: Point = if (from.y < to.y) .{ 1, from, to } else .{ -1, to, from };
    if (p1.y <= 0 or p0.y >= h) return;
    const dxdy = (p1.x - p0.x) / (p1.y - p0.y);

    var x = p0.x;
    if (p0.y < 0) x -= p0.y * dxdy; // start at the top edge of the canvas
    const y_start: usize = @intFromFloat(@max(0, p0.y));
    const y_end: usize = @intFromFloat(@min(h, @ceil(p1.y)));

    for (y_start..y_end) |y| {
        const yf: f32 = @floatFromInt(y);
        const row = y * r.width;
        const dy = @min(yf + 1, p1.y) - @max(yf, p0.y); // part of this row the edge spans
        const x_next = x + dxdy * dy;
        const d = dy * dir;
        // Clamping x to the canvas keeps the winding right: everything
        // left of the canvas still covers column 0 onwards.
        const x0 = std.math.clamp(@min(x, x_next), 0, w);
        const x1 = std.math.clamp(@max(x, x_next), 0, w);
        const x0_floor = @floor(x0);
        const x0i: usize = @intFromFloat(x0_floor);
        const x1_ceil = @ceil(x1);
        const x1i: usize = @intFromFloat(x1_ceil);

        if (x1i <= x0i + 1) {
            // Edge stays within one pixel column on this row.
            const xmf = 0.5 * (x0 + x1) - x0_floor;
            r.acc[row + x0i] += d - d * xmf;
            r.acc[row + x0i + 1] += d * xmf;
        } else {
            // Edge crosses several columns: trapezoid areas per column.
            const s = 1.0 / (x1 - x0);
            const x0f = x0 - x0_floor;
            const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
            const x1f = x1 - x1_ceil + 1;
            const am = 0.5 * s * x1f * x1f;
            r.acc[row + x0i] += d * a0;
            if (x1i == x0i + 2) {
                r.acc[row + x0i + 1] += d * (1 - a0 - am);
            } else {
                const a1 = s * (1.5 - x0f);
                r.acc[row + x0i + 1] += d * (a1 - a0);
                for (x0i + 2..x1i - 1) |xi| r.acc[row + xi] += d * s;
                const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                r.acc[row + x1i - 1] += d * (1 - a2 - am);
            }
            r.acc[row + x1i] += d * am;
        }
        x = x_next;
    }
}

/// Adds a quadratic Bézier edge (TrueType outlines), flattened into lines
/// fine enough that the error stays well under a pixel.
pub fn quad(r: *Rasterizer, p0: Point, p1: Point, p2: Point) void {
    const dev_x = p0.x - 2 * p1.x + p2.x;
    const dev_y = p0.y - 2 * p1.y + p2.y;
    const dev_sq = dev_x * dev_x + dev_y * dev_y;
    if (dev_sq < 0.333) return r.line(p0, p2); // nearly straight
    const tolerance = 3.0;
    const n: usize = 1 + @as(usize, @intFromFloat(@floor(@sqrt(@sqrt(tolerance * dev_sq)))));
    var prev = p0;
    for (1..n + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const mt = 1 - t;
        const next: Point = .{
            .x = mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
            .y = mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y,
        };
        r.line(prev, next);
        prev = next;
    }
}

/// Writes per-pixel coverage (0..255) into `out` (width × height).
// ponytail: min(|accumulated area|, 1) stands in for the non-zero rule.
// Inside one region it is the rule: any winding, +2 or -1, fills, and
// a hole drawn the other way sums to 0 and stays empty. It differs only
// in a pixel where regions of different winding meet: their partial
// areas add up before the clamp (+1 and -1 halves cancel to empty where
// non-zero would show both; winding 2 beside 0 over-covers). Exact edge
// pixels there need the winding per sub-pixel sample (supersampled
// coverage), not one area sum per pixel.
pub fn coverage(r: *const Rasterizer, out: []u8) void {
    var sum: f32 = 0;
    for (r.acc[0 .. r.width * r.height], out[0 .. r.width * r.height]) |a, *o| {
        sum += a;
        o.* = toCoverage(sum);
    }
}

/// Blends `color` into `b` with the canvas's top-left at (x, y).
pub fn fill(r: *const Rasterizer, b: *Bitmap, x: i32, y: i32, color: Color) void {
    var sum: f32 = 0;
    for (0..r.height) |cy| {
        for (0..r.width) |cx| {
            sum += r.acc[cy * r.width + cx];
            const cov = toCoverage(sum);
            if (cov != 0) b.blend(x + @as(i32, @intCast(cx)), y + @as(i32, @intCast(cy)), color, cov);
        }
    }
}

/// Writes per-pixel coverage like `coverage`, by the even-odd rule when
/// `even_odd` (where outlines overlap an even number of times, nothing):
/// the area sum folded into 0..1 (a sum of 1.5 is half covered).
// ponytail: the area sum only knows how much of a pixel is covered, not
// by how many outlines, so even-odd is exact inside shapes but not in a
// pixel where two outlines' edges overlap (two equal rects with
// fractional edges leave faint edges); exact needs per-sample winding
// (sparse scanlines or supersampling). Tracked in #376.
pub fn coverageRule(r: *const Rasterizer, out: []u8, even_odd: bool) void {
    if (!even_odd) return r.coverage(out);
    var sum: f32 = 0;
    for (r.acc[0 .. r.width * r.height], out[0 .. r.width * r.height]) |a, *o| {
        sum += a;
        const m = @mod(@abs(sum), 2);
        o.* = @intFromFloat(@round(std.math.clamp(if (m > 1) 2 - m else m, 0, 1) * 255.0));
    }
}

fn toCoverage(sum: f32) u8 {
    return @intFromFloat(@round(@min(@abs(sum), 1.0) * 255.0));
}

const testing = std.testing;

/// Test helper: rasterize an axis-aligned rectangle into a fresh canvas.
fn rect(r: *Rasterizer, x0: f32, y0: f32, x1: f32, y1: f32) void {
    r.line(.{ .x = x0, .y = y0 }, .{ .x = x1, .y = y0 });
    r.line(.{ .x = x1, .y = y0 }, .{ .x = x1, .y = y1 });
    r.line(.{ .x = x1, .y = y1 }, .{ .x = x0, .y = y1 });
    r.line(.{ .x = x0, .y = y1 }, .{ .x = x0, .y = y0 });
}

fn coverageOf(r: *Rasterizer, buf: []u8) []u8 {
    r.coverage(buf);
    return buf[0 .. r.width * r.height];
}

test "pixel-aligned rectangle covers whole pixels" {
    var r = try Rasterizer.init(testing.allocator, 4, 4);
    defer r.deinit(testing.allocator);
    rect(&r, 1, 1, 3, 3);
    var buf: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{
        0, 0,   0,   0,
        0, 255, 255, 0,
        0, 255, 255, 0,
        0, 0,   0,   0,
    }, coverageOf(&r, &buf));
}

test "half-covered pixels get half coverage" {
    var r = try Rasterizer.init(testing.allocator, 2, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 1.5, 1);
    var buf: [2]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 255, 128 }, coverageOf(&r, &buf));
}

test "diagonal edge splits pixels in half" {
    var r = try Rasterizer.init(testing.allocator, 2, 2);
    defer r.deinit(testing.allocator);
    // Triangle under the diagonal from (0,0) to (2,2).
    r.line(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 2 });
    r.line(.{ .x = 2, .y = 2 }, .{ .x = 0, .y = 2 });
    r.line(.{ .x = 0, .y = 2 }, .{ .x = 0, .y = 0 });
    var buf: [4]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 128, 0, 255, 128 }, coverageOf(&r, &buf));
}

test "contour direction does not matter" {
    var r = try Rasterizer.init(testing.allocator, 2, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 1.5, 1, 0, 0); // same rectangle, wound the other way
    var buf: [2]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 255, 128 }, coverageOf(&r, &buf));
}

test "outlines are clipped to the canvas" {
    var r = try Rasterizer.init(testing.allocator, 4, 2);
    defer r.deinit(testing.allocator);
    rect(&r, -5, -3, 2, 1); // pokes out left and top
    rect(&r, 3, 1, 9, 7); // pokes out right and bottom
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{
        255, 255, 0, 0,
        0,   0,   0, 255,
    }, coverageOf(&r, &buf));
}

test "quadratic curves: a circle covers pi r^2" {
    var r = try Rasterizer.init(testing.allocator, 40, 40);
    defer r.deinit(testing.allocator);
    // Circle of radius 16 at (20, 20) from 8 quadratic arcs.
    const c: Point = .{ .x = 20, .y = 20 };
    const radius: f32 = 16;
    const k = radius / @cos(std.math.pi / 8.0); // control point distance
    for (0..8) |i| {
        const a0 = @as(f32, @floatFromInt(i)) * std.math.pi / 4.0;
        const a1 = a0 + std.math.pi / 4.0;
        const am = (a0 + a1) / 2.0;
        r.quad(
            .{ .x = c.x + radius * @cos(a0), .y = c.y + radius * @sin(a0) },
            .{ .x = c.x + k * @cos(am), .y = c.y + k * @sin(am) },
            .{ .x = c.x + radius * @cos(a1), .y = c.y + radius * @sin(a1) },
        );
    }
    var buf: [1600]u8 = undefined;
    var total: f32 = 0;
    for (coverageOf(&r, &buf)) |v| total += @as(f32, @floatFromInt(v)) / 255.0;
    try testing.expectApproxEqRel(std.math.pi * radius * radius, total, 0.01);
}

test "reset clears for the next shape" {
    var r = try Rasterizer.init(testing.allocator, 2, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 2, 1);
    try r.reset(testing.allocator, 3, 1);
    rect(&r, 2, 0, 3, 1);
    var buf: [3]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, coverageOf(&r, &buf));
}

test "fill blends coverage into a bitmap at an offset" {
    var r = try Rasterizer.init(testing.allocator, 2, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 1.5, 1);
    var px = [_]u32{ 0xff000000, 0xff000000, 0xff000000 };
    var b: Bitmap = .{ .pixels = &px, .width = 3, .height = 1, .stride = 3 };
    r.fill(&b, 1, 0, Color.hex(0xffffff));
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0xffffffff, 0xffbcbcbc }, &px);
}

test "even-odd: a square inside another the same way round is a hole; non-zero fills it" {
    var r = try Rasterizer.init(testing.allocator, 6, 6);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 6, 6);
    rect(&r, 2, 2, 4, 4);
    var buf: [36]u8 = undefined;
    r.coverageRule(&buf, true);
    try testing.expectEqual(255, buf[0]);
    try testing.expectEqual(0, buf[2 * 6 + 2]);
    r.coverageRule(&buf, false);
    try testing.expectEqual(255, buf[2 * 6 + 2]);
}

test "even-odd: a half-covered edge of a hole is half covered" {
    var r = try Rasterizer.init(testing.allocator, 6, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 6, 1);
    rect(&r, 2.5, 0, 6, 1);
    var buf: [6]u8 = undefined;
    r.coverageRule(&buf, true);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 128, 0, 0, 0 }, &buf);
}
