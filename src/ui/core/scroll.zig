// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Scroll containers: a viewport (a rectangle on screen) showing part of
//! larger content, moved by scroll events while the pointer is over it.
//!
//! `Scroll` is the state, kept from frame to frame in the widget store:
//!
//!     const s = try f.state(Scroll, f.id(@src(), 0));
//!     s.update(f, .{ .hit = viewport, .view = viewport, .content_w = w, .content_h = h, .step = 3 * line_h });
//!     try s.begin(f, viewport); // clip to the viewport
//!     // draw content at (viewport.x - s.x + cx, viewport.y - s.y + cy)
//!     try s.end(f);
//!
//! ponytail: every scroll view under the pointer takes the event; input
//! routing (#50) will give it to the innermost one only.

const std = @import("std");
const Ui = @import("Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;

/// How far the content is scrolled: the content point shown at the
/// viewport's top-left corner, in pixels. Within the content after
/// `update`.
pub const Scroll = struct {
    x: f32 = 0,
    y: f32 = 0,

    /// Where a scroll view is and how big its content is.
    pub const Bounds = struct {
        /// Scroll events count while the pointer is over this (often the
        /// viewport, sometimes more: an editor's gutter scrolls its text).
        hit: Rect,
        /// The visible part of the content.
        view: Rect,
        content_w: f32,
        content_h: f32,
        /// Pixels per wheel notch.
        step: f32,
    };

    /// Applies `f`'s scroll events that happen while the pointer is over
    /// `b.hit` (following the pointer through the events, so a scroll
    /// counts where it happened), then clamps the offset to the content
    /// (also after content or viewport size changes). Wheel notches move
    /// `b.step` pixels each; touchpads and other smooth sources move by
    /// their own distance.
    pub fn update(s: *Scroll, f: *const Ui.Frame, b: Bounds) void {
        var pointer = f.pointer_before;
        var scale = f.scale_before;
        s.clamp(b);
        for (f.events) |e| {
            Ui.trackPointer(&pointer, &scale, e);
            const d = switch (e) {
                .scroll => |d| d,
                else => continue,
            };
            var p = pointer orelse continue;
            // Before a scale change in this frame, positions are in the
            // old scale; `b` is in the frame's.
            if (scale != f.scale and scale != 0) {
                p.x *= f.scale / scale;
                p.y *= f.scale / scale;
            }
            if (!contains(b.hit, p)) continue;
            // Wheels report notches; use them so a notch is the same
            // distance everywhere. Smooth sources report pixels.
            s.x += if (d.steps_x != 0) d.steps_x * b.step else d.x;
            s.y += if (d.steps_y != 0) d.steps_y * b.step else d.y;
            s.clamp(b); // each scroll from where the last one left off
        }
    }

    fn clamp(s: *Scroll, b: Bounds) void {
        s.x = std.math.clamp(s.x, 0, @max(0, b.content_w - b.view.w));
        s.y = std.math.clamp(s.y, 0, @max(0, b.content_h - b.view.h));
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

fn frame(events: []const Event, pointer: ?Event.Point) Ui.Frame {
    return .{ .arena = testing.allocator, .width = 200, .height = 200, .scale = 1, .events = events, .pointer_before = pointer };
}

fn bounds(content_w: f32, content_h: f32) Scroll.Bounds {
    return .{ .hit = view, .view = view, .content_w = content_w, .content_h = content_h, .step = 40 };
}

test "wheel notches move by the step, touchpads by their distance" {
    var s: Scroll = .{};
    s.update(&frame(&.{ wheel(1), wheel(1) }, inside), bounds(100, 500));
    try testing.expectEqual(80, s.y);
    s.update(&frame(&.{.{ .scroll = .{ .x = 0, .y = -12.5, .source = .finger } }}, inside), bounds(100, 500));
    try testing.expectEqual(67.5, s.y);
    s.update(&frame(&.{.{ .scroll = .{ .x = 7, .y = 0, .source = .finger } }}, inside), bounds(300, 500));
    try testing.expectEqual(7, s.x);
}

test "the offset stays within the content" {
    var s: Scroll = .{};
    s.update(&frame(&.{wheel(-3)}, inside), bounds(100, 500));
    try testing.expectEqual(0, s.y);
    s.update(&frame(&.{wheel(100)}, inside), bounds(100, 500));
    try testing.expectEqual(450, s.y); // content 500 - viewport 50
    // Content shrank (or the viewport grew): pulled back without events.
    s.update(&frame(&.{}, inside), bounds(100, 200));
    try testing.expectEqual(150, s.y);
    s.update(&frame(&.{}, inside), bounds(100, 20)); // fits: no scrolling
    try testing.expectEqual(0, s.y);
}

test "scrolling needs the pointer over the hit area" {
    var s: Scroll = .{};
    s.update(&frame(&.{wheel(1)}, null), bounds(100, 500));
    s.update(&frame(&.{wheel(1)}, .{ .x = 200, .y = 20 }), bounds(100, 500));
    s.update(&frame(&.{wheel(1)}, .{ .x = 10, .y = 60 }), bounds(100, 500)); // bottom edge is outside
    try testing.expectEqual(0, s.y);
    // A hit area wider than the view (an editor gutter) scrolls the view,
    // even one with no width left.
    var b = bounds(100, 500);
    b.hit = .{ .x = 0, .y = 0, .w = 200, .h = 200 };
    b.view.w = 0;
    s.update(&frame(&.{wheel(1)}, .{ .x = 5, .y = 5 }), b);
    try testing.expectEqual(40, s.y);
}

test "each scroll is hit-tested where the pointer was at that moment" {
    var s: Scroll = .{};
    // Scroll inside, then leave, in one frame: the scroll counts.
    s.update(&frame(&.{ wheel(1), .pointer_leave }, inside), bounds(100, 500));
    try testing.expectEqual(40, s.y);
    // Enter outside, scroll, move inside, scroll: only the second counts.
    s.update(&frame(&.{
        .{ .pointer_enter = .{ .x = 150, .y = 20 } },
        wheel(1),
        .{ .pointer_motion = inside },
        wheel(1),
    }, null), bounds(100, 500));
    try testing.expectEqual(80, s.y);
}

test "each scroll is clamped before the next" {
    var s: Scroll = .{};
    // At the top, up then down: down still moves, as in separate frames.
    s.update(&frame(&.{ wheel(-1), wheel(1) }, inside), bounds(100, 500));
    try testing.expectEqual(40, s.y);
}

test "a scale change mid-frame keeps scrolls where they happened" {
    var s: Scroll = .{};
    var f = frame(&.{
        wheel(1), // at (20, 20) in scale 1: (40, 40) in the frame's scale 2
        .{ .resize = .{ .width = 400, .height = 400, .scale = 2 } },
        wheel(1), // the pointer, rescaled: (40, 40)
    }, inside);
    f.scale = 2;
    f.scale_before = 1;
    var b = bounds(100, 500);
    b.hit = .{ .x = 30, .y = 30, .w = 100, .h = 100 }; // in scale 2 pixels
    s.update(&f, b);
    try testing.expectEqual(80, s.y);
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
