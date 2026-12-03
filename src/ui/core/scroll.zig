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
//!     try s.bars(f, id, bounds, style); // with `bounds.bar` > 0
//!
//! Scroll events reach only the topmost scroll view under the pointer
//! (input routing, `input.zig`), so nested views, registered after
//! their parents, scroll independently.

const std = @import("std");
const Ui = @import("Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;
const Id = @import("id.zig").Id;
const Color = @import("../render/color.zig").Color;

/// How far the content is scrolled: the content point shown at the
/// viewport's top-left corner, in pixels. Within the content after
/// `update`.
pub const Scroll = struct {
    x: f32 = 0,
    y: f32 = 0,
    /// Where a held thumb was grabbed, from its start (pixels).
    grab_x: f32 = 0,
    grab_y: f32 = 0,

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
        /// Scrollbar thickness in pixels; 0 for no scrollbars.
        bar: f32 = 0,
    };

    /// A scrollbar: the track it slides in and the thumb that shows the
    /// visible part.
    pub const Bar = struct { track: Rect, thumb: Rect };

    /// The scrollbars a view shows: one for each axis whose content
    /// doesn't fit.
    pub const Bars = struct { vertical: ?Bar = null, horizontal: ?Bar = null };

    /// Scrollbar colors.
    pub const BarStyle = struct { track: Color, thumb: Color, thumb_hot: Color };

    /// Where the scrollbars are for `b` at the current offset.
    pub fn barRects(s: *const Scroll, b: Bounds) Bars {
        if (!(b.bar > 0)) return .{};
        const over_x = b.content_w > b.view.w;
        const over_y = b.content_h > b.view.h;
        var r: Bars = .{};
        // Bars lie over the content's right and bottom edges; with both,
        // each stops short of the corner.
        if (over_y) {
            const track: Rect = .{ .x = b.view.x + b.view.w - b.bar, .y = b.view.y, .w = b.bar, .h = @max(0, b.view.h - if (over_x) b.bar else 0) };
            const t = thumb(track.y, track.h, b.view.h, b.content_h, s.y, b.bar);
            r.vertical = .{ .track = track, .thumb = .{ .x = track.x, .y = t.start, .w = b.bar, .h = t.len } };
        }
        if (over_x) {
            const track: Rect = .{ .x = b.view.x, .y = b.view.y + b.view.h - b.bar, .w = @max(0, b.view.w - if (over_y) b.bar else 0), .h = b.bar };
            const t = thumb(track.x, track.w, b.view.w, b.content_w, s.x, b.bar);
            r.horizontal = .{ .track = track, .thumb = .{ .x = t.start, .y = track.y, .w = t.len, .h = b.bar } };
        }
        return r;
    }

    const Span = struct { start: f32, len: f32 };

    /// The thumb along a track: as long as the visible part (at least two
    /// bars, at most the track), placed by the offset.
    fn thumb(start: f32, len: f32, view: f32, content: f32, offset: f32, bar: f32) Span {
        const l = @min(len, @max(2 * bar, len * view / content));
        const most = content - view; // > 0: the content overflows
        return .{ .start = start + (len - l) * std.math.clamp(offset / most, 0, 1), .len = l };
    }

    /// The offset that puts the thumb at `thumb_start` (pixels along the
    /// track), within the content.
    fn offsetAt(track: Span, thumb_len: f32, view: f32, content: f32, thumb_start: f32) f32 {
        const room = track.len - thumb_len;
        if (!(room > 0)) return 0;
        return std.math.clamp((thumb_start - track.start) / room, 0, 1) * (content - view);
    }

    fn barId(id: Id, axis: u64) Id {
        return .of(id, @src(), axis);
    }

    /// Follows the pointer while a thumb is held: grabbed where it was
    /// pressed, or by its middle when the track was pressed (a jump).
    fn drag(f: *const Ui.Frame, id: Id, track: Span, th: Span, view: f32, content: f32, grab: *f32, comptime along: enum { x, y }) ?f32 {
        const i = f.interaction(id);
        if (!i.active) return null;
        const p = f.pointer orelse return null;
        const pos = if (along == .x) p.x else p.y;
        if (i.pressed) {
            const at = if (along == .x) i.pressed_at.x else i.pressed_at.y;
            grab.* = if (at >= th.start and at < th.start + th.len) at - th.start else th.len / 2;
        }
        return offsetAt(track, th.len, view, content, pos - grab.*);
    }

    /// Draws the scrollbars over the view and registers them for input
    /// (dragged in the next frame's `update`). Call after drawing the
    /// content, so the bars are on top.
    pub fn bars(s: *const Scroll, f: *Ui.Frame, id: Id, b: Bounds, style: BarStyle) error{OutOfMemory}!void {
        const r = s.barRects(b);
        if (r.vertical) |bar| try drawBar(f, barId(id, 0), bar, style);
        if (r.horizontal) |bar| try drawBar(f, barId(id, 1), bar, style);
    }

    fn drawBar(f: *Ui.Frame, id: Id, bar: Bar, style: BarStyle) error{OutOfMemory}!void {
        const i = try f.interact(id, bar.track, .{ .click = true });
        const radius = @min(bar.thumb.w, bar.thumb.h) / 2;
        try f.add(.{ .rect = .{ .rect = bar.track, .color = style.track } });
        try f.add(.{ .rect = .{ .rect = bar.thumb, .color = if (i.hovered or i.active) style.thumb_hot else style.thumb, .radius = radius } });
    }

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
        // Held scrollbar thumbs (bars registered last frame by `bars`).
        const r = s.barRects(b);
        if (r.vertical) |bar| {
            const track: Span = .{ .start = bar.track.y, .len = bar.track.h };
            if (drag(f, barId(id, 0), track, .{ .start = bar.thumb.y, .len = bar.thumb.h }, b.view.h, b.content_h, &s.grab_y, .y)) |y| s.y = y;
        }
        if (r.horizontal) |bar| {
            const track: Span = .{ .start = bar.track.x, .len = bar.track.w };
            if (drag(f, barId(id, 1), track, .{ .start = bar.thumb.x, .len = bar.thumb.w }, b.view.w, b.content_w, &s.grab_x, .x)) |x| s.x = x;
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
const test_view: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 50 };
const inside: Event.Point = .{ .x = 20, .y = 20 };

fn wheel(steps_y: f32) Event {
    return .{ .scroll = .{ .x = 0, .y = steps_y * 15, .steps_y = steps_y, .source = .wheel } };
}

fn bounds(content_w: f32, content_h: f32) Scroll.Bounds {
    return .{ .hit = test_view, .view = test_view, .content_w = content_w, .content_h = content_h, .step = 40 };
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

fn barBounds(content_w: f32, content_h: f32) Scroll.Bounds {
    var b = bounds(content_w, content_h);
    b.bar = 10;
    return b;
}

const test_style: Scroll.BarStyle = .{ .track = .hex(0x111111), .thumb = .hex(0x444444), .thumb_hot = .hex(0x888888) };

/// A frame with `events` in which scroll view 1 is built with its bars.
fn frameWithBars(ui: *Ui, s: *Scroll, b: Scroll.Bounds, events: []const Event) !Ui.Frame {
    for (events) |e| ui.addEvent(e);
    var f = try ui.begin(200, 200, 1);
    try s.update(&f, testId(1), b);
    try s.bars(&f, testId(1), b, test_style);
    return f;
}

test "bars show where the content overflows, sized and placed by the offset" {
    var s: Scroll = .{};
    try testing.expectEqual(Scroll.Bars{}, s.barRects(barBounds(100, 50))); // fits
    try testing.expectEqual(Scroll.Bars{}, s.barRects(bounds(100, 500))); // no bars asked for
    // View 100 × 50 at (10, 10); content 4 times taller.
    const tall = s.barRects(barBounds(100, 200));
    try testing.expectEqual(null, tall.horizontal);
    try testing.expectEqual(Rect{ .x = 100, .y = 10, .w = 10, .h = 50 }, tall.vertical.?.track);
    // 50 / 200 of the track is 12.5 px; a thumb is at least 2 bars long.
    try testing.expectEqual(Rect{ .x = 100, .y = 10, .w = 10, .h = 20 }, tall.vertical.?.thumb);
    s.y = 150; // the end
    try testing.expectEqual(40, s.barRects(barBounds(100, 200)).vertical.?.thumb.y);
    // Both: each track stops short of the corner.
    s.y = 0;
    const both = s.barRects(barBounds(400, 200));
    try testing.expectEqual(40, both.vertical.?.track.h);
    try testing.expectEqual(Rect{ .x = 10, .y = 50, .w = 90, .h = 10 }, both.horizontal.?.track);
    try testing.expectEqual(22.5, both.horizontal.?.thumb.w); // 100 / 400 of 90
}

test "dragging the thumb scrolls in proportion" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    // Thumb 20 of a 50 px track: 30 px of travel for 500 px of content.
    const b = barBounds(100, 550);
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 105, .y = 15 } }});
    // Grab the thumb 5 px from its top and move 15 px down, in one frame.
    _ = try frameWithBars(&ui, &s, b, &.{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 15 } },
        .{ .pointer_motion = .{ .x = 105, .y = 30 } },
    });
    try testing.expectEqual(250, s.y);
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_motion = .{ .x = 150, .y = 200 } }}); // past the end, off the bar
    try testing.expectEqual(500, s.y);
    _ = try frameWithBars(&ui, &s, b, &.{
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = 150, .y = 200 } },
        .{ .pointer_motion = .{ .x = 105, .y = 15 } },
    });
    try testing.expectEqual(500, s.y); // released: no longer follows
}

test "pressing the track jumps there, then drags" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(100, 550);
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 105, .y = 35 } }});
    // Below the thumb (10..30): the thumb centres on the pointer.
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 35 } }});
    try testing.expectEqual(25, s.barRects(b).vertical.?.thumb.y);
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_motion = .{ .x = 105, .y = 41 } }});
    try testing.expectEqual(31, s.barRects(b).vertical.?.thumb.y);
}

test "bars draw a track and a thumb, brighter under the pointer" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(100, 200);
    var f = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 50, .y = 50 } }});
    const c = f.list.commands.items;
    try testing.expectEqual(2, c.len);
    try testing.expectEqual(test_style.track, c[0].rect.color);
    try testing.expectEqual(test_style.thumb, c[1].rect.color);
    f = try frameWithBars(&ui, &s, b, &.{.{ .pointer_motion = .{ .x = 105, .y = 15 } }});
    try testing.expectEqual(test_style.thumb_hot, f.list.commands.items[1].rect.color);
    f = try frameWithBars(&ui, &s, barBounds(100, 50), &.{}); // fits: nothing
    try testing.expectEqual(0, f.list.commands.items.len);
}

test "begin and end clip the content to the viewport" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(200, 200, 1);
    const s: Scroll = .{};
    try s.begin(&f, test_view);
    try s.end(&f);
    try testing.expectEqual(test_view, f.list.commands.items[0].push_clip);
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
