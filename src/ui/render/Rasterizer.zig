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

/// Blends `color` into `b` with the canvas's top-left at (x, y); parts
/// outside `b` are left out. The running sum still goes through every
/// canvas pixel above and left of them, in order, so a canvas drawn
/// into part of a bitmap gives the pixels there it gives drawn whole.
pub fn fill(r: *const Rasterizer, b: *Bitmap, x: i32, y: i32, color: Color) void {
    // The canvas columns inside `b`.
    const w: i64 = @intCast(r.width);
    const c0: usize = @intCast(std.math.clamp(-@as(i64, x), 0, w));
    const c1: usize = @intCast(std.math.clamp(@as(i64, b.width) - x, @as(i64, @intCast(c0)), w));
    var sum: f32 = 0;
    var cov: [256]u8 = undefined;
    for (0..r.height) |cy| {
        const by = @as(i64, y) + @as(i64, @intCast(cy));
        if (by >= b.height) return; // below `b`: nothing left to draw
        const acc = r.acc[cy * r.width ..][0..r.width];
        if (by < 0 or c0 == c1) {
            for (acc) |a| sum += a;
            continue;
        }
        for (acc[0..c0]) |a| sum += a;
        const row = b.pixels[@as(usize, @intCast(by)) * b.stride + @as(usize, @intCast(x + @as(i64, @intCast(c0)))) ..][0 .. c1 - c0];
        // In pieces of `cov`'s length: coverage, then blended.
        var cx = c0;
        while (cx < c1) {
            const n = @min(cov.len, c1 - cx);
            for (acc[cx..][0..n], cov[0..n]) |a, *o| {
                sum += a;
                o.* = toCoverage(sum);
            }
            Bitmap.blendRow(row[cx - c0 ..][0..n], cov[0..n], color, null);
            cx += n;
        }
        for (acc[c1..]) |a| sum += a;
    }
}

/// Fills an outline of vertical and horizontal edges only (`edges`, each
/// from and to, in canvas pixels: square-cornered rects and borders) as
/// `line` and `fill` would on a `width` × `height` canvas, without one:
/// each row's few cells added up in the same order, the sum carried down
/// the same way, so the same pixels. Edges that aren't vertical or
/// horizontal (or more than `max_edges`) aren't drawn: callers pass only
/// those.
pub fn fillEdges(edges: []const [2]Point, width: usize, height: usize, b: *Bitmap, x: i32, y: i32, color: Color) void {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    // Each vertical edge as `line` walks it.
    var walks: [max_edges]Walk = undefined;
    var n: usize = 0;
    for (edges[0..@min(edges.len, max_edges)]) |e| {
        const from = e[0];
        const to = e[1];
        if (from.y == to.y) continue;
        const dir: f32, const p0: Point, const p1: Point = if (from.y < to.y) .{ 1, from, to } else .{ -1, to, from };
        if (p1.y <= 0 or p0.y >= h) continue;
        const dxdy = (p1.x - p0.x) / (p1.y - p0.y);
        if (dxdy != 0) continue; // not vertical
        var x0 = p0.x;
        if (p0.y < 0) x0 -= p0.y * dxdy;
        walks[n] = .{
            .dir = dir,
            .p0 = p0,
            .p1 = p1,
            .dxdy = dxdy,
            .x = x0,
            .y_start = @intFromFloat(@max(0, p0.y)),
            .y_end = @intFromFloat(@min(h, @ceil(p1.y))),
        };
        n += 1;
    }
    // The canvas columns inside `b`.
    const wi: i64 = @intCast(width);
    const c0: usize = @intCast(std.math.clamp(-@as(i64, x), 0, wi));
    const c1: usize = @intCast(std.math.clamp(@as(i64, b.width) - x, @as(i64, @intCast(c0)), wi));
    var sum: f32 = 0;
    var cov: [256]u8 = undefined;
    for (0..height) |cy| {
        const by = @as(i64, y) + @as(i64, @intCast(cy));
        if (by >= b.height) return;
        // This row's cells, each added to in the order the dense canvas
        // adds to it: edge by edge, and within an edge the row above's
        // spill (an edge on the right border writes past its row) first.
        var cells: [4 * max_edges]Cell = undefined;
        var nc: usize = 0;
        for (walks[0..n]) |*wk| {
            for (wk.spill[0..wk.spills]) |sp| add(&cells, &nc, sp.col, sp.v);
            wk.spills = 0;
            if (cy < wk.y_start or cy >= wk.y_end) continue;
            const yf: f32 = @floatFromInt(cy);
            const dy = @min(yf + 1, wk.p1.y) - @max(yf, wk.p0.y);
            const x_next = wk.x + wk.dxdy * dy;
            const d = dy * wk.dir;
            const xa = std.math.clamp(@min(wk.x, x_next), 0, w);
            const xb = std.math.clamp(@max(wk.x, x_next), 0, w);
            const xa_floor = @floor(xa);
            const xai: usize = @intFromFloat(xa_floor);
            const xmf = 0.5 * (xa + xb) - xa_floor;
            for ([2]usize{ xai, xai + 1 }, [2]f32{ d - d * xmf, d * xmf }) |col, v| {
                if (col < width) {
                    add(&cells, &nc, col, v);
                } else {
                    wk.spill[wk.spills] = .{ .col = col - width, .v = v };
                    wk.spills += 1;
                }
            }
            wk.x = x_next;
        }
        std.mem.sort(Cell, cells[0..nc], {}, Cell.before);
        // The sum only changes at a cell: between them, runs of one
        // coverage.
        var at: usize = 0;
        var k: usize = 0;
        while (at < width) {
            const next = if (k < nc) cells[k].col else width;
            if (by >= 0 and next > at and c0 < c1) {
                const lo = @max(at, c0);
                const hi = @min(next, c1);
                if (lo < hi) {
                    const run_cov = toCoverage(sum);
                    var cx = lo;
                    while (cx < hi) {
                        const len = @min(cov.len, hi - cx);
                        @memset(cov[0..len], run_cov);
                        const row = b.pixels[@as(usize, @intCast(by)) * b.stride + @as(usize, @intCast(x + @as(i64, @intCast(cx)))) ..][0..len];
                        Bitmap.blendRow(row, cov[0..len], color, null);
                        cx += len;
                    }
                }
            }
            if (k == nc) break;
            sum += cells[k].v;
            at = next;
            if (by >= 0 and at >= c0 and at < c1) {
                cov[0] = toCoverage(sum);
                const px = &b.pixels[@as(usize, @intCast(by)) * b.stride + @as(usize, @intCast(x + @as(i64, @intCast(at))))];
                Bitmap.blendRow(px[0..1], cov[0..1], color, null);
            }
            at += 1;
            k += 1;
        }
    }
}

/// A vertical edge being walked down, row by row, as `line` walks it.
const Walk = struct {
    dir: f32,
    p0: Point,
    p1: Point,
    dxdy: f32,
    x: f32,
    y_start: usize,
    y_end: usize,
    /// What it wrote past the right border on the row above: the next
    /// row's first cells.
    spill: [2]Cell = undefined,
    spills: usize = 0,
};

/// One canvas cell of a row and what was added to it.
const Cell = struct {
    col: usize,
    v: f32,

    fn before(_: void, a: Cell, b: Cell) bool {
        return a.col < b.col;
    }
};

/// Adds `v` to the row's cell `col`, as `acc[..] += v` does.
fn add(cells: []Cell, n: *usize, col: usize, v: f32) void {
    for (cells[0..n.*]) |*c| if (c.col == col) {
        c.v += v;
        return;
    };
    // A new cell starts at 0, as the canvas does: 0 + v is v.
    cells[n.*] = .{ .col = col, .v = 0 + v };
    n.* += 1;
}

/// Most edges `fillEdges` takes: a border's eight.
pub const max_edges = 8;

/// Writes per-pixel coverage like `coverage`, by the even-odd rule when
/// `even_odd` (where outlines overlap an even number of times, nothing):
/// the area sum folded into 0..1 (a sum of 1.5 is half covered). Only
/// rows [`first`, `last`) are written, `out` holding width × their
/// count; the sum still runs through the rows above, so they're what
/// they'd be written whole.
// ponytail: the area sum only knows how much of a pixel is covered, not
// by how many outlines, so even-odd is exact inside shapes but not in a
// pixel where two outlines' edges overlap (two equal rects with
// fractional edges leave faint edges); exact needs per-sample winding
// (sparse scanlines or supersampling). Tracked in #376.
pub fn coverageRule(r: *const Rasterizer, out: []u8, even_odd: bool, first: usize, last: usize) void {
    var sum: f32 = 0;
    for (r.acc[0 .. first * r.width]) |a| sum += a;
    for (r.acc[first * r.width .. last * r.width], out[0 .. (last - first) * r.width]) |a, *o| {
        sum += a;
        if (!even_odd) {
            o.* = toCoverage(sum);
            continue;
        }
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
    r.coverageRule(&buf, true, 0, r.height);
    try testing.expectEqual(255, buf[0]);
    try testing.expectEqual(0, buf[2 * 6 + 2]);
    r.coverageRule(&buf, false, 0, r.height);
    try testing.expectEqual(255, buf[2 * 6 + 2]);
}

test "even-odd: a half-covered edge of a hole is half covered" {
    var r = try Rasterizer.init(testing.allocator, 6, 1);
    defer r.deinit(testing.allocator);
    rect(&r, 0, 0, 6, 1);
    rect(&r, 2.5, 0, 6, 1);
    var buf: [6]u8 = undefined;
    r.coverageRule(&buf, true, 0, r.height);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 128, 0, 0, 0 }, &buf);
}

test "fillEdges fills square outlines as line and fill do, pixel for pixel" {
    var prng: std.Random.DefaultPrng = .init(4620);
    const rnd = prng.random();
    var dense = try Rasterizer.init(testing.allocator, 1, 1);
    defer dense.deinit(testing.allocator);
    var want: [300 * 30]u32 = undefined;
    var got: [300 * 30]u32 = undefined;
    for (0..3000) |round| {
        // Now and then wider than a run's coverage buffer.
        const wide: usize = if (round % 8 == 0) 300 else 40;
        const w = 1 + rnd.uintLessThan(usize, wide);
        const h = 1 + rnd.uintLessThan(usize, 40);
        try dense.reset(testing.allocator, w, h);
        const v = struct {
            fn f(r: std.Random, most: usize) f32 {
                const m: f32 = @floatFromInt(most);
                const t = r.float(f32) * (m + 8) - 4;
                return switch (r.uintLessThan(u8, 4)) {
                    0 => @round(t),
                    1 => m, // on the canvas's edge
                    else => t,
                };
            }
        }.f;
        // A rect clockwise, then maybe a hole in it the other way round,
        // as `roundedRect` gives them with no radii.
        var edges: [8][2]Point = undefined;
        var n: usize = 0;
        for (0..1 + rnd.uintLessThan(usize, 2)) |k| {
            const x0 = v(rnd, w);
            const y0 = v(rnd, h);
            const x1 = x0 + @abs(v(rnd, w));
            const y1 = y0 + @abs(v(rnd, h));
            const tl: Point = .{ .x = x0, .y = y0 };
            const tr: Point = .{ .x = x1, .y = y0 };
            const br: Point = .{ .x = x1, .y = y1 };
            const bl: Point = .{ .x = x0, .y = y1 };
            const ring = if (k == 0) [4]Point{ tr, br, bl, tl } else [4]Point{ tl, bl, br, tr };
            for (0..4) |i| {
                edges[n] = .{ ring[i], ring[(i + 1) % 4] };
                n += 1;
            }
        }
        for (edges[0..n]) |e| dense.line(e[0], e[1]);
        // Drawn into part of a bitmap, or all of it.
        const bw: i32 = @intCast(1 + rnd.uintLessThan(usize, wide));
        const bh: i32 = @intCast(1 + rnd.uintLessThan(usize, 30));
        const ox = rnd.intRangeAtMost(i32, -10, 10);
        const oy = rnd.intRangeAtMost(i32, -10, 10);
        const c: Color = .{ .r = rnd.int(u8), .g = rnd.int(u8), .b = rnd.int(u8), .a = if (rnd.boolean()) 255 else rnd.int(u8) };
        const len: usize = @intCast(bw * bh);
        @memset(want[0..len], 0xff102030);
        @memset(got[0..len], 0xff102030);
        var a: Bitmap = .{ .pixels = want[0..len], .width = bw, .height = bh, .stride = @intCast(bw) };
        var b: Bitmap = .{ .pixels = got[0..len], .width = bw, .height = bh, .stride = @intCast(bw) };
        dense.fill(&a, ox, oy, c);
        fillEdges(edges[0..n], w, h, &b, ox, oy, c);
        try testing.expectEqualSlices(u32, want[0..len], got[0..len]);
    }
}
