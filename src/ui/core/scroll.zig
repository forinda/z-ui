// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Scroll containers: a viewport (a rectangle on screen) showing part of
//! larger content, moved by scroll events while the pointer is over it.
//!
//! `Scroll` is the state, kept by the app from frame to frame:
//!
//!     s.update(f.events, f.pointer, viewport, content_w, content_h, 3 * line_h);
//!     try s.begin(f, viewport); // clip to the viewport
//!     // draw content at (viewport.x - s.x + cx, viewport.y - s.y + cy)
//!     try s.end(f);
//!
//! ponytail: the app holds the state; widget IDs and a state store (#45)
//! will keep it for the app, and input routing (#50) will decide which
//! of nested scroll views gets the event.

const std = @import("std");
const Ui = @import("Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;

/// How far the content is scrolled: the content point shown at the
/// viewport's top-left corner, in pixels. Always within the content.
pub const Scroll = struct {
    x: f32 = 0,
    y: f32 = 0,

    /// Applies the scroll events in `events` that happen while `pointer`
    /// is over `viewport`, then clamps the offset to the content (which
    /// also handles content or viewport size changes). Wheel notches move
    /// `step` pixels each; touchpads and other smooth sources move by
    /// their own distance.
    pub fn update(s: *Scroll, events: []const Event, pointer: ?Event.Point, viewport: Rect, content_w: f32, content_h: f32, step: f32) void {
        if (pointer) |p| if (contains(viewport, p)) for (events) |e| switch (e) {
            .scroll => |d| {
                // Wheels report notches; use them so a notch is the same
                // distance everywhere. Smooth sources report pixels.
                s.x += if (d.steps_x != 0) d.steps_x * step else d.x;
                s.y += if (d.steps_y != 0) d.steps_y * step else d.y;
            },
            else => {},
        };
        s.x = std.math.clamp(s.x, 0, @max(0, content_w - viewport.w));
        s.y = std.math.clamp(s.y, 0, @max(0, content_h - viewport.h));
    }

    fn contains(r: Rect, p: Event.Point) bool {
        return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
    }

    /// Starts drawing the content: clips to `viewport`.
    pub fn begin(s: *const Scroll, f: *Ui.Frame, viewport: Rect) error{OutOfMemory}!void {
        _ = s;
        try f.add(.{ .push_clip = viewport });
    }

    /// Ends the content started by `begin`.
    pub fn end(s: *const Scroll, f: *Ui.Frame) error{OutOfMemory}!void {
        _ = s;
        try f.add(.pop_clip);
    }
};

const testing = std.testing;
const view: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 50 };
const inside: Event.Point = .{ .x = 20, .y = 20 };

fn wheel(steps_y: f32) Event {
    return .{ .scroll = .{ .x = 0, .y = steps_y * 15, .steps_y = steps_y, .source = .wheel } };
}

test "wheel notches move by the step, touchpads by their distance" {
    var s: Scroll = .{};
    s.update(&.{ wheel(1), wheel(1) }, inside, view, 100, 500, 40);
    try testing.expectEqual(80, s.y);
    s.update(&.{.{ .scroll = .{ .x = 0, .y = -12.5, .source = .finger } }}, inside, view, 100, 500, 40);
    try testing.expectEqual(67.5, s.y);
    s.update(&.{.{ .scroll = .{ .x = 7, .y = 0, .source = .finger } }}, inside, view, 300, 500, 40);
    try testing.expectEqual(7, s.x);
}

test "the offset stays within the content" {
    var s: Scroll = .{};
    s.update(&.{wheel(-3)}, inside, view, 100, 500, 40);
    try testing.expectEqual(0, s.y);
    s.update(&.{wheel(100)}, inside, view, 100, 500, 40);
    try testing.expectEqual(450, s.y); // content 500 - viewport 50
    // Content shrank (or the viewport grew): pulled back without events.
    s.update(&.{}, inside, view, 100, 200, 40);
    try testing.expectEqual(150, s.y);
    s.update(&.{}, inside, view, 100, 20, 40); // fits: no scrolling
    try testing.expectEqual(0, s.y);
}

test "scrolling needs the pointer over the viewport" {
    var s: Scroll = .{};
    s.update(&.{wheel(1)}, null, view, 100, 500, 40);
    s.update(&.{wheel(1)}, .{ .x = 200, .y = 20 }, view, 100, 500, 40);
    s.update(&.{wheel(1)}, .{ .x = 10, .y = 60 }, view, 100, 500, 40); // bottom edge is outside
    try testing.expectEqual(0, s.y);
}

test "begin and end clip the content to the viewport" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(200, 200, 1);
    const s: Scroll = .{};
    try s.begin(&f, view);
    try s.end(&f);
    try testing.expectEqual(view, f.list.commands.items[0].push_clip);
    try testing.expect(f.list.commands.items[1] == .pop_clip);
}
