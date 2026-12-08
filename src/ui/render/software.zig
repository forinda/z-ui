// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! CPU renderer: draws a DrawList into a Bitmap.
//!
//! Shapes become closed outlines rasterized by the same coverage
//! rasterizer as glyphs, so rounded corners and text share edge quality.
//! Clipping draws into a sub-view of the bitmap, so every drawing call
//! clips for free. A clip whose edges cross pixels (fractional scales,
//! content scrolled by part of a pixel) draws into every pixel it
//! touches, its edge pixels saved first; at its pop they're mixed back
//! in by how much of each the clip covers, in linear light: a coverage
//! mask, applied once at the edges. Whole-pixel clips, and clips whose
//! fractional edges are outside the area drawn, are plain sub-views.

const std = @import("std");
const Bitmap = @import("Bitmap.zig");
const Rasterizer = @import("Rasterizer.zig");
const damage = @import("damage.zig");
const DrawList = @import("DrawList.zig");
const Color = @import("color.zig").Color;
const srgb = @import("color.zig");
const GlyphCache = @import("../font/GlyphCache.zig");

const raster = @import("../font/rasterize.zig");

/// What rendering fails with.
pub const Error = raster.Error || error{UnbalancedClip};

const path = @import("path.zig");
const log = std.log.scoped(.render);

/// Deepest clip nesting; a UI nests far less.
const max_clips = 64;

/// Draws `cmds` onto `target`. `r` is scratch for shapes; glyph commands
/// look their font ids up in `glyphs`. Every push_clip needs a pop_clip.
pub fn render(gpa: std.mem.Allocator, cmds: []const DrawList.Command, target: *Bitmap, r: *Rasterizer, glyphs: *GlyphCache) Error!void {
    try renderArea(gpa, cmds, target, .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height }, r, glyphs);
}

/// Like `render`, but changes only the pixels in `area` (the damage
/// from `damage.diff`): everything draws clipped to it.
pub fn renderArea(gpa: std.mem.Allocator, cmds: []const DrawList.Command, target: *Bitmap, area: damage.Area, r: *Rasterizer, glyphs: *GlyphCache) Error!void {
    // Each entry: the clip and exact edges to go back to, whether a
    // group pushed it (pop_group's), and a soft clip's saved edge pixels.
    var stack: [max_clips]Pushed = undefined;
    var depth: usize = 0;
    // The open soft clips' saved edge pixels, innermost last.
    var saved: std.ArrayList(u32) = .empty;
    defer saved.deinit(gpa);
    var groups: [max_groups]Group = undefined;
    var ng: usize = 0;
    defer for (groups[0..ng]) |g| gpa.free(g.pixels);
    var clip: Clip = .{
        .x0 = std.math.clamp(area.x0, 0, target.width),
        .y0 = std.math.clamp(area.y0, 0, target.height),
        .x1 = std.math.clamp(area.x1, 0, target.width),
        .y1 = std.math.clamp(area.y1, 0, target.height),
    };
    clip.x1 = @max(clip.x0, clip.x1);
    clip.y1 = @max(clip.y0, clip.y1);
    // The clip's exact edges; those crossing pixels are covered in part
    // by the soft clips open.
    var edges: damage.Edges = .of(clip);
    // Where commands draw: the target, or a group's layer.
    var surface: Surface = .{ .bmp = target.*, .ox = 0, .oy = 0 };
    var view = surface.view(clip);
    for (cmds) |cmd| switch (cmd) {
        .push_clip => |rc| {
            if (depth == max_clips) return error.UnbalancedClip;
            const cut = edges.cut(rc);
            const span = cut.span(clip);
            stack[depth] = .{ .clip = clip, .edges = edges, .group = false, .soft = null };
            // A clip whose edges cross pixels draws into all the pixels
            // it touches; its edge pixels are saved first, and mixed back
            // in by how much of them it covers at pop_clip.
            if (edgeCoverage(cut, edges, span)) |cov| {
                const start = saved.items.len;
                const before = try saved.addManyAsSlice(gpa, ringLen(span));
                var it: Ring = .{ .span = span };
                var i: usize = 0;
                var sv = surface.view(span);
                while (it.next()) |p| : (i += 1) before[i] = sv.get(p.x - span.x0, p.y - span.y0);
                stack[depth].soft = .{ .span = span, .cov = cov, .start = start };
            }
            depth += 1;
            clip = span;
            edges = cut;
            view = surface.view(clip);
        },
        .pop_clip => {
            if (depth == 0 or stack[depth - 1].group) return error.UnbalancedClip;
            depth -= 1;
            const e = stack[depth];
            if (e.soft) |sf| {
                const before = saved.items[sf.start..];
                var sv = surface.view(sf.span);
                var it: Ring = .{ .span = sf.span };
                var i: usize = 0;
                while (it.next()) |p| : (i += 1) sv.mixBack(p.x - sf.span.x0, p.y - sf.span.y0, before[i], sf.cov.at(sf.span, p));
                saved.shrinkRetainingCapacity(sf.start);
            }
            clip = e.clip;
            edges = e.edges;
            view = surface.view(clip);
        },
        .push_group => |g| {
            if (depth == max_clips or ng == max_groups) return error.UnbalancedClip;
            stack[depth] = .{ .clip = clip, .edges = edges, .group = true, .soft = null };
            depth += 1;
            // ponytail: a group's rect rounds to whole pixels (its clip
            // path, when set, is what's anti-aliased; SVG and PDF set
            // one); its edges soft as push_clip's if a group without a
            // path ever lands between pixels.
            clip = .{
                .x0 = @max(clip.x0, toPixel(g.rect.x)),
                .y0 = @max(clip.y0, toPixel(g.rect.y)),
                .x1 = @min(clip.x1, toPixel(g.rect.x + g.rect.w)),
                .y1 = @min(clip.y1, toPixel(g.rect.y + g.rect.h)),
            };
            clip.x1 = @max(clip.x0, clip.x1);
            clip.y1 = @max(clip.y0, clip.y1);
            edges = edges.cut(.{ .x = @floatFromInt(clip.x0), .y = @floatFromInt(clip.y0), .w = @floatFromInt(clip.x1 - clip.x0), .h = @floatFromInt(clip.y1 - clip.y0) });
            const w: usize = @intCast(clip.x1 - clip.x0);
            const h: usize = @intCast(clip.y1 - clip.y0);
            const px = try gpa.alloc(u32, w * h);
            @memset(px, 0);
            groups[ng] = .{ .prev = surface, .pixels = px, .area = clip, .opacity = g.opacity, .clip = g.clip };
            ng += 1;
            surface = .{ .bmp = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w }, .ox = clip.x0, .oy = clip.y0 };
            view = surface.view(clip);
        },
        .pop_group => {
            if (depth == 0 or !stack[depth - 1].group) return error.UnbalancedClip;
            ng -= 1;
            const g = groups[ng];
            defer gpa.free(g.pixels);
            surface = g.prev;
            depth -= 1;
            clip = stack[depth].clip;
            edges = stack[depth].edges;
            view = surface.view(clip);
            try composite(gpa, r, surface, g);
        },
        .rect => |c| {
            if (c.radius.isZero() and isWhole(c.rect)) {
                fillAligned(&view, clip, c.rect, c.color);
            } else if (try cornersOnly(gpa, r, &view, clip, c.rect, c.radius, null, c.color)) {
                // Filled inside, rasterized at the corners.
            } else {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = c.rect };
                try shape.begin();
                roundedRect(&shape, c.rect, c.radius, false);
                shape.fill(c.color);
            }
        },
        .border => |c| {
            if (try cornersOnly(gpa, r, &view, clip, c.rect, c.radius, c.width, c.color)) continue;
            var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = c.rect };
            try shape.begin();
            roundedRect(&shape, c.rect, c.radius, false);
            const in: DrawList.Rect = .{ .x = c.rect.x + c.width, .y = c.rect.y + c.width, .w = c.rect.w - 2 * c.width, .h = c.rect.h - 2 * c.width };
            // The inner outline runs the other way, cutting a hole.
            if (in.w > 0 and in.h > 0) roundedRect(&shape, in, innerRadii(c.rect, c.radius, c.width), true);
            shape.fill(c.color);
        },
        .shadow => |c| {
            const s = c.spread;
            const box: DrawList.Rect = .{ .x = c.rect.x - s, .y = c.rect.y - s, .w = c.rect.w + 2 * s, .h = c.rect.h + 2 * s };
            if (!(box.w > 0 and box.h > 0)) continue;
            // CSS grows rounded corners with the spread, square ones stay.
            const grown: DrawList.Radii = .{
                .top_left = if (c.radius.top_left > 0) @max(0, c.radius.top_left + s) else 0,
                .top_right = if (c.radius.top_right > 0) @max(0, c.radius.top_right + s) else 0,
                .bottom_right = if (c.radius.bottom_right > 0) @max(0, c.radius.bottom_right + s) else 0,
                .bottom_left = if (c.radius.bottom_left > 0) @max(0, c.radius.bottom_left + s) else 0,
            };
            if (!(c.blur > 0)) {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = box };
                try shape.begin();
                roundedRect(&shape, box, grown, false);
                shape.fill(c.color);
                continue;
            }
            drawShadow(&view, clip, box, fitRadii(box, grown), c.blur / 2, c.color);
        },
        .line => |c| {
            const dx = c.to.x - c.from.x;
            const dy = c.to.y - c.from.y;
            const len = @sqrt(dx * dx + dy * dy);
            if (len == 0) continue;
            // Half-width perpendicular: the line is a thin rectangle.
            const nx = -dy / len * c.width / 2;
            const ny = dx / len * c.width / 2;
            const half = c.width / 2;
            var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = .{
                .x = @min(c.from.x, c.to.x) - half,
                .y = @min(c.from.y, c.to.y) - half,
                .w = @abs(dx) + c.width,
                .h = @abs(dy) + c.width,
            } };
            try shape.begin();
            shape.moveTo(.{ .x = c.from.x + nx, .y = c.from.y + ny });
            shape.lineTo(.{ .x = c.to.x + nx, .y = c.to.y + ny });
            shape.lineTo(.{ .x = c.to.x - nx, .y = c.to.y - ny });
            shape.lineTo(.{ .x = c.from.x - nx, .y = c.from.y - ny });
            shape.close();
            shape.fill(c.color);
        },
        .image => |c| {
            if (c.width == 0 or c.height == 0) continue;
            std.debug.assert(c.pixels.len >= c.width * c.height);
            const w: f32 = @floatFromInt(c.width);
            const h: f32 = @floatFromInt(c.height);
            if (isWhole(c.rect) and c.rect.w == w and c.rect.h == h) {
                // Unscaled at whole pixels: a copy.
                const left = toPixel(c.rect.x);
                const top = toPixel(c.rect.y);
                for (0..c.height) |iy| for (0..c.width) |ix| {
                    const x = left + @as(i32, @intCast(ix)) - clip.x0;
                    const y = top + @as(i32, @intCast(iy)) - clip.y0;
                    view.blendPremultiplied(x, y, c.pixels[iy * c.width + ix]);
                };
            } else drawScaled(&view, clip, c.rect, c.width, c.height, c.pixels, c.filter);
        },
        .path => |c| try drawPath(gpa, r, &view, clip, c),
        .glyph => |c| {
            // Off the clip (a line scrolled out, outside the damage):
            // not even looked up.
            // Far off the clip (a line scrolled away): not looked up. The
            // reach is the font's em, not its stored glyph boxes, which
            // can be wrong; ink past 4 em of the origin isn't drawn when
            // its origin is off the clip.
            const s4 = 4 * @max(0, c.size);
            const cx0: f32 = @floatFromInt(clip.x0);
            const cy0: f32 = @floatFromInt(clip.y0);
            const cx1: f32 = @floatFromInt(clip.x1);
            const cy1: f32 = @floatFromInt(clip.y1);
            if (!(c.x + s4 + c.size > cx0 and c.x - s4 < cx1 and c.y + s4 > cy0 and c.y - s4 < cy1)) continue;
            const p = try glyphs.getStyled(c.font, c.glyph, c.size, c.x, c.synthetic) orelse continue;
            const top = toPixel(c.y) - p.mask.top;
            view.blendMaskRamp(p.x - clip.x0, top - clip.y0, p.mask.width, p.mask.height, p.mask.coverage, c.color, glyphs.contrast.table(c.color));
        },
    };
    if (depth != 0) return error.UnbalancedClip;
}

/// Draws a vector path: its outline rasterized within the clip, each
/// covered pixel painted with its color or gradient. A path too complex
/// to draw (`path.Error.TooComplex`) is left out, with a warning.
fn drawPath(gpa: std.mem.Allocator, r: *Rasterizer, view: *Bitmap, clip: Clip, c: path.Path) Error!void {
    // Gradients are read in the path's space: without an inverse there
    // is none to read them in (a flattened path draws nothing anyway).
    const inverse: path.Transform = if (c.paint == .solid) .identity else c.transform.inverse() orelse return;
    const cov = try pathCoverage(gpa, r, view, clip, c) orelse return;
    defer gpa.free(cov.a);
    const dx = cov.ox - clip.x0;
    const dy = cov.oy - clip.y0;
    for (0..cov.h) |cy| for (0..cov.w) |cx| {
        const a = cov.a[cy * cov.w + cx];
        if (a == 0) continue;
        const px = cov.ox + @as(i32, @intCast(cx));
        const py = cov.oy + @as(i32, @intCast(cy));
        const color = switch (c.paint) {
            .solid => |s| s,
            else => path.paintAt(c.paint, inverse, @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5),
        };
        view.blend(dx + @as(i32, @intCast(cx)), dy + @as(i32, @intCast(cy)), color, a);
    };
}

/// A path's coverage within `clip`: `w` × `h` values from (`ox`, `oy`)
/// in target pixels. Null when it covers nothing there.
const Coverage = struct { ox: i32, oy: i32, w: usize, h: usize, a: []u8 };

fn pathCoverage(gpa: std.mem.Allocator, r: *Rasterizer, view: *Bitmap, clip: Clip, c: path.Path) Error!?Coverage {
    const box = path.bounds(c) orelse return null;
    // Off the clip (outside the damage): no outline built at all.
    const cx0: f32 = @floatFromInt(clip.x0);
    const cy0: f32 = @floatFromInt(clip.y0);
    const cx1: f32 = @floatFromInt(clip.x1);
    const cy1: f32 = @floatFromInt(clip.y1);
    if (!(box.x < cx1 and box.x + box.w > cx0 and box.y < cy1 and box.y + box.h > cy0)) return null;
    var o: path.Outline = .{};
    defer o.deinit(gpa);
    path.outline(gpa, c, &o) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooComplex => {
            log.warn("a path too complex to draw ({d} points or more) was left out", .{path.max_points});
            return null;
        },
    };
    if (o.ends.items.len == 0) return null;
    var shape: Shape = .{ .gpa = gpa, .r = r, .view = view, .clip = clip, .bounds = box };
    try shape.begin();
    if (shape.empty) return null;
    var from: usize = 0;
    for (o.ends.items) |e| {
        const poly = o.points.items[from..e];
        from = e;
        shape.moveTo(poly[0]);
        for (poly[1..]) |q| shape.lineTo(q);
        shape.close();
    }
    const w = r.width;
    const h = r.height;
    const cov = try gpa.alloc(u8, w * h);
    r.coverageRule(cov, c.stroke == null and c.rule == .even_odd);
    return .{ .ox = shape.ox, .oy = shape.oy, .w = w, .h = h, .a = cov };
}

/// Draws an image scaled into `rect`: each target pixel whose center is
/// inside samples the image at the matching point (`linear`: between
/// the four nearest pixels), or, shrunk by more than 2×, averages every
/// image pixel it covers, so none is skipped. Pixels are mixed in linear
/// light, as the renderer blends.
// ponytail: the average reads every covered pixel each time it's drawn:
// a large image drawn small costs its whole size per redraw. A mip chain
// cached per image (hashed, as damage does) if that shows.
fn drawScaled(view: *Bitmap, clip: Clip, rect: DrawList.Rect, width: usize, height: usize, pixels: []const u32, filter: DrawList.Filter) void {
    if (!(rect.w > 0 and rect.h > 0)) return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    // Pixel x's center is x + 0.5: inside when rect.x <= x + 0.5 < right.
    const x0 = @max(clip.x0, toPixel(@ceil(rect.x - 0.5)));
    const y0 = @max(clip.y0, toPixel(@ceil(rect.y - 0.5)));
    const x1 = @min(clip.x1, toPixel(@ceil(rect.x + rect.w - 0.5)));
    const y1 = @min(clip.y1, toPixel(@ceil(rect.y + rect.h - 0.5)));
    const sx = w / rect.w;
    const sy = h / rect.h;
    // A rect so thin the scale overflows covers no pixel center anyway.
    if (!std.math.isFinite(sx) or !std.math.isFinite(sy)) return;
    const average = filter == .linear and (sx > 2 or sy > 2);
    var y = y0;
    while (y < y1) : (y += 1) {
        if (average) {
            const down: Taps = .init((@as(f32, @floatFromInt(y)) - rect.y) * sy, sy, height);
            var x = x0;
            while (x < x1) : (x += 1) {
                const across: Taps = .init((@as(f32, @floatFromInt(x)) - rect.x) * sx, sx, width);
                view.blendPremultiplied(x - clip.x0, y - clip.y0, averaged(pixels, width, across, down));
            }
            continue;
        }
        // Where the pixel center falls in the image, in image pixels.
        const v = (@as(f32, @floatFromInt(y)) + 0.5 - rect.y) * sy;
        var x = x0;
        while (x < x1) : (x += 1) {
            const u = (@as(f32, @floatFromInt(x)) + 0.5 - rect.x) * sx;
            const px = switch (filter) {
                .nearest => pixels[index(v, height) * width + index(u, width)],
                .linear => bilinear(pixels, width, height, u - 0.5, v - 0.5),
            };
            view.blendPremultiplied(x - clip.x0, y - clip.y0, px);
        }
    }
}

/// The image pixel at position `p` (in pixels) of a row or column of `n`.
fn index(p: f32, n: usize) usize {
    // Clamped again as an integer: past 2^24, n - 1 as f32 can round up.
    const i: usize = @intFromFloat(std.math.clamp(@floor(p), 0, @as(f32, @floatFromInt(n - 1))));
    return @min(i, n - 1);
}

/// The four pixels around (`u`, `v`), pixel centers at whole numbers,
/// weighted by how close each is; edges repeat.
fn bilinear(pixels: []const u32, width: usize, height: usize, u: f32, v: f32) u32 {
    const fu = @floor(u);
    const fv = @floor(v);
    const tu = u - fu;
    const tv = v - fv;
    const last_x: f32 = @floatFromInt(width - 1);
    const last_y: f32 = @floatFromInt(height - 1);
    const xa: usize = @min(width - 1, @as(usize, @intFromFloat(std.math.clamp(fu, 0, last_x))));
    const xb: usize = @min(width - 1, @as(usize, @intFromFloat(std.math.clamp(fu + 1, 0, last_x))));
    const ya: usize = @min(height - 1, @as(usize, @intFromFloat(std.math.clamp(fv, 0, last_y))));
    const yb: usize = @min(height - 1, @as(usize, @intFromFloat(std.math.clamp(fv + 1, 0, last_y))));
    var m: Mix = .{};
    m.add(pixels[ya * width + xa], (1 - tu) * (1 - tv));
    m.add(pixels[ya * width + xb], tu * (1 - tv));
    m.add(pixels[yb * width + xa], (1 - tu) * tv);
    m.add(pixels[yb * width + xb], tu * tv);
    return m.pixel();
}

/// The image pixels one target pixel reads along one axis, with their
/// weights: shrunk by more than 2×, all those its footprint covers
/// (weighted by how much of each is inside); else the two nearest its
/// center (bilinear), edges repeating.
const Taps = struct {
    box: bool,
    from: f32 = 0,
    to: f32 = 0,
    at: usize,
    end: usize,
    pair: [2]usize = .{ 0, 0 },
    pair_w: [2]f32 = .{ 0, 0 },

    const Tap = struct { i: usize, w: f32 };

    /// For a target pixel starting at `start` (image pixels) and `scale`
    /// image pixels wide, in a row or column of `n`.
    fn init(start: f32, scale: f32, n: usize) Taps {
        const len: f32 = @floatFromInt(n);
        if (scale > 2) {
            const from = std.math.clamp(start, 0, len);
            const to = std.math.clamp(start + scale, from, len);
            const first = index(from, n);
            return .{ .box = true, .from = from, .to = to, .at = first, .end = @max(first + 1, @min(n, @as(usize, @intFromFloat(@ceil(to))))) };
        }
        const c = start + scale / 2 - 0.5; // the center, pixel centers at whole numbers
        const f = @floor(c);
        const t = std.math.clamp(c - f, 0, 1);
        return .{ .box = false, .at = 0, .end = 2, .pair = .{ index(f, n), index(f + 1, n) }, .pair_w = .{ 1 - t, t } };
    }

    fn next(t: *Taps) ?Tap {
        if (t.at >= t.end) return null;
        defer t.at += 1;
        if (!t.box) return .{ .i = t.pair[t.at], .w = t.pair_w[t.at] };
        const fi: f32 = @floatFromInt(t.at);
        return .{ .i = t.at, .w = @max(0, @min(t.to, fi + 1) - @max(t.from, fi)) };
    }
};

/// The image filtered at one target pixel: the taps across times the
/// taps down.
fn averaged(pixels: []const u32, width: usize, across: Taps, down: Taps) u32 {
    var m: Mix = .{};
    var ys = down;
    while (ys.next()) |y| {
        var xs = across;
        while (xs.next()) |x| m.add(pixels[y.i * width + x.i], x.w * y.w);
    }
    return m.pixel();
}

/// Premultiplied sRGB pixels mixed by weight in linear light (sums in
/// f64: a huge shrink adds millions of them): colors
/// decoded to light and weighted by their alpha, so transparent pixels
/// add no color and dark ones don't darken their neighbors' mix.
const Mix = struct {
    light: [3]f64 = .{ 0, 0, 0 },
    alpha: f64 = 0,
    weight: f64 = 0,

    fn add(m: *Mix, px: u32, weight: f32) void {
        const wt: f64 = weight;
        m.weight += wt;
        const a: u32 = px >> 24;
        if (a == 0 or !(weight > 0)) return;
        const af: f64 = @floatFromInt(a);
        m.alpha += af * wt;
        for (0..3) |ch| {
            const shift: u5 = @intCast(16 - 8 * ch);
            const v = (px >> shift) & 0xff;
            const straight: u8 = @intCast(@min(255, (v * 255 + a / 2) / a));
            m.light[ch] += @as(f64, @floatFromInt(srgb.decode(straight))) * af * wt;
        }
    }

    fn pixel(m: Mix) u32 {
        if (!(m.alpha > 0 and m.weight > 0)) return 0;
        const a = std.math.clamp(m.alpha / m.weight, 0, 255);
        var out: u32 = @as(u32, @intFromFloat(@round(a))) << 24;
        for (0..3) |ch| {
            const shift: u5 = @intCast(16 - 8 * ch);
            const light = std.math.clamp(@round(m.light[ch] / m.alpha), 0, @as(f64, @floatFromInt(srgb.linear_max)));
            const s: f64 = @floatFromInt(srgb.encode(@intFromFloat(light)));
            out |= @as(u32, @intFromFloat(@round(s * a / 255))) << shift;
        }
        return out;
    }
};

/// Draws a blurred rounded rect: the rect's coverage convolved with a
/// Gaussian of `sigma`, worked out per pixel instead of blurring pixels.
/// Evan Wallace's method (https://madebyevan.com/shaders/fast-rounded-rectangle-shadows/):
/// across x the blurred coverage of one row of the rect is exact (a
/// difference of two error functions); down y it is summed over four
/// rows within 3 sigma, each weighted by the Gaussian.
// ponytail: four samples down y: close for shadows (blurry by nature);
// sample more if large blurs show bands.
fn drawShadow(view: *Bitmap, clip: Clip, box: DrawList.Rect, radii: DrawList.Radii, sigma: f32, color: Color) void {
    const reach = 3 * sigma;
    const x0 = @max(clip.x0, toPixel(@floor(box.x - reach)));
    const y0 = @max(clip.y0, toPixel(@floor(box.y - reach)));
    const x1 = @min(clip.x1, toPixel(@ceil(box.x + box.w + reach)));
    const y1 = @min(clip.y1, toPixel(@ceil(box.y + box.h + reach)));
    const half_w = box.w / 2;
    const half_h = box.h / 2;
    const cx = box.x + half_w;
    const cy = box.y + half_h;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            // Pixel center, from the box's center.
            const px = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const py = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            const a = shadowAt(px, py, half_w, half_h, radii, sigma);
            const cov: u8 = @intFromFloat(std.math.clamp(@round(a * 255), 0, 255));
            if (cov != 0) view.blend(x - clip.x0, y - clip.y0, color, cov);
        }
    }
}

/// How much of a box of half size (`hw`, `hh`) with corners `radii`
/// (fitted to it), centered at 0, covers the point (`px`, `py`) once
/// blurred.
fn shadowAt(px: f32, py: f32, hw: f32, hh: f32, radii: DrawList.Radii, sigma: f32) f32 {
    // Only rows within 3 sigma of the point add anything.
    const start = std.math.clamp(-3 * sigma, py - hh, py + hh);
    const end = std.math.clamp(3 * sigma, py - hh, py + hh);
    const step = (end - start) / 4;
    var dy = start + step / 2;
    var total: f32 = 0;
    for (0..4) |_| {
        total += shadowRow(px, py - dy, hw, hh, radii, sigma) * gaussian(dy, sigma) * step;
        dy += step;
    }
    return total;
}

/// The blurred coverage across x of the box's row at `y`: from its left
/// end to its right end, each pulled in where its corner curves.
fn shadowRow(x: f32, y: f32, hw: f32, hh: f32, radii: DrawList.Radii, sigma: f32) f32 {
    const left = -hw + inset(y, hh, radii.top_left, radii.bottom_left);
    const right = hw - inset(y, hh, radii.top_right, radii.bottom_right);
    if (!(left < right)) return 0;
    const k = @sqrt(0.5) / sigma;
    return 0.5 * (erf((x - left) * k) - erf((x - right) * k));
}

/// How far a corner of radius `top` (above) or `bottom` (below) pulls a
/// side in at row `y` of a box of half height `hh`. Fitted radii on one
/// side add up to at most the side, so their rows never overlap.
fn inset(y: f32, hh: f32, top: f32, bottom: f32) f32 {
    const r, const from_center = if (y < -hh + top)
        .{ top, -hh + top - y }
    else if (y > hh - bottom)
        .{ bottom, y - (hh - bottom) }
    else
        return 0;
    return r - @sqrt(@max(0, r * r - from_center * from_center));
}

fn gaussian(x: f32, sigma: f32) f32 {
    return @exp(-(x * x) / (2 * sigma * sigma)) / (@sqrt(2 * std.math.pi) * sigma);
}

/// The error function, within 5e-4 (Abramowitz and Stegun 7.1.27).
fn erf(x: f32) f32 {
    const a = @abs(x);
    var t = 1 + (0.278393 + (0.230389 + (0.000972 + 0.078108 * a) * a) * a) * a;
    t *= t;
    const v = 1 - 1 / (t * t);
    return if (x < 0) -v else v;
}

/// Current clip in target pixels, [x0, x1) × [y0, y1).
const Clip = damage.Area;

/// Most groups open at once.
const max_groups = 16;

/// Pixels drawn into, and where they sit in the target.
const Surface = struct {
    bmp: Bitmap,
    ox: i32,
    oy: i32,

    /// The part of it inside `c` (target pixels).
    fn view(s: Surface, c: Clip) Bitmap {
        return s.bmp.view(c.x0 - s.ox, c.y0 - s.oy, c.x1 - s.ox, c.y1 - s.oy);
    }
};

/// A clip stack entry: what to go back to at the pop.
const Pushed = struct {
    clip: Clip,
    edges: damage.Edges,
    /// Pushed by push_group, popped by pop_group.
    group: bool,
    soft: ?Soft,
};

/// A soft clip: its pixels, its coverage of their edges and where what
/// its edge pixels held before it starts in the saved pixels (in `Ring`
/// order).
const Soft = struct { span: Clip, cov: EdgeCoverage, start: usize };

/// A clip's coverage (0..255) of the first and last column and row of
/// the pixels it touches; every pixel between is wholly inside.
const EdgeCoverage = struct {
    x0: u8,
    y0: u8,
    x1: u8,
    y1: u8,

    /// The coverage of pixel `p` on the edge of `span`.
    fn at(c: EdgeCoverage, span: Clip, p: Ring.Point) u8 {
        const mx: u32 = if (p.x == span.x0) c.x0 else if (p.x == span.x1 - 1) c.x1 else 255;
        const my: u32 = if (p.y == span.y0) c.y0 else if (p.y == span.y1 - 1) c.y1 else 255;
        return @intCast((mx * my + 127) / 255);
    }
};

/// How much of each edge pixel of `span` the clip `e` covers, beyond what
/// `outer` (the clip around it, whose own soft edges are mixed back at
/// its pop) covers there: the ratio of the two, so nested clips sharing
/// an edge cover it once. Null when that's all of every edge pixel
/// (whole-pixel edges, the same edges as `outer`'s, or edges outside
/// `span`, the area drawn): then it's a plain clip.
fn edgeCoverage(e: damage.Edges, outer: damage.Edges, span: Clip) ?EdgeCoverage {
    if (span.x0 >= span.x1 or span.y0 >= span.y1) return null;
    const ratio = struct {
        fn f(lo: f32, hi: f32, out_lo: f32, out_hi: f32, px: i32) u8 {
            const p: f32 = @floatFromInt(px);
            const in = std.math.clamp(@min(p + 1, hi) - @max(p, lo), 0, 1);
            const out = std.math.clamp(@min(p + 1, out_hi) - @max(p, out_lo), 0, 1);
            if (!(out > 0)) return 0;
            return @intFromFloat(@round(255 * std.math.clamp(in / out, 0, 1)));
        }
    }.f;
    const c: EdgeCoverage = .{
        .x0 = ratio(e.x0, e.x1, outer.x0, outer.x1, span.x0),
        .x1 = ratio(e.x0, e.x1, outer.x0, outer.x1, span.x1 - 1),
        .y0 = ratio(e.y0, e.y1, outer.y0, outer.y1, span.y0),
        .y1 = ratio(e.y0, e.y1, outer.y0, outer.y1, span.y1 - 1),
    };
    return if (c.x0 == 255 and c.x1 == 255 and c.y0 == 255 and c.y1 == 255) null else c;
}

/// The pixels around the edge of a (non-empty) span: its top and bottom
/// rows, then its left and right columns between them, each once.
const Ring = struct {
    span: Clip,
    x: i32 = 0,
    y: i32 = 0,
    started: bool = false,

    const Point = struct { x: i32, y: i32 };

    fn next(it: *Ring) ?Point {
        const s = it.span;
        if (!it.started) {
            it.started = true;
            it.x = s.x0;
            it.y = s.y0;
            return .{ .x = it.x, .y = it.y };
        }
        const full_row = it.y == s.y0 or it.y == s.y1 - 1;
        if (full_row and it.x + 1 < s.x1) {
            it.x += 1;
        } else if (!full_row and it.x == s.x0 and s.x1 - 1 > s.x0) {
            it.x = s.x1 - 1;
        } else {
            it.y += 1;
            if (it.y >= s.y1) return null;
            it.x = s.x0;
        }
        return .{ .x = it.x, .y = it.y };
    }
};

/// How many pixels a `Ring` around `span` visits.
fn ringLen(span: Clip) usize {
    const w: usize = @intCast(span.x1 - span.x0);
    const h: usize = @intCast(span.y1 - span.y0);
    if (h <= 2 or w <= 2) return w * h;
    return 2 * w + 2 * (h - 2);
}

/// An open group: its layer (premultiplied, `area`'s size) and what was
/// drawn into before it.
const Group = struct {
    prev: Surface,
    pixels: []u32,
    area: Clip,
    opacity: u8,
    clip: ?path.Path,
};

/// Puts a group's layer on `dst`: each pixel at the group's opacity,
/// times the clip path's coverage there.
fn composite(gpa: std.mem.Allocator, r: *Rasterizer, dst: Surface, g: Group) Error!void {
    const w: usize = @intCast(g.area.x1 - g.area.x0);
    const h: usize = @intCast(g.area.y1 - g.area.y0);
    if (w == 0 or h == 0 or g.opacity == 0) return;
    var view = dst.view(g.area);
    var cov: ?Coverage = null;
    defer if (cov) |c| gpa.free(c.a);
    if (g.clip) |cp| cov = try pathCoverage(gpa, r, &view, g.area, cp) orelse return;
    for (0..h) |y| for (0..w) |x| {
        const src = g.pixels[y * w + x];
        const a: u8 = @intCast(src >> 24);
        if (a == 0) continue;
        var m: u32 = g.opacity;
        if (cov) |c| {
            const px = g.area.x0 + @as(i32, @intCast(x)) - c.ox;
            const py = g.area.y0 + @as(i32, @intCast(y)) - c.oy;
            if (px < 0 or py < 0 or px >= c.w or py >= c.h) continue;
            m = (m * c.a[@as(usize, @intCast(py)) * c.w + @as(usize, @intCast(px))] + 127) / 255;
        }
        if (m == 0) continue;
        const un = struct {
            fn f(v: u32, alpha: u8) u8 {
                return @intCast(@min(255, ((v & 0xff) * 255 + alpha / 2) / alpha));
            }
        }.f;
        view.blend(@intCast(x), @intCast(y), .{ .r = un(src >> 16, a), .g = un(src >> 8, a), .b = un(src, a), .a = a }, @intCast(m));
    };
}

fn toPixel(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

fn isWhole(rc: DrawList.Rect) bool {
    return @round(rc.x) == rc.x and @round(rc.y) == rc.y and @round(rc.w) == rc.w and @round(rc.h) == rc.h;
}

/// Pixel-aligned rectangles need no rasterizer: just fill the pixels.
fn fillAligned(view: *Bitmap, clip: Clip, rc: DrawList.Rect, color: Color) void {
    const x0 = @max(clip.x0, toPixel(rc.x)) - clip.x0;
    const y0 = @max(clip.y0, toPixel(rc.y)) - clip.y0;
    const x1 = @min(clip.x1, toPixel(rc.x + rc.w)) - clip.x0;
    const y1 = @min(clip.y1, toPixel(rc.y + rc.h)) - clip.y0;
    view.fillRect(x0, y0, x1, y1, color);
}

/// A big rounded rect (or its border, `width` wide) with whole-pixel
/// edges, drawn as the rasterizer would but only rasterized in its
/// corner squares: the straight parts between them are whole pixels,
/// filled directly. A window-sized rect costs its corners, not its area.
/// False, drawing nothing, when it doesn't qualify (small, fractional
/// edges, corner squares that meet): then it's rasterized whole.
fn cornersOnly(gpa: std.mem.Allocator, r: *Rasterizer, view: *Bitmap, clip: Clip, rc: DrawList.Rect, radius: DrawList.Radii, width: ?f32, color: Color) error{OutOfMemory}!bool {
    if (!isWhole(rc) or rc.w * rc.h < 64 * 64) return false;
    const bw = width orelse 0;
    if (width != null and (!(bw >= 1) or @round(bw) != bw or !(rc.w > 2 * bw and rc.h > 2 * bw))) return false;
    const fr = fitRadii(rc, radius);
    // Corners past any canvas: the whole-shape path (no i32 overflow).
    const most: f32 = 1 << 20;
    if (!(bw <= most and fr.top_left <= most and fr.top_right <= most and fr.bottom_right <= most and fr.bottom_left <= most)) return false;
    // Each corner's square: its radius, and the border's width, rounded up.
    const size = struct {
        fn f(v: f32, w: f32) i32 {
            return @intFromFloat(@ceil(@max(v, w)));
        }
    }.f;
    const tl = size(fr.top_left, bw);
    const tr = size(fr.top_right, bw);
    const br = size(fr.bottom_right, bw);
    const bl = size(fr.bottom_left, bw);
    const x0 = toPixel(rc.x);
    const y0 = toPixel(rc.y);
    const x1 = toPixel(rc.x + rc.w);
    const y1 = toPixel(rc.y + rc.h);
    const w = x1 - x0;
    const h = y1 - y0;
    // No two corner squares may meet, opposite ones included, or the
    // pixels they share would be blended twice.
    const side = @min(w, h);
    if (tl + tr >= w or bl + br >= w or tl + bl >= h or tr + br >= h or tl + br >= side or tr + bl >= side) return false;
    const squares = [4]Clip{
        .{ .x0 = x0, .y0 = y0, .x1 = x0 + tl, .y1 = y0 + tl },
        .{ .x0 = x1 - tr, .y0 = y0, .x1 = x1, .y1 = y0 + tr },
        .{ .x0 = x1 - br, .y0 = y1 - br, .x1 = x1, .y1 = y1 },
        .{ .x0 = x0, .y0 = y1 - bl, .x1 = x0 + bl, .y1 = y1 },
    };
    for (squares) |q| {
        const sub: Clip = .{ .x0 = @max(clip.x0, q.x0), .y0 = @max(clip.y0, q.y0), .x1 = @min(clip.x1, q.x1), .y1 = @min(clip.y1, q.y1) };
        if (sub.x1 <= sub.x0 or sub.y1 <= sub.y0) continue;
        // The whole outline, on a canvas the size of the square.
        var sub_view = view.view(sub.x0 - clip.x0, sub.y0 - clip.y0, sub.x1 - clip.x0, sub.y1 - clip.y0);
        var shape: Shape = .{ .gpa = gpa, .r = r, .view = &sub_view, .clip = sub, .bounds = rc };
        try shape.begin();
        roundedRect(&shape, rc, radius, false);
        if (width) |bwid| {
            const in: DrawList.Rect = .{ .x = rc.x + bwid, .y = rc.y + bwid, .w = rc.w - 2 * bwid, .h = rc.h - 2 * bwid };
            roundedRect(&shape, in, innerRadii(rc, radius, bwid), true);
        }
        shape.fill(color);
    }
    const fill = struct {
        fn f(v: *Bitmap, c: Clip, ax: i32, ay: i32, bx: i32, by: i32, col: Color) void {
            // Cut to the clip while whole: far off the canvas, an f32
            // can't hold every edge exactly (the band would overlap a
            // corner).
            const lx = @max(ax, c.x0);
            const ly = @max(ay, c.y0);
            const hx = @min(bx, c.x1);
            const hy = @min(by, c.y1);
            if (hx <= lx or hy <= ly) return;
            fillAligned(v, c, .{ .x = @floatFromInt(lx), .y = @floatFromInt(ly), .w = @floatFromInt(hx - lx), .h = @floatFromInt(hy - ly) }, col);
        }
    }.f;
    if (width != null) {
        // The four straight sides between the corner squares.
        const b: i32 = @intFromFloat(bw);
        fill(view, clip, x0 + tl, y0, x1 - tr, y0 + b, color);
        fill(view, clip, x0 + bl, y1 - b, x1 - br, y1, color);
        fill(view, clip, x0, y0 + tl, x0 + b, y1 - bl, color);
        fill(view, clip, x1 - b, y0 + tr, x1, y1 - br, color);
        return true;
    }
    // Everything but the corner squares, in bands between their edges.
    var ys = [_]i32{ y0, y0 + tl, y0 + tr, y1 - bl, y1 - br, y1 };
    std.mem.sort(i32, &ys, {}, std.sort.asc(i32));
    for (ys[0 .. ys.len - 1], ys[1..]) |ya, yb| {
        if (yb <= ya) continue;
        const left = if (yb <= y0 + tl) tl else if (ya >= y1 - bl) bl else 0;
        const right = if (yb <= y0 + tr) tr else if (ya >= y1 - br) br else 0;
        fill(view, clip, x0 + left, ya, x1 - right, yb, color);
    }
    return true;
}

/// One filled outline: rasterized on a canvas covering its bounds
/// within the clip, then blended into the clipped view.
const Shape = struct {
    gpa: std.mem.Allocator,
    r: *Rasterizer,
    view: *Bitmap,
    clip: Clip,
    bounds: DrawList.Rect,
    // Canvas origin in target pixels, and its size.
    ox: i32 = 0,
    oy: i32 = 0,
    empty: bool = false,
    start: Rasterizer.Point = undefined,
    cur: Rasterizer.Point = undefined,

    fn begin(s: *Shape) error{OutOfMemory}!void {
        const x0 = @max(s.clip.x0, @as(i32, @intFromFloat(@floor(std.math.clamp(s.bounds.x, -1e9, 1e9)))));
        const y0 = @max(s.clip.y0, @as(i32, @intFromFloat(@floor(std.math.clamp(s.bounds.y, -1e9, 1e9)))));
        const x1 = @min(s.clip.x1, @as(i32, @intFromFloat(@ceil(std.math.clamp(s.bounds.x + s.bounds.w, -1e9, 1e9)))));
        const y1 = @min(s.clip.y1, @as(i32, @intFromFloat(@ceil(std.math.clamp(s.bounds.y + s.bounds.h, -1e9, 1e9)))));
        s.empty = x1 <= x0 or y1 <= y0;
        if (s.empty) return;
        s.ox = x0;
        s.oy = y0;
        try s.r.reset(s.gpa, @intCast(x1 - x0), @intCast(y1 - y0));
    }
    fn map(s: *const Shape, p: DrawList.Point) Rasterizer.Point {
        return .{ .x = p.x - @as(f32, @floatFromInt(s.ox)), .y = p.y - @as(f32, @floatFromInt(s.oy)) };
    }
    fn moveTo(s: *Shape, p: DrawList.Point) void {
        s.start = s.map(p);
        s.cur = s.start;
    }
    fn lineTo(s: *Shape, p: DrawList.Point) void {
        const q = s.map(p);
        if (!s.empty) s.r.line(s.cur, q);
        s.cur = q;
    }
    fn quadTo(s: *Shape, c: DrawList.Point, p: DrawList.Point) void {
        const q = s.map(p);
        if (!s.empty) s.r.quad(s.cur, s.map(c), q);
        s.cur = q;
    }
    fn close(s: *Shape) void {
        if (!s.empty) s.r.line(s.cur, s.start);
        s.cur = s.start;
    }
    fn fill(s: *Shape, color: Color) void {
        if (!s.empty) s.r.fill(s.view, s.ox - s.clip.x0, s.oy - s.clip.y0, color);
    }
};

/// Rectangle with circular corners, clockwise (y down), or
/// counter-clockwise when `reverse` (for holes).
fn roundedRect(s: *Shape, rc: DrawList.Rect, radius: DrawList.Radii, reverse: bool) void {
    const r = fitRadii(rc, radius);
    // Corner centers, radius, and the angle (degrees, y down) each arc
    // starts at.
    const corners = [4][4]f32{
        .{ rc.x + rc.w - r.top_right, rc.y + r.top_right, r.top_right, -90 },
        .{ rc.x + rc.w - r.bottom_right, rc.y + rc.h - r.bottom_right, r.bottom_right, 0 },
        .{ rc.x + r.bottom_left, rc.y + rc.h - r.bottom_left, r.bottom_left, 90 },
        .{ rc.x + r.top_left, rc.y + r.top_left, r.top_left, 180 },
    };
    for (0..4) |i| {
        const c = corners[if (reverse) 3 - i else i];
        const a0 = if (reverse) c[3] + 90 else c[3];
        const a1 = if (reverse) c[3] else c[3] + 90;
        arc(s, c[0], c[1], c[2], a0, a1, i == 0);
    }
    s.close();
}

/// Radii no smaller than 0, scaled down together so the two on each side
/// fit along it (CSS backgrounds 3, "Overlapping Curves"). Infinite radii
/// make a pill; NaN ones are square.
fn fitRadii(rc: DrawList.Rect, radius: DrawList.Radii) DrawList.Radii {
    // An infinite radius would turn the scaling below into inf * 0 =
    // NaN: cap it at a finite one so big that it still takes the whole
    // side, and finite neighbours shrink to nothing next to it.
    const clamp = struct {
        fn f(v: f32) f32 {
            return if (v > 0) @min(v, 1e30) else 0; // NaN fails `>`
        }
    }.f;
    var r: DrawList.Radii = .{
        .top_left = clamp(radius.top_left),
        .top_right = clamp(radius.top_right),
        .bottom_right = clamp(radius.bottom_right),
        .bottom_left = clamp(radius.bottom_left),
    };
    var f: f32 = 1;
    for ([_][2]f32{
        .{ rc.w, r.top_left + r.top_right },
        .{ rc.w, r.bottom_left + r.bottom_right },
        .{ rc.h, r.top_left + r.bottom_left },
        .{ rc.h, r.top_right + r.bottom_right },
    }) |side| {
        if (side[1] > 0) f = @min(f, @max(0, side[0]) / side[1]);
    }
    r.top_left *= f;
    r.top_right *= f;
    r.bottom_right *= f;
    r.bottom_left *= f;
    return r;
}

/// A border's inner corner radii: the outer ones as fitted to `rc`, less
/// the border's `width`.
fn innerRadii(rc: DrawList.Rect, radius: DrawList.Radii, width: f32) DrawList.Radii {
    const r = fitRadii(rc, radius);
    return .{
        .top_left = @max(0, r.top_left - width),
        .top_right = @max(0, r.top_right - width),
        .bottom_right = @max(0, r.bottom_right - width),
        .bottom_left = @max(0, r.bottom_left - width),
    };
}

/// Circular arc as two quadratic curves (off by at most 0.32% of the radius).
fn arc(s: *Shape, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, first: bool) void {
    const deg = std.math.pi / 180.0;
    const p0: DrawList.Point = .{ .x = cx + rad * @cos(a0 * deg), .y = cy + rad * @sin(a0 * deg) };
    if (first) s.moveTo(p0) else s.lineTo(p0);
    if (rad == 0) return;
    const step = (a1 - a0) / 2;
    // A quadratic's control point sits where the tangents at both ends
    // meet: on the middle angle, at radius / cos(half the sweep).
    const reach = rad / @cos(step / 2 * deg);
    for (0..2) |k| {
        const a = a0 + step * @as(f32, @floatFromInt(k));
        const m = (a + step / 2) * deg;
        const e = (a + step) * deg;
        s.quadTo(.{ .x = cx + reach * @cos(m), .y = cy + reach * @sin(m) }, .{ .x = cx + rad * @cos(e), .y = cy + rad * @sin(e) });
    }
}

const testing = std.testing;
const TestFont = @import("../font/test_font.zig").TestFont;
const Font = @import("../font/Font.zig");
const golden = @import("golden.zig");

const white = Color.hex(0xffffff);
const black: u32 = 0xff000000;
const W = 8;

/// Renders `cmds` onto an 8×8 black bitmap; returns its pixels.
fn draw(cmds: []const DrawList.Command) ![W * W]u32 {
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    try drawInto(&b, cmds);
    return px;
}

/// Renders `cmds` onto `b` with the test font as font 0.
fn drawInto(b: *Bitmap, cmds: []const DrawList.Command) !void {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    try render(testing.allocator, cmds, b, &r, &cache);
}

/// A gray pixel's level.
fn level8(px: u32) u8 {
    return @truncate(px);
}

fn at(px: [W * W]u32, x: usize, y: usize) u32 {
    return px[y * W + x];
}

/// Whole rows as text: '#' white, '.' black, '+' anything between.
fn rows(px: [W * W]u32) [W * (W + 1)]u8 {
    var out: [W * (W + 1)]u8 = undefined;
    for (0..W) |y| {
        for (0..W) |x| out[y * (W + 1) + x] = switch (at(px, x, y)) {
            0xffffffff => '#',
            black => '.',
            else => '+',
        };
        out[y * (W + 1) + W] = '\n';
    }
    return out;
}

test "pixel-aligned rect" {
    const px = try draw(&.{.{ .rect = .{ .rect = .{ .x = 2, .y = 1, .w = 3, .h = 2 }, .color = white } }});
    try testing.expectEqualStrings(
        "........\n" ++
            "..###...\n" ++
            "..###...\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "fractional rect edges are anti-aliased" {
    const px = try draw(&.{.{ .rect = .{ .rect = .{ .x = 1.5, .y = 0, .w = 1, .h = 1 }, .color = white } }});
    // Half coverage of white over black in linear light (see Bitmap tests).
    try testing.expectEqual(0xffbcbcbc, at(px, 1, 0));
    try testing.expectEqual(0xffbcbcbc, at(px, 2, 0));
}

test "rounded rect has soft, symmetric corners" {
    const px = try draw(&.{.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white, .radius = .all(4) } }});
    try testing.expect(at(px, 0, 0) & 0xff < 0x40); // corner mostly outside
    try testing.expectEqual(0xffffffff, at(px, 4, 4));
    try testing.expect(at(px, 0, 4) & 0xff > 0xf0); // radius 4 makes a circle: ~97% covered here
    try testing.expectEqual(at(px, 0, 0), at(px, 7, 7));
    try testing.expectEqual(at(px, 1, 0), at(px, 0, 1));
    try testing.expectEqual(at(px, 6, 0), at(px, 1, 0));
}

/// Draws `cmd` into a w × h bitmap (dark gray, so blends show) both as
/// `render` does and as one shape rasterized whole, and checks the two
/// match; returns the canvas size `render` rasterized at most.
fn sameAsWhole(cmd: DrawList.Command, w: usize, h: usize, clip: ?DrawList.Rect) !usize {
    const gpa = testing.allocator;
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const a = try gpa.alloc(u32, w * h);
    defer gpa.free(a);
    const b = try gpa.alloc(u32, w * h);
    defer gpa.free(b);
    var ba: Bitmap = .{ .pixels = a, .width = @intCast(w), .height = @intCast(h), .stride = w };
    var bb: Bitmap = .{ .pixels = b, .width = @intCast(w), .height = @intCast(h), .stride = w };
    ba.clear(.hex(0x202020));
    bb.clear(.hex(0x202020));
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cmds: [3]DrawList.Command = undefined;
    var n: usize = 0;
    if (clip) |c| {
        cmds[n] = .{ .push_clip = c };
        n += 1;
    }
    cmds[n] = cmd;
    n += 1;
    if (clip != null) {
        cmds[n] = .pop_clip;
        n += 1;
    }
    try render(gpa, cmds[0..n], &ba, &r, &cache);
    const most = r.width * r.height;
    // The reference: the whole outline on one canvas.
    var view = bb.view(0, 0, @intCast(w), @intCast(h));
    var cl: Clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) };
    if (clip) |c| cl = .{ .x0 = toPixel(c.x), .y0 = toPixel(c.y), .x1 = toPixel(c.x + c.w), .y1 = toPixel(c.y + c.h) };
    view = bb.view(cl.x0, cl.y0, cl.x1, cl.y1);
    switch (cmd) {
        .rect => |c| {
            var shape: Shape = .{ .gpa = gpa, .r = &r, .view = &view, .clip = cl, .bounds = c.rect };
            try shape.begin();
            roundedRect(&shape, c.rect, c.radius, false);
            shape.fill(c.color);
        },
        .border => |c| {
            var shape: Shape = .{ .gpa = gpa, .r = &r, .view = &view, .clip = cl, .bounds = c.rect };
            try shape.begin();
            roundedRect(&shape, c.rect, c.radius, false);
            const in: DrawList.Rect = .{ .x = c.rect.x + c.width, .y = c.rect.y + c.width, .w = c.rect.w - 2 * c.width, .h = c.rect.h - 2 * c.width };
            if (in.w > 0 and in.h > 0) roundedRect(&shape, in, innerRadii(c.rect, c.radius, c.width), true);
            shape.fill(c.color);
        },
        else => unreachable,
    }
    for (a, b, 0..) |x, y, k| if (x != y) {
        std.debug.print("pixel {d},{d}: {x} drawn, {x} whole\n", .{ k % w, k / w, x, y });
        return error.TestExpectedEqual;
    };
    return most;
}

test "big rounded rects and borders: the inside filled, only the corners rasterized, the same pixels" {
    const red: Color = .hex(0xe04040);
    const glass: Color = .hexa(0x40a0e080);
    for ([_]Color{ red, glass }) |color| {
        for ([_]DrawList.Radii{ .all(12), .{ .top_left = 30, .top_right = 0, .bottom_right = 7.5, .bottom_left = 2 }, .all(0.5) }) |radius| {
            const rc: DrawList.Rect = .{ .x = 10, .y = 6, .w = 300, .h = 200 };
            for ([_]?DrawList.Rect{ null, .{ .x = 0, .y = 50, .w = 120, .h = 300 } }) |clip| {
                const most = try sameAsWhole(.{ .rect = .{ .rect = rc, .color = color, .radius = radius } }, 330, 220, clip);
                try testing.expect(most <= 32 * 32);
                const most_b = try sameAsWhole(.{ .border = .{ .rect = rc, .color = color, .radius = radius, .width = 2 } }, 330, 220, clip);
                try testing.expect(most_b <= 32 * 32);
            }
        }
    }
    // A pill: its corners meet, so it's rasterized whole, as before.
    _ = try sameAsWhole(.{ .rect = .{ .rect = .{ .x = 10, .y = 10, .w = 200, .h = 40 }, .color = red, .radius = .all(20) } }, 220, 60, null);
    // Opposite corners whose squares overlap, translucent: each pixel
    // blended once.
    const diagonal: DrawList.Radii = .{ .top_left = 60, .bottom_right = 60 };
    const sea: Color = .hexa(0x40a0e080);
    _ = try sameAsWhole(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = sea, .radius = diagonal } }, 110, 110, null);
    _ = try sameAsWhole(.{ .border = .{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = sea, .radius = diagonal, .width = 30 } }, 110, 110, null);
}

test "border leaves the inside alone" {
    const px = try draw(&.{.{ .border = .{ .rect = .{ .x = 1, .y = 1, .w = 6, .h = 6 }, .color = white, .width = 1 } }});
    try testing.expectEqualStrings(
        "........\n" ++
            ".######.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".######.\n" ++
            "........\n",
        &rows(px),
    );
}

test "line" {
    const px = try draw(&.{.{ .line = .{ .from = .{ .x = 1, .y = 3 }, .to = .{ .x = 7, .y = 3 }, .width = 2, .color = white } }});
    try testing.expectEqualStrings(
        "........\n" ++
            "........\n" ++
            ".######.\n" ++
            ".######.\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "clips nest and pop" {
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 5, .h = 5 } },
        .{ .push_clip = .{ .x = 3, .y = 0, .w = 8, .h = 3 } }, // intersects to x 3..6, y 1..3
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_clip,
        .{ .rect = .{ .rect = .{ .x = 0, .y = 7, .w = 1, .h = 1 }, .color = white } },
    });
    try testing.expectEqualStrings(
        "........\n" ++
            "...###..\n" ++
            "...###..\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "#.......\n",
        &rows(px),
    );
}

test "a clip at fractional edges covers its edge pixels in part, as the clipped shape would draw" {
    const clipped = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 2.25, .w = 5, .h = 3.5 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    const shape = try draw(&.{.{ .rect = .{ .rect = .{ .x = 1.5, .y = 2.25, .w = 5, .h = 3.5 }, .color = white } }});
    try testing.expectEqualStrings(&rows(shape), &rows(clipped));
    try testing.expectEqual(at(shape, 1, 3), at(clipped, 1, 3)); // half
    try testing.expectEqual(at(shape, 3, 2), at(clipped, 3, 2)); // three quarters
    try testing.expectEqual(at(shape, 6, 5), at(clipped, 6, 5)); // a corner: half of three quarters
}

test "nested fractional clips cover a shared edge pixel once, as the tighter clip" {
    const one = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 4.75, .h = 8 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    // The same left edge twice; the right edges in the same pixel.
    const two = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 5, .h = 8 } },
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 4.75, .h = 8 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_clip,
    });
    // The shared edge exactly; the right one mixed twice (by half, then
    // half again), a step of rounding away.
    try testing.expectEqual(at(one, 1, 0), at(two, 1, 0));
    for (0..W) |x| try testing.expect(@abs(@as(i32, level8(at(one, x, 0))) - level8(at(two, x, 0))) <= 2);
    try testing.expect(at(one, 1, 0) != black and at(one, 1, 0) != 0xffffffff);
    try testing.expect(at(one, 6, 0) != black and at(one, 6, 0) != 0xffffffff);
}

test "edges a hair off whole pixels clip as whole ones" {
    const whole = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 5, .h = 5 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffff80) } },
        .pop_clip,
    });
    const hair = try draw(&.{
        .{ .push_clip = .{ .x = 1.0001, .y = 0.9999, .w = 5, .h = 5.0001 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffff80) } },
        .pop_clip,
    });
    try testing.expectEqualSlices(u32, &whole, &hair);
}

test "a fractional clip: an area drawn alone matches the whole render there, its edges in it or not" {
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 1.5, .y = 1.5, .w = 5, .h = 5 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffffc0) } },
        .pop_clip,
    };
    const full = try draw(&cmds);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    for ([_]damage.Area{ .{ .x0 = 2, .y0 = 2, .x1 = 6, .y1 = 6 }, .{ .x0 = 0, .y0 = 3, .x1 = 8, .y1 = 4 } }) |area| {
        var px: [W * W]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
        try renderArea(testing.allocator, &cmds, &b, area, &r, &cache);
        for (0..W) |y| for (0..W) |x| {
            const in = x >= area.x0 and x < area.x1 and y >= area.y0 and y < area.y1;
            try testing.expectEqual(if (in) at(full, x, y) else black, at(px, x, y));
        };
    }
}

test "fractional clips nested deep: the same clip again is covered once, tighter ones each" {
    // The same clip again mixes nothing back: its edges are the outer's.
    var same: [2 * 20 + 1]DrawList.Command = undefined;
    for (0..20) |i| {
        same[i] = .{ .push_clip = .{ .x = 0.5, .y = 0.5, .w = 7, .h = 7 } };
        same[21 + i] = .pop_clip;
    }
    same[20] = .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } };
    const px = try draw(&same);
    try testing.expectEqual(0xffffffff, at(px, 4, 4));
    try testing.expect(at(px, 7, 4) != black and at(px, 7, 4) != 0xffffffff);
    // Each tighter than the last, more than groups may nest.
    var tighter: [2 * 20 + 1]DrawList.Command = undefined;
    for (0..20) |i| {
        const k: f32 = @floatFromInt(i);
        tighter[i] = .{ .push_clip = .{ .x = 0.5 + k, .y = 0.5, .w = 63 - k, .h = 63 } };
        tighter[21 + i] = .pop_clip;
    }
    tighter[20] = .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .color = white } };
    const deep = try draw64(&tighter);
    try testing.expectEqual(0xff, level(deep, 40, 32));
    try testing.expectEqual(0, level(deep, 10, 32));
}

test "out of memory under a fractional clip is an error, nothing leaked" {
    const Run = struct {
        fn f(gpa: std.mem.Allocator) !void {
            var px: [W * W]u32 = @splat(black);
            var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
            var r = try Rasterizer.init(gpa, 1, 1);
            defer r.deinit(gpa);
            var cache = GlyphCache.init(gpa, 1 << 20);
            defer cache.deinit();
            try render(gpa, &.{
                .{ .push_clip = .{ .x = 0.5, .y = 0.5, .w = 7, .h = 7 } },
                .{ .push_clip = .{ .x = 1.5, .y = 1.5, .w = 5, .h = 5 } },
                .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
                .pop_clip,
                .pop_clip,
            }, &b, &r, &cache);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.f, .{});
}

test "unbalanced clips are errors" {
    try testing.expectError(error.UnbalancedClip, draw(&.{.pop_clip}));
    try testing.expectError(error.UnbalancedClip, draw(&.{.{ .push_clip = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }}));
}

test "image draws premultiplied pixels and skips transparent ones" {
    const img = [_]u32{ 0xffffffff, 0x00000000, 0xffffffff, 0xffffffff };
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 8, .h = 2 } },
        .{ .image = .{ .rect = .{ .x = 6, .y = 1, .w = 2, .h = 2 }, .width = 2, .height = 2, .pixels = &img } },
        .pop_clip,
    });
    try testing.expectEqualStrings(
        "........\n" ++
            "......#.\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "a glyph with a NaN position or an enormous size draws nothing; the rest of the frame draws" {
    const nan = std.math.nan(f32);
    const px = try draw(&.{
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = nan, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 1e7, .x = 0, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 3, .y = 5, .color = white } },
    });
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
}

test "glyph lands on the pen and baseline" {
    // Test font glyph 1: a 100-unit square, units per em 1000; at 10 px
    // it fills the one pixel above the baseline, right of the pen.
    const px = try draw(&.{.{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 3, .y = 5, .color = white } }});
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
    var lit: usize = 0;
    for (px) |p| lit += @intFromBool(p != black);
    try testing.expectEqual(1, lit);
}

test "glyphs far outside the clip aren't looked up; those near its edge draw clipped" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 2, .y = 2, .w = 4, .h = 4 } },
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 3, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 3, .y = 500, .color = white } },
        .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = -400, .y = 5, .color = white } },
        .pop_clip,
    };
    try render(testing.allocator, &cmds, &b, &r, &cache);
    try testing.expectEqual(1, cache.hits + cache.misses);
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
}

test "a glyph whose stored box is wrong still draws where its outline reaches the clip" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var pixels: [2][W * W]u32 = undefined;
    for (0..2) |k| {
        var t: TestFont = .{};
        defer t.deinit();
        const bytes = try t.build(false);
        if (k == 1) { // the glyf header's box zeroed, as bad tooling leaves it
            const f = try Font.parse(bytes);
            const box = f.glyphBox(1).?;
            var want: [8]u8 = undefined;
            for ([_]i16{ box.x_min, box.y_min, box.x_max, box.y_max }, 0..) |v, j| std.mem.writeInt(i16, want[2 * j ..][0..2], v, .big);
            const glyf = f.tables.glyf.?;
            const at_ = @intFromPtr(glyf.ptr) - @intFromPtr(bytes.ptr) + std.mem.indexOf(u8, glyf, &want).?;
            @memset(bytes[at_ .. at_ + 8], 0);
        }
        var cache = GlyphCache.init(testing.allocator, 1 << 20);
        defer cache.deinit();
        _ = try cache.addFont(try Font.parse(bytes));
        pixels[k] = @splat(black);
        var b: Bitmap = .{ .pixels = &pixels[k], .width = W, .height = W, .stride = W };
        const cmds = [_]DrawList.Command{
            .{ .push_clip = .{ .x = 2, .y = 2, .w = 4, .h = 4 } },
            .{ .glyph = .{ .font = 0, .glyph = 1, .size = 100, .x = -2, .y = 5, .color = white } }, // ink 10 px wide
            .pop_clip,
        };
        try render(testing.allocator, &cmds, &b, &r, &cache);
    }
    try testing.expect(std.mem.indexOfNone(u32, &pixels[0], &.{black}) != null);
    try testing.expectEqualSlices(u32, &pixels[0], &pixels[1]);
}

test "a mask partly off the bitmap draws its inside part, as pixel by pixel" {
    const mask = [_]u8{ 255, 128, 0, 64, 255, 255, 32, 0, 200, 10, 20, 30 }; // 4 × 3
    for ([_][2]i32{ .{ -2, -1 }, .{ 6, 6 }, .{ 0, 0 }, .{ -10, 0 }, .{ 3, -2 } }) |at_| {
        var a: [8 * 8]u32 = @splat(0xff102030);
        var b: [8 * 8]u32 = @splat(0xff102030);
        var ba: Bitmap = .{ .pixels = &a, .width = 8, .height = 8, .stride = 8 };
        var bb: Bitmap = .{ .pixels = &b, .width = 8, .height = 8, .stride = 8 };
        ba.blendMask(at_[0], at_[1], 4, 3, &mask, .hex(0xc0ffee));
        for (0..3) |my| for (0..4) |mx| {
            const cov = mask[my * 4 + mx];
            if (cov != 0) bb.blend(at_[0] + @as(i32, @intCast(mx)), at_[1] + @as(i32, @intCast(my)), .hex(0xc0ffee), cov);
        };
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "golden: one of every command" {
    const w = 48;
    const h = 32;
    var px: [w * h]u32 = @splat(0xff1e1e2e);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const checker = [_]u32{ 0xffffffff, 0x80000080, 0x80000080, 0xffffffff };
    try drawInto(&b, &.{
        .{ .rect = .{ .rect = .{ .x = 2, .y = 2, .w = 12, .h = 8 }, .color = Color.hex(0x89b4fa) } },
        .{ .rect = .{ .rect = .{ .x = 16.5, .y = 2.25, .w = 13, .h = 9.5 }, .color = Color.hex(0xa6e3a1), .radius = .all(4) } },
        .{ .rect = .{ .rect = .{ .x = 10, .y = 6, .w = 12, .h = 8 }, .color = Color.hexa(0xf38ba880) } },
        .{ .border = .{ .rect = .{ .x = 32, .y = 2, .w = 14, .h = 12 }, .color = Color.hex(0xf9e2af), .width = 1.5, .radius = .all(3) } },
        .{ .line = .{ .from = .{ .x = 2, .y = 30 }, .to = .{ .x = 22, .y = 16 }, .width = 1.25, .color = Color.hex(0xcdd6f4) } },
        .{ .push_clip = .{ .x = 26, .y = 18, .w = 8, .h = 8 } },
        .{ .rect = .{ .rect = .{ .x = 22, .y = 14, .w = 16, .h = 16 }, .color = Color.hex(0xfab387), .radius = .all(8) } },
        .pop_clip,
        .{ .image = .{ .rect = .{ .x = 36, .y = 18, .w = 2, .h = 2 }, .width = 2, .height = 2, .pixels = &checker } },
        .{ .glyph = .{ .font = 0, .glyph = 2, .size = 20, .x = 38.3, .y = 30, .color = Color.hex(0xffffff) } },
        .{ .glyph = .{ .font = 0, .glyph = 6, .size = 40, .x = 41.6, .y = 30, .color = Color.hex(0xcba6f7) } },
    });
    try golden.expectMatches(b, "software_every_command");
}

test "corners round on their own" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const px = try draw(&.{.{ .rect = .{ .rect = sq, .color = white, .radius = .{ .top_left = 4, .top_right = 4 } } }});
    try testing.expect(at(px, 0, 0) & 0xff < 0x40); // rounded away
    try testing.expect(at(px, 7, 0) & 0xff < 0x40);
    try testing.expectEqual(0xffffffff, at(px, 0, 7)); // square
    try testing.expectEqual(0xffffffff, at(px, 7, 7));
    const ring = try draw(&.{.{ .border = .{ .rect = sq, .color = white, .width = 1, .radius = .{ .bottom_right = 4 } } }});
    try testing.expectEqual(0xffffffff, at(ring, 0, 0));
    try testing.expect(at(ring, 7, 7) & 0xff < 0x40);
    try testing.expectEqual(black, at(ring, 3, 3)); // the hole
}

test "radii too big for their sides shrink together, keeping their ratio" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    // 12 + 4 along an 8 px side: both halve (CSS backgrounds 5.5).
    const big = try draw(&.{.{ .rect = .{ .rect = sq, .color = white, .radius = .{ .top_left = 12, .top_right = 4 } } }});
    const fit = try draw(&.{.{ .rect = .{ .rect = sq, .color = white, .radius = .{ .top_left = 6, .top_right = 2 } } }});
    try testing.expectEqualSlices(u32, &fit, &big);
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .rect = sq, .color = white, .radius = .all(4) } }})), &(try draw(&.{.{ .rect = .{ .rect = sq, .color = white, .radius = .all(40) } }})));
}

/// Draws `cmds` on a 64 × 64 black bitmap; returns its pixels.
fn draw64(cmds: []const DrawList.Command) ![64 * 64]u32 {
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    try drawInto(&b, cmds);
    return px;
}

/// The green channel (white drawn on black: how covered).
fn level(px: [64 * 64]u32, x: usize, y: usize) u8 {
    return @truncate(px[y * 64 + x] >> 8);
}

const shadow_box: DrawList.Rect = .{ .x = 16, .y = 16, .w = 32, .h = 32 };

test "a shadow is solid inside, fades across its edge, and is gone past three sigma" {
    const px = try draw64(&.{.{ .shadow = .{ .rect = shadow_box, .color = white, .blur = 8 } }}); // sigma 4
    try testing.expect(level(px, 32, 32) >= 0xfc);
    // Half covered at the edge: 0.5 in linear light, ~0xbc in sRGB.
    try testing.expect(level(px, 16, 32) > 0x90 and level(px, 16, 32) < 0xe0);
    try testing.expect(level(px, 10, 32) < level(px, 14, 32));
    try testing.expect(level(px, 14, 32) < level(px, 18, 32));
    try testing.expectEqual(black, px[32 * 64 + 3]); // 13 px out: past 3 sigma
    // Mirror images on both sides (pixel x and 63 - x).
    for (0..64) |x| try testing.expect(@abs(@as(i16, level(px, x, 32)) - level(px, 63 - x, 32)) <= 1);
}

test "rounded shadows fade at the corners" {
    const px = try draw64(&.{.{ .shadow = .{ .rect = shadow_box, .color = white, .blur = 2, .radius = .all(12) } }});
    try testing.expect(level(px, 32, 17) > 0xe0); // along the edge
    try testing.expect(level(px, 17, 17) < 0x40); // rounded away
}

test "a shadow without blur is its rect, grown by the spread" {
    const shadow = try draw(&.{.{ .shadow = .{ .rect = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = white, .blur = 0, .spread = 1, .radius = .all(1) } }});
    const rect = try draw(&.{.{ .rect = .{ .rect = .{ .x = 1, .y = 1, .w = 6, .h = 6 }, .color = white, .radius = .all(2) } }});
    try testing.expectEqualSlices(u32, &rect, &shadow);
}

test "golden: shadows and per-corner radii" {
    const w = 64;
    const h = 40;
    var px: [w * h]u32 = @splat(0xffeff1f5);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    try drawInto(&b, &.{
        // A card: its shadow 2 px down, then the card.
        .{ .shadow = .{ .rect = .{ .x = 6, .y = 8, .w = 24, .h = 20 }, .color = Color.hexa(0x00000060), .blur = 8, .radius = .all(4) } },
        .{ .rect = .{ .rect = .{ .x = 6, .y = 6, .w = 24, .h = 20 }, .color = Color.hex(0xffffff), .radius = .all(4) } },
        // A tab: only its top corners round, sitting on a bar.
        .{ .rect = .{ .rect = .{ .x = 34, .y = 30, .w = 28, .h = 8 }, .color = Color.hex(0x7287fd) } },
        .{ .rect = .{ .rect = .{ .x = 38, .y = 18, .w = 18, .h = 12 }, .color = Color.hex(0x7287fd), .radius = .{ .top_left = 5, .top_right = 5 } } },
        .{ .border = .{ .rect = .{ .x = 36, .y = 2, .w = 24, .h = 12 }, .color = Color.hex(0x4c4f69), .width = 1.5, .radius = .{ .top_left = 6, .bottom_right = 6 } } },
    });
    try golden.expectMatches(b, "software_shadows_corners");
}

const gray_ramp = [_]u32{ 0xff000000, 0xffffffff }; // black, white

/// The green channel of pixel (x, y) in an 8-wide test bitmap.
fn green(px: [W * W]u32, x: usize, y: usize) u8 {
    return @truncate(at(px, x, y) >> 8);
}

test "images scale: nearest repeats pixels, linear blends between them" {
    const big = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 2 }, .width = 2, .height = 1, .pixels = &gray_ramp, .filter = .nearest } }});
    try testing.expectEqualStrings(
        "..##....\n" ++
            "..##....\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(big),
    );
    // Sample points 0, 0.25, 0.75 and 1 of the way from black to white
    // (edges clamp), mixed in linear light.
    const smooth = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 1 }, .width = 2, .height = 1, .pixels = &gray_ramp } }});
    try testing.expectEqual(0x00, green(smooth, 0, 0));
    try testing.expectEqual(lightFraction(0.25), green(smooth, 1, 0));
    try testing.expectEqual(lightFraction(0.75), green(smooth, 2, 0));
    try testing.expectEqual(0xff, green(smooth, 3, 0));
}

test "images shrink, and draw only the pixels whose centers they cover" {
    const four = [_]u32{ 0xffffffff, 0xff000000, 0xff000000, 0xffffffff };
    // 4 × 1 into 2 × 1: each pixel half white, half black, in light.
    const half = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .width = 4, .height = 1, .pixels = &four } }});
    try testing.expectEqual(lightFraction(0.5), green(half, 0, 0));
    try testing.expectEqual(lightFraction(0.5), green(half, 1, 0));
    // A rect from 1.6 to 4.4 covers the centers of pixels 2 and 3 only.
    const white_px = [_]u32{0xffffffff};
    const frac = try draw(&.{.{ .image = .{ .rect = .{ .x = 1.6, .y = 0, .w = 2.8, .h = 1 }, .width = 1, .height = 1, .pixels = &white_px } }});
    try testing.expectEqualStrings("..##....", rows(frac)[0..8]);
    // Empty images draw nothing.
    const none = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .width = 0, .height = 0, .pixels = &.{} } }});
    try testing.expectEqual(black, at(none, 0, 0));
}

/// The sRGB value of white light at `fraction` of full.
fn lightFraction(fraction: f32) u8 {
    return srgb.encode(@intFromFloat(@round(fraction * @as(f32, @floatFromInt(srgb.linear_max)))));
}

test "a 4× shrink averages every source pixel, in linear light; transparent ones add no color" {
    const w_ = 0xffffffff;
    const b_ = 0xff000000;
    // Each half has one white pixel of four, where sampling points would
    // land on the black ones.
    const row = [_]u32{ w_, b_, b_, b_, b_, b_, b_, w_ };
    const quarter = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .width = 8, .height = 1, .pixels = &row } }});
    try testing.expectEqual(lightFraction(0.25), green(quarter, 0, 0));
    try testing.expectEqual(lightFraction(0.25), green(quarter, 1, 0));
    // Both ways: 8 × 8 into 2 × 2, one white pixel of sixteen.
    var block: [64]u32 = @splat(b_);
    block[0] = w_;
    block[63] = w_;
    const square = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .width = 8, .height = 8, .pixels = &block } }});
    try testing.expectEqual(lightFraction(1.0 / 16.0), green(square, 0, 0));
    try testing.expectEqual(lightFraction(1.0 / 16.0), green(square, 1, 1));
    try testing.expectEqual(black, at(square, 1, 0));
    // Half white, half transparent: white at half alpha over black.
    const holes = [_]u32{ w_, 0, w_, 0, 0, w_, 0, w_ };
    const thin = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .width = 8, .height = 1, .pixels = &holes } }});
    try testing.expectEqual(lightFraction(0.5), green(thin, 0, 0));
}

test "shrunk one way and stretched the other: averaged across, smooth along" {
    // 16 × 2, rows uniform, into 2 × 8: x shrinks 8×, y stretches 4×.
    // Rows uniform, the x average is the row's pixel: the same as the
    // 2 × 2 image stretched both ways.
    var wide: [32]u32 = undefined;
    @memset(wide[0..16], 0xff000000);
    @memset(wide[16..], 0xffffffff);
    const small = [_]u32{ 0xff000000, 0xff000000, 0xffffffff, 0xffffffff };
    const a = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 8 }, .width = 16, .height = 2, .pixels = &wide } }});
    const b = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 8 }, .width = 2, .height = 2, .pixels = &small } }});
    try testing.expectEqualSlices(u32, &b, &a);
    try testing.expect(green(a, 0, 2) > 0 and green(a, 0, 2) < 0xff); // smooth, not a step
}

test "a huge shrink keeps its color: sums don't lose precision" {
    const n = 2048;
    const big = try testing.allocator.alloc(u32, n * n);
    defer testing.allocator.free(big);
    @memset(big, 0xff808080);
    const px = try draw(&.{.{ .image = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .width = n, .height = n, .pixels = big } }});
    try testing.expectEqual(0xff808080, at(px, 0, 0));
}

test "rendering an area leaves the pixels outside it alone" {
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const all: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    try renderArea(testing.allocator, &.{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 6, .h = 8 } },
        .{ .rect = .{ .rect = all, .color = white } },
        .pop_clip,
    }, &b, .{ .x0 = 2, .y0 = 1, .x1 = 8, .y1 = 3 }, &r, &cache);
    try testing.expectEqualStrings(
        "........\n" ++
            "..####..\n" ++
            "..####..\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "infinite and NaN radii stay finite: a pill, and square corners" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 6, .h = 4 };
    const pill = fitRadii(sq, .all(std.math.inf(f32)));
    try testing.expectEqual(DrawList.Radii.all(2), pill);
    try testing.expectEqual(DrawList.Radii{}, fitRadii(sq, .all(std.math.nan(f32))));
}

test "a border's inner corners follow its fitted outer ones" {
    // 12 + 4 along 8 px fit to 6 + 2; 1 px in, 5 + 1 (as CSS).
    const r = innerRadii(.{ .x = 0, .y = 0, .w = 8, .h = 8 }, .{ .top_left = 12, .top_right = 4 }, 1);
    try testing.expectEqual(DrawList.Radii{ .top_left = 5, .top_right = 1 }, r);
}

test "erf is within 5e-4 everywhere" {
    // Reference values of the error function.
    const cases = [_][2]f32{ .{ 0.1, 0.1124629 }, .{ 0.3, 0.3286268 }, .{ 0.5, 0.5204999 }, .{ 0.8, 0.7421010 }, .{ 1, 0.8427008 }, .{ 1.5, 0.9661051 }, .{ 2, 0.9953223 }, .{ 3, 0.9999779 } };
    for (cases) |c| {
        try testing.expectApproxEqAbs(c[1], erf(c[0]), 5e-4);
        try testing.expectApproxEqAbs(-c[1], erf(-c[0]), 5e-4);
    }
}

test "a shadow follows corners bigger than half its box, each on its own" {
    // A quarter disc: the top-left corner is the whole 40 px box.
    const px = try draw64(&.{.{ .shadow = .{ .rect = .{ .x = 12, .y = 12, .w = 40, .h = 40 }, .color = white, .blur = 1, .radius = .{ .top_left = 40 } } }});
    try testing.expect(level(px, 32, 12) < 0x20); // top edge, middle: outside the disc
    try testing.expect(level(px, 13, 32) < 0x20); // left edge, middle: outside too
    try testing.expect(level(px, 50, 13) > 0xe0); // the square corners stay
    try testing.expect(level(px, 50, 50) > 0xe0);
    try testing.expect(level(px, 13, 50) > 0xe0);
    try testing.expect(level(px, 40, 30) > 0xe0); // inside the disc
}

test "no command changes a pixel outside its damage bounds" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const bundled = @import("../font/bundled.zig");
    const mono = try cache.addFont(try Font.parse(bundled.mono));
    const sans = try cache.addFont(try Font.parse(bundled.sans));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const img = [_]u32{ 0xffffffff, 0xff808080, 0xff404040, 0xffffffff };

    var cmds: std.ArrayList(DrawList.Command) = .empty;
    defer cmds.deinit(testing.allocator);
    const wht = Color.hex(0xffffff);
    try cmds.appendSlice(testing.allocator, &.{
        .{ .rect = .{ .rect = .{ .x = 10.3, .y = 20.7, .w = 30.2, .h = 9.1 }, .color = wht, .radius = .all(3) } },
        .{ .border = .{ .rect = .{ .x = 10.5, .y = 20.5, .w = 30, .h = 30 }, .color = wht, .width = 2.5, .radius = .{ .top_left = 9 } } },
        .{ .line = .{ .from = .{ .x = 12.2, .y = 90.6 }, .to = .{ .x = 70.4, .y = 31.1 }, .width = 3.3, .color = wht } },
        .{ .shadow = .{ .rect = .{ .x = 40, .y = 40, .w = 30, .h = 20 }, .color = wht, .blur = 9, .spread = -3, .radius = .all(6) } },
        .{ .shadow = .{ .rect = .{ .x = 40.5, .y = 40.5, .w = 30, .h = 20 }, .color = wht, .blur = 0, .spread = 2.5 } },
        .{ .image = .{ .rect = .{ .x = 30.4, .y = 50.6, .w = 17.3, .h = 9.2 }, .width = 2, .height = 2, .pixels = &img } },
    });
    // Glyphs that reach far from their pen: combining marks to the left
    // (U+0336 in JetBrains Mono, U+0488 in Inter), tall and deep ones.
    for ([_]struct { font: u16, cp: u21 }{
        .{ .font = mono, .cp = 0x336 }, .{ .font = mono, .cp = 0x30f }, .{ .font = mono, .cp = 'g' },
        .{ .font = mono, .cp = 0xc5 },  .{ .font = mono, .cp = 'W' },   .{ .font = sans, .cp = 0x488 },
        .{ .font = sans, .cp = 0x489 }, .{ .font = sans, .cp = 'j' },   .{ .font = sans, .cp = 0x1ec4 },
    }) |g| for ([_]f32{ 14, 31.3 }) |size| {
        const id = cache.fonts.items[g.font].glyphIndex(g.cp);
        try testing.expect(id != 0);
        for ([_]DrawList.FontStyle{ .{}, .{ .bold = true }, .{ .italic = true }, .{ .bold = true, .italic = true } }) |synthetic| {
            try cmds.append(testing.allocator, .{ .glyph = .{ .font = g.font, .glyph = id, .size = size, .x = 60.37, .y = 70.2, .color = wht, .synthetic = synthetic } });
        }
    };

    for (cmds.items) |cmd| {
        var px: [128 * 128]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = 128, .height = 128, .stride = 128 };
        try render(testing.allocator, &.{cmd}, &b, &r, &cache);
        const area = damage.bounds(cmd, cache.fonts.items).?;
        for (0..128) |y| for (0..128) |x| {
            const ix: i32 = @intCast(x);
            const iy: i32 = @intCast(y);
            const inside = ix >= area.x0 and ix < area.x1 and iy >= area.y0 and iy < area.y1;
            if (!inside and px[y * 128 + x] != black) {
                std.debug.print("{t} drew at ({d}, {d}) outside {any}\n", .{ cmd, x, y, area });
                return error.TestUnexpectedResult;
            }
        };
        // Under a clip with fractional edges: what `diff` damages for a
        // list holding it covers every pixel it changes, the clip's
        // partly covered edges included.
        var px2: [128 * 128]u32 = @splat(black);
        var b2: Bitmap = .{ .pixels = &px2, .width = 128, .height = 128, .stride = 128 };
        const clipped = [_]DrawList.Command{ .{ .push_clip = .{ .x = 20.6, .y = 30.3, .w = 35.5, .h = 40.2 } }, cmd, .pop_clip };
        try render(testing.allocator, &clipped, &b2, &r, &cache);
        const region = damage.diff(&.{}, &clipped, .{ .x0 = 0, .y0 = 0, .x1 = 128, .y1 = 128 }, cache.fonts.items);
        for (0..128) |y| for (0..128) |x| {
            if (px2[y * 128 + x] == black) continue;
            const ix: i32 = @intCast(x);
            const iy: i32 = @intCast(y);
            const inside = if (region) |reg| for (reg.slice()) |a| {
                if (ix >= a.x0 and ix < a.x1 and iy >= a.y0 and iy < a.y1) break true;
            } else false else false;
            if (!inside) {
                std.debug.print("{t} under a fractional clip drew at ({d}, {d}) outside its damage\n", .{ cmd, x, y });
                return error.TestUnexpectedResult;
            }
        };
    }
}

test "a huge rounded rect far off the canvas, its radii past i32, draws nothing and never panics" {
    const huge: DrawList.Rect = .{ .x = -1e10, .y = -1e10, .w = 1e10, .h = 1e10 };
    const px = try draw(&.{
        .{ .rect = .{ .rect = huge, .color = white, .radius = .all(3e9) } },
        .{ .border = .{ .rect = huge, .color = white, .radius = .all(3e9), .width = 2 } },
    });
    for (px) |p| try testing.expect(p != 0xffffffff);
}

test "a rounded rect reaching from far off the canvas: its straight band stops at the corner" {
    const tint = Color.hexa(0xffffff80);
    const far = try draw64(&.{.{ .rect = .{ .rect = .{ .x = -33554432, .y = 0, .w = 33554432 + 64, .h = 64 }, .color = tint, .radius = .all(1) } }});
    const near = try draw64(&.{.{ .rect = .{ .rect = .{ .x = -64, .y = 0, .w = 128, .h = 64 }, .color = tint, .radius = .all(1) } }});
    try testing.expectEqual(near[63], far[63]);
    try testing.expectEqual(near[62], far[62]);
}

test "a filled path square draws as the same rect would" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 1, .y = 1 } }, .{ .line = .{ .x = 6.5, .y = 1 } }, .{ .line = .{ .x = 6.5, .y = 5 } }, .{ .line = .{ .x = 1, .y = 5 } }, .close };
    const a = try draw(&.{.{ .path = .{ .segments = &sq, .paint = .{ .solid = white } } }});
    const b = try draw(&.{.{ .rect = .{ .rect = .{ .x = 1, .y = 1, .w = 5.5, .h = 4 }, .color = white } }});
    try testing.expectEqualSlices(u32, &b, &a);
}

test "paths: even-odd holes, strokes, transforms" {
    var b: path.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.rect(.{ .x = 0, .y = 0, .w = 8, .h = 8 });
    try b.rect(.{ .x = 2, .y = 2, .w = 4, .h = 4 });
    const holed = try draw(&.{.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = white }, .rule = .even_odd } }});
    try testing.expectEqual(0xffffffff, at(holed, 1, 1));
    try testing.expectEqual(black, at(holed, 3, 3));
    const line = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 2 } }, .{ .line = .{ .x = 4, .y = 2 } } };
    // Twice the size: a stroke 2 wide from x 0 to 8, rows 3 and 4.
    const stroked = try draw(&.{.{ .path = .{ .segments = &line, .paint = .{ .solid = white }, .stroke = .{ .width = 1 }, .transform = .scaling(2, 2) } }});
    try testing.expectEqualStrings(
        \\........
        \\........
        \\........
        \\########
        \\########
        \\........
        \\........
        \\........
        \\
    , &rows(stroked));
}

test "paths painted with a gradient: one color at each end, mixed between" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 8, .y = 0 } }, .{ .line = .{ .x = 8, .y = 8 } }, .{ .line = .{ .x = 0, .y = 8 } }, .close };
    const stops = [_]path.Stop{ .{ .offset = 0, .color = Color.hex(0xff0000) }, .{ .offset = 1, .color = Color.hex(0x0000ff) } };
    const px = try draw(&.{.{ .path = .{ .segments = &sq, .paint = .{ .linear = .{ .from = .{ .x = 0.5, .y = 0 }, .to = .{ .x = 7.5, .y = 0 }, .gradient = .{ .stops = &stops } } } } }});
    try testing.expectEqual(0xffff0000, at(px, 0, 4));
    try testing.expectEqual(0xff0000ff, at(px, 7, 4));
    const mid = at(px, 4, 4);
    try testing.expect(mid & 0xff > 0 and (mid >> 16) & 0xff > 0);
}

test "paths keep within the clip" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 8, .y = 0 } }, .{ .line = .{ .x = 8, .y = 8 } }, .{ .line = .{ .x = 0, .y = 8 } }, .close };
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 2, .y = 2, .w = 2, .h = 2 } },
        .{ .path = .{ .segments = &sq, .paint = .{ .solid = white } } },
        .pop_clip,
    });
    try testing.expectEqual(0xffffffff, at(px, 2, 2));
    try testing.expectEqual(black, at(px, 1, 1));
    try testing.expectEqual(black, at(px, 4, 4));
}

test "random paths render without a panic (fuzz)" {
    var prng = std.Random.DefaultPrng.init(0x2370);
    const rnd = prng.random();
    var segs: [12]path.Segment = undefined;
    for (0..500) |_| {
        const v = struct {
            fn f(r: std.Random) f32 {
                return switch (r.uintLessThan(u8, 12)) {
                    0 => std.math.nan(f32),
                    1 => 1e30,
                    2 => -1e9,
                    else => r.float(f32) * 24 - 8,
                };
            }
        }.f;
        const n = rnd.uintLessThan(usize, segs.len);
        for (segs[0..n]) |*s| s.* = switch (rnd.uintLessThan(u8, 4)) {
            0 => .{ .move = .{ .x = v(rnd), .y = v(rnd) } },
            1 => .{ .line = .{ .x = v(rnd), .y = v(rnd) } },
            2 => .{ .cubic = .{ .c1 = .{ .x = v(rnd), .y = v(rnd) }, .c2 = .{ .x = v(rnd), .y = v(rnd) }, .to = .{ .x = v(rnd), .y = v(rnd) } } },
            else => .close,
        };
        const stops = [_]path.Stop{ .{ .offset = rnd.float(f32), .color = white }, .{ .offset = rnd.float(f32), .color = Color.hex(0x00ff00) } };
        const paint: path.Paint = switch (rnd.uintLessThan(u8, 3)) {
            0 => .{ .solid = white },
            1 => .{ .linear = .{ .from = .{ .x = v(rnd), .y = 0 }, .to = .{ .x = v(rnd), .y = 8 }, .gradient = .{ .stops = &stops, .spread = rnd.enumValue(path.Spread) } } },
            else => .{ .radial = .{ .center = .{ .x = 4, .y = 4 }, .radius = v(rnd), .focus = .{ .x = v(rnd), .y = v(rnd) }, .gradient = .{ .stops = &stops } } },
        };
        const stroke: ?path.Stroke = if (rnd.boolean()) null else .{ .width = v(rnd), .join = rnd.enumValue(path.Join), .cap = rnd.enumValue(path.Cap) };
        _ = try draw(&.{.{ .path = .{ .segments = segs[0..n], .paint = paint, .stroke = stroke, .rule = rnd.enumValue(path.FillRule), .transform = .{ .a = v(rnd), .d = v(rnd), .b = rnd.float(f32) } } }});
    }
}

test "a group at half opacity: shapes overlapping inside it don't add up" {
    const px = try draw(&.{
        .{ .push_group = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .opacity = 128 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 8 }, .color = white } },
        .{ .rect = .{ .rect = .{ .x = 2, .y = 0, .w = 4, .h = 8 }, .color = white } },
        .pop_group,
    });
    const alone = try draw(&.{.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 6, .h = 8 }, .color = Color.hexa(0xffffff80) } }});
    try testing.expectEqualSlices(u32, &alone, &px);
}

test "a group clipped by a path shows what's inside through the path's coverage" {
    var b: path.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.ellipse(.{ .x = 4, .y = 4 }, 3, 2.5);
    const circle: path.Path = .{ .segments = b.segments.items, .paint = .{ .solid = white } };
    const px = try draw(&.{
        .{ .push_group = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .clip = circle } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_group,
    });
    const direct = try draw(&.{.{ .path = circle }});
    try testing.expectEqualSlices(u32, &direct, &px);
    try testing.expectEqual(black, at(px, 0, 0));
}

test "a group clips like push_clip, and clips inside it work" {
    const px = try draw(&.{
        .{ .push_group = .{ .rect = .{ .x = 1, .y = 1, .w = 6, .h = 6 } } },
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 4, .h = 4 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_group,
    });
    const want = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 3, .h = 3 } },
        .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    try testing.expectEqualSlices(u32, &want, &px);
}

test "groups and clips must nest" {
    const g: DrawList.Command = .{ .push_group = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 } } };
    try testing.expectError(error.UnbalancedClip, draw(&.{.pop_group}));
    try testing.expectError(error.UnbalancedClip, draw(&.{g}));
    try testing.expectError(error.UnbalancedClip, draw(&.{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }, .pop_group }));
    try testing.expectError(error.UnbalancedClip, draw(&.{ g, .pop_clip }));
}
