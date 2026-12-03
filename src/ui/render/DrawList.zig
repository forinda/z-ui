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

const DrawList = @This();

pub const Point = struct { x: f32, y: f32 };
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Command = union(enum) {
    /// Filled rectangle; `radius` > 0 rounds the corners.
    rect: struct { rect: Rect, color: Color, radius: f32 = 0 },
    /// Outline `width` pixels wide drawn inside `rect`.
    border: struct { rect: Rect, color: Color, width: f32, radius: f32 = 0 },
    /// Straight line with flat (butt) ends at `from` and `to`.
    line: struct { from: Point, to: Point, width: f32, color: Color },
    /// Premultiplied ARGB pixels (Bitmap layout), unscaled, top-left at
    /// (x, y). Borrowed: must stay alive until the list is rendered.
    image: struct { x: i32, y: i32, width: usize, height: usize, pixels: []const u32 },
    /// One glyph, pen at x on the baseline y. Font ids come from the
    /// renderer's GlyphCache.
    glyph: struct { font: u16, glyph: u16, size: f32, x: f32, y: f32, color: Color },
    /// Restricts later commands to this rectangle (intersected with the
    /// current clip) until the matching pop_clip.
    push_clip: Rect,
    pop_clip,
};

commands: std.ArrayList(Command) = .empty,

pub fn deinit(l: *DrawList, gpa: std.mem.Allocator) void {
    l.commands.deinit(gpa);
}

pub fn add(l: *DrawList, gpa: std.mem.Allocator, c: Command) error{OutOfMemory}!void {
    try l.commands.append(gpa, c);
}

/// Empties the list for the next frame, keeping its memory.
pub fn clear(l: *DrawList) void {
    l.commands.clearRetainingCapacity();
}
