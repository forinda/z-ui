// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! CPU renderer: draws a DrawList into a Bitmap.
//!
//! Shapes become closed outlines rasterized by the same coverage
//! rasterizer as glyphs, so rounded corners and text share edge quality.
//! Clipping draws into a sub-view of the bitmap, so every drawing call
//! clips for free.

const std = @import("std");
const Bitmap = @import("Bitmap.zig");
const Rasterizer = @import("Rasterizer.zig");
const DrawList = @import("DrawList.zig");
const Color = @import("color.zig").Color;
const GlyphCache = @import("../font/GlyphCache.zig");

const raster = @import("../font/rasterize.zig");

pub const Error = raster.Error || error{UnbalancedClip};

/// Deepest clip nesting; a UI nests far less.
const max_clips = 64;

/// Draws `cmds` onto `target`. `r` is scratch for shapes; glyph commands
/// look their font ids up in `glyphs`. Every push_clip needs a pop_clip.
pub fn render(gpa: std.mem.Allocator, cmds: []const DrawList.Command, target: *Bitmap, r: *Rasterizer, glyphs: *GlyphCache) Error!void {
    var stack: [max_clips]Clip = undefined;
    var depth: usize = 0;
    var clip: Clip = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
    var view = target.*;
    for (cmds) |cmd| switch (cmd) {
        .push_clip => |rc| {
            if (depth == max_clips) return error.UnbalancedClip;
            stack[depth] = clip;
            depth += 1;
            // ponytail: clips round to whole pixels; soft (anti-aliased)
            // clip edges would need a coverage mask per clip.
            clip = .{
                .x0 = @max(clip.x0, toPixel(rc.x)),
                .y0 = @max(clip.y0, toPixel(rc.y)),
                .x1 = @min(clip.x1, toPixel(rc.x + rc.w)),
                .y1 = @min(clip.y1, toPixel(rc.y + rc.h)),
            };
            view = target.view(clip.x0, clip.y0, clip.x1, clip.y1);
        },
        .pop_clip => {
            if (depth == 0) return error.UnbalancedClip;
            depth -= 1;
            clip = stack[depth];
            view = target.view(clip.x0, clip.y0, clip.x1, clip.y1);
        },
        .rect => |c| {
            if (c.radius <= 0 and isWhole(c.rect)) {
                fillAligned(&view, clip, c.rect, c.color);
            } else {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = c.rect };
                try shape.begin();
                roundedRect(&shape, c.rect, c.radius, false);
                shape.fill(c.color);
            }
        },
        .border => |c| {
            // ponytail: rasterizes the whole rect area (~1.5 ms for a
            // window-sized border); split into edge and corner strips if
            // big borders show up in profiles.
            var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .bounds = c.rect };
            try shape.begin();
            roundedRect(&shape, c.rect, c.radius, false);
            const in: DrawList.Rect = .{ .x = c.rect.x + c.width, .y = c.rect.y + c.width, .w = c.rect.w - 2 * c.width, .h = c.rect.h - 2 * c.width };
            // The inner outline runs the other way, cutting a hole.
            if (in.w > 0 and in.h > 0) roundedRect(&shape, in, @max(0, c.radius - c.width), true);
            shape.fill(c.color);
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
            std.debug.assert(c.pixels.len >= c.width * c.height);
            for (0..c.height) |iy| for (0..c.width) |ix| {
                const x = c.x + @as(i32, @intCast(ix)) - clip.x0;
                const y = c.y + @as(i32, @intCast(iy)) - clip.y0;
                view.blendPremultiplied(x, y, c.pixels[iy * c.width + ix]);
            };
        },
        .glyph => |c| {
            const p = try glyphs.get(c.font, c.glyph, c.size, c.x) orelse continue;
            const top = toPixel(c.y) - p.mask.top;
            view.blendMask(p.x - clip.x0, top - clip.y0, p.mask.width, p.mask.height, p.mask.coverage, c.color);
        },
    };
    if (depth != 0) return error.UnbalancedClip;
}

/// Current clip in target pixels, [x0, x1) × [y0, y1).
const Clip = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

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
fn roundedRect(s: *Shape, rc: DrawList.Rect, radius: f32, reverse: bool) void {
    const rad = std.math.clamp(radius, 0, @min(rc.w, rc.h) / 2);
    // Corner centers and the angle (degrees, y down) each arc starts at.
    const corners = [4][3]f32{
        .{ rc.x + rc.w - rad, rc.y + rad, -90 }, // top right
        .{ rc.x + rc.w - rad, rc.y + rc.h - rad, 0 }, // bottom right
        .{ rc.x + rad, rc.y + rc.h - rad, 90 }, // bottom left
        .{ rc.x + rad, rc.y + rad, 180 }, // top left
    };
    for (0..4) |i| {
        const c = corners[if (reverse) 3 - i else i];
        const a0 = if (reverse) c[2] + 90 else c[2];
        const a1 = if (reverse) c[2] else c[2] + 90;
        arc(s, c[0], c[1], rad, a0, a1, i == 0);
    }
    s.close();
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
    const px = try draw(&.{.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white, .radius = 4 } }});
    try testing.expect(at(px, 0, 0) & 0xff < 0x40); // corner mostly outside
    try testing.expectEqual(0xffffffff, at(px, 4, 4));
    try testing.expect(at(px, 0, 4) & 0xff > 0xf0); // radius 4 makes a circle: ~97% covered here
    try testing.expectEqual(at(px, 0, 0), at(px, 7, 7));
    try testing.expectEqual(at(px, 1, 0), at(px, 0, 1));
    try testing.expectEqual(at(px, 6, 0), at(px, 1, 0));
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

test "unbalanced clips are errors" {
    try testing.expectError(error.UnbalancedClip, draw(&.{.pop_clip}));
    try testing.expectError(error.UnbalancedClip, draw(&.{.{ .push_clip = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }}));
}

test "image draws premultiplied pixels and skips transparent ones" {
    const img = [_]u32{ 0xffffffff, 0x00000000, 0xffffffff, 0xffffffff };
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 8, .h = 2 } },
        .{ .image = .{ .x = 6, .y = 1, .width = 2, .height = 2, .pixels = &img } },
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

test "glyph lands on the pen and baseline" {
    // Test font glyph 1: a 100-unit square, units per em 1000; at 10 px
    // it fills the one pixel above the baseline, right of the pen.
    const px = try draw(&.{.{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 3, .y = 5, .color = white } }});
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
    var lit: usize = 0;
    for (px) |p| lit += @intFromBool(p != black);
    try testing.expectEqual(1, lit);
}

test "golden: one of every command" {
    const w = 48;
    const h = 32;
    var px: [w * h]u32 = @splat(0xff1e1e2e);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const checker = [_]u32{ 0xffffffff, 0x80000080, 0x80000080, 0xffffffff };
    try drawInto(&b, &.{
        .{ .rect = .{ .rect = .{ .x = 2, .y = 2, .w = 12, .h = 8 }, .color = Color.hex(0x89b4fa) } },
        .{ .rect = .{ .rect = .{ .x = 16.5, .y = 2.25, .w = 13, .h = 9.5 }, .color = Color.hex(0xa6e3a1), .radius = 4 } },
        .{ .rect = .{ .rect = .{ .x = 10, .y = 6, .w = 12, .h = 8 }, .color = Color.hexa(0xf38ba880) } },
        .{ .border = .{ .rect = .{ .x = 32, .y = 2, .w = 14, .h = 12 }, .color = Color.hex(0xf9e2af), .width = 1.5, .radius = 3 } },
        .{ .line = .{ .from = .{ .x = 2, .y = 30 }, .to = .{ .x = 22, .y = 16 }, .width = 1.25, .color = Color.hex(0xcdd6f4) } },
        .{ .push_clip = .{ .x = 26, .y = 18, .w = 8, .h = 8 } },
        .{ .rect = .{ .rect = .{ .x = 22, .y = 14, .w = 16, .h = 16 }, .color = Color.hex(0xfab387), .radius = 8 } },
        .pop_clip,
        .{ .image = .{ .x = 36, .y = 18, .width = 2, .height = 2, .pixels = &checker } },
        .{ .glyph = .{ .font = 0, .glyph = 2, .size = 20, .x = 38.3, .y = 30, .color = Color.hex(0xffffff) } },
        .{ .glyph = .{ .font = 0, .glyph = 6, .size = 40, .x = 41.6, .y = 30, .color = Color.hex(0xcba6f7) } },
    });
    try golden.expectMatches(b, "software_every_command");
}
