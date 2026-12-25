// SPDX-License-Identifier: MIT

//! The boundary between UI and pixels. Widgets and layout append flat
//! drawing commands; a renderer (software now, GPU later) consumes them.
//! Nothing above this touches pixels.
//!
//! Coordinates are pixels, y down, origin at the window's top-left.
//! Commands draw in order, each over the ones before (painter's order).

const std = @import("std");
const Color = @import("color.zig").Color;
const path = @import("path.zig");

const DrawList = @This();

/// A point in pixels.
pub const Point = struct { x: f32, y: f32 };
/// A rectangle in pixels: top left corner and size.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// How a scaled image picks its colors.
pub const Filter = enum {
    /// Blends the four nearest pixels (bilinear), or, along an axis shrunk
    /// past 2×, averages every pixel covered; in linear light: smooth
    /// photos, icons and thumbnails.
    linear,
    /// Takes the nearest pixel: sharp pixel art.
    nearest,
};

/// Corner radii in pixels, each corner on its own (a tab rounds only its
/// top two). Radii too big for their side shrink together, keeping their
/// ratio, as in CSS (https://www.w3.org/TR/css-backgrounds-3/#corner-overlap).
pub const Radii = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,

    /// The same radius on every corner.
    pub fn all(r: f32) Radii {
        return .{ .top_left = r, .top_right = r, .bottom_right = r, .bottom_left = r };
    }

    /// Whether every corner is square.
    pub fn isZero(r: Radii) bool {
        return r.top_left <= 0 and r.top_right <= 0 and r.bottom_right <= 0 and r.bottom_left <= 0;
    }
};

/// Bold and italic: what text asks for (`text.Style`), and what a glyph
/// command has the glyph cache make up when its font has no such face
/// (`glyph.synthetic`: a bold widened, an italic slanted).
pub const FontStyle = packed struct(u2) {
    bold: bool = false,
    italic: bool = false,
};

/// What a filter step reads (`FilterStep`).
/// How a group's colors mix with what's beneath (`blend.zig`).
pub const Blend = enum { normal, multiply, screen, overlay, darken, lighten, color_dodge, color_burn, hard_light, soft_light, difference, exclusion, hue, saturation, color, luminosity };

/// What a group's mask reads: each pixel's luminance times its alpha
/// (SVG's mask, PDF's Luminosity soft mask), or its alpha alone (PDF's
/// Alpha soft mask).
pub const Mask = enum { none, luminance, alpha };

pub const FilterInput = union(enum) {
    /// The group's layer as drawn.
    source,
    /// Its alpha alone, black.
    source_alpha,
    /// The step before's result (the source for the first step).
    previous,
    /// Step `n`'s result (an earlier step).
    result: u8,
};

/// How `FilterStep.composite` puts `in` on `in2` (Porter-Duff).
pub const CompositeOp = enum { over, in, out, atop, xor };

/// Most inputs one merge step reads.
pub const max_merge = 8;

/// One step of a group's filter (SVG's filter primitives): each makes an
/// image from its inputs, the last one's what the group draws. Lengths
/// in pixels, x and y apart (SVG's user space scaled into pixels).
pub const FilterStep = struct {
    in: FilterInput = .previous,
    /// The second input (composite's backdrop).
    in2: FilterInput = .previous,
    op: union(enum) {
        /// A Gaussian blur, standard deviations per axis (feGaussianBlur).
        blur: struct { x: f32, y: f32 },
        /// Moved (feOffset).
        offset: struct { x: f32, y: f32 },
        /// The whole region one color (feFlood).
        flood: Color,
        /// `in` blurred, moved and tinted, under `in` (feDropShadow).
        drop_shadow: struct { dx: f32, dy: f32, x: f32, y: f32, color: Color },
        /// The inputs over each other, first at the bottom (feMerge).
        merge: struct { inputs: [max_merge]FilterInput = undefined, len: u8 = 0 },
        /// `in` on `in2` (feComposite).
        composite: CompositeOp,
        /// Colors toward gray by a factor: 0 gray, 1 as they are, more
        /// richer (feColorMatrix saturate, CSS `saturate()`; #956).
        saturate: f32,
        /// Colors times a factor in linear light: 0 black, 1 as they
        /// are (feComponentTransfer linear, CSS `brightness()`; #956).
        brightness: f32,
    },
};

/// Most steps in one group's filter.
pub const max_filter_steps = 16;

/// One thing to draw.
pub const Command = union(enum) {
    /// Filled rectangle `bounds`, its corners rounded by `radius`.
    rect: struct { bounds: Rect, color: Color, radius: Radii = .{} },
    /// Outline `width` pixels wide drawn inside `bounds`; its inner
    /// corners are rounded by `radius` less `width`.
    border: struct { bounds: Rect, color: Color, width: f32, radius: Radii = .{} },
    /// A soft shadow: `bounds` (put it where the shadow falls, e.g. a few
    /// pixels below its box) grown by `spread` on every side, its corners
    /// rounded by `radius` (grown by `spread` too), blurred by `blur`
    /// pixels: CSS box-shadow's blur radius, a Gaussian with sigma
    /// `blur / 2`. Draw it before its box.
    ///
    /// With `inset` (#952: CSS's `inset` box-shadow, its offset), drawn
    /// inside `bounds` instead (the element's box, its corners `radius`):
    /// where the box moved by `inset` and shrunk by `spread` doesn't
    /// cover it, blurred. Draw it after the box's fill.
    shadow: struct { bounds: Rect, color: Color, blur: f32, spread: f32 = 0, radius: Radii = .{}, inset: ?Point = null },
    /// Straight line with flat (butt) ends at `from` and `to`.
    line: struct { from: Point, to: Point, width: f32, color: Color },
    /// Premultiplied ARGB pixels (Bitmap layout), `pixel_width` ×
    /// `pixel_height` (the buffer's size, not the area drawn), scaled to
    /// fill `bounds`: it draws the pixels whose centers `bounds` covers. Borrowed: must stay alive until the list is rendered.
    /// With a `transform` (#382) drawn through it instead: the image as
    /// the unit square (its top left corner at 0,0, y down) to pixels,
    /// turned or sheared; `bounds` then holds all it covers, what damage
    /// and threads go by.
    image: struct { bounds: Rect, pixel_width: usize, pixel_height: usize, pixels: []const u32, filter: Filter = .linear, transform: ?path.Transform = null },
    /// A vector path: lines and curves filled or stroked with a color or
    /// gradient, through a transform (`path.zig`; build one with
    /// `path.Builder`). Borrowed: its segments, stops and dashes must
    /// stay alive until the list is rendered.
    path: path.Path,
    /// One glyph, `id` (its index in the font), pen at x on the baseline
    /// y. Font ids come from the renderer's GlyphCache. `synthetic`: drawn bolder or slanted than
    /// the font draws it (its family has no such face).
    glyph: struct { font: u16, id: u16, size: f32, x: f32, y: f32, color: Color, synthetic: FontStyle = .{} },
    /// Restricts later commands to this rectangle (intersected with the
    /// current clip) until the matching pop_clip. Edges between pixels
    /// (fractional scales, content scrolled by part of a pixel) cover
    /// the pixels they cross in part, anti-aliased as a shape's edge;
    /// edges on whole pixels cut there.
    push_clip: Rect,
    pop_clip,
    /// Draws the commands up to the matching pop_group on a layer of its
    /// own, then puts that on what's beneath through `clip` (a path's
    /// coverage, if set) at `opacity`: SVG's clip-path and group opacity.
    /// It also clips to `bounds` (the area the group may draw in), as
    /// push_clip does. Borrowed: the clip path's slices must stay alive
    /// until the list is rendered.
    ///
    /// With a `mask`, the commands up to `end_mask` draw it, the rest
    /// the group. With a `blend` mode, the group's colors mix with
    /// what's beneath as it says. With a `filter` (at most `max_filter_steps`), the layer
    /// goes through it first; it reaches across the whole `bounds` (the
    /// filter region), whatever the clip around it. In SVG's order: the
    /// filter, then the clip path, the mask and the opacity. The steps'
    /// lengths (blurs, offsets) are times `filter_scale` in pixels: a
    /// document's units, drawn at any size.
    ///
    /// With a `transform` (#954), the commands up to the matching
    /// pop_group are in the group's own space and drawn through it to
    /// pixels; `bounds` (in pixels) holds all they cover. With a
    /// `backdrop` (#956), what's beneath within `bounds` goes through
    /// those steps first (a frosted panel), then the group is drawn
    /// over it.
    push_group: struct { bounds: Rect, clip: ?path.Path = null, opacity: u8 = 255, mask: Mask = .none, filter: []const FilterStep = &.{}, filter_scale: f32 = 1, blend: Blend = .normal, transform: ?path.Transform = null, backdrop: []const FilterStep = &.{} },
    /// Ends a group's mask: what follows is what it masks.
    end_mask,
    pop_group,
};

commands: std.ArrayList(Command) = .empty,

/// Frees the commands.
pub fn deinit(l: *DrawList, gpa: std.mem.Allocator) void {
    l.commands.deinit(gpa);
}

/// Appends a command.
pub fn add(l: *DrawList, gpa: std.mem.Allocator, c: Command) error{OutOfMemory}!void {
    try l.commands.append(gpa, c);
}

/// Empties the list for the next frame, keeping its memory.
pub fn clear(l: *DrawList) void {
    l.commands.clearRetainingCapacity();
}

/// `c` moved by `dx`, `dy` pixels: drawn the same, elsewhere (a popup's
/// commands, built in its window's pixels, onto its own surface). Whole
/// pixels keep text and edges exactly as they were. A group's
/// `transform` is moved too, so what it draws (each command inside moved
/// as well) lands moved: T'(p + d) = T(p) + d. An inset shadow's offset
/// stays.
pub fn translated(c: Command, dx: f32, dy: f32) Command {
    const S = struct {
        fn rect(r: Rect, x: f32, y: f32) Rect {
            return .{ .x = r.x + x, .y = r.y + y, .w = r.w, .h = r.h };
        }
        fn point(p: Point, x: f32, y: f32) Point {
            return .{ .x = p.x + x, .y = p.y + y };
        }
        fn shape(p: path.Path, x: f32, y: f32) path.Path {
            var q = p;
            q.transform.e += x;
            q.transform.f += y;
            return q;
        }
    };
    var out = c;
    switch (out) {
        .rect => |*v| v.bounds = S.rect(v.bounds, dx, dy),
        .border => |*v| v.bounds = S.rect(v.bounds, dx, dy),
        .shadow => |*v| v.bounds = S.rect(v.bounds, dx, dy),
        .image => |*v| {
            v.bounds = S.rect(v.bounds, dx, dy);
            if (v.transform) |*t| {
                t.e += dx;
                t.f += dy;
            }
        },
        .line => |*v| {
            v.from = S.point(v.from, dx, dy);
            v.to = S.point(v.to, dx, dy);
        },
        .path => |*v| v.* = S.shape(v.*, dx, dy),
        .glyph => |*v| {
            v.x += dx;
            // The renderer puts the baseline on @round(y), half away from
            // zero: moved by whole pixels, it is snapped where it was
            // first, so 19.5 moved up 20 is row 0, not -1.
            v.y = if (@round(dy) == dy) @round(v.y) + dy else v.y + dy;
        },
        .push_clip => |*v| v.* = S.rect(v.*, dx, dy),
        .push_group => |*v| {
            v.bounds = S.rect(v.bounds, dx, dy);
            if (v.clip) |cp| v.clip = S.shape(cp, dx, dy);
            if (v.transform) |t| v.transform = path.Transform.translation(-dx, -dy).then(t).then(.translation(dx, dy));
        },
        .pop_clip, .pop_group, .end_mask => {},
    }
    return out;
}

const testing = std.testing;

test "translated moves every kind of command, and their paths and clips, and nothing else" {
    const seg = [_]path.Segment{.{ .move = .{ .x = 1, .y = 1 } }};
    const p: path.Path = .{ .segments = &seg, .paint = .{ .solid = .hex(0xff0000) }, .transform = .{ .a = 2, .e = 3, .f = 4 } };
    const r: Rect = .{ .x = 10, .y = 20, .w = 5, .h = 6 };
    const moved: Rect = .{ .x = 7, .y = 25, .w = 5, .h = 6 };
    const pixels = [_]u32{0};
    const cases = [_][2]Command{
        .{ .{ .rect = .{ .bounds = r, .color = .hex(0x112233) } }, .{ .rect = .{ .bounds = moved, .color = .hex(0x112233) } } },
        .{ .{ .border = .{ .bounds = r, .color = .hex(0x112233), .width = 2 } }, .{ .border = .{ .bounds = moved, .color = .hex(0x112233), .width = 2 } } },
        .{ .{ .shadow = .{ .bounds = r, .color = .hex(0x112233), .blur = 4 } }, .{ .shadow = .{ .bounds = moved, .color = .hex(0x112233), .blur = 4 } } },
        .{ .{ .line = .{ .from = .{ .x = 1, .y = 2 }, .to = .{ .x = 3, .y = 4 }, .width = 1, .color = .hex(0) } }, .{ .line = .{ .from = .{ .x = -2, .y = 7 }, .to = .{ .x = 0, .y = 9 }, .width = 1, .color = .hex(0) } } },
        .{ .{ .image = .{ .bounds = r, .pixel_width = 1, .pixel_height = 1, .pixels = &pixels } }, .{ .image = .{ .bounds = moved, .pixel_width = 1, .pixel_height = 1, .pixels = &pixels } } },
        .{ .{ .glyph = .{ .font = 1, .id = 2, .size = 12, .x = 10, .y = 20, .color = .hex(0) } }, .{ .glyph = .{ .font = 1, .id = 2, .size = 12, .x = 7, .y = 25, .color = .hex(0) } } },
        .{ .{ .push_clip = r }, .{ .push_clip = moved } },
        .{ .{ .image = .{ .bounds = r, .pixel_width = 1, .pixel_height = 1, .pixels = &pixels, .transform = .{ .a = 5, .b = 1, .d = 6, .e = 10, .f = 20 } } }, .{ .image = .{ .bounds = moved, .pixel_width = 1, .pixel_height = 1, .pixels = &pixels, .transform = .{ .a = 5, .b = 1, .d = 6, .e = 7, .f = 25 } } } },
        .{ .pop_clip, .pop_clip },
        .{ .pop_group, .pop_group },
    };
    for (cases) |c| try testing.expectEqualDeep(c[1], translated(c[0], -3, 5));
    const tp = translated(.{ .path = p }, -3, 5).path;
    try testing.expectEqual(path.Transform{ .a = 2, .e = 0, .f = 9 }, tp.transform);
    try testing.expectEqual(&seg, @as(*const [1]path.Segment, @ptrCast(tp.segments.ptr)));
    const g = translated(.{ .push_group = .{ .bounds = r, .clip = p, .opacity = 9 } }, -3, 5).push_group;
    try testing.expectEqual(moved, g.bounds);
    try testing.expectEqual(9, g.opacity);
    try testing.expectEqual(path.Transform{ .a = 2, .e = 0, .f = 9 }, g.clip.?.transform);
}

test "a group's transform moved with its commands lands what it draws moved: T'(p + d) = T(p) + d" {
    const r: Rect = .{ .x = 10, .y = 20, .w = 5, .h = 6 };
    const turn: path.Transform = .{ .a = 0, .b = 2, .c = -3, .d = 0.5, .e = 7, .f = -4 };
    const g = translated(.{ .push_group = .{ .bounds = r, .transform = turn } }, -3, 5).push_group;
    const t2 = g.transform.?;
    for ([_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 4, .y = -1 }, .{ .x = -2.5, .y = 9 } }) |p| {
        const want = turn.apply(p);
        const got = t2.apply(.{ .x = p.x - 3, .y = p.y + 5 });
        try testing.expectApproxEqAbs(want.x - 3, got.x, 1e-4);
        try testing.expectApproxEqAbs(want.y + 5, got.y, 1e-4);
    }
    try testing.expectEqual(null, translated(.{ .push_group = .{ .bounds = r } }, -3, 5).push_group.transform);
    // An inset shadow's offset is relative to its box: it stays.
    const sh = translated(.{ .shadow = .{ .bounds = r, .color = .hex(0), .blur = 2, .inset = .{ .x = 1, .y = 2 } } }, -3, 5).shadow;
    try testing.expectEqual(Point{ .x = 1, .y = 2 }, sh.inset.?);
}

test "a glyph moved by whole pixels lands on the row it would have: half-pixel baselines" {
    // The renderer puts a glyph's baseline on @round(y): half away from
    // zero, so 19.5 - 20 (row -1) isn't 19.5's row 20 moved up 20.
    for ([_]f32{ 19.5, 20.5, 19.4, 20.6, -0.5 }) |y| {
        const g = translated(.{ .glyph = .{ .font = 0, .id = 1, .size = 12, .x = 3.25, .y = y, .color = .hex(0) } }, -20, -20).glyph;
        try testing.expectEqual(@round(y) - 20, @round(g.y));
        try testing.expectEqual(-16.75, g.x);
    }
    // Moved by a fraction: no snapping.
    try testing.expectEqual(0, translated(.{ .glyph = .{ .font = 0, .id = 1, .size = 12, .x = 0, .y = 19.5, .color = .hex(0) } }, 0, -19.5).glyph.y);
}
