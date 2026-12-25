// SPDX-License-Identifier: MIT

//! Transforms on any subtree (#954): a `push_group` with a `transform`
//! draws what it holds through it, as CSS Transforms 1 draws an element
//! with a `transform` (https://www.w3.org/TR/css-transforms-1/): paint
//! only, layout unchanged.
//!
//! `matrixAt` makes the matrix from a style's `Style.Transform` about a
//! widget's box (CSS's `transform-origin`). `flatten` turns a draw list's
//! transformed groups into what they draw, in pixels, so the software
//! renderer, its bands, glyph look-ups and image cache need nothing new:
//! moved and scaled the same both ways, each command keeps its kind (a
//! glyph is the cache's glyph at the scaled size, sharp); otherwise
//! shapes become paths through it, a glyph its outline, a clip a group
//! clipped by the clip's path, a blurred shadow a path in a blurred
//! group. `groupBounds`, `rectThrough` and `areaThrough` give where
//! things land, for a frame's group bounds, damage, input and semantic
//! nodes. `usable` says which transforms are drawn through at all: one
//! that isn't finite, flattens the plane or stretches past `max_stretch`
//! draws nothing inside.

const std = @import("std");
const path = @import("path.zig");
const DrawList = @import("DrawList.zig");
const Command = DrawList.Command;
const Rect = DrawList.Rect;
const Point = DrawList.Point;
const Radii = DrawList.Radii;
const damage = @import("damage.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const Font = @import("../font/Font.zig");
const raster = @import("../font/rasterize.zig");
const fitRadii = @import("software.zig").fitRadii;
const Style = @import("../core/theme.zig").Style;
const Transform = path.Transform;

/// `t` as a matrix about `rect` (where the widget is laid out, in
/// pixels): about its `origin` (fractions of the box), scaled, sheared
/// (CSS's `skew(x, y)`), turned clockwise, then moved by `translate`
/// logical pixels times `scale` (the frame's pixels a logical pixel),
/// in that order: CSS's `translate() rotate() skew() scale()` with
/// `transform-origin`.
pub fn matrixAt(t: Style.Transform, rect: Rect, scale: f32) Transform {
    const ox = rect.x + t.origin[0] * rect.w;
    const oy = rect.y + t.origin[1] * rect.h;
    const rad = std.math.pi / 180.0;
    const skew: Transform = .{ .c = @tan(t.skew[0] * rad), .b = @tan(t.skew[1] * rad) };
    return Transform.translation(-ox, -oy)
        .then(.scaling(t.scale[0], t.scale[1]))
        .then(skew)
        .then(.rotation(t.rotate * rad))
        .then(.translation(t.translate[0] * scale + ox, t.translate[1] * scale + oy));
}

/// Most a transform (or its inverse) stretches a length, past which it
/// isn't drawn through: a UI scales by a few times at most.
pub const max_stretch = 1e4;
/// Furthest a transform moves things, in pixels.
pub const max_move = 1e7;

/// Whether `t` is drawn through: finite, with an inverse, neither it nor
/// the inverse stretching past `max_stretch` nor moving past `max_move`.
pub fn usable(t: Transform) bool {
    if (!(@abs(t.e) <= max_move and @abs(t.f) <= max_move)) return false;
    const inv = t.inverse() orelse return false;
    for ([_]f32{ t.a, t.b, t.c, t.d, inv.a, inv.b, inv.c, inv.d }) |v| if (!(@abs(v) <= max_stretch)) return false;
    return true;
}

/// The smallest rect holding `r` through `t`.
pub fn rectThrough(t: Transform, r: Rect) Rect {
    const corners = [4]Point{ .{ .x = r.x, .y = r.y }, .{ .x = r.x + r.w, .y = r.y }, .{ .x = r.x, .y = r.y + r.h }, .{ .x = r.x + r.w, .y = r.y + r.h } };
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for (corners) |c| {
        const p = t.apply(c);
        x0 = @min(x0, p.x);
        y0 = @min(y0, p.y);
        x1 = @max(x1, p.x);
        y1 = @max(y1, p.y);
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// The pixels area `a` may change through `t`: the box holding it there,
/// rounded out, a pixel more each way (what's drawn through a turn or a
/// fractional scale is anti-aliased over a pixel's edge).
pub fn areaThrough(t: Transform, a: damage.Area) damage.Area {
    const r = rectThrough(t, .{ .x = @floatFromInt(a.x0), .y = @floatFromInt(a.y0), .w = @floatFromInt(a.x1 - a.x0), .h = @floatFromInt(a.y1 - a.y0) });
    const g = damage.Area.around(r);
    return .{ .x0 = g.x0 -| 1, .y0 = g.y0 -| 1, .x1 = g.x1 +| 1, .y1 = g.y1 +| 1 };
}

/// The bounds of a group drawn through `t` holding `inside` (the
/// commands between its push_group and pop_group, in its own space):
/// all they may draw through it, in whole pixels. A nested transformed
/// group counts by its own bounds. Nothing when `t` isn't `usable` or
/// nothing inside draws.
pub fn groupBounds(t: Transform, inside: []const Command, fonts: []const Font) Rect {
    const none: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    if (!usable(t)) return none;
    var all: ?damage.Area = null;
    var nested: usize = 0;
    for (inside) |c| {
        if (nested > 0) {
            switch (c) {
                .push_clip, .push_group => nested += 1,
                .pop_clip, .pop_group => nested -= 1,
                else => {},
            }
            continue;
        }
        if (c == .push_group and c.push_group.transform != null) nested = 1;
        const a = damage.bounds(c, fonts) orelse continue;
        if (a.x0 < a.x1 and a.y0 < a.y1) all = .join(all, a);
    }
    const a = areaThrough(t, all orelse return none);
    return .{ .x = @floatFromInt(a.x0), .y = @floatFromInt(a.y0), .w = @floatFromInt(a.x1 - a.x0), .h = @floatFromInt(a.y1 - a.y0) };
}

/// Whether `cmds` has a group drawn through a transform.
pub fn has(cmds: []const Command) bool {
    for (cmds) |c| if (c == .push_group and c.push_group.transform != null) return true;
    return false;
}

/// What `flatten` fails with: a glyph's mask looked up (a color glyph
/// turned) as the glyph cache fails, or out of memory.
pub const Error = raster.Error || error{OutOfMemory};

/// `cmds` with every group drawn through a transform turned into what it
/// draws, in pixels; `cmds` itself when it has none. Its slices are in
/// `a` (an arena). A group with nothing to it but its transform (no
/// opacity, clip, mask, filter, blend or backdrop) leaves no group.
/// What's inside a transform that isn't `usable` is left out.
pub fn flatten(a: std.mem.Allocator, cmds: []const Command, glyphs: *GlyphCache) Error![]const Command {
    if (!has(cmds)) return cmds;
    var out: std.ArrayList(Command) = try .initCapacity(a, cmds.len);
    var stack: std.ArrayList(Open) = .empty;
    // From the open groups' space to pixels; null when they have none.
    var now: ?Transform = null;
    // Inside a transform left out: how many pushes deep.
    var skip: usize = 0;
    for (cmds) |cmd| {
        if (skip > 0) {
            switch (cmd) {
                .push_clip, .push_group => skip += 1,
                .pop_clip, .pop_group => skip -= 1,
                else => {},
            }
            continue;
        }
        switch (cmd) {
            .push_clip => |rc| {
                const m = now orelse {
                    try out.append(a, cmd);
                    try stack.append(a, .{ .now = now, .was = .clip, .left = .clip });
                    continue;
                };
                if (uniform(m)) |u| {
                    try out.append(a, .{ .push_clip = u.rect(rc) });
                    try stack.append(a, .{ .now = now, .was = .clip, .left = .clip });
                } else {
                    // A turned clip: a group clipped by its outline.
                    const segs = try roundedSegments(a, rc, .{});
                    try out.append(a, .{ .push_group = .{ .bounds = whole(rectThrough(m, rc)), .clip = .{ .segments = segs, .paint = .{ .solid = .hex(0) }, .transform = m } } });
                    try stack.append(a, .{ .now = now, .was = .clip, .left = .group });
                }
            },
            .push_group => |g| {
                var ng = g;
                ng.transform = null;
                if (now) |m| {
                    ng.bounds = whole(rectThrough(m, g.bounds));
                    if (g.clip) |cp| ng.clip.?.transform = cp.transform.then(m);
                    ng.filter_scale = g.filter_scale * stretchOf(m);
                }
                const inner: ?Transform = if (g.transform) |gt| blk: {
                    const c = if (now) |m| gt.then(m) else gt;
                    if (!usable(gt) or !usable(c)) {
                        skip = 1;
                        break :blk null;
                    }
                    break :blk c;
                } else now;
                if (skip > 0) continue;
                const plain = g.transform != null and g.opacity == 255 and g.clip == null and g.mask == .none and
                    g.filter.len == 0 and g.blend == .normal and g.backdrop.len == 0;
                if (!plain) try out.append(a, .{ .push_group = ng });
                try stack.append(a, .{ .now = now, .was = .group, .left = if (plain) .none else .group });
                now = inner;
            },
            .pop_clip, .pop_group => {
                const was: Kind = if (cmd == .pop_clip) .clip else .group;
                const o = stack.pop() orelse {
                    try out.append(a, cmd);
                    continue;
                };
                now = o.now;
                // A pop of the other kind is left as it is: the renderer
                // says it doesn't nest.
                if (o.was != was) {
                    try out.append(a, cmd);
                    continue;
                }
                switch (o.left) {
                    .none => {},
                    .clip => try out.append(a, .pop_clip),
                    .group => try out.append(a, .pop_group),
                }
            },
            .end_mask => try out.append(a, cmd),
            else => if (now) |m| try mapped(a, &out, cmd, m, glyphs) else try out.append(a, cmd),
        }
    }
    return out.items;
}

const Kind = enum { none, clip, group };

/// An open push in `flatten`: the transform outside it, what it was and
/// what it left in the list.
const Open = struct { now: ?Transform, was: Kind, left: Kind };

/// A transform that only scales the same both ways (by `s` > 0) and
/// moves: each command keeps its kind through it.
const Uniform = struct {
    s: f32,
    e: f32,
    f: f32,

    fn point(u: Uniform, p: Point) Point {
        return .{ .x = p.x * u.s + u.e, .y = p.y * u.s + u.f };
    }

    fn rect(u: Uniform, r: Rect) Rect {
        return .{ .x = r.x * u.s + u.e, .y = r.y * u.s + u.f, .w = r.w * u.s, .h = r.h * u.s };
    }

    fn radii(u: Uniform, r: Radii) Radii {
        return .{ .top_left = r.top_left * u.s, .top_right = r.top_right * u.s, .bottom_right = r.bottom_right * u.s, .bottom_left = r.bottom_left * u.s };
    }
};

fn uniform(m: Transform) ?Uniform {
    if (m.b != 0 or m.c != 0 or m.a != m.d or !(m.a > 0)) return null;
    return .{ .s = m.a, .e = m.e, .f = m.f };
}

/// How much `m` scales an area's side, on average: its blurs and
/// filters' lengths go through it so.
fn stretchOf(m: Transform) f32 {
    return @sqrt(@abs(m.a * m.d - m.b * m.c));
}

/// `r` rounded out to whole pixels.
fn whole(r: Rect) Rect {
    const g = damage.Area.around(r);
    return .{ .x = @floatFromInt(g.x0), .y = @floatFromInt(g.y0), .w = @floatFromInt(g.x1 - g.x0), .h = @floatFromInt(g.y1 - g.y0) };
}

fn roundedSegments(a: std.mem.Allocator, r: Rect, radii: Radii) error{OutOfMemory}![]const path.Segment {
    var buf: [18]path.Segment = undefined;
    return a.dupe(path.Segment, path.roundedRect(&buf, r, radii));
}

fn grow(r: Rect, by: f32) Rect {
    return .{ .x = r.x - by, .y = r.y - by, .w = r.w + 2 * by, .h = r.h + 2 * by };
}

/// Appends what `cmd` (a drawing command, in the space `m` takes to
/// pixels) draws, in pixels.
fn mapped(a: std.mem.Allocator, out: *std.ArrayList(Command), cmd: Command, m: Transform, glyphs: *GlyphCache) Error!void {
    if (uniform(m)) |u| return out.append(a, switch (cmd) {
        .rect => |c| .{ .rect = .{ .bounds = u.rect(c.bounds), .color = c.color, .radius = u.radii(c.radius) } },
        .border => |c| .{ .border = .{ .bounds = u.rect(c.bounds), .color = c.color, .width = c.width * u.s, .radius = u.radii(c.radius) } },
        .shadow => |c| .{ .shadow = .{
            .bounds = u.rect(c.bounds),
            .color = c.color,
            .blur = c.blur * u.s,
            .spread = c.spread * u.s,
            .radius = u.radii(c.radius),
            .inset = if (c.inset) |o| .{ .x = o.x * u.s, .y = o.y * u.s } else null,
        } },
        .line => |c| .{ .line = .{ .from = u.point(c.from), .to = u.point(c.to), .width = c.width * u.s, .color = c.color } },
        .image => |c| blk: {
            var n = c;
            n.bounds = u.rect(c.bounds);
            if (c.transform) |t| n.transform = t.then(m);
            break :blk .{ .image = n };
        },
        .path => |c| blk: {
            var n = c;
            n.transform = c.transform.then(m);
            break :blk .{ .path = n };
        },
        // The cache's glyph at the scaled size: hinted and sharp.
        .glyph => |c| blk: {
            var n = c;
            const p = u.point(.{ .x = c.x, .y = c.y });
            n.x = p.x;
            n.y = p.y;
            n.size = c.size * u.s;
            break :blk .{ .glyph = n };
        },
        else => cmd,
    });
    switch (cmd) {
        .rect => |c| try out.append(a, .{ .path = .{ .segments = try roundedSegments(a, c.bounds, c.radius), .paint = .{ .solid = c.color }, .transform = m } }),
        .border => |c| {
            const outer = try roundedSegments(a, c.bounds, c.radius);
            const w = c.width;
            const in: Rect = .{ .x = c.bounds.x + w, .y = c.bounds.y + w, .w = c.bounds.w - 2 * w, .h = c.bounds.h - 2 * w };
            const fit = fitRadii(c.bounds, c.radius);
            const inner = if (in.w > 0 and in.h > 0) try roundedSegments(a, in, .{
                .top_left = @max(0, fit.top_left - w),
                .top_right = @max(0, fit.top_right - w),
                .bottom_right = @max(0, fit.bottom_right - w),
                .bottom_left = @max(0, fit.bottom_left - w),
            }) else &.{};
            const both = try std.mem.concat(a, path.Segment, &.{ outer, inner });
            try out.append(a, .{ .path = .{ .segments = both, .paint = .{ .solid = c.color }, .rule = .even_odd, .transform = m } });
        },
        .line => |c| {
            const dx = c.to.x - c.from.x;
            const dy = c.to.y - c.from.y;
            const len = @sqrt(dx * dx + dy * dy);
            if (!(len > 0)) return;
            const nx = -dy / len * c.width / 2;
            const ny = dx / len * c.width / 2;
            const segs = try a.dupe(path.Segment, &.{
                .{ .move = .{ .x = c.from.x + nx, .y = c.from.y + ny } },
                .{ .line = .{ .x = c.to.x + nx, .y = c.to.y + ny } },
                .{ .line = .{ .x = c.to.x - nx, .y = c.to.y - ny } },
                .{ .line = .{ .x = c.from.x - nx, .y = c.from.y - ny } },
                .close,
            });
            try out.append(a, .{ .path = .{ .segments = segs, .paint = .{ .solid = c.color }, .transform = m } });
        },
        .shadow => |c| try shadowThrough(a, out, c, m),
        .image => |c| {
            var n = c;
            const unit = c.transform orelse Transform.scaling(c.bounds.w, c.bounds.h).then(.translation(c.bounds.x, c.bounds.y));
            n.transform = unit.then(m);
            n.bounds = rectThrough(m, c.bounds);
            try out.append(a, .{ .image = n });
        },
        .path => |c| {
            var n = c;
            n.transform = c.transform.then(m);
            try out.append(a, .{ .path = n });
        },
        .glyph => |c| try glyphThrough(a, out, c, m, glyphs),
        else => try out.append(a, cmd),
    }
}

/// A shadow through a turn or shear: its box as a path; blurred, in a
/// group of its own blurred by a filter (the list then drawn on one
/// thread). An inset one: a hole of the box moved and shrunk, in a group
/// clipped by the box.
// ponytail: the blur is the same both ways (its axes don't turn with
// the box, as SVG's `blurAxes` doesn't either), and a filter draws the
// whole list on one thread; shadows turned in big frames would want the
// analytic blur turned with them.
fn shadowThrough(a: std.mem.Allocator, out: *std.ArrayList(Command), c: @FieldType(Command, "shadow"), m: Transform) error{OutOfMemory}!void {
    const sigma = @max(0, c.blur) / 2;
    const filter: []const DrawList.FilterStep = if (sigma > 0) try a.dupe(DrawList.FilterStep, &.{.{ .op = .{ .blur = .{ .x = sigma * stretchOf(m), .y = sigma * stretchOf(m) } } }}) else &.{};
    if (c.inset) |o| {
        const reach = 3 * sigma + @abs(o.x) + @abs(o.y) + @abs(c.spread) + 1;
        const fit = fitRadii(c.bounds, c.radius);
        const s = c.spread;
        const hole: Rect = .{ .x = c.bounds.x + o.x + s, .y = c.bounds.y + o.y + s, .w = c.bounds.w - 2 * s, .h = c.bounds.h - 2 * s };
        const outside = try roundedSegments(a, grow(c.bounds, reach), .{});
        const inner = if (hole.w > 0 and hole.h > 0) try roundedSegments(a, hole, .{
            .top_left = @max(0, fit.top_left - s),
            .top_right = @max(0, fit.top_right - s),
            .bottom_right = @max(0, fit.bottom_right - s),
            .bottom_left = @max(0, fit.bottom_left - s),
        }) else &.{};
        try out.append(a, .{ .push_group = .{
            .bounds = whole(rectThrough(m, c.bounds)),
            .clip = .{ .segments = try roundedSegments(a, c.bounds, c.radius), .paint = .{ .solid = .hex(0) }, .transform = m },
            .filter = filter,
        } });
        try out.append(a, .{ .path = .{ .segments = try std.mem.concat(a, path.Segment, &.{ outside, inner }), .paint = .{ .solid = c.color }, .rule = .even_odd, .transform = m } });
        return out.append(a, .pop_group);
    }
    const s = c.spread;
    const box = grow(c.bounds, s);
    if (!(box.w > 0 and box.h > 0)) return;
    // CSS grows rounded corners with the spread, square ones stay.
    const g = struct {
        fn f(r: f32, by: f32) f32 {
            return if (r > 0) @max(0, r + by) else 0;
        }
    }.f;
    const radii: Radii = .{ .top_left = g(c.radius.top_left, s), .top_right = g(c.radius.top_right, s), .bottom_right = g(c.radius.bottom_right, s), .bottom_left = g(c.radius.bottom_left, s) };
    const shape: Command = .{ .path = .{ .segments = try roundedSegments(a, box, radii), .paint = .{ .solid = c.color }, .transform = m } };
    if (sigma == 0) return out.append(a, shape);
    try out.append(a, .{ .push_group = .{ .bounds = whole(rectThrough(m, grow(box, 3 * sigma + 1))), .filter = filter } });
    try out.append(a, shape);
    try out.append(a, .pop_group);
}

/// Most segments one glyph's outline is taken with.
const max_glyph_segments = 4096;

/// A glyph through a turn or shear: its outline as a path (unhinted, no
/// text contrast), synthetic bold also stroked; a color glyph its image
/// through it.
// ponytail: unhinted outlines, no glyph cache: a turned label is
// rasterized each frame it's drawn; cache turned glyphs by angle if
// animated turns of long text show.
fn glyphThrough(a: std.mem.Allocator, out: *std.ArrayList(Command), c: @FieldType(Command, "glyph"), m: Transform, glyphs: *GlyphCache) Error!void {
    const fonts = glyphs.fonts.items;
    if (c.font >= fonts.len or !(c.size > 0) or !std.math.isFinite(c.size + c.x + c.y)) return;
    const font = &fonts[c.font];
    if (font.hasColor() and font.isColorGlyph(c.id)) {
        const p = try glyphs.getPainted(c.font, c.id, c.size, c.x, c.synthetic, c.color) orelse return;
        if (p.mask.color) |px| {
            const w: f32 = @floatFromInt(p.mask.width);
            const h: f32 = @floatFromInt(p.mask.height);
            const local: Rect = .{ .x = @floatFromInt(p.x), .y = @round(c.y) - @as(f32, @floatFromInt(p.mask.top)), .w = w, .h = h };
            const t = Transform.scaling(w, h).then(.translation(local.x, local.y)).then(m);
            return out.append(a, .{ .image = .{ .bounds = rectThrough(m, local), .pixel_width = p.mask.width, .pixel_height = p.mask.height, .pixels = try a.dupe(u32, px), .transform = t } });
        }
    }
    var segs: std.ArrayList(path.Segment) = .empty;
    var sink: Sink = .{ .segs = &segs, .a = a, .ox = c.x, .oy = c.y, .k = c.size / @as(f32, @floatFromInt(font.units_per_em)), .slant = if (c.synthetic.italic) raster.italic_slant else 0 };
    font.outline(a, c.id, &sink) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // a glyph that doesn't read: left out
    };
    if (sink.failed) return error.OutOfMemory;
    if (segs.items.len == 0) return;
    try out.append(a, .{ .path = .{ .segments = segs.items, .paint = .{ .solid = c.color }, .transform = m } });
    if (c.synthetic.bold) try out.append(a, .{ .path = .{ .segments = segs.items, .paint = .{ .solid = c.color }, .stroke = .{ .width = raster.boldStrength(c.size), .join = .round }, .transform = m } });
}

/// A glyph's outline into segments at its pen, font units scaled to
/// pixels, y down, a synthetic italic slanted.
const Sink = struct {
    segs: *std.ArrayList(path.Segment),
    a: std.mem.Allocator,
    ox: f32,
    oy: f32,
    k: f32,
    slant: f32,
    failed: bool = false,

    fn add(s: *Sink, seg: path.Segment) void {
        if (s.failed or s.segs.items.len >= max_glyph_segments) return;
        s.segs.append(s.a, seg) catch {
            s.failed = true;
        };
    }
    fn at(s: *const Sink, p: Font.Point) Point {
        return .{ .x = s.ox + (p.x + s.slant * p.y) * s.k, .y = s.oy - p.y * s.k };
    }
    pub fn moveTo(s: *Sink, p: Font.Point) void {
        s.add(.{ .move = s.at(p) });
    }
    pub fn lineTo(s: *Sink, p: Font.Point) void {
        s.add(.{ .line = s.at(p) });
    }
    pub fn quadTo(s: *Sink, c: Font.Point, p: Font.Point) void {
        s.add(.{ .quad = .{ .c = s.at(c), .to = s.at(p) } });
    }
    pub fn close(s: *Sink) void {
        s.add(.close);
    }
    /// Past the budget: a composite glyph stops here.
    pub fn full(s: *const Sink) bool {
        return s.failed or s.segs.items.len >= max_glyph_segments;
    }
};

const testing = std.testing;

fn expectNear(want: path.Point, got: path.Point) !void {
    try testing.expectApproxEqAbs(want.x, got.x, 1e-3);
    try testing.expectApproxEqAbs(want.y, got.y, 1e-3);
}

test "#954: matrixAt scales about the origin it names, turns clockwise, moves by logical pixels, skews before turning" {
    const box: Rect = .{ .x = 10, .y = 20, .w = 20, .h = 40 };
    // Scaled twice about its middle (20, 40): its corner goes out.
    try expectNear(.{ .x = 0, .y = 0 }, matrixAt(.{ .scale = .{ 2, 2 } }, box, 1).apply(.{ .x = 10, .y = 20 }));
    // A quarter turn about its top-left corner: (20, 20) to (10, 30).
    try expectNear(.{ .x = 10, .y = 30 }, matrixAt(.{ .rotate = 90, .origin = .{ 0, 0 } }, box, 1).apply(.{ .x = 20, .y = 20 }));
    // Moved 3, 4 logical pixels at a scale of 2.
    try expectNear(.{ .x = 16, .y = 38 }, matrixAt(.{ .translate = .{ 3, 4 } }, box, 2).apply(.{ .x = 10, .y = 30 }));
    // Scaled, then skewed 45° along x about (0, 0): (1, 1) to (2, 1), then (3, 1).
    try expectNear(.{ .x = 3, .y = 1 }, matrixAt(.{ .scale = .{ 2, 1 }, .skew = .{ 45, 0 }, .origin = .{ 0, 0 } }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, 1).apply(.{ .x = 1, .y = 1 }));
    // Nothing set: nothing moves.
    try expectNear(.{ .x = 13, .y = 27 }, matrixAt(.{}, box, 3).apply(.{ .x = 13, .y = 27 }));
}

test "#954: usable refuses what can't be drawn through" {
    try testing.expect(usable(.identity));
    try testing.expect(usable(.rotation(1)));
    const nan = std.math.nan(f32);
    for ([_]Transform{ .{ .a = nan }, .{ .f = std.math.inf(f32) }, .scaling(0, 1), .{ .a = 1, .b = 2, .c = 2, .d = 4 }, .scaling(1e5, 1e5), .scaling(1e-5, 1e-5), .translation(1e8, 0) }) |t|
        try testing.expect(!usable(t));
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 0, .h = 0 }, groupBounds(.scaling(0, 0), &.{}, &.{}));
}

test "#954: rectThrough holds the turned corners; areaThrough rounds out with a pixel to spare" {
    const r = rectThrough(.rotation(std.math.pi / 2.0), .{ .x = 0, .y = 0, .w = 10, .h = 4 });
    try testing.expectApproxEqAbs(-4, r.x, 1e-4);
    try testing.expectApproxEqAbs(10, r.h, 1e-4);
    try testing.expectEqual(damage.Area{ .x0 = 1, .y0 = 1, .x1 = 25, .y1 = 25 }, areaThrough(.scaling(2, 2), .{ .x0 = 1, .y0 = 1, .x1 = 12, .y1 = 12 }));
}
