// SPDX-License-Identifier: MIT

//! COLRv1 color glyphs: a glyph drawn by a graph of paints (`COLR`
//! version 1), as Noto Color Emoji's COLRv1 build and icon fonts do.
//!
//! A base glyph (BaseGlyphList) names its root paint. Paints nest: a
//! glyph's outline clips what it holds (PaintGlyph), transforms move it
//! (translate, scale, rotate, skew, a matrix, about a center or not),
//! layers stack (PaintColrLayers, from the LayerList), a composite puts
//! one paint over another, another color glyph is reused whole
//! (PaintColrGlyph), and fills paint: a palette color, or a gradient
//! along a color line (linear, radial, sweep).
//!
//! `draw` turns that into draw-list commands, in pixels through a
//! transform the caller gives: a fill is a path of the outline that
//! clips it, in the fill's paint (gradient points mapped into the
//! outline's space); an outline inside another clips through a group
//! (`push_group` with the outer outline as its clip). The glyph cache
//! renders those into the glyph's image (`GlyphCache.colorGlyph`).
//!
//! Fonts are untrusted input: every offset is checked, and the graph
//! may loop (a glyph reused inside itself, layers naming their own list)
//! or fan out: `max_depth` nesting and `max_paints` paints visited a
//! glyph bound the work, past them `InvalidFont`.
//!
//! ponytail: composite modes other than source-over put the source
//! over the backdrop (clear, source and destination alone, destination
//! over are kept; the renderer blends only source-over); a sweep
//! gradient fills with its middle stop's color (the renderer has no
//! conic gradients); a radial gradient's start circle is taken as
//! concentric with its end one (exact when they share a center, else
//! approximated); color stops outside 0..1 are spread over the line for
//! linear gradients, clamped for radial ones; variable COLR (the Var
//! paints' deltas) is drawn at the default; a glyph without a clip box
//! has the font's box (damage areas).
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/colr

const std = @import("std");
const Font = @import("Font.zig");
const color = @import("color.zig");
const path = @import("../render/path.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;

/// Deepest a paint graph may nest.
pub const max_depth = 64;
/// Most paints drawn for one glyph, reused ones each time.
pub const max_paints = 4096;
/// The most outline segments one glyph may paint, uses of a shared
/// outline counted each time.
pub const max_segments = 1 << 20;
/// Most stops a color line may have.
pub const max_stops = 256;

pub const Error = error{ InvalidFont, OutOfMemory };

/// Where `glyph`'s root paint is in `colr` (version 1's BaseGlyphList),
/// or null when it has none.
pub fn rootOf(colr: []const u8, glyph: u16) ?usize {
    if ((be(u16, colr, 0) orelse return null) < 1) return null;
    const list = be(u32, colr, 14) orelse return null;
    if (list == 0) return null;
    const count = be(u32, colr, list) orelse return null;
    var lo: usize = 0;
    var hi: usize = count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = @as(usize, list) + 4 + 6 * mid;
        const g = be(u16, colr, r) orelse return null;
        if (g < glyph) {
            lo = mid + 1;
        } else if (g > glyph) {
            hi = mid;
        } else {
            const off = be(u32, colr, r + 2) orelse return null;
            const at = @as(u64, list) + off;
            return if (at < colr.len) @intCast(at) else null;
        }
    }
    return null;
}

/// `glyph`'s clip box (ClipList), in font units, or null.
pub fn clipBox(colr: []const u8, glyph: u16) ?Font.Box {
    const list = be(u32, colr, 22) orelse return null;
    if (list == 0) return null;
    const count = be(u32, colr, @as(usize, list) + 1) orelse return null;
    for (0..@min(count, max_paints)) |k| {
        const r = @as(usize, list) + 5 + 7 * k;
        const first = be(u16, colr, r) orelse return null;
        const last = be(u16, colr, r + 2) orelse return null;
        if (glyph < first or glyph > last) continue;
        const box = @as(usize, list) + (read24(colr, r + 4) orelse return null);
        const format = be(u8, colr, box) orelse return null;
        if (format != 1 and format != 2) return null;
        return .{
            .x_min = be(i16, colr, box + 1) orelse return null,
            .y_min = be(i16, colr, box + 3) orelse return null,
            .x_max = be(i16, colr, box + 5) orelse return null,
            .y_max = be(i16, colr, box + 7) orelse return null,
        };
    }
    return null;
}

/// Adds `glyph`'s paints to `list`, font units mapped to pixels by
/// `to_px`, `fg` for the text's color; false when it isn't a COLRv1
/// glyph. Paths, stops and clips are allocated with `a` (an arena: they
/// live as long as the list).
pub fn draw(a: std.mem.Allocator, f: *const Font, glyph: u16, to_px: path.Transform, fg: Color, list: *DrawList) Error!bool {
    const colr = f.tables.colr orelse return false;
    const root = rootOf(colr, glyph) orelse return false;
    var c: Ctx = .{ .a = a, .f = f, .colr = colr, .fg = fg, .list = list };
    var clip: ?Clip = null;
    if (clipBox(colr, glyph)) |b| clip = .{ .segs = try rect(a, b), .t = to_px };
    try c.paint(root, to_px, clip, 0);
    return true;
}

/// An outline that clips: its segments in font units and the transform
/// to pixels it was drawn with.
const Clip = struct { segs: []const path.Segment, t: path.Transform };

const Ctx = struct {
    a: std.mem.Allocator,
    f: *const Font,
    colr: []const u8,
    fg: Color,
    list: *DrawList,
    visits: u32 = 0,
    /// Outlines read so far, each once (a graph may paint one glyph in
    /// every layer), and the segments painted in all: past
    /// `max_segments` the glyph is refused.
    outlines: [32]struct { glyph: u16, segs: []const path.Segment } = undefined,
    kept: usize = 0,
    segments: u64 = 0,

    fn paint(c: *Ctx, at: usize, t: path.Transform, clip: ?Clip, depth: u32) Error!void {
        c.visits += 1;
        if (c.visits > max_paints or depth > max_depth) return error.InvalidFont;
        const d = c.colr;
        const format = be(u8, d, at) orelse return error.InvalidFont;
        switch (format) {
            1 => { // PaintColrLayers
                const n = be(u8, d, at + 1) orelse return error.InvalidFont;
                const first = be(u32, d, at + 2) orelse return error.InvalidFont;
                const ll = be(u32, d, 18) orelse return error.InvalidFont;
                if (ll == 0) return error.InvalidFont;
                const count = be(u32, d, ll) orelse return error.InvalidFont;
                if (@as(u64, first) + n > count) return error.InvalidFont;
                for (0..n) |i| {
                    const off = be(u32, d, @as(usize, ll) + 4 + 4 * (@as(usize, first) + i)) orelse return error.InvalidFont;
                    try c.paint(try c.offset(ll, off), t, clip, depth + 1);
                }
            },
            2, 3 => { // PaintSolid
                const col = c.colorOf(be(u16, d, at + 1) orelse return error.InvalidFont, try f2dot14(d, at + 3));
                try c.fill(.{ .solid = col }, t, clip);
            },
            4, 5 => { // PaintLinearGradient
                const line = try c.colorLine(try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont), format == 5);
                var p: [6]f32 = undefined;
                for (&p, 0..) |*v, i| v.* = @floatFromInt(be(i16, d, at + 4 + 2 * i) orelse return error.InvalidFont);
                try c.linear(line, p, t, clip);
            },
            6, 7 => { // PaintRadialGradient
                const line = try c.colorLine(try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont), format == 7);
                const x0: f32 = @floatFromInt(be(i16, d, at + 4) orelse return error.InvalidFont);
                const y0: f32 = @floatFromInt(be(i16, d, at + 6) orelse return error.InvalidFont);
                const r0: f32 = @floatFromInt(be(u16, d, at + 8) orelse return error.InvalidFont);
                const x1: f32 = @floatFromInt(be(i16, d, at + 10) orelse return error.InvalidFont);
                const y1: f32 = @floatFromInt(be(i16, d, at + 12) orelse return error.InvalidFont);
                const r1: f32 = @floatFromInt(be(u16, d, at + 14) orelse return error.InvalidFont);
                try c.radial(line, .{ x0, y0, r0 }, .{ x1, y1, r1 }, t, clip);
            },
            8, 9 => { // PaintSweepGradient: its middle stop's color
                const line = try c.colorLine(try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont), format == 9);
                if (line.stops.len == 0) return;
                try c.fill(.{ .solid = line.stops[line.stops.len / 2].color }, t, clip);
            },
            10 => { // PaintGlyph: the outline clips what it holds
                const child = try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont);
                const g = be(u16, d, at + 4) orelse return error.InvalidFont;
                const segs = try c.outline(g);
                if (segs.len == 0) return;
                const inner: Clip = .{ .segs = segs, .t = t };
                if (clip) |outer| {
                    const p: path.Path = .{ .segments = outer.segs, .paint = .{ .solid = .{ .r = 0, .g = 0, .b = 0 } }, .transform = outer.t };
                    try c.charge(outer.segs.len);
                    const box = path.bounds(p) orelse return;
                    try c.list.add(c.a, .{ .push_group = .{ .bounds = grown(box), .clip = p } });
                    try c.paint(child, t, inner, depth + 1);
                    try c.list.add(c.a, .pop_group);
                } else try c.paint(child, t, inner, depth + 1);
            },
            11 => { // PaintColrGlyph
                const g = be(u16, d, at + 1) orelse return error.InvalidFont;
                const root = rootOf(d, g) orelse return;
                try c.paint(root, t, clip, depth + 1);
            },
            12...31 => try c.transformed(at, format, t, clip, depth),
            32 => { // PaintComposite
                const source = try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont);
                const mode = be(u8, d, at + 4) orelse return error.InvalidFont;
                const backdrop = try c.offset(at, read24(d, at + 5) orelse return error.InvalidFont);
                switch (mode) {
                    0 => {}, // clear
                    1 => try c.paint(source, t, clip, depth + 1),
                    2 => try c.paint(backdrop, t, clip, depth + 1),
                    4 => { // destination over: the backdrop on top
                        try c.paint(source, t, clip, depth + 1);
                        try c.paint(backdrop, t, clip, depth + 1);
                    },
                    else => {
                        try c.paint(backdrop, t, clip, depth + 1);
                        try c.paint(source, t, clip, depth + 1);
                    },
                }
            },
            else => {}, // a paint of a later version: nothing, as the spec asks
        }
    }

    /// The transform paints (12 to 31, each with its Var twin).
    fn transformed(c: *Ctx, at: usize, format: u8, t: path.Transform, clip: ?Clip, depth: u32) Error!void {
        const d = c.colr;
        const child = try c.offset(at, read24(d, at + 1) orelse return error.InvalidFont);
        const kind = format - (format % 2); // the Var twin reads the same
        const v = struct {
            fn word(b: []const u8, off: usize) Error!f32 {
                return @floatFromInt(be(i16, b, off) orelse return error.InvalidFont);
            }
        }.word;
        const m: path.Transform = switch (kind) {
            12 => blk: {
                const aff = try c.offset(at, read24(d, at + 4) orelse return error.InvalidFont);
                var x: [6]f32 = undefined;
                for (&x, 0..) |*o, i| o.* = @as(f32, @floatFromInt(be(i32, d, aff + 4 * i) orelse return error.InvalidFont)) / 65536;
                break :blk .{ .a = x[0], .b = x[1], .c = x[2], .d = x[3], .e = x[4], .f = x[5] };
            },
            14 => .translation(try v(d, at + 4), try v(d, at + 6)),
            16 => .scaling(try f2dot14(d, at + 4), try f2dot14(d, at + 6)),
            18 => around(.scaling(try f2dot14(d, at + 4), try f2dot14(d, at + 6)), try v(d, at + 8), try v(d, at + 10)),
            20 => .scaling(try f2dot14(d, at + 4), try f2dot14(d, at + 4)),
            22 => around(.scaling(try f2dot14(d, at + 4), try f2dot14(d, at + 4)), try v(d, at + 6), try v(d, at + 8)),
            24 => .rotation(try f2dot14(d, at + 4) * std.math.pi),
            26 => around(.rotation(try f2dot14(d, at + 4) * std.math.pi), try v(d, at + 6), try v(d, at + 8)),
            28 => skew(try f2dot14(d, at + 4), try f2dot14(d, at + 6)),
            30 => around(skew(try f2dot14(d, at + 4), try f2dot14(d, at + 6)), try v(d, at + 8), try v(d, at + 10)),
            else => unreachable,
        };
        try c.paint(child, m.then(t), clip, depth + 1);
    }

    /// Fills the clip's outline with `p` (in paint space, which `t` maps
    /// to pixels). Nothing without a clip: a fill is unbounded.
    fn fill(c: *Ctx, p: path.Paint, t: path.Transform, clip: ?Clip) Error!void {
        const cl = clip orelse return;
        try c.charge(cl.segs.len);
        var fill_paint = p;
        // Gradient points: paint space, through pixels, into the outline's.
        const into = t.then(cl.t.inverse() orelse return);
        switch (fill_paint) {
            .solid => {},
            .linear => |*g| g.gradient.transform = into,
            .radial => |*g| g.gradient.transform = into,
            .conic => |*g| g.gradient.transform = into,
        }
        try c.list.add(c.a, .{ .path = .{ .segments = cl.segs, .paint = fill_paint, .transform = cl.t } });
    }

    /// `n` more segments painted, within `max_segments`.
    fn charge(c: *Ctx, n: usize) Error!void {
        c.segments += n;
        if (c.segments > max_segments) return error.InvalidFont;
    }

    fn linear(c: *Ctx, line: Line, p: [6]f32, t: path.Transform, clip: ?Clip) Error!void {
        if (line.stops.len == 0) return;
        // p0, p1 and p2 on one line (p1 or p2 on p0 too): no gradient,
        // nothing painted, as COLR says.
        if ((p[2] - p[0]) * (p[5] - p[1]) - (p[3] - p[1]) * (p[4] - p[0]) == 0) return;
        if (line.stops.len == 1) return c.fill(.{ .solid = line.stops[0].color }, t, clip);
        // The gradient runs from p0 toward p1, along the normal of p0p2.
        var p1: path.Point = .{ .x = p[2], .y = p[3] };
        const nx = -(p[5] - p[1]);
        const ny = p[4] - p[0];
        const nn = nx * nx + ny * ny;
        if (nn > 0) {
            const k = ((p[2] - p[0]) * nx + (p[3] - p[1]) * ny) / nn;
            p1 = .{ .x = p[0] + k * nx, .y = p[1] + k * ny };
        }
        var from: path.Point = .{ .x = p[0], .y = p[1] };
        if (from.x == p1.x and from.y == p1.y) return;
        // Stops past 0..1: the line stretched to hold them.
        const lo = line.stops[0].offset;
        const hi = line.stops[line.stops.len - 1].offset;
        if (hi > lo and (lo < 0 or hi > 1)) {
            const dx = p1.x - from.x;
            const dy = p1.y - from.y;
            const new_from: path.Point = .{ .x = from.x + lo * dx, .y = from.y + lo * dy };
            p1 = .{ .x = from.x + hi * dx, .y = from.y + hi * dy };
            from = new_from;
            for (line.stops) |*s| s.offset = (s.offset - lo) / (hi - lo);
        }
        try c.fill(.{ .linear = .{ .from = from, .to = p1, .gradient = .{ .stops = line.stops, .spread = line.spread } } }, t, clip);
    }

    fn radial(c: *Ctx, line: Line, c0_in: [3]f32, c1_in: [3]f32, t: path.Transform, clip: ?Clip) Error!void {
        if (line.stops.len == 0) return;
        // Identical circles (two radii of 0 among them): nothing painted.
        if (std.meta.eql(c0_in, c1_in) or (c0_in[2] == 0 and c1_in[2] == 0)) return;
        if (line.stops.len == 1) return c.fill(.{ .solid = line.stops[0].color }, t, clip);
        var c0 = c0_in;
        var c1 = c1_in;
        // Colors running inward: the circles swapped, the line turned round.
        if (c1[2] < c0[2]) {
            std.mem.swap([3]f32, &c0, &c1);
            for (line.stops) |*s| s.offset = 1 - s.offset;
            std.mem.reverse(path.Stop, line.stops);
        }
        if (c1[2] <= 0) return;
        // Offsets measured from the start circle, as the renderer measures
        // them from the center.
        const k = c0[2] / c1[2];
        for (line.stops) |*s| s.offset = std.math.clamp(k + s.offset * (1 - k), 0, 1);
        const focus: ?path.Point = if (c0[0] != c1[0] or c0[1] != c1[1]) .{ .x = c0[0], .y = c0[1] } else null;
        try c.fill(.{ .radial = .{ .center = .{ .x = c1[0], .y = c1[1] }, .radius = c1[2], .focus = focus, .gradient = .{ .stops = line.stops, .spread = line.spread } } }, t, clip);
    }

    const Line = struct { stops: []path.Stop, spread: path.Spread };

    /// A color line's stops, sorted by offset, in the arena.
    fn colorLine(c: *Ctx, at: usize, variable: bool) Error!Line {
        const d = c.colr;
        const extend = be(u8, d, at) orelse return error.InvalidFont;
        const n = be(u16, d, at + 1) orelse return error.InvalidFont;
        if (n > max_stops) return error.InvalidFont;
        const size: usize = if (variable) 10 else 6;
        const stops = try c.a.alloc(path.Stop, n);
        for (stops, 0..) |*s, i| {
            const r = at + 3 + size * i;
            s.* = .{ .offset = try f2dot14(d, r), .color = c.colorOf(be(u16, d, r + 2) orelse return error.InvalidFont, try f2dot14(d, r + 4)) };
        }
        std.sort.insertion(path.Stop, stops, {}, struct {
            fn lt(_: void, x: path.Stop, y: path.Stop) bool {
                return x.offset < y.offset;
            }
        }.lt);
        return .{ .stops = stops, .spread = switch (extend) {
            1 => .repeat,
            2 => .reflect,
            else => .pad,
        } };
    }

    fn colorOf(c: *Ctx, palette: u16, alpha: f32) Color {
        var col = color.paletteColor(c.f.tables.cpal, palette) orelse c.fg;
        col.a = @intFromFloat(@round(@as(f32, @floatFromInt(col.a)) * std.math.clamp(alpha, 0, 1)));
        return col;
    }

    /// Glyph `g`'s outline as path segments, in font units: read once.
    fn outline(c: *Ctx, g: u16) Error![]const path.Segment {
        const segs = for (c.outlines[0..c.kept]) |o| {
            if (o.glyph == g) break o.segs;
        } else try c.read(g);
        c.segments += segs.len;
        if (c.segments > max_segments) return error.InvalidFont;
        return segs;
    }

    fn read(c: *Ctx, g: u16) Error![]const path.Segment {
        var sink: Sink = .{ .a = c.a, .room = max_segments - @min(c.segments, max_segments) };
        c.f.outline(c.a, g, &sink) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidFont,
        };
        if (sink.failed) return error.OutOfMemory;
        if (sink.over) return error.InvalidFont;
        if (c.kept < c.outlines.len) {
            c.outlines[c.kept] = .{ .glyph = g, .segs = sink.segs.items };
            c.kept += 1;
        }
        return sink.segs.items;
    }

    fn offset(c: *Ctx, base: usize, off: u32) Error!usize {
        const at = @as(u64, base) + off;
        if (at >= c.colr.len) return error.InvalidFont;
        return @intCast(at);
    }
};

/// Collects an outline's segments (`Font.outline`'s sink).
const Sink = struct {
    a: std.mem.Allocator,
    segs: std.ArrayList(path.Segment) = .empty,
    failed: bool = false,
    /// Segments it may still add (the glyph's budget left), and whether
    /// the outline went past them.
    room: u64 = max_segments,
    over: bool = false,

    fn add(s: *Sink, seg: path.Segment) void {
        if (s.segs.items.len >= s.room) {
            s.over = true;
            return;
        }
        s.segs.append(s.a, seg) catch {
            s.failed = true;
        };
    }
    pub fn moveTo(s: *Sink, p: Font.Point) void {
        s.add(.{ .move = .{ .x = p.x, .y = p.y } });
    }
    pub fn lineTo(s: *Sink, p: Font.Point) void {
        s.add(.{ .line = .{ .x = p.x, .y = p.y } });
    }
    pub fn quadTo(s: *Sink, ctrl: Font.Point, p: Font.Point) void {
        s.add(.{ .quad = .{ .c = .{ .x = ctrl.x, .y = ctrl.y }, .to = .{ .x = p.x, .y = p.y } } });
    }
    pub fn close(s: *Sink) void {
        s.add(.close);
    }
    /// Past its budget: `Font.outline` stops a composite here.
    pub fn full(s: *const Sink) bool {
        return s.over;
    }
};

/// `m` about (`cx`, `cy`) instead of the origin.
fn around(m: path.Transform, cx: f32, cy: f32) path.Transform {
    return path.Transform.translation(-cx, -cy).then(m).then(.translation(cx, cy));
}

/// A skew by half turns (`x` along x, `y` along y), as fontTools reads
/// COLRv1's: x' = x + tan(-x)·y, y' = tan(y)·x + y.
fn skew(x: f32, y: f32) path.Transform {
    return .{ .b = @tan(y * std.math.pi), .c = @tan(-x * std.math.pi) };
}

/// A rectangle's outline, for a clip box.
fn rect(a: std.mem.Allocator, b: Font.Box) Error![]const path.Segment {
    const x0: f32 = @floatFromInt(b.x_min);
    const y0: f32 = @floatFromInt(b.y_min);
    const x1: f32 = @floatFromInt(b.x_max);
    const y1: f32 = @floatFromInt(b.y_max);
    return a.dupe(path.Segment, &.{ .{ .move = .{ .x = x0, .y = y0 } }, .{ .line = .{ .x = x1, .y = y0 } }, .{ .line = .{ .x = x1, .y = y1 } }, .{ .line = .{ .x = x0, .y = y1 } }, .close });
}

/// A box a pixel larger each way (a group's room for its edges).
fn grown(r: DrawList.Rect) DrawList.Rect {
    return .{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 };
}

fn f2dot14(d: []const u8, off: usize) Error!f32 {
    return @as(f32, @floatFromInt(be(i16, d, off) orelse return error.InvalidFont)) / 16384;
}

fn read24(d: []const u8, off: usize) ?u32 {
    if (off > d.len or d.len - off < 3) return null;
    return @as(u32, d[off]) << 16 | @as(u32, d[off + 1]) << 8 | d[off + 2];
}

fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;
const test_font = @import("test_font.zig");

/// Test helper: `paint` as glyph 5's root in a test font with palette 0
/// red, 1 blue; its commands drawn at 1 px a unit (y up), in `arena`.
fn drawOne(arena: std.mem.Allocator, paint: test_font.Paint, layers: []const test_font.Paint) !DrawList {
    const gpa = testing.allocator;
    const table = try test_font.colrV1Table(gpa, &.{.{ .glyph = 5, .paint = paint }}, layers);
    defer gpa.free(table);
    const cpal = try test_font.cpalTable(gpa, 2, &.{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 255 } });
    defer gpa.free(cpal);
    var t: test_font.TestFont = .{ .extra = &.{ .{ .tag = "COLR", .data = table }, .{ .tag = "CPAL", .data = cpal } } };
    defer t.deinit();
    const data = try arena.dupe(u8, try t.build(true));
    const f = try arena.create(Font);
    f.* = try Font.parse(data);
    var list: DrawList = .{};
    try testing.expect(try draw(arena, f, 5, .identity, .{ .r = 0, .g = 0, .b = 0 }, &list));
    return list;
}

test "transforms compose child first: a translate under a rotate turns the moved square" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const red: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    const square: test_font.Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    const moved: test_font.Paint = .{ .translate = .{ .dx = 100, .dy = 0, .paint = &square } };
    const list = try drawOne(arena.allocator(), .{ .rotate = .{ .angle = 0.5, .paint = &moved } }, &.{});
    try testing.expectEqual(1, list.commands.items.len);
    const p = list.commands.items[0].path;
    // The square's corner (0, 0): moved to (100, 0), turned a quarter to (0, 100).
    const at = p.transform.apply(.{ .x = 0, .y = 0 });
    try testing.expectApproxEqAbs(0, at.x, 0.01);
    try testing.expectApproxEqAbs(100, at.y, 0.01);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, p.paint.solid);
}

test "scale, skew and a matrix map the outline; a rotation about a center keeps that center" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const red: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    const square: test_font.Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    const cases = [_]struct { test_font.Paint, Font.Point, Font.Point }{
        .{ .{ .scale = .{ .sx = 0.5, .sy = 1.5, .paint = &square } }, .{ .x = 100, .y = 100 }, .{ .x = 50, .y = 150 } },
        .{ .{ .skew = .{ .x = 0, .y = 0.25, .paint = &square } }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 } },
        .{ .{ .transform = .{ .m = .{ 1, 0, 0, 1, 7, -3 }, .paint = &square } }, .{ .x = 0, .y = 0 }, .{ .x = 7, .y = -3 } },
        .{ .{ .rotate = .{ .angle = 1, .cx = 50, .cy = 50, .paint = &square } }, .{ .x = 50, .y = 50 }, .{ .x = 50, .y = 50 } },
        .{ .{ .rotate = .{ .angle = 1, .cx = 50, .cy = 50, .paint = &square } }, .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 100 } },
    };
    for (cases) |c| {
        const list = try drawOne(a, c[0], &.{});
        const at = list.commands.items[0].path.transform.apply(.{ .x = c[1].x, .y = c[1].y });
        try testing.expectApproxEqAbs(c[2].x, at.x, 0.05);
        try testing.expectApproxEqAbs(c[2].y, at.y, 0.05);
    }
}

test "composites: clear draws nothing, src and dest one side, dest-over the backdrop last, others source over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const red: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    const blue: test_font.Paint = .{ .solid = .{ .palette = 1 } };
    const src: test_font.Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    const dst: test_font.Paint = .{ .glyph = .{ .glyph = 2, .paint = &blue } };
    const r: Color = .{ .r = 255, .g = 0, .b = 0 };
    const b: Color = .{ .r = 0, .g = 0, .b = 255 };
    const cases = [_]struct { u8, []const Color }{
        .{ 0, &.{} }, .{ 1, &.{r} }, .{ 2, &.{b} }, .{ 3, &.{ b, r } }, .{ 4, &.{ r, b } }, .{ 12, &.{ b, r } },
    };
    for (cases) |c| {
        const list = try drawOne(a, .{ .composite = .{ .mode = c[0], .source = &src, .backdrop = &dst } }, &.{});
        try testing.expectEqual(c[1].len, list.commands.items.len);
        for (c[1], list.commands.items) |want, cmd| try testing.expectEqual(want, cmd.path.paint.solid);
    }
}

test "gradients: a linear one along p0p1's projection on p0p2's normal, radial with its focus, sweep a color" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stops: []const test_font.ColorStop = &.{ .{ .offset = 1, .palette = 1 }, .{ .offset = 0, .palette = 0, .alpha = 0.5 } };
    // p2 straight up from p0: the line runs along x; p1 off the axis.
    const lin: test_font.Paint = .{ .linear = .{ .stops = stops, .extend = 2, .p = .{ 0, 0, 100, 40, 0, 100 } } };
    var list = try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &lin } }, &.{});
    const l = list.commands.items[0].path.paint.linear;
    try testing.expectApproxEqAbs(100, l.to.x, 0.01);
    try testing.expectApproxEqAbs(0, l.to.y, 0.01);
    try testing.expectEqual(path.Spread.reflect, l.gradient.spread);
    // Sorted, alpha applied.
    try testing.expectEqual(0, l.gradient.stops[0].offset);
    try testing.expectEqual(128, l.gradient.stops[0].color.a);
    const rad: test_font.Paint = .{ .radial = .{ .stops = stops, .c0 = .{ 10, 0 }, .r0 = 0, .c1 = .{ 50, 50 }, .r1 = 50 } };
    list = try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &rad } }, &.{});
    const r = list.commands.items[0].path.paint.radial;
    try testing.expectEqual(50, r.radius);
    try testing.expectEqual(10, r.focus.?.x);
    const sweep: test_font.Paint = .{ .sweep = .{ .stops = stops, .center = .{ 0, 0 }, .start = 0, .end = 1 } };
    list = try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &sweep } }, &.{});
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255 }, list.commands.items[0].path.paint.solid);
}

test "a radial gradient from a ring: offsets measured from it; colors running inward turned round" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stops: []const test_font.ColorStop = &.{ .{ .offset = 0, .palette = 0 }, .{ .offset = 1, .palette = 1 } };
    const ring: test_font.Paint = .{ .radial = .{ .stops = stops, .c0 = .{ 50, 50 }, .r0 = 25, .c1 = .{ 50, 50 }, .r1 = 50 } };
    var list = try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &ring } }, &.{});
    var g = list.commands.items[0].path.paint.radial;
    try testing.expectEqual(null, g.focus);
    try testing.expectApproxEqAbs(0.5, g.gradient.stops[0].offset, 1e-6);
    try testing.expectEqual(1, g.gradient.stops[1].offset);
    const inward: test_font.Paint = .{ .radial = .{ .stops = stops, .c0 = .{ 50, 50 }, .r0 = 50, .c1 = .{ 50, 50 }, .r1 = 0 } };
    list = try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &inward } }, &.{});
    g = list.commands.items[0].path.paint.radial;
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255 }, g.gradient.stops[0].color);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0 }, g.gradient.stops[1].color);
}

test "a fill outside any glyph draws nothing; an unknown paint format is skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try drawOne(arena.allocator(), .{ .solid = .{ .palette = 0 } }, &.{});
    try testing.expectEqual(0, list.commands.items.len);
    // Format 2 relabelled 99.
    const gpa = testing.allocator;
    const table = try test_font.colrV1Table(gpa, &.{.{ .glyph = 5, .paint = .{ .solid = .{ .palette = 0 } } }}, &.{});
    defer gpa.free(table);
    const root = rootOf(table, 5).?;
    table[root] = 99;
    var t: test_font.TestFont = .{ .extra = &.{.{ .tag = "COLR", .data = table }} };
    defer t.deinit();
    const f = try Font.parse(try t.build(true));
    var l2: DrawList = .{};
    try testing.expect(try draw(arena.allocator(), &f, 5, .identity, .{ .r = 0, .g = 0, .b = 0 }, &l2));
    try testing.expectEqual(0, l2.commands.items.len);
}

test "a version 0 table, a glyph without a paint, or none at all is no COLRv1 glyph" {
    const gpa = testing.allocator;
    const v0 = try test_font.colrTable(gpa, &.{.{ .glyph = 5, .layers = &.{.{ .glyph = 1, .palette = 0 }} }});
    defer gpa.free(v0);
    try testing.expectEqual(null, rootOf(v0, 5));
    const v1 = try test_font.colrV1Table(gpa, &.{.{ .glyph = 5, .paint = .{ .colr_glyph = 3 } }}, &.{});
    defer gpa.free(v1);
    try testing.expect(rootOf(v1, 5) != null);
    try testing.expectEqual(null, rootOf(v1, 4));
    // The same table labelled version 0: no BaseGlyphList to read.
    v1[1] = 0;
    try testing.expectEqual(null, rootOf(v1, 5));
    v1[1] = 1;
    try testing.expectEqual(null, clipBox(v1, 5));
    try testing.expectEqual(null, rootOf(&.{}, 5));
}

test "truncated or byte-flipped COLRv1 tables are an error or nothing, never a crash" {
    const gpa = testing.allocator;
    const data = try test_font.colrV1Font(gpa);
    defer gpa.free(data);
    const f0 = try Font.parse(data);
    const table = f0.tables.colr.?;
    const copy = try gpa.dupe(u8, table);
    defer gpa.free(copy);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const glyphs = [_]u16{ 5, 7, 8, 9, 10, 11, 12, 13 };
    for (0..copy.len + 1) |cut| {
        var f = f0;
        f.tables.colr = copy[0..cut];
        for (glyphs) |g| {
            var list: DrawList = .{};
            _ = draw(arena.allocator(), &f, g, .identity, .{ .r = 0, .g = 0, .b = 0 }, &list) catch {};
            _ = clipBox(copy[0..cut], g);
        }
        _ = arena.reset(.retain_capacity);
    }
    for (0..copy.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        copy[i] ^= x;
        defer copy[i] ^= x;
        var f = f0;
        f.tables.colr = copy;
        for (glyphs) |g| {
            var list: DrawList = .{};
            _ = draw(arena.allocator(), &f, g, .identity, .{ .r = 0, .g = 0, .b = 0 }, &list) catch {};
        }
        _ = arena.reset(.retain_capacity);
    };
}

test "a paint graph that fans out is cut off by the visit budget, at once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const red: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    var layers: [30]test_font.Paint = undefined;
    // Each entry names the next two: 2^30 paints in 30 levels.
    for (&layers, 0..) |*l, i| l.* = if (i < 28) .{ .layers = .{ .first = @intCast(i + 1), .count = 2 } } else .{ .glyph = .{ .glyph = 1, .paint = &red } };
    try testing.expectError(error.InvalidFont, drawOne(arena.allocator(), .{ .layers = .{ .first = 0, .count = 1 } }, &layers));
    // Deeper than `max_depth`, one paint a level.
    var deep: [max_depth + 2]test_font.Paint = undefined;
    for (&deep, 0..) |*l, i| l.* = if (i + 1 < deep.len) .{ .layers = .{ .first = @intCast(i + 1), .count = 1 } } else .{ .glyph = .{ .glyph = 1, .paint = &red } };
    try testing.expectError(error.InvalidFont, drawOne(arena.allocator(), .{ .layers = .{ .first = 0, .count = 1 } }, &deep));
}

test "an outline painted many times is read once: every use shares its segments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const red: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    var layers: [200]test_font.Paint = undefined;
    @memset(&layers, .{ .glyph = .{ .glyph = 1, .paint = &red } });
    const list = try drawOne(arena.allocator(), .{ .layers = .{ .first = 0, .count = 200 } }, &layers);
    try testing.expectEqual(200, list.commands.items.len);
    const first = list.commands.items[0].path.segments;
    for (list.commands.items) |cmd| try testing.expectEqual(first.ptr, cmd.path.segments.ptr);
}

test "an outline is cut off as it passes the segment budget, before it is all read" {
    // A composite glyph can name a huge outline a thousand times: the
    // budget stops the sink adding, not a check once it is read.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sink: Sink = .{ .a = arena.allocator(), .room = 10 };
    for (0..1000) |_| sink.lineTo(.{ .x = 1, .y = 2 });
    try testing.expect(sink.over);
    try testing.expectEqual(10, sink.segs.items.len);
}

test "degenerate gradients paint nothing, one stop or many; every fill counts its outline's segments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = &[_]test_font.ColorStop{ .{ .offset = 0, .palette = 0 }, .{ .offset = 1, .palette = 1 } };
    const one = &[_]test_font.ColorStop{.{ .offset = 0, .palette = 0 }};
    for ([_][]const test_font.ColorStop{ two, one }) |stops| {
        // p0 = p2: no direction to run across.
        const lin: test_font.Paint = .{ .linear = .{ .stops = stops, .p = .{ 0, 0, 100, 0, 0, 0 } } };
        try testing.expectEqual(0, (try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &lin } }, &.{})).commands.items.len);
        // Two identical circles.
        const rad: test_font.Paint = .{ .radial = .{ .stops = stops, .c0 = .{ 50, 50 }, .r0 = 50, .c1 = .{ 50, 50 }, .r1 = 50 } };
        try testing.expectEqual(0, (try drawOne(a, .{ .glyph = .{ .glyph = 1, .paint = &rad } }, &.{})).commands.items.len);
    }
    // A fill past the segment budget is refused before it's added.
    var list: DrawList = .{};
    var c: Ctx = .{ .a = a, .f = undefined, .colr = &.{}, .fg = .{ .r = 0, .g = 0, .b = 0 }, .list = &list, .segments = max_segments };
    const segs = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 1, .y = 0 } }, .close };
    try testing.expectError(error.InvalidFont, c.fill(.{ .solid = .{ .r = 0, .g = 0, .b = 0 } }, .identity, .{ .segs = &segs, .t = .identity }));
    try testing.expectEqual(0, list.commands.items.len);
}

test "a group clip counts its outline before its bounds are taken, so one with no bounds still counts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gpa = testing.allocator;
    const solid: test_font.Paint = .{ .solid = .{ .palette = 0 } };
    const inner: test_font.Paint = .{ .glyph = .{ .glyph = 1, .paint = &solid } };
    const table = try test_font.colrV1Table(gpa, &.{.{ .glyph = 5, .paint = .{ .glyph = .{ .glyph = 1, .paint = &inner } } }}, &.{});
    defer gpa.free(table);
    var t: test_font.TestFont = .{ .extra = &.{.{ .tag = "COLR", .data = table }} };
    defer t.deinit();
    const data = try a.dupe(u8, try t.build(true));
    const f = try a.create(Font);
    f.* = try Font.parse(data);
    const colr = f.tables.colr.?;
    // Glyph 1's outline: n segments. The outer PaintGlyph and the inner
    // one each charge n as they read it; the group clip charges n more.
    var probe: Ctx = .{ .a = a, .f = f, .colr = colr, .fg = .{ .r = 0, .g = 0, .b = 0 }, .list = undefined };
    const n = (try probe.outline(1)).len;
    // A transform past f32's range: the outer clip has no bounds.
    const huge: path.Transform = .{ .a = std.math.inf(f32) };
    var list: DrawList = .{};
    var c: Ctx = .{ .a = a, .f = f, .colr = colr, .fg = .{ .r = 0, .g = 0, .b = 0 }, .list = &list, .segments = max_segments - 2 * n };
    try testing.expectError(error.InvalidFont, c.paint(rootOf(colr, 5).?, huge, null, 0));
    try testing.expectEqual(0, list.commands.items.len);
}
