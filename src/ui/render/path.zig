// SPDX-License-Identifier: MIT

//! Vector paths for the draw list: outlines of lines and Bézier curves,
//! filled (non-zero or even-odd) or stroked (width, joins, caps, dashes),
//! painted with a color or a linear or radial gradient, through a 2D
//! affine transform. What SVG, PDF, icons and charts draw with.
//!
//! The model is SVG's (https://www.w3.org/TR/SVG2/painting.html) and
//! PDF's: a path's coordinates are in its own space, `transform` maps
//! them to pixels. Arcs are built into cubic Béziers (`Builder.arcTo`,
//! SVG's endpoint arcs: https://www.w3.org/TR/SVG2/implnote.html#ArcImplementationNotes).
//!
//! Drawing a path turns it into an `Outline`: curves flattened into
//! lines (finer the more they're scaled up), a stroke into the polygons
//! that cover it, all in pixels, for the rasterizer the glyphs use.

const std = @import("std");
const DrawList = @import("DrawList.zig");
const Color = @import("color.zig").Color;

/// A point in a path's own space (`x` across, `y` down).
pub const Point = DrawList.Point;
const Rect = DrawList.Rect;

/// A piece of a path, in the path's own coordinates. A path starts at
/// the origin until its first `move`; `close` draws back to where the
/// subpath started and the next piece starts there.
pub const Segment = union(enum) {
    move: Point,
    line: Point,
    /// A quadratic Bézier through control point `c`.
    quad: struct { c: Point, to: Point },
    /// A cubic Bézier through control points `c1` and `c2`.
    cubic: struct { c1: Point, c2: Point, to: Point },
    close,
};

/// A 2D affine transform, as SVG and PDF write it: a point (x, y) goes
/// to (a·x + c·y + e, b·x + d·y + f).
pub const Transform = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    /// Leaves points where they are.
    pub const identity: Transform = .{};

    /// Moves points by (`x`, `y`).
    pub fn translation(x: f32, y: f32) Transform {
        return .{ .e = x, .f = y };
    }

    /// Scales by `sx` across and `sy` down.
    pub fn scaling(sx: f32, sy: f32) Transform {
        return .{ .a = sx, .d = sy };
    }

    /// Turns by `radians`, from +x toward +y (clockwise on screen, y down).
    pub fn rotation(radians: f32) Transform {
        const cos = @cos(radians);
        const sin = @sin(radians);
        return .{ .a = cos, .b = sin, .c = -sin, .d = cos };
    }

    /// Where `p` goes.
    pub fn apply(t: Transform, p: Point) Point {
        return .{ .x = t.a * p.x + t.c * p.y + t.e, .y = t.b * p.x + t.d * p.y + t.f };
    }

    /// `t`, then `u`.
    pub fn then(t: Transform, u: Transform) Transform {
        return .{
            .a = u.a * t.a + u.c * t.b,
            .b = u.b * t.a + u.d * t.b,
            .c = u.a * t.c + u.c * t.d,
            .d = u.b * t.c + u.d * t.d,
            .e = u.a * t.e + u.c * t.f + u.e,
            .f = u.b * t.e + u.d * t.f + u.f,
        };
    }

    /// The transform that undoes `t`, or null when `t` flattens the
    /// plane (to a line or a point), isn't finite, or its inverse isn't
    /// (stretches past what f32 holds).
    pub fn inverse(t: Transform) ?Transform {
        // In f64: a determinant of f32 values can overflow or underflow
        // f32 while the inverse itself fits.
        const a: f64 = t.a;
        const b: f64 = t.b;
        const c: f64 = t.c;
        const d: f64 = t.d;
        const det = a * d - b * c;
        if (det == 0 or !std.math.isFinite(det)) return null;
        const ia = d / det;
        const ib = -b / det;
        const ic = -c / det;
        const id = a / det;
        const e: f64 = t.e;
        const f: f64 = t.f;
        const r: [6]f64 = .{ ia, ib, ic, id, -(ia * e + ic * f), -(ib * e + id * f) };
        var out: [6]f32 = undefined;
        for (r, &out) |v, *o| {
            o.* = @floatCast(v);
            if (!std.math.isFinite(o.*)) return null;
        }
        return .{ .a = out[0], .b = out[1], .c = out[2], .d = out[3], .e = out[4], .f = out[5] };
    }

    /// At least how much `t` stretches any length (the Frobenius norm,
    /// never below the largest stretch).
    fn stretch(t: Transform) f32 {
        return @sqrt(t.a * t.a + t.b * t.b + t.c * t.c + t.d * t.d);
    }

    fn finite(t: Transform) bool {
        return std.math.isFinite(t.a + t.b + t.c + t.d + t.e + t.f);
    }
};

/// Which points a filled path covers where it crosses itself or holds
/// another path (SVG's `fill-rule`).
pub const FillRule = enum {
    /// Inside wherever the outline winds around the point at all.
    non_zero,
    /// Inside where the outline crosses an odd number of times: nested
    /// subpaths make holes whichever way they run.
    even_odd,
};

/// How two stroked pieces meet.
pub const Join = enum { miter, round, bevel };

/// How a stroke's open ends look.
pub const Cap = enum {
    /// Square, at the end.
    butt,
    /// A half circle past the end.
    round,
    /// Square, half the width past the end.
    square,
};

/// A path drawn as a line `width` wide (in the path's space) along it.
pub const Stroke = struct {
    width: f32 = 1,
    join: Join = .miter,
    cap: Cap = .butt,
    /// A miter longer than this many half widths is beveled instead.
    miter_limit: f32 = 4,
    /// Lengths drawn and skipped in turn (an odd list goes twice);
    /// empty, or with a length below zero or none above, a solid line.
    dashes: []const f32 = &.{},
    /// How far into the dashes the path starts.
    dash_offset: f32 = 0,
};

/// A gradient's color at `offset` (0 to 1) along it.
pub const Stop = struct { offset: f32, color: Color };

/// What a gradient does past its ends.
pub const Spread = enum {
    /// The end colors go on.
    pad,
    /// It goes back and forth.
    reflect,
    /// It starts over.
    repeat,
};

/// Colors along a line or out from a point: `stops` ordered by offset
/// (a lower offset after a higher one counts as the higher), mixed in
/// sRGB, premultiplied, as SVG and CSS do. `transform` maps the gradient's space into the
/// path's (SVG's `gradientTransform`).
pub const Gradient = struct {
    stops: []const Stop,
    spread: Spread = .pad,
    transform: Transform = .identity,
    /// #1150: where stops are mixed: sRGB's values (SVG, CSS's default)
    /// or OKLab (CSS's `in oklab`: no grey between hues).
    space: Space = .srgb,
};

/// #1150: a gradient's interpolation space.
pub const Space = enum { srgb, oklab };

/// What a path is filled or stroked with. Points are in the gradient's
/// space, which its `Gradient.transform` maps into the path's (before the
/// path's own `transform`); with no gradient transform the two are one.
pub const Paint = union(enum) {
    solid: Color,
    /// The first stop at `from`, the last at `to`, the same color along
    /// lines across.
    linear: struct { from: Point, to: Point, gradient: Gradient },
    /// The last stop on the circle around `center`; the first at
    /// `focus` (the center when null; one outside is pulled in).
    radial: struct { center: Point, radius: f32, focus: ?Point = null, gradient: Gradient },
    /// #1156: stops round `center`, clockwise (y down) from `angle`
    /// radians past the +x axis, as CSS's `conic-gradient` (whose 0 is
    /// up: −π/2 here).
    conic: struct { center: Point, angle: f32 = 0, gradient: Gradient },
};

/// A path to draw (the draw list's `path` command): `segments` filled
/// by `rule` with `paint`, or stroked when `stroke` is set, mapped to
/// pixels by `transform`. Borrowed: the segments, stops and dashes must
/// stay alive until the list is rendered.
pub const Path = struct {
    segments: []const Segment,
    paint: Paint,
    rule: FillRule = .non_zero,
    stroke: ?Stroke = null,
    transform: Transform = .identity,
};

/// Builds a path's segments: lines, curves, arcs, rectangles, ellipses.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    segments: std.ArrayList(Segment) = .empty,
    start: Point = .{ .x = 0, .y = 0 },
    cur: Point = .{ .x = 0, .y = 0 },

    /// An empty path; its segments taken from `gpa`.
    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .gpa = gpa };
    }

    /// Frees the segments.
    pub fn deinit(b: *Builder) void {
        b.segments.deinit(b.gpa);
    }

    /// Starts a new subpath at `p`.
    pub fn moveTo(b: *Builder, p: Point) error{OutOfMemory}!void {
        try b.segments.append(b.gpa, .{ .move = p });
        b.start = p;
        b.cur = p;
    }

    /// A straight line to `p`.
    pub fn lineTo(b: *Builder, p: Point) error{OutOfMemory}!void {
        try b.segments.append(b.gpa, .{ .line = p });
        b.cur = p;
    }

    /// A quadratic curve to `p`, pulled toward `c`.
    pub fn quadTo(b: *Builder, c: Point, p: Point) error{OutOfMemory}!void {
        try b.segments.append(b.gpa, .{ .quad = .{ .c = c, .to = p } });
        b.cur = p;
    }

    /// A cubic curve to `p`, leaving toward `c1` and arriving from `c2`.
    pub fn cubicTo(b: *Builder, c1: Point, c2: Point, p: Point) error{OutOfMemory}!void {
        try b.segments.append(b.gpa, .{ .cubic = .{ .c1 = c1, .c2 = c2, .to = p } });
        b.cur = p;
    }

    /// Closes the subpath: back to where it started.
    pub fn close(b: *Builder) error{OutOfMemory}!void {
        try b.segments.append(b.gpa, .close);
        b.cur = b.start;
    }

    /// A closed rectangle, clockwise on screen.
    pub fn rect(b: *Builder, r: Rect) error{OutOfMemory}!void {
        try b.moveTo(.{ .x = r.x, .y = r.y });
        try b.lineTo(.{ .x = r.x + r.w, .y = r.y });
        try b.lineTo(.{ .x = r.x + r.w, .y = r.y + r.h });
        try b.lineTo(.{ .x = r.x, .y = r.y + r.h });
        try b.close();
    }

    /// A closed ellipse around `center`, as four cubics.
    pub fn ellipse(b: *Builder, center: Point, rx: f32, ry: f32) error{OutOfMemory}!void {
        const k = 0.5522847498; // a quarter circle's cubic handles, per radius
        const cx = center.x;
        const cy = center.y;
        try b.moveTo(.{ .x = cx + rx, .y = cy });
        try b.cubicTo(.{ .x = cx + rx, .y = cy + k * ry }, .{ .x = cx + k * rx, .y = cy + ry }, .{ .x = cx, .y = cy + ry });
        try b.cubicTo(.{ .x = cx - k * rx, .y = cy + ry }, .{ .x = cx - rx, .y = cy + k * ry }, .{ .x = cx - rx, .y = cy });
        try b.cubicTo(.{ .x = cx - rx, .y = cy - k * ry }, .{ .x = cx - k * rx, .y = cy - ry }, .{ .x = cx, .y = cy - ry });
        try b.cubicTo(.{ .x = cx + k * rx, .y = cy - ry }, .{ .x = cx + rx, .y = cy - k * ry }, .{ .x = cx + rx, .y = cy });
        try b.close();
    }

    /// An elliptical arc to `to`, as SVG's `A` command: radii `rx` and
    /// `ry`, the ellipse turned by `x_rotation` degrees; of the four arcs
    /// that fit, the larger or smaller (`large`) going the positive-angle
    /// way (`sweep`: clockwise on screen) or not. Radii too small to
    /// reach are scaled up; a zero radius makes a line; the same end as
    /// start draws nothing. As cubics, a quarter turn or less each.
    pub fn arcTo(b: *Builder, rx_in: f32, ry_in: f32, x_rotation: f32, large: bool, sweep: bool, to: Point) error{OutOfMemory}!void {
        const from = b.cur;
        if (from.x == to.x and from.y == to.y) return;
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (!(rx > 0 and ry > 0) or !std.math.isFinite(rx + ry + x_rotation)) return b.lineTo(to);
        const phi = x_rotation * std.math.pi / 180;
        const cos = @cos(phi);
        const sin = @sin(phi);
        // SVG 2 implementation notes, B.2.4: to the center form.
        const hx = (from.x - to.x) / 2;
        const hy = (from.y - to.y) / 2;
        const x1 = cos * hx + sin * hy;
        const y1 = -sin * hx + cos * hy;
        const lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
        if (lambda > 1) {
            rx *= @sqrt(lambda);
            ry *= @sqrt(lambda);
        }
        const num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
        const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        const sign: f32 = if (large != sweep) 1 else -1;
        const coef = sign * @sqrt(@max(0, num / den));
        const cxp = coef * rx * y1 / ry;
        const cyp = -coef * ry * x1 / rx;
        const cx = cos * cxp - sin * cyp + (from.x + to.x) / 2;
        const cy = sin * cxp + cos * cyp + (from.y + to.y) / 2;
        const theta1 = std.math.atan2((y1 - cyp) / ry, (x1 - cxp) / rx);
        var dtheta = std.math.atan2((-y1 - cyp) / ry, (-x1 - cxp) / rx) - theta1;
        if (sweep and dtheta < 0) dtheta += 2 * std.math.pi;
        if (!sweep and dtheta > 0) dtheta -= 2 * std.math.pi;
        if (!std.math.isFinite(dtheta)) return b.lineTo(to);
        // Pieces of a quarter turn at most, each a cubic.
        const n: usize = @intFromFloat(@max(1, @ceil(@abs(dtheta) / (std.math.pi / 2.0) - 1e-4)));
        const step = dtheta / @as(f32, @floatFromInt(n));
        const k = 4.0 / 3.0 * @tan(step / 4);
        const on = struct {
            fn f(ax: f32, ay: f32, rcx: f32, rcy: f32, rrx: f32, rry: f32, c: f32, s: f32) Point {
                return .{ .x = rcx + c * rrx * ax - s * rry * ay, .y = rcy + s * rrx * ax + c * rry * ay };
            }
        }.f;
        var a = theta1;
        for (0..n) |i| {
            const a2 = a + step;
            const c1 = on(@cos(a) - k * @sin(a), @sin(a) + k * @cos(a), cx, cy, rx, ry, cos, sin);
            const c2 = on(@cos(a2) + k * @sin(a2), @sin(a2) - k * @cos(a2), cx, cy, rx, ry, cos, sin);
            const end = if (i == n - 1) to else on(@cos(a2), @sin(a2), cx, cy, rx, ry, cos, sin);
            try b.cubicTo(c1, c2, end);
            a = a2;
        }
    }
};

/// A path made ready for the rasterizer: polygons in pixels, each
/// closed (its last point joins its first). A stroke's polygons all run
/// the same way, so filled non-zero they make the stroke.
pub const Outline = struct {
    points: std.ArrayList(Point) = .empty,
    /// Where each polygon ends in `points`.
    ends: std.ArrayList(u32) = .empty,

    /// Frees the points and ends.
    pub fn deinit(o: *Outline, gpa: std.mem.Allocator) void {
        o.points.deinit(gpa);
        o.ends.deinit(gpa);
    }

    fn clear(o: *Outline) void {
        o.points.clearRetainingCapacity();
        o.ends.clearRetainingCapacity();
    }
};

/// What `outline` can fail with.
pub const Error = error{
    OutOfMemory,
    /// More than `max_points` points would draw it: curves scaled far
    /// past any screen, dashes too fine for their length.
    TooComplex,
};

/// Most points an outline may have.
pub const max_points = 1 << 20;

/// How far a flattened curve may stray from the true one (pixels).
const tolerance = 0.2;

/// Turns `p` into polygons in pixels (in `out`, cleared first). A path
/// with a point that isn't a number, or stroked with no width, gives
/// none.
pub fn outline(gpa: std.mem.Allocator, p: Path, out: *Outline) Error!void {
    out.clear();
    const t = p.transform;
    if (!t.finite() or !finitePath(p.segments)) return;
    const s = t.stretch();
    if (!(s > 0)) return;
    var flat: Flat = .{ .gpa = gpa, .tol = tolerance / s };
    defer flat.deinit();
    try flat.build(p.segments);
    errdefer out.clear();
    if (p.stroke) |st| {
        if (!(st.width > 0) or !std.math.isFinite(st.width)) return;
        var em: Emit = .{ .gpa = gpa, .out = out, .t = t, .hw = st.width / 2, .tol = flat.tol };
        defer em.deinit();
        const dashes = dashPattern(st.dashes);
        for (flat.subs.items) |sub| {
            const pts = flat.points.items[sub.from..sub.to];
            if (dashes) |d| {
                try em.dashed(pts, sub.closed, d, st);
            } else try em.stroke(pts, sub.closed, st);
        }
    } else {
        for (flat.subs.items) |sub| {
            const pts = flat.points.items[sub.from..sub.to];
            if (pts.len < 2) continue;
            for (pts) |q| try add(gpa, out, t.apply(q));
            try endPolygon(gpa, out);
        }
    }
    for (out.points.items) |q| if (!std.math.isFinite(q.x) or !std.math.isFinite(q.y)) {
        out.clear(); // overflowed on the way to pixels
        return;
    };
}

fn add(gpa: std.mem.Allocator, out: *Outline, q: Point) Error!void {
    if (out.points.items.len >= max_points) return error.TooComplex;
    try out.points.append(gpa, q);
}

fn endPolygon(gpa: std.mem.Allocator, out: *Outline) Error!void {
    const from: usize = if (out.ends.items.len == 0) 0 else out.ends.getLast();
    if (out.points.items.len == from) return;
    try out.ends.append(gpa, @intCast(out.points.items.len));
}

fn finitePath(segments: []const Segment) bool {
    for (segments) |s| switch (s) {
        .move, .line => |q| if (!fin(q)) return false,
        .quad => |q| if (!fin(q.c) or !fin(q.to)) return false,
        .cubic => |q| if (!fin(q.c1) or !fin(q.c2) or !fin(q.to)) return false,
        .close => {},
    };
    return true;
}

fn fin(p: Point) bool {
    return std.math.isFinite(p.x) and std.math.isFinite(p.y);
}

/// A path's subpaths flattened into lines, in its own space.
const Flat = struct {
    gpa: std.mem.Allocator,
    tol: f32,
    points: std.ArrayList(Point) = .empty,
    subs: std.ArrayList(Sub) = .empty,

    const Sub = struct { from: usize, to: usize, closed: bool };

    fn deinit(f: *Flat) void {
        f.points.deinit(f.gpa);
        f.subs.deinit(f.gpa);
    }

    fn build(f: *Flat, segments: []const Segment) Error!void {
        var start: Point = .{ .x = 0, .y = 0 };
        var cur = start;
        var open: ?usize = null; // where the subpath being built starts
        for (segments) |s| switch (s) {
            .move => |q| {
                if (open) |o| try f.finish(o, false);
                open = null;
                start = q;
                cur = q;
            },
            .close => {
                if (open) |o| try f.finish(o, true);
                open = null;
                cur = start;
            },
            else => {
                if (open == null) {
                    open = f.points.items.len;
                    try f.point(cur);
                }
                switch (s) {
                    .line => |q| try f.point(q),
                    .quad => |q| try f.quad(cur, q.c, q.to),
                    .cubic => |q| try f.cubic(cur, q.c1, q.c2, q.to),
                    else => unreachable,
                }
                cur = switch (s) {
                    .line => |q| q,
                    .quad => |q| q.to,
                    .cubic => |q| q.to,
                    else => unreachable,
                };
            },
        };
        if (open) |o| try f.finish(o, false);
    }

    fn finish(f: *Flat, from: usize, closed: bool) Error!void {
        try f.subs.append(f.gpa, .{ .from = from, .to = f.points.items.len, .closed = closed });
    }

    fn point(f: *Flat, q: Point) Error!void {
        if (f.points.items.len >= max_points) return error.TooComplex;
        try f.points.append(f.gpa, q);
    }

    /// Pieces needed for a curve whose second differences reach `m`
    /// (Wang's formula, with `k` for its degree), or TooComplex.
    fn pieces(f: *const Flat, m: f32, k: f32) Error!usize {
        const n = @ceil(@sqrt(k * m / f.tol));
        if (!(n <= max_points) or f.points.items.len + @as(usize, @intFromFloat(n)) > max_points) return error.TooComplex;
        return @max(1, @as(usize, @intFromFloat(n)));
    }

    fn quad(f: *Flat, p0: Point, p1: Point, p2: Point) Error!void {
        const m = len(p0.x - 2 * p1.x + p2.x, p0.y - 2 * p1.y + p2.y);
        const n = try f.pieces(m, 0.25);
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const mt = 1 - t;
            try f.point(.{ .x = mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x, .y = mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y });
        }
    }

    fn cubic(f: *Flat, p0: Point, p1: Point, p2: Point, p3: Point) Error!void {
        const m = @max(len(p0.x - 2 * p1.x + p2.x, p0.y - 2 * p1.y + p2.y), len(p1.x - 2 * p2.x + p3.x, p1.y - 2 * p2.y + p3.y));
        const n = try f.pieces(m, 0.75);
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const mt = 1 - t;
            const a = mt * mt * mt;
            const b = 3 * mt * mt * t;
            const c = 3 * mt * t * t;
            const d = t * t * t;
            try f.point(.{ .x = a * p0.x + b * p1.x + c * p2.x + d * p3.x, .y = a * p0.y + b * p1.y + c * p2.y + d * p3.y });
        }
    }
};

fn len(x: f32, y: f32) f32 {
    return @sqrt(x * x + y * y);
}

/// A dash list as drawn: an odd list goes twice, so the pattern's
/// `period` lengths alternate dash, gap, dash...
const Dashes = struct {
    d: []const f32,
    period: usize,

    fn at(p: Dashes, k: usize) f32 {
        return p.d[k % p.d.len];
    }
};

/// The dashes to draw with, or null for a solid line.
fn dashPattern(d: []const f32) ?Dashes {
    if (d.len == 0) return null;
    var total: f32 = 0;
    for (d) |v| {
        if (!(v >= 0) or !std.math.isFinite(v)) return null;
        total += v;
    }
    if (!(total > 0)) return null;
    return .{ .d = d, .period = if (d.len % 2 == 0) d.len else 2 * d.len };
}

/// Writes a stroke's polygons: one per straight piece, one per join and
/// cap, each turned to run the same way.
// ponytail: overlapping polygons add their edge coverage before the
// rasterizer clamps it, so where a join or cap overlaps a piece, the
// pixels on their shared outer edge come out a little heavier (seen in
// a translucent stroke). An offset outline (one polygon per side, joins
// built in) is exact; write it if a stroke ever shows it.
const Emit = struct {
    gpa: std.mem.Allocator,
    out: *Outline,
    t: Transform,
    hw: f32,
    tol: f32,
    /// A dash being gathered.
    piece: std.ArrayList(Point) = .empty,

    fn deinit(e: *Emit) void {
        e.piece.deinit(e.gpa);
    }

    /// Adds one polygon (in the path's space), turned the outline's way.
    fn poly(e: *Emit, pts: []const Point) Error!void {
        const from = e.out.points.items.len;
        for (pts) |q| try add(e.gpa, e.out, e.t.apply(q));
        const mine = e.out.points.items[from..];
        // Relative to the first point: far from the origin, products of
        // absolute coordinates would round a thin polygon's area away.
        var area: f32 = 0;
        const o = mine[0];
        for (mine, 0..) |q, i| {
            const r = mine[(i + 1) % mine.len];
            area += (q.x - o.x) * (r.y - o.y) - (r.x - o.x) * (q.y - o.y);
        }
        if (area < 0) std.mem.reverse(Point, mine);
        try endPolygon(e.gpa, e.out);
    }

    /// A circle around `c`, `hw` across, fine enough for its size in pixels.
    fn circle(e: *Emit, c: Point) Error!void {
        const r_px = e.hw * e.t.stretch();
        const n_f = std.math.clamp(@ceil(std.math.pi / @sqrt(2 * tolerance / @max(r_px, tolerance))), 8, 256);
        const n: usize = @intFromFloat(n_f);
        var pts: [256]Point = undefined;
        for (0..n) |i| {
            const a = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / n_f;
            pts[i] = .{ .x = c.x + e.hw * @cos(a), .y = c.y + e.hw * @sin(a) };
        }
        try e.poly(pts[0..n]);
    }

    /// A solid stroke along `in` (closed: back to its first point).
    fn stroke(e: *Emit, in: []const Point, closed: bool, st: Stroke) Error!void {
        // Without points too close to the last to give a direction.
        e.piece.clearRetainingCapacity();
        for (in) |q| if (e.piece.items.len == 0 or apart(e.piece.getLast(), q)) try e.piece.append(e.gpa, q);
        var pts = e.piece.items;
        if (closed and pts.len > 1 and !apart(pts[0], pts[pts.len - 1])) pts = pts[0 .. pts.len - 1];
        if (pts.len == 0) return;
        if (pts.len == 1) {
            // A dot: drawn by round and square caps (SVG).
            switch (st.cap) {
                .butt => {},
                .round => try e.circle(pts[0]),
                .square => {
                    const p = pts[0];
                    const h = e.hw;
                    try e.poly(&.{ .{ .x = p.x - h, .y = p.y - h }, .{ .x = p.x + h, .y = p.y - h }, .{ .x = p.x + h, .y = p.y + h }, .{ .x = p.x - h, .y = p.y + h } });
                },
            }
            return;
        }
        const n = pts.len;
        const segs = if (closed) n else n - 1;
        for (0..segs) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % n];
            const nv = normal(a, b, e.hw);
            try e.poly(&.{ .{ .x = a.x + nv.x, .y = a.y + nv.y }, .{ .x = b.x + nv.x, .y = b.y + nv.y }, .{ .x = b.x - nv.x, .y = b.y - nv.y }, .{ .x = a.x - nv.x, .y = a.y - nv.y } });
        }
        // Joins where pieces meet.
        const first_join: usize = if (closed) 0 else 1;
        const last_join: usize = if (closed) n else n - 1;
        for (first_join..last_join) |i| try e.join(pts[(i + n - 1) % n], pts[i], pts[(i + 1) % n], st);
        if (!closed) {
            try e.cap(pts[0], pts[1], st.cap);
            try e.cap(pts[n - 1], pts[n - 2], st.cap);
        }
    }

    fn join(e: *Emit, a: Point, v: Point, b: Point, st: Stroke) Error!void {
        const d0 = unit(a, v);
        const d1 = unit(v, b);
        const cross = d0.x * d1.y - d0.y * d1.x;
        const dot = d0.x * d1.x + d0.y * d1.y;
        if (@abs(cross) < 1e-6 and dot > 0) return; // straight on
        if (st.join == .round) return e.circle(v);
        const s: f32 = if (cross > 0) -1 else 1; // the outer side
        const n0: Point = .{ .x = -d0.y * e.hw * s, .y = d0.x * e.hw * s };
        const n1: Point = .{ .x = -d1.y * e.hw * s, .y = d1.x * e.hw * s };
        const o0: Point = .{ .x = v.x + n0.x, .y = v.y + n0.y };
        const o1: Point = .{ .x = v.x + n1.x, .y = v.y + n1.y };
        if (st.join == .miter) {
            const half_sin = @sqrt(@max(0, (1 + dot) / 2));
            const ratio = if (half_sin > 0) 1 / half_sin else std.math.inf(f32);
            // A limit that isn't a number bevels, as `bounds` expects.
            if (std.math.isFinite(st.miter_limit) and ratio <= st.miter_limit) {
                const mx = n0.x + n1.x;
                const my = n0.y + n1.y;
                const ml = len(mx, my);
                if (ml > 0) {
                    const k = e.hw * ratio / ml;
                    return e.poly(&.{ v, o0, .{ .x = v.x + mx * k, .y = v.y + my * k }, o1 });
                }
            }
        }
        try e.poly(&.{ v, o0, o1 });
    }

    /// The cap at `p`, the stroke coming from `from`.
    fn cap(e: *Emit, p: Point, from: Point, kind: Cap) Error!void {
        switch (kind) {
            .butt => {},
            .round => try e.circle(p),
            .square => {
                const d = unit(from, p);
                const nv = normal(from, p, e.hw);
                const q: Point = .{ .x = p.x + d.x * e.hw, .y = p.y + d.y * e.hw };
                try e.poly(&.{ .{ .x = p.x + nv.x, .y = p.y + nv.y }, .{ .x = q.x + nv.x, .y = q.y + nv.y }, .{ .x = q.x - nv.x, .y = q.y - nv.y }, .{ .x = p.x - nv.x, .y = p.y - nv.y } });
            },
        }
    }

    /// Strokes the dashes along `in`: each on length is its own open
    /// stroke.
    fn dashed(e: *Emit, in: []const Point, closed: bool, pattern: Dashes, st: Stroke) Error!void {
        if (in.len < 2) return e.stroke(in, closed, st);
        var total: f32 = 0;
        for (0..pattern.period) |k| total += pattern.at(k);
        var length: f32 = 0;
        const n = in.len;
        const segs = if (closed) n else n - 1;
        for (0..segs) |i| length += len(in[(i + 1) % n].x - in[i].x, in[(i + 1) % n].y - in[i].y);
        if (!(length / total * @as(f32, @floatFromInt(pattern.period)) <= max_points / 4)) return error.TooComplex;
        // Where the offset puts us in the pattern.
        var k: usize = 0;
        var off = @mod(st.dash_offset, total);
        if (!std.math.isFinite(off)) off = 0;
        // Past each length used up; a zero-length dash right at the
        // start stays (a dotted line's first dot).
        while (off > pattern.at(k) or (off == pattern.at(k) and pattern.at(k) > 0)) {
            off -= pattern.at(k);
            k = (k + 1) % pattern.period;
        }
        var left = pattern.at(k) - off; // of the current dash or gap
        var dash: std.ArrayList(Point) = .empty;
        defer dash.deinit(e.gpa);
        if (k % 2 == 0) try dash.append(e.gpa, in[0]);
        for (0..segs) |i| {
            var a = in[i];
            const b = in[(i + 1) % n];
            var seg = len(b.x - a.x, b.y - a.y);
            while (seg > left) {
                const f = left / seg;
                const q: Point = .{ .x = a.x + (b.x - a.x) * f, .y = a.y + (b.y - a.y) * f };
                if (k % 2 == 0) {
                    try dash.append(e.gpa, q);
                    try e.stroke(dash.items, false, st);
                    dash.clearRetainingCapacity();
                } else try dash.append(e.gpa, q);
                seg -= left;
                a = q;
                k = (k + 1) % pattern.period;
                left = pattern.at(k);
            }
            left -= seg;
            if (k % 2 == 0) try dash.append(e.gpa, b);
        }
        if (k % 2 == 0 and dash.items.len > 1) try e.stroke(dash.items, false, st);
    }
};

/// Whether `a` → `b` has a direction (its length doesn't round to 0).
fn apart(a: Point, b: Point) bool {
    return len(b.x - a.x, b.y - a.y) > 0;
}

fn unit(a: Point, b: Point) Point {
    const l = len(b.x - a.x, b.y - a.y);
    return .{ .x = (b.x - a.x) / l, .y = (b.y - a.y) / l };
}

/// Half `hw` to the left of a → b.
fn normal(a: Point, b: Point, hw: f32) Point {
    const d = unit(a, b);
    return .{ .x = -d.y * hw, .y = d.x * hw };
}

/// The ellipse filling `r` (#1021), into `buf`: a move, four cubics, a
/// close (`Builder.ellipse`'s curves, nothing allocated). A rect with no
/// width or height, or not finite, is no segments.
pub fn ellipseIn(buf: *[6]Segment, r: Rect) []const Segment {
    if (!(r.w > 0 and r.h > 0) or !std.math.isFinite(r.x + r.y + r.w + r.h)) return buf[0..0];
    const k = 0.5522847498; // a quarter circle's cubic handles, per radius
    const rx = r.w / 2;
    const ry = r.h / 2;
    const cx = r.x + rx;
    const cy = r.y + ry;
    buf.* = .{
        .{ .move = .{ .x = cx + rx, .y = cy } },
        .{ .cubic = .{ .c1 = .{ .x = cx + rx, .y = cy + k * ry }, .c2 = .{ .x = cx + k * rx, .y = cy + ry }, .to = .{ .x = cx, .y = cy + ry } } },
        .{ .cubic = .{ .c1 = .{ .x = cx - k * rx, .y = cy + ry }, .c2 = .{ .x = cx - rx, .y = cy + k * ry }, .to = .{ .x = cx - rx, .y = cy } } },
        .{ .cubic = .{ .c1 = .{ .x = cx - rx, .y = cy - k * ry }, .c2 = .{ .x = cx - k * rx, .y = cy - ry }, .to = .{ .x = cx, .y = cy - ry } } },
        .{ .cubic = .{ .c1 = .{ .x = cx + k * rx, .y = cy - ry }, .c2 = .{ .x = cx + rx, .y = cy - k * ry }, .to = .{ .x = cx + rx, .y = cy } } },
        .close,
    };
    return buf;
}

/// The outline of `r` with its corners rounded by `radii`, clockwise on
/// screen, into `buf`: a move, a line along each side and a quarter
/// circle (one cubic) at each rounded corner, then a close. Radii are fit
/// as CSS fits them (`software.fitRadii`: too big for a side, they shrink
/// together; NaN and negative ones square). A rect with no width or
/// height, or not finite, is no segments.
pub fn roundedRect(buf: *[18]Segment, r: Rect, radii: DrawList.Radii) []const Segment {
    if (!(r.w > 0 and r.h > 0) or !std.math.isFinite(r.x + r.y + r.w + r.h)) return buf[0..0];
    const fit = @import("software.zig").fitRadii(r, radii);
    const k = 0.5522847498; // a quarter circle's cubic handles, per radius
    const x0 = r.x;
    const y0 = r.y;
    const x1 = r.x + r.w;
    const y1 = r.y + r.h;
    // Each corner: where its curve starts and ends, and the corner itself.
    const corners = [4]struct { rad: f32, from: Point, at: Point, to: Point }{
        .{ .rad = fit.top_right, .from = .{ .x = x1 - fit.top_right, .y = y0 }, .at = .{ .x = x1, .y = y0 }, .to = .{ .x = x1, .y = y0 + fit.top_right } },
        .{ .rad = fit.bottom_right, .from = .{ .x = x1, .y = y1 - fit.bottom_right }, .at = .{ .x = x1, .y = y1 }, .to = .{ .x = x1 - fit.bottom_right, .y = y1 } },
        .{ .rad = fit.bottom_left, .from = .{ .x = x0 + fit.bottom_left, .y = y1 }, .at = .{ .x = x0, .y = y1 }, .to = .{ .x = x0, .y = y1 - fit.bottom_left } },
        .{ .rad = fit.top_left, .from = .{ .x = x0, .y = y0 + fit.top_left }, .at = .{ .x = x0, .y = y0 }, .to = .{ .x = x0 + fit.top_left, .y = y0 } },
    };
    var n: usize = 0;
    buf[n] = .{ .move = corners[3].to };
    n += 1;
    for (corners) |c| {
        buf[n] = .{ .line = c.from };
        n += 1;
        if (c.rad > 0) {
            buf[n] = .{ .cubic = .{
                .c1 = .{ .x = c.from.x + (c.at.x - c.from.x) * k, .y = c.from.y + (c.at.y - c.from.y) * k },
                .c2 = .{ .x = c.to.x + (c.at.x - c.to.x) * k, .y = c.to.y + (c.at.y - c.to.y) * k },
                .to = c.to,
            } };
            n += 1;
        }
    }
    buf[n] = .close;
    return buf[0 .. n + 1];
}

/// Where `p` may draw, in pixels: around every point it goes through
/// (its curves stay within their control points), out by its stroke and
/// a pixel; null when it draws nothing or has a point that isn't a
/// number.
pub fn bounds(p: Path) ?Rect {
    const t = p.transform;
    if (!t.finite() or !finitePath(p.segments)) return null;
    var reach: f32 = 1;
    if (p.stroke) |st| {
        if (!(st.width > 0) or !std.math.isFinite(st.width)) return null;
        const miter = if (st.join == .miter and std.math.isFinite(st.miter_limit)) @max(st.miter_limit, 1) else 1;
        reach += st.width / 2 * @max(miter, std.math.sqrt2) * t.stretch();
    }
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    var start: Point = .{ .x = 0, .y = 0 };
    var cur = start;
    var any = false;
    const grow = struct {
        fn f(q: Point, tt: Transform, ax0: *f32, ay0: *f32, ax1: *f32, ay1: *f32) void {
            const d = tt.apply(q);
            ax0.* = @min(ax0.*, d.x);
            ay0.* = @min(ay0.*, d.y);
            ax1.* = @max(ax1.*, d.x);
            ay1.* = @max(ay1.*, d.y);
        }
    }.f;
    for (p.segments) |s| switch (s) {
        .move => |q| {
            start = q;
            cur = q;
        },
        .close => cur = start,
        .line => |q| {
            grow(cur, t, &x0, &y0, &x1, &y1);
            grow(q, t, &x0, &y0, &x1, &y1);
            cur = q;
            any = true;
        },
        .quad => |q| {
            grow(cur, t, &x0, &y0, &x1, &y1);
            grow(q.c, t, &x0, &y0, &x1, &y1);
            grow(q.to, t, &x0, &y0, &x1, &y1);
            cur = q.to;
            any = true;
        },
        .cubic => |q| {
            grow(cur, t, &x0, &y0, &x1, &y1);
            grow(q.c1, t, &x0, &y0, &x1, &y1);
            grow(q.c2, t, &x0, &y0, &x1, &y1);
            grow(q.to, t, &x0, &y0, &x1, &y1);
            cur = q.to;
            any = true;
        },
    };
    if (!any) return null;
    var r: Rect = .{ .x = x0 - reach, .y = y0 - reach, .w = x1 - x0 + 2 * reach, .h = y1 - y0 + 2 * reach };
    if (!std.math.isFinite(r.x + r.y + r.w + r.h)) return null;
    // Rounding can leave x + w short of the far edge when the two edges
    // are far apart; grow the size until it holds it.
    for (0..8) |_| {
        if (r.x + r.w >= x1 + reach) break;
        r.w = std.math.nextAfter(f32, r.w, std.math.inf(f32)) + @abs(r.x + r.w - (x1 + reach));
    }
    for (0..8) |_| {
        if (r.y + r.h >= y1 + reach) break;
        r.h = std.math.nextAfter(f32, r.h, std.math.inf(f32)) + @abs(r.y + r.h - (y1 + reach));
    }
    return r;
}

/// A hash of everything `p` draws, its borrowed slices included (the
/// damage tracker keeps it for when they're gone).
pub fn hash(p: Path) u64 {
    var h = std.hash.Wyhash.init(0x9a7);
    const put = struct {
        fn f(hh: *std.hash.Wyhash, v: anytype) void {
            hh.update(std.mem.asBytes(&v));
        }
    }.f;
    // Each list's length goes first, so where one ends and the next
    // begins is part of the hash.
    put(&h, p.segments.len);
    for (p.segments) |s| {
        put(&h, @backingInt(s));
        switch (s) {
            .move, .line => |q| put(&h, q),
            .quad => |q| put(&h, [2]Point{ q.c, q.to }),
            .cubic => |q| put(&h, [3]Point{ q.c1, q.c2, q.to }),
            .close => {},
        }
    }
    put(&h, @backingInt(p.paint));
    const grad: ?Gradient = switch (p.paint) {
        .solid => |c| blk: {
            put(&h, [4]u8{ c.r, c.g, c.b, c.a });
            break :blk null;
        },
        .linear => |l| blk: {
            put(&h, [2]Point{ l.from, l.to });
            break :blk l.gradient;
        },
        .radial => |r| blk: {
            put(&h, [2]Point{ r.center, r.focus orelse r.center });
            put(&h, [2]f32{ r.radius, @floatFromInt(@intFromBool(r.focus != null)) });
            break :blk r.gradient;
        },
        .conic => |c| blk: {
            put(&h, [3]f32{ c.center.x, c.center.y, c.angle });
            break :blk c.gradient;
        },
    };
    if (grad) |g| {
        put(&h, g.stops.len);
        for (g.stops) |st| {
            put(&h, st.offset);
            put(&h, [4]u8{ st.color.r, st.color.g, st.color.b, st.color.a });
        }
        put(&h, @backingInt(g.spread));
        put(&h, @backingInt(g.space));
        put(&h, transformFloats(g.transform));
    }
    put(&h, @backingInt(p.rule));
    if (p.stroke) |st| {
        put(&h, [3]f32{ st.width, st.miter_limit, st.dash_offset });
        put(&h, [2]u8{ @backingInt(st.join), @backingInt(st.cap) });
        put(&h, st.dashes.len);
        for (st.dashes) |d| put(&h, d);
    }
    put(&h, transformFloats(p.transform));
    return h.final();
}

fn transformFloats(t: Transform) [6]f32 {
    return .{ t.a, t.b, t.c, t.d, t.e, t.f };
}

/// The color `paint` gives the pixel at (`x`, `y`), `inverse` taking
/// pixels back to the path's space (its transform's inverse).
pub fn paintAt(paint: Paint, inverse: Transform, x: f32, y: f32) Color {
    const q = inverse.apply(.{ .x = x, .y = y });
    return switch (paint) {
        .solid => |c| c,
        .linear => |l| blk: {
            const g = gradientPoint(l.gradient, q) orelse break :blk lastStop(l.gradient);
            const dx = l.to.x - l.from.x;
            const dy = l.to.y - l.from.y;
            const d2 = dx * dx + dy * dy;
            // Ends in one place: the last stop's color (SVG).
            if (!(d2 > 0)) break :blk lastStop(l.gradient);
            break :blk stopsAt(l.gradient, ((g.x - l.from.x) * dx + (g.y - l.from.y) * dy) / d2);
        },
        .radial => |r| blk: {
            const g = gradientPoint(r.gradient, q) orelse break :blk lastStop(r.gradient);
            if (!(r.radius > 0)) break :blk lastStop(r.gradient);
            // The focus, pulled inside the circle if it's on or past it
            // (a focus on the circle leaves no growing circles to read).
            var f = r.focus orelse r.center;
            const fd = len(f.x - r.center.x, f.y - r.center.y);
            if (fd >= r.radius) {
                const k = 0.99 * r.radius / fd;
                f = .{ .x = r.center.x + (f.x - r.center.x) * k, .y = r.center.y + (f.y - r.center.y) * k };
            }
            // t where g is on the circle grown from the focus (t = 0) to
            // the outer one (t = 1): |g - f - t(c - f)| = t·r.
            const qx = g.x - f.x;
            const qy = g.y - f.y;
            const dx = r.center.x - f.x;
            const dy = r.center.y - f.y;
            const a = dx * dx + dy * dy - r.radius * r.radius;
            const qd = qx * dx + qy * dy;
            const qq = qx * qx + qy * qy;
            const disc = @max(0, qd * qd - a * qq);
            break :blk stopsAt(r.gradient, (qd - @sqrt(disc)) / a);
        },
        .conic => |c| blk: {
            const g = gradientPoint(c.gradient, q) orelse break :blk lastStop(c.gradient);
            const dx = g.x - c.center.x;
            const dy = g.y - c.center.y;
            if (dx == 0 and dy == 0) break :blk stopsAt(c.gradient, 0);
            const start = if (std.math.isFinite(c.angle)) c.angle else 0;
            var turn = (std.math.atan2(dy, dx) - start) / (2 * std.math.pi);
            turn -= @floor(turn);
            break :blk stopsAt(c.gradient, turn);
        },
    };
}

fn gradientPoint(g: Gradient, q: Point) ?Point {
    const inv = g.transform.inverse() orelse return null;
    return inv.apply(q);
}

/// What a gradient with no length or circle paints: its last stop.
pub fn lastStop(g: Gradient) Color {
    if (g.stops.len == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return g.stops[g.stops.len - 1].color;
}

/// The gradient's color at `t_in`, after its spread.
fn stopsAt(g: Gradient, t_in: f32) Color {
    if (g.stops.len == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    var t = if (std.math.isFinite(t_in)) t_in else 0;
    t = switch (g.spread) {
        .pad => std.math.clamp(t, 0, 1),
        .repeat => t - @floor(t),
        .reflect => blk: {
            const m = @mod(t, 2);
            break :blk if (m > 1) 2 - m else m;
        },
    };
    // Offsets clamped to 0..1 and never going back (SVG).
    var prev_off: f32 = 0;
    var prev = g.stops[0].color;
    for (g.stops, 0..) |s, i| {
        const off = @max(prev_off, std.math.clamp(if (std.math.isFinite(s.offset)) s.offset else 0, 0, 1));
        // Stops at one offset: the latter controls that point (SVG).
        const next_same = i + 1 < g.stops.len and t == off and
            @max(off, std.math.clamp(if (std.math.isFinite(g.stops[i + 1].offset)) g.stops[i + 1].offset else 0, 0, 1)) == off;
        if (t <= off and !next_same) {
            if (i == 0 or off == prev_off) return s.color;
            const k = (t - prev_off) / (off - prev_off);
            return if (g.space == .oklab) mixOk(prev, s.color, k) else mix(prev, s.color, k);
        }
        prev_off = off;
        prev = s.color;
    }
    return prev;
}

/// #1150: `a` to `b` by `f` in OKLab, premultiplied as `mix` is (a stop
/// fading out keeps its hue).
fn mixOk(a: Color, b: Color, f: f32) Color {
    if (!(f > 0)) return a;
    if (f >= 1) return b;
    const aa: f32 = @as(f32, @floatFromInt(a.a)) / 255;
    const ba: f32 = @as(f32, @floatFromInt(b.a)) / 255;
    const alpha = aa + (ba - aa) * f;
    if (!(alpha > 0)) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    // Each stop's OKLab weighted by its alpha, then divided out: a stop
    // fading out counts for less and keeps its hue.
    const x = a.toOklab();
    const y = b.toOklab();
    const l = (x.l * aa + (y.l * ba - x.l * aa) * f) / alpha;
    const ca = (x.a * aa + (y.a * ba - x.a * aa) * f) / alpha;
    const cb = (x.b * aa + (y.b * ba - x.b * aa) * f) / alpha;
    return Color.fromOklab(.{ .l = l, .a = ca, .b = cb }, @intFromFloat(@round(alpha * 255)));
}

/// `a` to `b` by `f`, premultiplied (CSS Images 3): a stop's color
/// counts by its alpha, so a fade to transparent doesn't go gray.
fn mix(a: Color, b: Color, f: f32) Color {
    const aa: f32 = @as(f32, @floatFromInt(a.a)) / 255;
    const ba: f32 = @as(f32, @floatFromInt(b.a)) / 255;
    const alpha = aa + (ba - aa) * f;
    if (!(alpha > 0)) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const ch = struct {
        fn c(x: u8, xa: f32, y: u8, ya: f32, k: f32, al: f32) u8 {
            const px = @as(f32, @floatFromInt(x)) * xa;
            const py = @as(f32, @floatFromInt(y)) * ya;
            return @intFromFloat(@round(std.math.clamp((px + (py - px) * k) / al, 0, 255)));
        }
    }.c;
    return .{
        .r = ch(a.r, aa, b.r, ba, f, alpha),
        .g = ch(a.g, aa, b.g, ba, f, alpha),
        .b = ch(a.b, aa, b.b, ba, f, alpha),
        .a = @intFromFloat(@round(std.math.clamp(alpha * 255, 0, 255))),
    };
}

const testing = std.testing;

const red = Color.hex(0xff0000);
const blue = Color.hex(0x0000ff);

fn near(a: f32, b: f32, tol: f32) bool {
    return @abs(a - b) <= tol;
}

/// The outline of `p`, for a test.
fn outlineOf(p: Path) !Outline {
    var o: Outline = .{};
    errdefer o.deinit(testing.allocator);
    try outline(testing.allocator, p, &o);
    return o;
}

/// The box around an outline's points.
fn box(o: *const Outline) Rect {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for (o.points.items) |p| {
        x0 = @min(x0, p.x);
        y0 = @min(y0, p.y);
        x1 = @max(x1, p.x);
        y1 = @max(y1, p.y);
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

test "a rounded rect's corners fit its sides as CSS fits them" {
    var buf: [18]Segment = undefined;
    // 4 on every corner of a 10 x 4 box: the short sides hold 2 each.
    const s = roundedRect(&buf, .{ .x = 1, .y = 2, .w = 10, .h = 4 }, .all(4));
    try testing.expectEqual(10, s.len);
    try testing.expectEqual(Segment{ .move = .{ .x = 3, .y = 2 } }, s[0]);
    try testing.expectEqual(Segment{ .line = .{ .x = 9, .y = 2 } }, s[1]);
    try testing.expectEqual(Point{ .x = 11, .y = 4 }, s[2].cubic.to);
    try testing.expectEqual(Segment{ .line = .{ .x = 11, .y = 4 } }, s[3]);
    try testing.expectEqual(Point{ .x = 9, .y = 6 }, s[4].cubic.to);
    try testing.expectEqual(Point{ .x = 1, .y = 4 }, s[6].cubic.to);
    try testing.expectEqual(Point{ .x = 3, .y = 2 }, s[8].cubic.to);
    try testing.expectEqual(Segment.close, s[9]);
    // Its outline fills the box, no further.
    const b = bounds(.{ .segments = s, .paint = .{ .solid = .hex(0) } }).?;
    try testing.expect(b.x >= 0 and b.x <= 1 and b.y >= 1 and b.y <= 2 and b.x + b.w <= 12 and b.y + b.h <= 7);
    // Square corners are lines alone; uneven ones keep their own.
    const sq = roundedRect(&buf, .{ .x = 0, .y = 0, .w = 6, .h = 6 }, .{});
    try testing.expectEqual(6, sq.len);
    try testing.expectEqual(Segment{ .line = .{ .x = 6, .y = 0 } }, sq[1]);
    const tab = roundedRect(&buf, .{ .x = 0, .y = 0, .w = 20, .h = 10 }, .{ .top_left = 3, .top_right = 3 });
    try testing.expectEqual(8, tab.len);
    try testing.expectEqual(Segment{ .move = .{ .x = 3, .y = 0 } }, tab[0]);
    try testing.expectEqual(Point{ .x = 20, .y = 3 }, tab[2].cubic.to);
    try testing.expectEqual(Segment{ .line = .{ .x = 20, .y = 10 } }, tab[3]);
    // Nothing for an empty or broken box.
    try testing.expectEqual(0, roundedRect(&buf, .{ .x = 0, .y = 0, .w = 0, .h = 5 }, .all(2)).len);
    try testing.expectEqual(0, roundedRect(&buf, .{ .x = std.math.nan(f32), .y = 0, .w = 5, .h = 5 }, .all(2)).len);
}

test "a builder's rect: move, three lines, close" {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    try b.rect(.{ .x = 1, .y = 2, .w = 3, .h = 4 });
    const s = b.segments.items;
    try testing.expectEqual(5, s.len);
    try testing.expectEqual(Segment{ .move = .{ .x = 1, .y = 2 } }, s[0]);
    try testing.expectEqual(Segment{ .line = .{ .x = 4, .y = 2 } }, s[1]);
    try testing.expectEqual(Segment{ .line = .{ .x = 4, .y = 6 } }, s[2]);
    try testing.expectEqual(Segment{ .line = .{ .x = 1, .y = 6 } }, s[3]);
    try testing.expectEqual(Segment.close, s[4]);
}

test "SVG arcs: a half circle ends where asked and passes through the far side" {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    try b.moveTo(.{ .x = 0, .y = 0 });
    try b.arcTo(10, 10, 0, false, true, .{ .x = 20, .y = 0 });
    var o = try outlineOf(.{ .segments = b.segments.items, .paint = .{ .solid = red } });
    defer o.deinit(testing.allocator);
    const pts = o.points.items;
    try testing.expect(near(pts[pts.len - 1].x, 20, 1e-3) and near(pts[pts.len - 1].y, 0, 1e-3));
    // Sweep on, y down: the arc goes through (10, -10) (clockwise on screen).
    const k = box(&o);
    try testing.expect(near(k.y, -10, 0.1));
    for (pts) |p| try testing.expect(near(@sqrt((p.x - 10) * (p.x - 10) + p.y * p.y), 10, 0.3));
}

test "SVG arcs: radii too small to reach are scaled up; zero radii are a line; same ends draw nothing" {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    try b.moveTo(.{ .x = 0, .y = 0 });
    try b.arcTo(1, 1, 0, false, false, .{ .x = 20, .y = 0 }); // radius 10 needed
    try testing.expect(b.segments.items.len > 2);
    var o = try outlineOf(.{ .segments = b.segments.items, .paint = .{ .solid = red } });
    defer o.deinit(testing.allocator);
    try testing.expect(near(box(&o).h, 10, 0.1));
    b.segments.clearRetainingCapacity();
    try b.moveTo(.{ .x = 0, .y = 0 });
    try b.arcTo(0, 5, 0, false, false, .{ .x = 20, .y = 0 });
    try testing.expectEqual(Segment{ .line = .{ .x = 20, .y = 0 } }, b.segments.items[1]);
    const n = b.segments.items.len;
    try b.arcTo(5, 5, 0, false, false, .{ .x = 20, .y = 0 });
    try testing.expectEqual(n, b.segments.items.len);
}

test "a filled circle's outline stays on the circle, finer when scaled up" {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    try b.ellipse(.{ .x = 0, .y = 0 }, 1, 1);
    var small = try outlineOf(.{ .segments = b.segments.items, .paint = .{ .solid = red }, .transform = .scaling(10, 10) });
    defer small.deinit(testing.allocator);
    var big = try outlineOf(.{ .segments = b.segments.items, .paint = .{ .solid = red }, .transform = .scaling(1000, 1000) });
    defer big.deinit(testing.allocator);
    for (big.points.items) |p| try testing.expect(near(@sqrt(p.x * p.x + p.y * p.y), 1000, 0.5));
    try testing.expect(big.points.items.len > small.points.items.len);
}

test "strokes: butt, square and round caps; width in the path's space" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } };
    var butt = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2 } });
    defer butt.deinit(testing.allocator);
    try testing.expectEqual(Rect{ .x = 0, .y = -1, .w = 10, .h = 2 }, box(&butt));
    var square = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .cap = .square } });
    defer square.deinit(testing.allocator);
    try testing.expectEqual(Rect{ .x = -1, .y = -1, .w = 12, .h = 2 }, box(&square));
    var round = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .cap = .round } });
    defer round.deinit(testing.allocator);
    const k = box(&round);
    try testing.expect(near(k.x, -1, 0.01) and near(k.w, 12, 0.02));
    var scaled = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2 }, .transform = .scaling(3, 3) });
    defer scaled.deinit(testing.allocator);
    try testing.expectEqual(Rect{ .x = 0, .y = -3, .w = 30, .h = 6 }, box(&scaled));
}

test "strokes: a sharp miter past its limit is beveled" {
    // A V with a 20 degree point at (10, 0).
    const v = [_]Segment{ .{ .move = .{ .x = 0, .y = -2 } }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 0, .y = 2 } } };
    var mitered = try outlineOf(.{ .segments = &v, .paint = .{ .solid = red }, .stroke = .{ .width = 1, .miter_limit = 100 } });
    defer mitered.deinit(testing.allocator);
    var beveled = try outlineOf(.{ .segments = &v, .paint = .{ .solid = red }, .stroke = .{ .width = 1 } });
    defer beveled.deinit(testing.allocator);
    const tip = box(&mitered).x + box(&mitered).w;
    try testing.expect(tip > 12); // the miter reaches 1/sin(~11°)/2 past the point
    try testing.expect(box(&beveled).x + box(&beveled).w < 10.6);
}

test "dashes: on and off along the path, from the offset; odd lists repeat" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } };
    var o = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = &.{ 2, 2 } } });
    defer o.deinit(testing.allocator);
    try testing.expectEqual(3, o.ends.items.len); // 0-2, 4-6, 8-10
    var shifted = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = &.{ 2, 2 }, .dash_offset = 1 } });
    defer shifted.deinit(testing.allocator);
    try testing.expectEqual(3, shifted.ends.items.len); // 0-1, 3-5, 7-9
    try testing.expectEqual(0, box(&shifted).x);
    var odd = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = &.{3} } });
    defer odd.deinit(testing.allocator);
    try testing.expectEqual(2, odd.ends.items.len); // 0-3, 6-9
}

test "dashes that can't be drawn are ignored: all zero, negative, not a number" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } };
    for ([_][]const f32{ &.{ 0, 0 }, &.{ 2, -1 }, &.{ std.math.nan(f32), 1 } }) |d| {
        var o = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = d } });
        defer o.deinit(testing.allocator);
        try testing.expectEqual(1, o.ends.items.len);
    }
}

test "bounds hold the outline: fill, and a mitered stroke" {
    const v = [_]Segment{ .{ .move = .{ .x = 0, .y = -2 } }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 0, .y = 2 } } };
    const p: Path = .{ .segments = &v, .paint = .{ .solid = red }, .stroke = .{ .width = 1, .miter_limit = 100 }, .transform = .scaling(2, 3) };
    var o = try outlineOf(p);
    defer o.deinit(testing.allocator);
    const k = box(&o);
    const b = bounds(p).?;
    try testing.expect(b.x <= k.x and b.y <= k.y and b.x + b.w >= k.x + k.w and b.y + b.h >= k.y + k.h);
}

test "linear gradients: the stops at the ends, mixed between, padded, reflected, repeated" {
    const stops = [_]Stop{ .{ .offset = 0, .color = red }, .{ .offset = 1, .color = blue } };
    const lin = struct {
        fn at(spread: Spread, x: f32) Color {
            return paintAt(.{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 }, .gradient = .{ .stops = &stops, .spread = spread } } }, .identity, x, 0);
        }
    }.at;
    try testing.expectEqual(red, lin(.pad, 0));
    try testing.expectEqual(blue, lin(.pad, 10));
    try testing.expectEqual(Color{ .r = 128, .g = 0, .b = 128, .a = 255 }, lin(.pad, 5));
    try testing.expectEqual(red, lin(.pad, -5));
    try testing.expectEqual(blue, lin(.pad, 50));
    try testing.expectEqual(blue, lin(.reflect, 10));
    try testing.expectEqual(lin(.pad, 8), lin(.reflect, 12));
    try testing.expectEqual(lin(.pad, 2), lin(.repeat, 12));
}

test "#1156: conic gradients round their center from their angle, clockwise" {
    const stops = [_]Stop{ .{ .offset = 0, .color = .hex(0x000000) }, .{ .offset = 1, .color = .hex(0xffffff) } };
    const p: Paint = .{ .conic = .{ .center = .{ .x = 0, .y = 0 }, .gradient = .{ .stops = &stops } } };
    // Along +x the start; a quarter turn down (y down) a quarter of the way.
    try std.testing.expectEqual(Color.hex(0x000000), paintAt(p, .identity, 10, 0.0001));
    const quarter = paintAt(p, .identity, 0, 10);
    const half = paintAt(p, .identity, -10, 0.0001);
    try std.testing.expect(quarter.r > 0 and quarter.r < half.r);
    // From the top, as CSS: up is the start.
    const css: Paint = .{ .conic = .{ .center = .{ .x = 0, .y = 0 }, .angle = -std.math.pi / 2.0, .gradient = .{ .stops = &stops } } };
    try std.testing.expectEqual(Color.hex(0x000000), paintAt(css, .identity, 0.0001, -10));
    // Its center, and an angle that isn't a number, still a color.
    _ = paintAt(p, .identity, 0, 0);
    const bad: Paint = .{ .conic = .{ .center = .{ .x = 0, .y = 0 }, .angle = std.math.nan(f32), .gradient = .{ .stops = &stops } } };
    _ = paintAt(bad, .identity, 3, 4);
}

test "radial gradients: by distance from the center, or from a focus" {
    const stops = [_]Stop{ .{ .offset = 0, .color = red }, .{ .offset = 1, .color = blue } };
    const p: Paint = .{ .radial = .{ .center = .{ .x = 0, .y = 0 }, .radius = 10, .gradient = .{ .stops = &stops } } };
    try testing.expectEqual(red, paintAt(p, .identity, 0, 0));
    try testing.expectEqual(paintAt(p, .identity, 5, 0), paintAt(p, .identity, 0, -5));
    try testing.expectEqual(blue, paintAt(p, .identity, 0, 10));
    const f: Paint = .{ .radial = .{ .center = .{ .x = 0, .y = 0 }, .radius = 10, .focus = .{ .x = 5, .y = 0 }, .gradient = .{ .stops = &stops } } };
    try testing.expectEqual(red, paintAt(f, .identity, 5, 0));
    try testing.expectEqual(blue, paintAt(f, .identity, -10, 0));
}

test "gradients follow the path's transform: given in its space, read at pixels" {
    const stops = [_]Stop{ .{ .offset = 0, .color = red }, .{ .offset = 1, .color = blue } };
    const p: Paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 }, .gradient = .{ .stops = &stops } } };
    const t: Transform = .scaling(2, 2);
    try testing.expectEqual(blue, paintAt(p, t.inverse().?, 20, 0));
    try testing.expectEqual(paintAt(p, .identity, 5, 0), paintAt(p, t.inverse().?, 10, 0));
}

test "transforms: then, inverse; a flat one has none" {
    const t = Transform.translation(5, 0).then(.scaling(2, 2)).then(.rotation(std.math.pi / 2.0));
    const p = t.apply(.{ .x = 1, .y = 0 }); // (6, 0), (12, 0), then (0, 12)
    try testing.expect(near(p.x, 0, 1e-4) and near(p.y, 12, 1e-4));
    const back = t.inverse().?.apply(p);
    try testing.expect(near(back.x, 1, 1e-4) and near(back.y, 0, 1e-4));
    try testing.expectEqual(null, Transform.scaling(0, 1).inverse());
}

test "malformed paths: points not a number, widths below zero, no stops: nothing, never a panic" {
    const nan = std.math.nan(f32);
    const bad = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = nan, .y = 1 } }, .{ .line = .{ .x = 4, .y = 4 } } };
    try testing.expectEqual(null, bounds(.{ .segments = &bad, .paint = .{ .solid = red } }));
    var o = try outlineOf(.{ .segments = &bad, .paint = .{ .solid = red } });
    defer o.deinit(testing.allocator);
    try testing.expectEqual(0, o.points.items.len);
    const ok = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 4, .y = 4 } } };
    for ([_]f32{ -1, 0, nan, std.math.inf(f32) }) |w| {
        try testing.expectEqual(null, bounds(.{ .segments = &ok, .paint = .{ .solid = red }, .stroke = .{ .width = w } }));
    }
    // Segments before any move start at the origin; lone closes do nothing.
    const loose = [_]Segment{ .close, .{ .line = .{ .x = 4, .y = 0 } }, .{ .line = .{ .x = 4, .y = 4 } }, .close, .close };
    var l = try outlineOf(.{ .segments = &loose, .paint = .{ .solid = red } });
    defer l.deinit(testing.allocator);
    try testing.expectEqual(1, l.ends.items.len);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0, .a = 0 }, paintAt(.{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 1, .y = 0 }, .gradient = .{ .stops = &.{} } } }, .identity, 0, 0));
}

test "paths too complex to draw are an error, not a hang: curves scaled past any screen, dashes too fine" {
    const curve = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .cubic = .{ .c1 = .{ .x = 0, .y = 1 }, .c2 = .{ .x = 1, .y = 1 }, .to = .{ .x = 1, .y = 0 } } } };
    var o: Outline = .{};
    defer o.deinit(testing.allocator);
    var many: [4096]Segment = undefined;
    for (&many, 0..) |*s, k| s.* = if (k == 0) .{ .move = .{ .x = 0, .y = 0 } } else curve[1];
    try testing.expectError(error.TooComplex, outline(testing.allocator, .{ .segments = &many, .paint = .{ .solid = red }, .transform = .scaling(1e7, 1e7) }, &o));
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 1e9, .y = 0 } } };
    try testing.expectError(error.TooComplex, outline(testing.allocator, .{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .dashes = &.{ 1e-3, 1e-3 } } }, &o));
}

test "random paths never panic (fuzz)" {
    var prng = std.Random.DefaultPrng.init(0x237);
    const rnd = prng.random();
    var segs: [24]Segment = undefined;
    const specials = [_]f32{ 0, -0.0, 1e30, -1e30, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 1e-30 };
    for (0..2000) |_| {
        const pt = struct {
            fn f(r: std.Random, sp: []const f32) Point {
                const v = struct {
                    fn g(rr: std.Random, s: []const f32) f32 {
                        return if (rr.uintLessThan(u8, 10) == 0) s[rr.uintLessThan(usize, s.len)] else rr.float(f32) * 200 - 100;
                    }
                }.g;
                return .{ .x = v(r, sp), .y = v(r, sp) };
            }
        }.f;
        const n = rnd.uintLessThan(usize, segs.len);
        for (segs[0..n]) |*s| s.* = switch (rnd.uintLessThan(u8, 5)) {
            0 => .{ .move = pt(rnd, &specials) },
            1 => .{ .line = pt(rnd, &specials) },
            2 => .{ .quad = .{ .c = pt(rnd, &specials), .to = pt(rnd, &specials) } },
            3 => .{ .cubic = .{ .c1 = pt(rnd, &specials), .c2 = pt(rnd, &specials), .to = pt(rnd, &specials) } },
            else => .close,
        };
        const dashes = [_]f32{ rnd.float(f32) * 5, rnd.float(f32) * 5 };
        const stroke: ?Stroke = switch (rnd.uintLessThan(u8, 3)) {
            0 => null,
            1 => .{ .width = rnd.float(f32) * 10, .join = rnd.enumValue(Join), .cap = rnd.enumValue(Cap), .miter_limit = rnd.float(f32) * 10 },
            else => .{ .width = rnd.float(f32) * 10, .join = rnd.enumValue(Join), .cap = rnd.enumValue(Cap), .dashes = &dashes, .dash_offset = rnd.float(f32) * 20 - 10 },
        };
        const p: Path = .{ .segments = segs[0..n], .paint = .{ .solid = red }, .rule = rnd.enumValue(FillRule), .stroke = stroke, .transform = .{ .a = rnd.float(f32) * 4 - 2, .b = rnd.float(f32), .c = rnd.float(f32), .d = rnd.float(f32) * 4 - 2, .e = 5, .f = 5 } };
        _ = bounds(p);
        _ = hash(p);
        var o: Outline = .{};
        defer o.deinit(testing.allocator);
        outline(testing.allocator, p, &o) catch |e| switch (e) {
            error.TooComplex => continue,
            error.OutOfMemory => return e,
        };
        for (o.points.items) |q| try testing.expect(std.math.isFinite(q.x) and std.math.isFinite(q.y));
    }
}

const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

test "dashes starting with a zero length draw a dot at the start (a dotted line)" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } };
    var o = try outlineOf(.{ .segments = &line, .paint = .{ .solid = white }, .stroke = .{ .width = 2, .cap = .round, .dashes = &.{ 0, 4 } } });
    defer o.deinit(testing.allocator);
    try testing.expectEqual(3, o.ends.items.len); // dots at 0, 4 and 8
    try testing.expect(near(box(&o).x, -1, 0.05));
}

test "a miter limit that isn't finite bevels: the outline stays within bounds" {
    const v = [_]Segment{ .{ .move = .{ .x = 0, .y = -0.1 } }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 0, .y = 0.1 } } };
    const p: Path = .{ .segments = &v, .paint = .{ .solid = white }, .stroke = .{ .width = 2, .miter_limit = std.math.inf(f32) } };
    var o = try outlineOf(p);
    defer o.deinit(testing.allocator);
    const b = bounds(p).?;
    const ob = box(&o);
    try testing.expect(ob.x >= b.x and ob.x + ob.w <= b.x + b.w and ob.y >= b.y and ob.y + ob.h <= b.y + b.h);
}

test "gradient stops mix premultiplied: a fade to transparent keeps its color" {
    const stops = [_]Stop{ .{ .offset = 0, .color = white }, .{ .offset = 1, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } };
    const paint: Paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 }, .gradient = .{ .stops = &stops } } };
    const c = paintAt(paint, .identity, 5, 0);
    try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255, .a = 128 }, c);
    const end_c = paintAt(paint, .identity, 10, 0);
    try testing.expectEqual(0, end_c.a);
}

test "a piece too short to have a direction is skipped, not the whole stroke" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 1e-30, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } };
    var o = try outlineOf(.{ .segments = &line, .paint = .{ .solid = white }, .stroke = .{ .width = 2 } });
    defer o.deinit(testing.allocator);
    try testing.expect(o.points.items.len > 0);
}

test "review of #369: long dash lists are dashes, not a solid line" {
    const line = [_]Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 20, .y = 0 } } };
    const even: [34]f32 = @splat(2);
    var o = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = &even } });
    defer o.deinit(testing.allocator);
    try testing.expectEqual(5, o.ends.items.len); // 0-2, 4-6, 8-10, 12-14, 16-18
    const odd: [33]f32 = @splat(2);
    var p = try outlineOf(.{ .segments = &line, .paint = .{ .solid = red }, .stroke = .{ .width = 2, .dashes = &odd } });
    defer p.deinit(testing.allocator);
    try testing.expectEqual(5, p.ends.items.len);
}

test "review of #369: a stroke's polygons all turn the same way far from the origin" {
    for ([_]f32{ 4096, 30000, 1e6 }) |at| for (0..4) |dirs| {
        const h: [2]f32 = if (dirs & 1 == 0) .{ at, at + 1 } else .{ at + 1, at };
        const v: [2]f32 = if (dirs & 2 == 0) .{ at, at + 1 } else .{ at + 1, at };
        const cross = [_]Segment{
            .{ .move = .{ .x = h[0], .y = at + 0.5 } }, .{ .line = .{ .x = h[1], .y = at + 0.5 } },
            .{ .move = .{ .x = at + 0.5, .y = v[0] } }, .{ .line = .{ .x = at + 0.5, .y = v[1] } },
        };
        var o = try outlineOf(.{ .segments = &cross, .paint = .{ .solid = red }, .stroke = .{ .width = 1 } });
        defer o.deinit(testing.allocator);
        var from: usize = 0;
        var sign: f64 = 0;
        for (o.ends.items) |e| {
            const poly = o.points.items[from..e];
            from = e;
            var area: f64 = 0; // exact enough in f64, relative to the first point
            for (poly, 0..) |q, i| {
                const r = poly[(i + 1) % poly.len];
                const qx = @as(f64, q.x) - poly[0].x;
                const qy = @as(f64, q.y) - poly[0].y;
                area += qx * (@as(f64, r.y) - poly[0].y) - (@as(f64, r.x) - poly[0].x) * qy;
            }
            if (area == 0) continue;
            if (sign == 0) sign = std.math.sign(area);
            try testing.expectEqual(sign, std.math.sign(area));
        }
    };
}

test "review of #369: bounds hold the near edge when the far one is huge" {
    const tri = [_]Segment{ .{ .move = .{ .x = -1e9, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } }, .{ .line = .{ .x = 10, .y = 10 } }, .close };
    const b = bounds(.{ .segments = &tri, .paint = .{ .solid = red } }).?;
    try testing.expect(b.x + b.w >= 10);
    try testing.expect(b.y + b.h >= 10);
}

test "review of #369: a radial focus inside the circle stays where it is" {
    const stops = [_]Stop{ .{ .offset = 0, .color = red }, .{ .offset = 1, .color = blue } };
    const f: Paint = .{ .radial = .{ .center = .{ .x = 0, .y = 0 }, .radius = 100, .focus = .{ .x = 99.5, .y = 0 }, .gradient = .{ .stops = &stops } } };
    try testing.expectEqual(red, paintAt(f, .identity, 99.5, 0));
}

test "review of #369: transforms with huge or tiny scales still have inverses" {
    const big = Transform.scaling(1e20, 1e20).inverse().?;
    const p = big.apply(.{ .x = 4e20, .y = 8e20 });
    try testing.expect(near(p.x, 4, 1e-4) and near(p.y, 8, 1e-4));
    const tiny = Transform.scaling(1e-16, 1e-16).inverse().?;
    const q = tiny.apply(.{ .x = 3e-16, .y = 0 });
    try testing.expect(near(q.x, 3, 1e-4));
}

test "at a hard stop the latter stop's color: SVG's overlap rule, COLR's too" {
    const blue_c: Color = .{ .r = 0, .g = 0, .b = 255 };
    const g: Gradient = .{ .stops = @constCast(&[_]Stop{ .{ .offset = 0, .color = red }, .{ .offset = 0.5, .color = red }, .{ .offset = 0.5, .color = blue_c }, .{ .offset = 1, .color = blue_c } }) };
    try testing.expectEqual(blue_c, stopsAt(g, 0.5));
    try testing.expectEqual(red, stopsAt(g, 0.49));
    try testing.expectEqual(blue_c, stopsAt(g, 0.51));
}

test "#1021: ellipseIn: the ellipse touching each side of its rect at its middle, none for an empty rect" {
    var buf: [6]Segment = undefined;
    const segs = ellipseIn(&buf, .{ .x = 10, .y = 20, .w = 80, .h = 40 });
    try std.testing.expectEqual(6, segs.len);
    try std.testing.expectEqual(Point{ .x = 90, .y = 40 }, segs[0].move);
    try std.testing.expectEqual(Point{ .x = 50, .y = 60 }, segs[1].cubic.to);
    try std.testing.expectEqual(Point{ .x = 10, .y = 40 }, segs[2].cubic.to);
    try std.testing.expectEqual(Point{ .x = 50, .y = 20 }, segs[3].cubic.to);
    try std.testing.expectEqual(Point{ .x = 90, .y = 40 }, segs[4].cubic.to);
    try std.testing.expect(segs[5] == .close);
    try std.testing.expectEqual(0, ellipseIn(&buf, .{ .x = 0, .y = 0, .w = 0, .h = 10 }).len);
    try std.testing.expectEqual(0, ellipseIn(&buf, .{ .x = std.math.nan(f32), .y = 0, .w = 5, .h = 10 }).len);
}

test "#1150: a gradient mixed in OKLab keeps its chroma through the middle; its space in the hash" {
    const stops = [_]Stop{ .{ .offset = 0, .color = Color.hex(0x0000ff) }, .{ .offset = 1, .color = Color.hex(0xffff00) } };
    var p: Paint = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 }, .gradient = .{ .stops = &stops } } };
    const grey = paintAt(p, .identity, 5, 0).toOklch();
    p.linear.gradient.space = .oklab;
    const ok = paintAt(p, .identity, 5, 0).toOklch();
    try testing.expect(ok.c > grey.c);
    try testing.expectEqual(Color.hex(0x0000ff), paintAt(p, .identity, 0, 0));
    const seg = [_]Segment{.{ .move = .{ .x = 0, .y = 0 } }};
    var a: Path = .{ .segments = &seg, .paint = p };
    const h1 = hash(a);
    a.paint.linear.gradient.space = .srgb;
    try testing.expect(hash(a) != h1);
}
