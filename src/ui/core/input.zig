// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Input routing: which widget an event goes to. While a frame is built,
//! each interactive widget registers a region (its ID, a rectangle and
//! what it senses); the next frame's events are routed against those
//! regions, the topmost (registered last, drawn on top) first. A UI
//! rebuilt every frame can't know where widgets are before building them,
//! so routing uses where they were one frame ago, as every immediate-mode
//! UI does.
//!
//! Routing gives every frame:
//! - `hovered`: the widget under the pointer (none while another is held);
//! - `pressed`, `clicked`: the left button went down on a widget, or came
//!   up over the widget it went down on;
//! - `active`: the widget held by the left button, from press to release
//!   (dragging);
//! - `focused`: the widget keyboard input goes to, set by clicking a
//!   focusable widget (kept by clicking a widget that isn't, cleared by
//!   clicking where there is none) and moved by Tab and Shift+Tab in
//!   registration order, unless the focused widget keeps Tab;
//! - for each scroll event, the topmost scroll region under the pointer.
//!
//! Lookups that need a sense (scroll, focus) pass through regions without
//! it: a wheel over a button in a scroll view scrolls the view.
//! ponytail: that also passes through an overlay (a popup over a scroll
//! view scrolls the view beneath); give regions their parent scope and
//! pass through to ancestors only, once overlays exist.

const std = @import("std");
const Ui = @import("Ui.zig");
const Id = @import("id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Event = @import("../platform/event.zig").Event;

/// What a region responds to.
pub const Sense = struct {
    click: bool = false,
    scroll: bool = false,
    focus: bool = false,
    /// Keeps Tab while focused (a text editor indents with it) instead of
    /// letting it move focus.
    tab: bool = false,
};

/// An interactive widget's area, in pixels.
pub const Region = struct { id: Id, rect: Rect, sense: Sense };

/// How one widget is being interacted with this frame.
pub const Interaction = struct {
    hovered: bool = false,
    /// The left button went down on it this frame.
    pressed: bool = false,
    /// Where it went down (pixels, the frame's scale), when `pressed`.
    pressed_at: Event.Point = .{ .x = 0, .y = 0 },
    /// The left button is held on it (pressed on it, not yet released).
    active: bool = false,
    /// The left button came up over it after going down on it.
    clicked: bool = false,
    focused: bool = false,
};

// ponytail: key codes are evdev's until keyboard input (#12) names keys
// and tracks modifiers; Shift released while the window is unfocused
// stays held until pressed again (no keyboard leave yet).
const key_tab = 15;
const key_left_shift = 42;
const key_right_shift = 54;

/// Routing state, kept across frames.
pub const Input = struct {
    gpa: std.mem.Allocator,
    /// Regions from the last frame: this frame's events are routed to them.
    regions: std.ArrayList(Region) = .empty,
    /// The scale `regions` are in.
    regions_scale: f32 = 1,
    /// Regions the frame being built registers.
    next: std.ArrayList(Region) = .empty,
    next_scale: f32 = 1,
    hovered: Id = .none,
    pressed: Id = .none,
    active: Id = .none,
    clicked: Id = .none,
    /// Where `pressed` went down, in the frame's scale.
    pressed_at: Event.Point = .{ .x = 0, .y = 0 },
    focused: Id = .none,
    shift: bool = false,

    pub fn init(gpa: std.mem.Allocator) Input {
        return .{ .gpa = gpa };
    }

    pub fn deinit(in: *Input) void {
        in.regions.deinit(in.gpa);
        in.next.deinit(in.gpa);
    }

    /// Starts a frame at `scale`: routes `events` (which start with the
    /// pointer at `pointer_before`, in `scale_before`) to last frame's
    /// regions, and fills `targets` (one per event) with the widget each
    /// goes to: for a scroll, the topmost scroll region under the
    /// pointer; none for others.
    pub fn beginFrame(in: *Input, targets: []Id, events: []const Event, pointer_before: ?Event.Point, scale_before: f32, scale: f32) void {
        std.debug.assert(targets.len == events.len);
        std.mem.swap(std.ArrayList(Region), &in.regions, &in.next);
        in.next.clearRetainingCapacity();
        in.regions_scale = in.next_scale;
        in.next_scale = scale;
        in.pressed = .none;
        in.clicked = .none;
        // A widget that wasn't built can't be held or take keys.
        if (!in.has(in.active)) in.active = .none;
        if (!in.has(in.focused)) in.focused = .none;

        var pointer = pointer_before;
        var pointer_scale = scale_before;
        for (events, targets) |e, *target| {
            Ui.trackPointer(&pointer, &pointer_scale, e);
            target.* = .none;
            const at = in.inRegions(pointer, pointer_scale);
            switch (e) {
                .pointer_button => |b| if (b.button == .left) {
                    if (b.pressed) {
                        in.active = in.topmost(at, .click);
                        in.pressed = in.active;
                        // The frame's scale (the pointer may be in an
                        // older one before a resize in this frame).
                        const factor = if (pointer_scale != 0) scale / pointer_scale else 1;
                        in.pressed_at = .{ .x = b.x * factor, .y = b.y * factor };
                        // A focusable widget takes focus, nothing at all
                        // clears it, a widget that isn't (a toolbar
                        // button) leaves it.
                        const focus = in.topmost(at, .focus);
                        if (focus != .none or in.topmost(at, null) == .none) in.focused = focus;
                    } else {
                        if (in.active != .none and in.topmost(at, .click) == in.active) in.clicked = in.active;
                        in.active = .none;
                    }
                },
                .scroll => target.* = in.topmost(at, .scroll),
                // The compositor ended the press elsewhere (a grab broke):
                // no release follows, so let go here.
                .pointer_leave => in.active = .none,
                .key => |k| switch (k.code) {
                    key_left_shift, key_right_shift => in.shift = k.pressed,
                    key_tab => if (k.pressed and !in.keepsTab()) in.cycleFocus(),
                    else => {},
                },
                else => {},
            }
        }
        in.hovered = in.topmost(in.inRegions(pointer, pointer_scale), null);
        if (in.active != .none and in.hovered != in.active) in.hovered = .none;
    }

    fn keepsTab(in: *const Input) bool {
        for (in.regions.items) |r| if (r.id == in.focused and r.sense.tab) return true;
        return false;
    }

    /// Registers a region for routing the next frame's events.
    pub fn add(in: *Input, r: Region) error{OutOfMemory}!void {
        try in.next.append(in.gpa, r);
    }

    /// How `id` is being interacted with this frame.
    pub fn interaction(in: *const Input, id: Id) Interaction {
        if (id == .none) return .{};
        return .{
            .hovered = in.hovered == id,
            .pressed = in.pressed == id,
            .pressed_at = if (in.pressed == id) in.pressed_at else .{ .x = 0, .y = 0 },
            .active = in.active == id,
            .clicked = in.clicked == id,
            .focused = in.focused == id,
        };
    }

    fn has(in: *const Input, id: Id) bool {
        if (id == .none) return false;
        for (in.regions.items) |r| if (r.id == id) return true;
        return false;
    }

    /// `p` (in `scale`) in the scale of `regions`.
    fn inRegions(in: *const Input, p: ?Event.Point, scale: f32) ?Event.Point {
        var q = p orelse return null;
        if (scale != 0 and scale != in.regions_scale) {
            q.x *= in.regions_scale / scale;
            q.y *= in.regions_scale / scale;
        }
        return q;
    }

    /// The topmost region at `p` that senses `sense` (any, for null).
    fn topmost(in: *const Input, p: ?Event.Point, sense: ?std.meta.FieldEnum(Sense)) Id {
        const q = p orelse return .none;
        var i = in.regions.items.len;
        while (i > 0) {
            i -= 1;
            const r = in.regions.items[i];
            const senses = if (sense) |which| switch (which) {
                inline else => |field| @field(r.sense, @tagName(field)),
            } else true;
            if (senses and contains(r.rect, q)) return r.id;
        }
        return .none;
    }

    /// Moves focus to the next focusable region (the previous one with
    /// Shift), wrapping around; from no focus, to the first (last).
    fn cycleFocus(in: *Input) void {
        var first: Id = .none;
        var last: Id = .none;
        var before: Id = .none; // the focusable region before the focused one
        var after: Id = .none; // and after it
        var seen = false;
        for (in.regions.items) |r| {
            if (!r.sense.focus) continue;
            if (first == .none) first = r.id;
            last = r.id;
            if (r.id == in.focused) {
                seen = true;
            } else if (!seen) {
                before = r.id;
            } else if (after == .none) {
                after = r.id;
            }
        }
        if (!seen) {
            in.focused = if (in.shift) last else first;
        } else if (in.shift) {
            in.focused = if (before != .none) before else last;
        } else {
            in.focused = if (after != .none) after else first;
        }
    }
};

fn contains(r: Rect, p: Event.Point) bool {
    return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
}

const testing = std.testing;

fn testId(n: u64) Id {
    return @fromBackingInt(@intCast(n));
}

const outer: Region = .{ .id = testId(1), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .click = true, .scroll = true } };
const inner: Region = .{ .id = testId(2), .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .sense = .{ .click = true, .scroll = true } };
const button: Region = .{ .id = testId(3), .rect = .{ .x = 50, .y = 50, .w = 10, .h = 10 }, .sense = .{ .click = true } };

fn focusable(n: u64, x: f32) Region {
    return .{ .id = testId(n), .rect = .{ .x = x, .y = 0, .w = 10, .h = 10 }, .sense = .{ .click = true, .focus = true } };
}

/// One frame: routes `events` to the last frame's regions, then registers
/// `regions` for the next.
fn step(in: *Input, arena: std.mem.Allocator, regions: []const Region, events: []const Event, pointer: ?Event.Point) ![]Id {
    const targets = try arena.alloc(Id, events.len);
    in.beginFrame(targets, events, pointer, 1, 1);
    for (regions) |r| try in.add(r);
    return targets;
}

fn press(x: f32, y: f32) Event {
    return .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } };
}

fn release(x: f32, y: f32) Event {
    return .{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } };
}

fn key(code: u32, pressed: bool) Event {
    return .{ .key = .{ .code = code, .pressed = pressed } };
}

const wheel: Event = .{ .scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel } };

test "the topmost region under the pointer is hovered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, inner };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 15, .y = 15 });
    try testing.expect(in.interaction(inner.id).hovered);
    try testing.expect(!in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 50, .y = 50 });
    try testing.expect(in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    try testing.expect(!in.interaction(outer.id).hovered);
    try testing.expectEqual(Interaction{}, in.interaction(.none));
}

test "a click is a press and a release on the same widget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{press(55, 55)}, null);
    try testing.expectEqual(Interaction{ .hovered = true, .pressed = true, .pressed_at = .{ .x = 55, .y = 55 }, .active = true }, in.interaction(button.id));
    _ = try step(&in, arena.allocator(), &regions, &.{release(55, 55)}, .{ .x = 55, .y = 55 });
    try testing.expectEqual(Interaction{ .hovered = true, .clicked = true }, in.interaction(button.id));
    // Down and up in one frame: both.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(55, 55) }, .{ .x = 55, .y = 55 });
    try testing.expect(in.interaction(button.id).pressed and in.interaction(button.id).clicked);
    // Down on the button, up elsewhere: no click, for either.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(5, 5) }, .{ .x = 55, .y = 55 });
    try testing.expect(!in.interaction(button.id).clicked and !in.interaction(outer.id).clicked);
}

test "while a widget is held, it keeps the pointer and nothing else is hovered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), .{ .pointer_motion = .{ .x = 5, .y = 5 } } }, null);
    try testing.expectEqual(Interaction{ .pressed = true, .pressed_at = .{ .x = 55, .y = 55 }, .active = true }, in.interaction(button.id));
    try testing.expect(!in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 5, .y = 5 });
    try testing.expect(in.interaction(button.id).active); // still held
}

test "clicking focuses a focusable widget, elsewhere unfocuses; Tab cycles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), focusable(12, 20), focusable(13, 40) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(25, 5), release(25, 5) }, null);
    try testing.expectEqual(testId(12), in.focused);
    try testing.expect(in.interaction(testId(12)).focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(90, 90), release(90, 90) }, null);
    try testing.expectEqual(Id.none, in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ key(key_tab, true), key(key_tab, false) }, null);
    try testing.expectEqual(testId(11), in.focused); // from nothing: the first
    _ = try step(&in, arena.allocator(), &regions, &.{ key(key_tab, true), key(key_tab, true) }, null);
    try testing.expectEqual(testId(13), in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ key(key_tab, true), key(key_left_shift, true), key(key_tab, true), key(key_tab, true) }, null);
    try testing.expectEqual(testId(12), in.focused); // to 11 (wraps), then back to 13, then 12
    _ = try step(&in, arena.allocator(), &regions, &.{ key(key_left_shift, false), key(key_tab, true) }, null);
    try testing.expectEqual(testId(13), in.focused);
}

test "a widget that is no longer built loses focus and its hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), focusable(12, 20) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), regions[1..], &.{press(5, 5)}, null); // 11 gone next frame
    try testing.expectEqual(testId(11), in.focused);
    try testing.expectEqual(testId(11), in.active);
    _ = try step(&in, arena.allocator(), regions[1..], &.{}, null);
    try testing.expectEqual(Id.none, in.focused);
    try testing.expectEqual(Id.none, in.active);
}

test "each scroll goes to the innermost scroll region under the pointer then" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, inner, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const targets = try step(&in, arena.allocator(), &regions, &.{
        wheel, // at (15, 15): inner
        .{ .pointer_motion = .{ .x = 55, .y = 55 } },
        wheel, // over the button, which doesn't scroll: outer
        .pointer_leave,
        wheel, // nowhere
    }, .{ .x = 15, .y = 15 });
    try testing.expectEqualSlices(Id, &.{ inner.id, .none, outer.id, .none, .none }, targets);
}

test "a scale change mid-frame keeps routing where the pointer was" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    in.beginFrame(&.{}, &.{}, null, 1, 1);
    try in.add(inner); // registered at scale 1
    var targets: [3]Id = undefined;
    in.beginFrame(&targets, &.{
        wheel,
        .{ .resize = .{ .width = 200, .height = 200, .scale = 2 } },
        wheel, // the pointer is now (30, 30) at scale 2: still (15, 15) in inner's
    }, .{ .x = 15, .y = 15 }, 1, 2);
    try testing.expectEqualSlices(Id, &.{ inner.id, .none, inner.id }, &targets);
}

test "a pointer that leaves mid-press lets go, without a click" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), .pointer_leave, .{ .pointer_enter = .{ .x = 5, .y = 5 } } }, null);
    try testing.expectEqual(Id.none, in.active);
    try testing.expectEqual(Id.none, in.clicked);
    try testing.expect(in.interaction(outer.id).hovered);
}

test "a release outside the window lets go, without a click" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{button};
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(-20, 300) }, null);
    try testing.expectEqual(Id.none, in.active);
    try testing.expectEqual(Id.none, in.clicked);
}

test "only the left button presses, clicks and focuses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{focusable(11, 0)};
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{
        .{ .pointer_button = .{ .button = .right, .pressed = true, .x = 5, .y = 5 } },
        .{ .pointer_button = .{ .button = .right, .pressed = false, .x = 5, .y = 5 } },
    }, null);
    try testing.expectEqual(Interaction{ .hovered = true }, in.interaction(testId(11)));
}

test "pressing a click-only widget keeps focus; pressing nothing clears it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(5, 5), release(5, 5) }, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(55, 55) }, null); // a toolbar button
    try testing.expectEqual(testId(11), in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(90, 90), release(90, 90) }, null);
    try testing.expectEqual(Id.none, in.focused);
}

test "Tab with one focusable widget stays, with none does nothing; a widget can keep Tab" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    _ = try step(&in, arena.allocator(), &.{button}, &.{}, null);
    _ = try step(&in, arena.allocator(), &.{focusable(11, 0)}, &.{key(key_tab, true)}, null);
    try testing.expectEqual(Id.none, in.focused);
    _ = try step(&in, arena.allocator(), &.{focusable(11, 0)}, &.{ key(key_tab, true), key(key_tab, true) }, null);
    try testing.expectEqual(testId(11), in.focused);
    // A text editor indents with Tab: focused, it keeps the key.
    var editor = focusable(12, 20);
    editor.sense.tab = true;
    const regions = [_]Region{ focusable(11, 0), editor };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(25, 5), release(25, 5), key(key_tab, true) }, null);
    try testing.expectEqual(testId(12), in.focused);
}
