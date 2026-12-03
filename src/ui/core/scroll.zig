// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Scroll containers: a viewport (a rectangle on screen) showing part of
//! larger content, moved by scroll events while the pointer is over it.
//!
//! `Scroll` is the state, kept from frame to frame in the widget store:
//!
//!     const s = try f.state(Scroll, f.id(@src(), 0));
//!     try s.update(f, id, .{ .hit = viewport, .view = viewport, .content_w = w, .content_h = h, .step = 3 * line_h });
//!     try s.begin(f, viewport); // clip to the viewport
//!     // draw content at (viewport.x - s.x + cx, viewport.y - s.y + cy)
//!     try s.end(f);
//!
//! Scroll events reach only the topmost scroll view under the pointer
//! (input routing, `input.zig`), so nested views, registered after
//! their parents, scroll independently.

const std = @import("std");
const Ui = @import("Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;
const Id = @import("id.zig").Id;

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

    /// Registers the view as `id`'s scroll region (`b.hit`), applies
    /// the scroll events routed to it (those over `b.hit` and over no
    /// scroll region registered after it, as of last frame), then clamps the offset to
    /// the content (also after content or viewport size changes). Wheel
    /// notches move `b.step` pixels each; touchpads and other smooth
    /// sources move by their own distance.
    pub fn update(s: *Scroll, f: *Ui.Frame, id: Id, b: Bounds) error{OutOfMemory}!void {
        _ = try f.interact(id, b.hit, .{ .scroll = true });
        s.clamp(b);
        for (f.events, f.targets) |e, target| {
            if (target != id or e != .scroll) continue;
            const d = e.scroll;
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

fn bounds(content_w: f32, content_h: f32) Scroll.Bounds {
    return .{ .hit = view, .view = view, .content_w = content_w, .content_h = content_h, .step = 40 };
}

fn testId(n: u64) Id {
    return @fromBackingInt(@intCast(n));
}

/// A frame with `events` in which scroll view 1 (`s`, bounds `b`) is built.
fn frame(ui: *Ui, s: *Scroll, b: Scroll.Bounds, events: []const Event) !void {
    for (events) |e| ui.addEvent(e);
    var f = try ui.begin(200, 200, 1);
    try s.update(&f, testId(1), b);
}

test "wheel notches move by the step, touchpads by their distance" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    try frame(&ui, &s, bounds(100, 500), &.{.{ .pointer_enter = inside }});
    try frame(&ui, &s, bounds(100, 500), &.{ wheel(1), wheel(1) });
    try testing.expectEqual(80, s.y);
    try frame(&ui, &s, bounds(100, 500), &.{.{ .scroll = .{ .x = 0, .y = -12.5, .source = .finger } }});
    try testing.expectEqual(67.5, s.y);
    try frame(&ui, &s, bounds(300, 500), &.{.{ .scroll = .{ .x = 7, .y = 0, .source = .finger } }});
    try testing.expectEqual(7, s.x);
}

test "the offset stays within the content" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    try frame(&ui, &s, bounds(100, 500), &.{.{ .pointer_enter = inside }});
    try frame(&ui, &s, bounds(100, 500), &.{wheel(-3)});
    try testing.expectEqual(0, s.y);
    try frame(&ui, &s, bounds(100, 500), &.{wheel(100)});
    try testing.expectEqual(450, s.y); // content 500 - viewport 50
    // Content shrank (or the viewport grew): pulled back without events.
    try frame(&ui, &s, bounds(100, 200), &.{});
    try testing.expectEqual(150, s.y);
    try frame(&ui, &s, bounds(100, 20), &.{}); // fits: no scrolling
    try testing.expectEqual(0, s.y);
}

test "each scroll is clamped before the next" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    try frame(&ui, &s, bounds(100, 500), &.{.{ .pointer_enter = inside }});
    // At the top, up then down: down still moves, as in separate frames.
    try frame(&ui, &s, bounds(100, 500), &.{ wheel(-1), wheel(1) });
    try testing.expectEqual(40, s.y);
}

test "only scrolls over the hit area count" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    try frame(&ui, &s, bounds(100, 500), &.{});
    try frame(&ui, &s, bounds(100, 500), &.{wheel(1)}); // no pointer
    try frame(&ui, &s, bounds(100, 500), &.{ .{ .pointer_enter = .{ .x = 200, .y = 20 } }, wheel(1) });
    try frame(&ui, &s, bounds(100, 500), &.{ .{ .pointer_motion = .{ .x = 10, .y = 60 } }, wheel(1) }); // bottom edge is outside
    try testing.expectEqual(0, s.y);
    // A hit area wider than the view (an editor gutter) scrolls the view,
    // even one with no width left.
    var b = bounds(100, 500);
    b.hit = .{ .x = 0, .y = 0, .w = 200, .h = 200 };
    b.view.w = 0;
    try frame(&ui, &s, b, &.{.{ .pointer_motion = .{ .x = 5, .y = 5 } }});
    try frame(&ui, &s, b, &.{wheel(1)});
    try testing.expectEqual(40, s.y);
}

test "nested scroll views: the inner one under the pointer takes the scroll" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var outer: Scroll = .{};
    var inner: Scroll = .{};
    const inner_b: Scroll.Bounds = .{ .hit = .{ .x = 20, .y = 20, .w = 30, .h = 20 }, .view = .{ .x = 20, .y = 20, .w = 30, .h = 20 }, .content_w = 30, .content_h = 200, .step = 10 };
    for ([_][]const Event{
        &.{.{ .pointer_enter = .{ .x = 25, .y = 25 } }},
        &.{wheel(1)}, // over the inner view
        &.{ .{ .pointer_motion = .{ .x = 80, .y = 15 } }, wheel(1) }, // over the outer only
    }) |events| {
        for (events) |e| ui.addEvent(e);
        var f = try ui.begin(200, 200, 1);
        try outer.update(&f, testId(1), bounds(100, 500));
        try inner.update(&f, testId(2), inner_b);
    }
    try testing.expectEqual(10, inner.y);
    try testing.expectEqual(40, outer.y);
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

test "a scroll view without an id ignores other events" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.addEvent(.{ .pointer_enter = inside });
    var f = try ui.begin(200, 200, 1);
    var s: Scroll = .{};
    try s.update(&f, .none, bounds(100, 500)); // must not read a scroll out of pointer_enter
    try testing.expectEqual(0, s.y);
}
