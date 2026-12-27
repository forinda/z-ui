// SPDX-License-Identifier: MIT

//! Scroll containers: a viewport (a rectangle on screen) showing part of
//! larger content, moved by scroll events while the pointer is over it.
//!
//! `Scroll` is the state, kept from frame to frame in the widget store:
//!
//!     const id = f.id(@src(), 0);
//!     const s = try f.state(Scroll, id);
//!     const bounds: Scroll.Bounds = .{ .hit = viewport, .view = viewport, .content_w = w, .content_h = h, .step = 3 * line_h, .bar = 10 };
//!     try s.update(f, id, bounds);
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
/// `update`. Offsets and content sizes are f64: an f32 is exact only to
/// 16M pixels, a million lines; content positions relative to the
/// viewport (`x - s.x`) are small and drawn as f32.
pub const Scroll = struct {
    x: f64 = 0,
    y: f64 = 0,
    /// Where a held thumb was grabbed, as a fraction of its length.
    grab_x: f32 = 0,
    grab_y: f32 = 0,

    /// Where a scroll view is and how big its content is.
    pub const Bounds = struct {
        /// Scroll events count while the pointer is over this (often the
        /// viewport, sometimes more: an editor's gutter scrolls its text).
        hit: Rect,
        /// The visible part of the content.
        view: Rect,
        content_w: f64,
        content_h: f64,
        /// Pixels per wheel notch.
        step: f32,
        /// Scrollbar thickness in pixels; 0 for no scrollbars. Bars lie
        /// over the content's right and bottom edges: leave that much room
        /// at the content's end so its last row and column can be seen.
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
    fn thumb(start: f32, len: f32, view: f32, content: f64, offset: f64, bar: f32) Span {
        const l: f32 = @floatCast(@min(len, @max(2 * bar, len * view / content)));
        const most = content - view; // > 0: the content overflows
        const along: f32 = @floatCast(std.math.clamp(offset / most, 0, 1));
        return .{ .start = start + (len - l) * along, .len = l };
    }

    /// The offset that puts the thumb at `thumb_start` (pixels along the
    /// track), within the content; null when the thumb can't move.
    fn offsetAt(track: Span, thumb_len: f32, view: f32, content: f64, thumb_start: f32) ?f64 {
        const room = track.len - thumb_len;
        if (!(room > 0)) return null; // the thumb fills the track: nowhere to move
        // Multiplied first, in f64: whole pixels stay whole.
        const moved = std.math.clamp(@as(f64, thumb_start) - track.start, 0, room);
        return moved * (content - view) / room;
    }

    fn barId(id: Id, axis: u64) Id {
        return .of(id, @src(), axis);
    }

    /// Follows the pointer while a thumb is held. The grab is decided
    /// against `seen`, the thumb as last drawn (before this frame's
    /// wheel), and kept as a fraction of the thumb, so the pointer stays
    /// on the same part of it if the content changes size mid-drag: where
    /// it was pressed, or the middle when the track was pressed (a jump).
    fn drag(f: *const Ui.Frame, id: Id, track: Span, seen: Span, now_len: f32, view: f32, content: f64, grab: *f32, comptime along: enum { x, y }) ?f64 {
        const i = f.interaction(id);
        if (!i.active) return null;
        // In the space the bar is laid out in (review of #997).
        const p = f.layoutPoint(f.pointer orelse return null) orelse return null;
        const pos = if (along == .x) p.x else p.y;
        if (i.pressed) {
            const q = f.layoutPoint(i.pressed_at) orelse return null;
            const at = if (along == .x) q.x else q.y;
            const on_thumb = at >= seen.start and at < seen.start + seen.len;
            grab.* = if (on_thumb and seen.len > 0) (at - seen.start) / seen.len else 0.5;
            // Grabbed and not moved yet: nothing moves (even if a wheel
            // in this frame moved the thumb from under the pointer).
            if (on_thumb and pos == at) return null;
        }
        return offsetAt(track, now_len, view, content, pos - grab.* * now_len);
    }

    fn span(r: Rect, comptime along: enum { x, y }) Span {
        return if (along == .x) .{ .start = r.x, .len = r.w } else .{ .start = r.y, .len = r.h };
    }

    /// Draws the scrollbars over the view, registers them for input
    /// (dragged in the next frame's `update`; only the thumb when the
    /// track is transparent) and describes them in the
    /// semantic tree (role `scrollbar`, value: how far along, in percent).
    /// Call after drawing the content, so the bars are on top.
    pub fn bars(s: *const Scroll, f: *Ui.Frame, id: Id, b: Bounds, style: BarStyle) error{OutOfMemory}!void {
        const r = s.barRects(b);
        if (r.vertical) |bar| try drawBar(f, barId(id, 0), bar, style, "vertical", @floatCast(s.y / (b.content_h - b.view.h)));
        if (r.horizontal) |bar| try drawBar(f, barId(id, 1), bar, style, "horizontal", @floatCast(s.x / (b.content_w - b.view.w)));
    }

    /// `along`: the offset as a fraction of how far it can go (the content
    /// overflows when a bar shows, so the division is by more than 0).
    fn drawBar(f: *Ui.Frame, id: Id, bar: Bar, style: BarStyle, label: []const u8, along: f32) error{OutOfMemory}!void {
        var buf: [8]u8 = undefined;
        const percent = std.fmt.bufPrint(&buf, "{d:.0}%", .{100 * std.math.clamp(along, 0, 1)}) catch unreachable;
        try f.describe(.{ .id = id, .role = .scrollbar, .label = label, .value = percent, .bounds = bar.track, .range = .{ .min = 0, .max = 100, .value = 100 * std.math.clamp(along, 0, 1) } });
        // An overlay bar (no track drawn) lies over the content: only its
        // thumb takes presses, the rest reach the content beneath (text
        // at a view's edge). A drawn track jumps where it is pressed.
        // ponytail: overlay bars can't jump by the track; a thin strip
        // at the outer edge could.
        const overlay = style.track.a == 0;
        const i = try f.interact(id, if (overlay) bar.thumb else bar.track, .{ .click = true });
        // Lit while held, or with the pointer on the thumb itself.
        const on_thumb = if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| p.x >= bar.thumb.x and p.x < bar.thumb.x + bar.thumb.w and p.y >= bar.thumb.y and p.y < bar.thumb.y + bar.thumb.h else false else false;
        const hot = i.active or (i.hovered and on_thumb);
        const radius = @min(bar.thumb.w, bar.thumb.h) / 2;
        if (style.track.a != 0) try f.draw(.{ .rect = .{ .bounds = bar.track, .color = style.track } });
        try f.draw(.{ .rect = .{ .bounds = bar.thumb, .color = if (hot) style.thumb_hot else style.thumb, .radius = .all(radius) } });
    }

    /// Registers the view as `id`'s scroll region (`b.hit`), applies
    /// the scroll events routed to it (those over `b.hit` and over no
    /// scroll region registered after it, as of last frame), then clamps the offset to
    /// the content (also after content or viewport size changes). Wheel
    /// notches move `b.step` pixels each; touchpads and other smooth
    /// sources move by their own distance. A held scrollbar thumb
    /// (`bars`) then follows the pointer, over any wheel scrolling.
    pub fn update(s: *Scroll, f: *Ui.Frame, id: Id, b: Bounds) error{OutOfMemory}!void {
        _ = try f.interact(id, b.hit, .{ .scroll = true });
        s.clamp(b);
        const seen = s.barRects(b); // the bars as last drawn, for presses
        // A frame built by hand has no routing: its scrolls go nowhere.
        if (f.targets.len == f.events.len) for (f.events, f.targets) |e, target| {
            if (target != id or e != .scroll) continue;
            const d = e.scroll;
            // Wheels report notches; use them so a notch is the same
            // distance everywhere. Smooth sources report pixels.
            s.x += if (d.steps_x != 0) d.steps_x * b.step else d.x;
            s.y += if (d.steps_y != 0) d.steps_y * b.step else d.y;
            s.clamp(b); // each scroll from where the last one left off
        };
        // Held scrollbar thumbs (bars registered last frame by `bars`)
        // follow the pointer, over any wheel scrolling in this frame.
        const r = s.barRects(b);
        if (r.vertical) |bar| {
            const thumb_seen = if (seen.vertical) |v| span(v.thumb, .y) else span(bar.thumb, .y);
            if (drag(f, barId(id, 0), span(bar.track, .y), thumb_seen, bar.thumb.h, b.view.h, b.content_h, &s.grab_y, .y)) |y| s.y = y;
        }
        if (r.horizontal) |bar| {
            const thumb_seen = if (seen.horizontal) |h| span(h.thumb, .x) else span(bar.thumb, .x);
            if (drag(f, barId(id, 1), span(bar.track, .x), thumb_seen, bar.thumb.w, b.view.w, b.content_w, &s.grab_x, .x)) |x| s.x = x;
        }
    }

    fn clamp(s: *Scroll, b: Bounds) void {
        s.x = std.math.clamp(s.x, 0, @max(0, b.content_w - b.view.w));
        s.y = std.math.clamp(s.y, 0, @max(0, b.content_h - b.view.h));
    }

    /// Starts drawing the content: clips to `viewport`, drawing and the
    /// pointer (#831).
    pub fn begin(s: *const Scroll, f: *Ui.Frame, viewport: Rect) error{OutOfMemory}!void {
        _ = s;
        try f.draw(.{ .push_clip = viewport });
        try f.pushInputClip(viewport);
    }

    /// Ends the content started by `begin`.
    pub fn end(s: *const Scroll, f: *Ui.Frame) error{OutOfMemory}!void {
        _ = s;
        f.popInputClip();
        try f.draw(.pop_clip);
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

test "#1019: a widget that takes scrolls hears the wheel over it with its modifiers; one beside it hears nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const canvas: @import("../render/DrawList.zig").Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    const beside: @import("../render/DrawList.zig").Rect = .{ .x = 100, .y = 0, .w = 100, .h = 100 };
    const Build = struct {
        fn run(u: *Ui, events: []const Event, out: *std.ArrayList(Event.Scroll), other: *usize) !void {
            for (events) |e| u.addEvent(e);
            var f = try u.begin(200, 200, 1);
            _ = try f.interact(testId(1), canvas, .{ .scroll = true });
            _ = try f.interact(testId(2), beside, .{ .scroll = true });
            for (try f.scrolled(testId(1))) |d| try out.append(testing.allocator, d);
            other.* += (try f.scrolled(testId(2))).len;
        }
    };
    var got: std.ArrayList(Event.Scroll) = .empty;
    defer got.deinit(testing.allocator);
    var other: usize = 0;
    try Build.run(&ui, &.{.{ .pointer_enter = inside }}, &got, &other);
    try Build.run(&ui, &.{.{ .scroll = .{ .x = 0, .y = -15, .steps_y = -1, .source = .wheel, .mods = .{ .ctrl = true } } }}, &got, &other);
    try testing.expectEqual(1, got.items.len);
    try testing.expect(got.items[0].mods.ctrl);
    try testing.expectEqual(-1, got.items[0].steps_y);
    try testing.expectEqual(.wheel, got.items[0].source);
    try testing.expectEqual(0, other);
    // Over the region beside it: that one's, not the canvas's.
    try Build.run(&ui, &.{ .{ .pointer_motion = .{ .x = 150, .y = 20 } }, .{ .scroll = .{ .x = 4, .y = 0, .source = .finger } } }, &got, &other);
    try testing.expectEqual(1, got.items.len);
    try testing.expectEqual(1, other);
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

test "review of #997: a scrollbar moved by a transform jumps and drags where it's drawn" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(100, 550);
    // Drawn 100 px down: the track at 110..160, the thumb 110..130.
    const steps = [_]Event{
        .{ .pointer_enter = .{ .x = 105, .y = 135 } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 135 } },
        .{ .pointer_motion = .{ .x = 105, .y = 141 } },
    };
    const want = [_]f32{ 10, 25, 31 };
    for (steps, want) |e, w| {
        ui.addEvent(e);
        var f = try ui.begin(200, 300, 1);
        try f.pushTransform(.translation(0, 100));
        try s.update(&f, testId(1), b);
        try s.bars(&f, testId(1), b, test_style);
        try f.popTransform();
        try f.end();
        try testing.expectEqual(w, s.barRects(b).vertical.?.thumb.y);
    }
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

test "a thumb that fills its track can't move the view" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{ .y = 300 };
    var b = barBounds(100, 550);
    b.view.h = 15; // shorter than the 20 px minimum thumb
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 105, .y = 15 } }});
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 15 } }});
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_motion = .{ .x = 105, .y = 12 } }}); // dragged
    try testing.expectEqual(300, s.y);
}

test "a press is judged against the thumb the user saw, before this frame's wheel" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(100, 550); // thumb at 10..30
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 105, .y = 11 } }});
    // The wheel moves the thumb to 12.4..32.4; the press at 11 was on it.
    _ = try frameWithBars(&ui, &s, b, &.{ wheel(1), .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 11 } } });
    try testing.expectEqual(40, s.y); // held where it was: no jump
}

test "the horizontal thumb drags too, and letting go of the window ends a drag" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    // View 100 wide at x 10; content 400: thumb 25 of a 100 px track.
    const b = barBounds(400, 50);
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 15, .y = 55 } }});
    _ = try frameWithBars(&ui, &s, b, &.{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 15, .y = 55 } },
        .{ .pointer_motion = .{ .x = 40, .y = 55 } },
    });
    try testing.expectEqual(100, s.x); // 25 of 75 px of travel: a third of 300
    _ = try frameWithBars(&ui, &s, b, &.{ .pointer_leave, .{ .pointer_enter = .{ .x = 80, .y = 55 } } });
    try testing.expectEqual(100, s.x);
}

test "the thumb lights up under the pointer, not anywhere on the track" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const f = try frameWithBars(&ui, &s, barBounds(100, 200), &.{.{ .pointer_enter = .{ .x = 105, .y = 50 } }});
    _ = f;
    const g = try frameWithBars(&ui, &s, barBounds(100, 200), &.{}); // hovered: on the track, below the thumb
    try testing.expectEqual(test_style.thumb, g.list.commands.items[1].rect.color);
}

test "scrollbars describe themselves: which axis, where it is, and whether it's held" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(400, 200); // both bars
    _ = try frameWithBars(&ui, &s, b, &.{.{ .pointer_enter = .{ .x = 105, .y = 15 } }});
    s.y = 75; // half of the 150 px it can scroll
    var f = try frameWithBars(&ui, &s, b, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 15 } }});
    const n = f.semantics.nodes.items;
    try testing.expectEqual(2, n.len);
    try testing.expectEqual(.scrollbar, n[0].role);
    try testing.expectEqualStrings("vertical", n[0].label);
    try testing.expect(n[0].state.pressed);
    try testing.expectEqual(s.barRects(b).vertical.?.track, n[0].bounds);
    try testing.expectEqualStrings("horizontal", n[1].label);
    try testing.expectEqualStrings("0%", n[1].value);
    try testing.expect(!n[1].state.pressed);
    // The drag moved the view; the value says where it is now.
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d:.0}%", .{100 * s.y / 150}), n[0].value);
    f = try frameWithBars(&ui, &s, barBounds(100, 50), &.{}); // fits: no bars, no nodes
    try testing.expectEqual(0, f.semantics.nodes.items.len);
}

test "a wheel over a button drawn in the view scrolls the view, scopes or not" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = bounds(100, 500);
    const btn: Rect = .{ .x = 20, .y = 20, .w = 20, .h = 20 };
    for (0..2) |_| {
        var f = try ui.begin(200, 200, 1);
        try s.update(&f, testId(1), b);
        _ = try f.interact(testId(2), btn, .{ .click = true }); // no pushId
        try f.pushId(testId(9)); // a keyed row: a scope, not a region
        _ = try f.interact(testId(3), .{ .x = 50, .y = 20, .w = 20, .h = 20 }, .{ .click = true });
        f.popId();
        ui.addEvent(.{ .pointer_enter = .{ .x = 25, .y = 25 } });
    }
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = 1, .source = .wheel } });
    ui.addEvent(.{ .pointer_motion = .{ .x = 55, .y = 25 } });
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = 1, .source = .wheel } });
    var f = try ui.begin(200, 200, 1);
    try s.update(&f, testId(1), b);
    try testing.expectEqual(2 * b.step, s.y);
}

test "overlay bars (no track drawn) take presses on the thumb only; the rest goes beneath" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Scroll = .{};
    const b = barBounds(100, 550); // thumb at y 10..30 of a 10..60 track, x 100..110
    const overlay: Scroll.BarStyle = .{ .track = .hexa(0x00000000), .thumb = test_style.thumb, .thumb_hot = test_style.thumb_hot };
    const Under = struct {
        /// A frame in which a region beneath the bars (registered first) takes clicks.
        fn frame(u: *Ui, sc: *Scroll, bb: Scroll.Bounds, style: Scroll.BarStyle, events: []const Event) !@import("input.zig").Interaction {
            for (events) |e| u.addEvent(e);
            var f = try u.begin(200, 200, 1);
            try sc.update(&f, testId(1), bb);
            const i = try f.interact(testId(2), bb.view, .{ .click = true });
            try sc.bars(&f, testId(1), bb, style);
            return i;
        }
    };
    _ = try Under.frame(&ui, &s, b, overlay, &.{.{ .pointer_enter = .{ .x = 105, .y = 45 } }});
    // On the track, below the thumb: the text beneath gets it, the view stays.
    const under = try Under.frame(&ui, &s, b, overlay, &.{.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 45 } }});
    try testing.expect(under.pressed);
    try testing.expectEqual(0, s.y);
    _ = try Under.frame(&ui, &s, b, overlay, &.{.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 105, .y = 45 } }});
    // The thumb still drags.
    _ = try Under.frame(&ui, &s, b, overlay, &.{
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = 105, .y = 15 } },
        .{ .pointer_motion = .{ .x = 105, .y = 30 } },
    });
    try testing.expectEqual(250, s.y);
}

test "content billions of pixels tall still scrolls a notch at a time" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    // 100 million lines of 17 px.
    var s: Scroll = .{ .y = 1_700_000_000 };
    try frame(&ui, &s, bounds(100, 2e9), &.{.{ .pointer_enter = inside }});
    try frame(&ui, &s, bounds(100, 2e9), &.{wheel(1)});
    try testing.expectEqual(1_700_000_040, s.y);
}

/// #831: a header at y 0–20 over a scroll view's viewport (y 20–100),
/// its content's button at `button` registered after the header.
fn underHeader(ui: *Ui, button: Rect, events: []const Event) !struct { header: bool, button: bool } {
    for (events) |e| ui.addEvent(e);
    var f = try ui.begin(200, 200, 1);
    const header = try f.interact(testId(10), .{ .x = 0, .y = 0, .w = 100, .h = 20 }, .{ .click = true });
    const s: Scroll = .{};
    try s.begin(&f, .{ .x = 0, .y = 20, .w = 100, .h = 80 });
    const b = try f.interact(testId(11), button, .{ .click = true, .focus = true });
    try s.end(&f);
    // After `end`, regions aren't cut any more.
    const after = try f.interact(testId(12), .{ .x = 0, .y = 150, .w = 10, .h = 10 }, .{ .click = true });
    _ = after;
    try f.end();
    return .{ .header = header.clicked, .button = b.clicked };
}

fn clickAt(x: f32, y: f32) [3]Event {
    const p: Event.Point = .{ .x = x, .y = y };
    return .{ .{ .pointer_motion = p }, .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } }, .{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } } };
}

test "#831: content scrolled under a fixed header doesn't take the header's click; half shown, it takes clicks on its shown half only" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const half: Rect = .{ .x = 0, .y = 5, .w = 100, .h = 30 }; // y 5–35: 5–20 under the header
    _ = try underHeader(&ui, half, &.{});
    var got = try underHeader(&ui, half, &clickAt(50, 10));
    try testing.expect(got.header);
    try testing.expect(!got.button);
    got = try underHeader(&ui, half, &clickAt(50, 30));
    try testing.expect(got.button);
    // Wholly out of view: no click, wherever it was.
    const gone: Rect = .{ .x = 0, .y = 120, .w = 100, .h = 20 };
    _ = try underHeader(&ui, gone, &.{});
    got = try underHeader(&ui, gone, &clickAt(50, 130));
    try testing.expect(!got.button);
}

test "#831: a node half scrolled out keeps its bounds, its shown part cut to both views; a popup's nodes inside aren't cut" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(200, 200, 1);
    const s: Scroll = .{};
    try s.begin(&f, .{ .x = 0, .y = 20, .w = 100, .h = 80 });
    try s.begin(&f, .{ .x = 50, .y = 0, .w = 100, .h = 200 });
    const b: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 };
    try f.describe(.{ .id = testId(5), .role = .button, .label = "B", .bounds = b });
    try f.pushLayer(.popup);
    try f.describe(.{ .id = testId(6), .role = .menu, .label = "M", .bounds = b });
    try f.popLayer();
    try s.end(&f);
    try s.end(&f);
    const nodes = f.semantics.nodes.items;
    try testing.expectEqual(b, nodes[0].bounds);
    try testing.expectEqual(Rect{ .x = 50, .y = 20, .w = 50, .h = 20 }, nodes[0].shown.?);
    try testing.expectEqual(null, nodes[1].shown);
    try f.end();
}
