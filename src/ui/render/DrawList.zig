// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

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

/// One thing to draw.
pub const Command = union(enum) {
    /// Filled rectangle, its corners rounded by `radius`.
    rect: struct { rect: Rect, color: Color, radius: Radii = .{} },
    /// Outline `width` pixels wide drawn inside `rect`; its inner corners
    /// are rounded by `radius` less `width`.
    border: struct { rect: Rect, color: Color, width: f32, radius: Radii = .{} },
    /// A soft shadow: `rect` (put it where the shadow falls, e.g. a few
    /// pixels below its box) grown by `spread` on every side, its corners
    /// rounded by `radius` (grown by `spread` too), blurred by `blur`
    /// pixels: CSS box-shadow's blur radius, a Gaussian with sigma
    /// `blur / 2`. Draw it before its box.
    shadow: struct { rect: Rect, color: Color, blur: f32, spread: f32 = 0, radius: Radii = .{} },
    /// Straight line with flat (butt) ends at `from` and `to`.
    line: struct { from: Point, to: Point, width: f32, color: Color },
    /// Premultiplied ARGB pixels (Bitmap layout), `width` × `height`,
    /// scaled to fill `rect`: it draws the pixels whose centers `rect`
    /// covers. Borrowed: must stay alive until the list is rendered.
    image: struct { rect: Rect, width: usize, height: usize, pixels: []const u32, filter: Filter = .linear },
    /// A vector path: lines and curves filled or stroked with a color or
    /// gradient, through a transform (`path.zig`; build one with
    /// `path.Builder`). Borrowed: its segments, stops and dashes must
    /// stay alive until the list is rendered.
    path: path.Path,
    /// One glyph, pen at x on the baseline y. Font ids come from the
    /// renderer's GlyphCache. `synthetic`: drawn bolder or slanted than
    /// the font draws it (its family has no such face).
    glyph: struct { font: u16, glyph: u16, size: f32, x: f32, y: f32, color: Color, synthetic: FontStyle = .{} },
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
    /// It also clips to `rect` (the area the group may draw in), as
    /// push_clip does. Borrowed: the clip path's slices must stay alive
    /// until the list is rendered.
    push_group: struct { rect: Rect, clip: ?path.Path = null, opacity: u8 = 255 },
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
