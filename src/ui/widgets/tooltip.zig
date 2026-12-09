// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Tooltips: a short text shown below a widget once the pointer has
//! rested on it a moment, or once the keyboard (Tab) has focused it;
//! gone when the pointer leaves or presses, the focus moves on, or Escape
//! is pressed. The widget's semantic node is described by the text, so a
//! screen reader reads it with the widget, and, while it shows, by the
//! tooltip's node (`described_by`). The wait asks the frame loop
//! for a frame when it's over (`Frame.redraw_in`), so an idle window
//! stays idle. Where the window has popups of its own
//! (`Frame.popup_native`) it goes on one, with no grab, placed by the
//! system below the widget and free to pass the window's edge.
//! WAI-ARIA tooltip pattern:
//! https://www.w3.org/WAI/ARIA/apg/patterns/tooltip/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Store = @import("../core/store.zig").Store;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const popup = @import("popup.zig");
const common = @import("common.zig");
const Input = @import("../core/input.zig").Input;
const Id = @import("../core/id.zig").Id;

/// How a tooltip behaves.
pub const Options = struct {
    /// Tells apart tooltips built by the same call (in a loop).
    key: u64 = 0,
    /// How long the pointer rests before it shows, in ms.
    delay_ms: u32 = 500,
};

const State = struct {
    /// When the pointer came to rest on the widget, or the keyboard
    /// focused it (`Frame.time_ms`).
    since: ?i64 = null,
    /// Pressed since: hidden until the pointer leaves.
    pressed: bool = false,
    /// Escape pressed since the keyboard focused the widget: hidden until
    /// the focus leaves it.
    dismissed: bool = false,
    /// Shown last frame (Escape then hides it, and goes no further).
    shown: bool = false,
};

/// Shows `text` below `rect` (a widget's) once the pointer has been over
/// it, or the keyboard has focused it, for `delay_ms`; call it right
/// after the widget, with the widget's rect. It takes no input, so the
/// widget keeps its hover and clicks.
///
/// The widget is the one built with that rect just before; when it is
/// interactive, "over it" means hovering it (a popup on top hides the
/// tooltip), and its semantic node gets `text` as its description. A
/// rect no widget has (a picture) falls back to the pointer's position.
// ponytail: the widget is found by its rect: a disabled widget (no
// region) gets the pointer's position and no description, and a picture
// exactly the size of an interactive region built before it binds to it.
// A widget id argument would end the guessing.
pub fn tooltip(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, opts: Options) (error{OutOfMemory} || Store.Error)!void {
    const tip_id = f.id(src, opts.key);
    const st = try f.state(State, tip_id);
    const in = f.input.?;
    const widget = widgetAt(in, rect);
    if (widget != .none) try f.describeBy(widget, text);
    const over = if (widget != .none) in.hovered == widget else if (f.pointer) |p| pointerOn(f, in, rect, p) else false;
    const keyed = widget != .none and in.focused == widget and in.focus_by_key and !covered(in, widget);
    // Dismissed until the keyboard focus leaves; then it starts over.
    if (!keyed and st.dismissed) st.* = .{};
    if (keyed) for (f.events, 0..) |e, i| {
        if (e != .key or !e.key.pressed or e.key.key != .escape) continue;
        if (i < f.targets.len and f.targets[i] != widget) continue;
        // Escape hides a tooltip that's showing and goes no further (a
        // dialog stays open); one still waiting is quietly cancelled.
        if (st.shown and !f.escape_taken) f.escape_taken = true;
        st.dismissed = true;
        st.shown = false;
    };
    // Escape hid it: the pointer resting on the widget doesn't bring it
    // back (nor would it take the next Escape).
    if (st.dismissed) return;
    if (!over and !(keyed and !st.dismissed)) {
        st.* = .{ .dismissed = st.dismissed };
        return;
    }
    if (over) for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
        st.pressed = true;
    };
    st.shown = false;
    if ((over and st.pressed and !keyed) or in.active != .none) return;
    // A clock that went back (a test's, a system clock set) starts over.
    const since = if (st.since) |at| if (at <= f.time_ms) at else f.time_ms else f.time_ms;
    st.since = since;
    const waited = f.time_ms - since;
    if (waited < opts.delay_ms) {
        const left: u32 = @intCast(opts.delay_ms - waited);
        f.redraw_in = @min(f.redraw_in orelse left, left);
        return;
    }

    const s = f.scale;
    const size = f.theme.text.small * s;
    const pad_x = @round(f.theme.spacing.md * s);
    const pad_y = @round(f.theme.spacing.xs * s);
    const line = @ceil(measure.lineMetricsFor(f.faces, text, size).height);
    const w = @ceil(measure.width(f.faces, text, size)) + 2 * pad_x;
    const h = line + 2 * pad_y;
    const screen: Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    const gap = @round(f.theme.spacing.sm * s);
    // On a surface of its own (no grab: it takes no input) the system
    // places it, past the window's edge if need be.
    const key = @backingInt(tip_id);
    var box = popup.place(rect, w, h, screen, .below, gap);
    if (f.popupPlace(key)) |p| if (p.box) |b| {
        box = b;
    };
    _ = try f.pushPopup(.tooltip, .{ .key = key, .anchor = rect, .width = w, .height = h, .side = .below, .gap = gap });
    // It fades in each time it shows (`common.appear`).
    const fading = try common.beginFade(f, box, try common.appear(f, .of(tip_id, @src(), 0)));
    // Text on the text color: the contrast of text, in either theme.
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .rect = box, .color = c.text, .radius = .all(f.theme.radii.md * s) } });
    try label.draw(f, box, text, .{ .size = f.theme.text.small, .color = c.background, .@"align" = .center });
    try common.endFade(f, fading);
    try f.describe(.{ .id = tip_id, .role = .tooltip, .label = text, .bounds = box });
    f.relate(widget, .described_by, tip_id);
    try f.popLayer();
    st.shown = true;
}

/// Whether the pointer is on the part of `rect` (no widget's) that
/// shows: inside it and the clip, under no region that blocks what's
/// beneath (a popup, a dialog's backdrop) laid over it last frame:
/// every layer's over the base, and the base's after the count built
/// before it this frame.
// ponytail: "over it" is known by order only in the base layer, where a
// rect's place among last frame's regions is the count built before it;
// in a layer (a picture in a dialog) a popup over it isn't seen. A
// widget id argument would end that too.
fn pointerOn(f: *const Ui.Frame, in: *const Input, rect: Rect, p: anytype) bool {
    const part = common.visible(f, rect) orelse return false;
    if (!(p.x >= part.x and p.x < part.x + part.w and p.y >= part.y and p.y < part.y + part.h)) return false;
    if (f.open_layers.items.len > 0) return true;
    // Last frame's regions are in last frame's scale.
    const q = in.inRegions(p, f.scale).?;
    const regions = in.regions.items;
    for (regions[@min(in.next.items.len, in.regions_base, regions.len)..]) |r| {
        if (r.sense.block and q.x >= r.rect.x and q.x < r.rect.x + r.rect.w and q.y >= r.rect.y and q.y < r.rect.y + r.rect.h) return false;
    }
    return true;
}

/// Whether a region that blocks what's beneath (a popup, a dialog's
/// backdrop) lay over `widget` last frame: its tooltip stays hidden.
fn covered(in: *const Input, widget: Id) bool {
    const regions = in.regions.items;
    const at = for (regions, 0..) |r, i| {
        if (r.id == widget) break i;
    } else return false;
    const w = regions[at].rect;
    for (regions[at + 1 ..]) |r| {
        if (!r.sense.block) continue;
        if (r.rect.x < w.x + w.w and w.x < r.rect.x + r.rect.w and r.rect.y < w.y + w.h and w.y < r.rect.y + r.rect.h) return true;
    }
    return false;
}

/// The widget built with `rect` most recently this frame, or none.
fn widgetAt(in: *const Input, rect: Rect) Id {
    var i = in.next.items.len;
    while (i > 0) {
        i -= 1;
        const r = in.next.items[i];
        if (std.meta.eql(r.rect, rect)) return r.id;
    }
    return .none;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const target: Rect = .{ .x = 50, .y = 50, .w = 80, .h = 30 };

fn tip(t: *t_ui.TestUi, now: i64) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 300, 1);
    try tooltip(&f, @src(), target, "Save the file", .{});
    try f.end();
    return f;
}

fn shown(f: *const Ui.Frame) ?Rect {
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) return n.bounds;
    return null;
}

test "a tooltip shows once the pointer has rested on its widget, below it; the wait asks for its frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try tip(&t, 0);
    try testing.expectEqual(null, f.redraw_in); // nothing to wait for
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try tip(&t, 1000);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(500, f.redraw_in.?);
    f = try tip(&t, 1400);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(100, f.redraw_in.?);
    f = try tip(&t, 1500);
    const r = shown(&f).?;
    try testing.expect(r.y >= target.y + target.h);
    try testing.expect(r.w > 40 and r.h > 10);
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) try testing.expectEqualStrings("Save the file", n.label);
    try testing.expectEqual(null, f.redraw_in);
}

test "#392: with popups of the window's own, a tooltip shown asks for one below its widget, taking no grab, and is drawn where the system put it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    var places: []const @import("../platform/frame.zig").Place = &.{};
    for ([_]i64{ 1000, 1500, 1600 }) |now| {
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        f.popup_native = true;
        f.popup_places = places;
        try tooltip(&f, @src(), target, "Save the file", .{});
        try f.end();
        if (now == 1000) {
            try testing.expectEqual(0, f.popup_asks.items.len); // still waiting
            continue;
        }
        try testing.expectEqual(1, f.popup_asks.items.len);
        const ask = f.popup_asks.items[0];
        try testing.expect(!ask.grab);
        try testing.expectEqual(target, ask.anchor);
        try testing.expectEqual(.below, ask.side);
        try testing.expectEqual(0, f.list.commands.items.len); // on its own surface
        const box = t_ui.firstIn(f.native_layers.items[0].list.commands.items, .rect).?.rect;
        if (now == 1500) {
            try testing.expect(box.y >= target.y + target.h);
            places = &.{.{ .key = ask.key, .box = .{ .x = 300, .y = 290, .w = ask.width, .h = ask.height } }};
        } else {
            try testing.expectEqual(places[0].box.?, box);
            try testing.expectEqual(places[0].box.?, shown(&f).?);
        }
    }
}

test "#413: a tooltip fades in when it shows, and starts over each time it shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 0);
    var f = try tip(&t, 500);
    try testing.expectEqual(0, t_ui.first(&f, .push_group).?.opacity);
    try testing.expect(f.redraw);
    f = try tip(&t, 600);
    const half = @import("../core/animate.zig").transition.tween.ease.at(0.5);
    try testing.expectEqual(@as(u8, @intFromFloat(@round(255 * half))), t_ui.first(&f, .push_group).?.opacity);
    f = try tip(&t, 700);
    try testing.expectEqual(null, t_ui.first(&f, .push_group));
    try testing.expect(!f.redraw);
    // Away and back: it fades in again.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 200 } });
    _ = try tip(&t, 800);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 900);
    f = try tip(&t, 1400);
    try testing.expectEqual(0, t_ui.first(&f, .push_group).?.opacity);
}

test "leaving or pressing hides it; back on the widget it waits again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 0);
    var f = try tip(&t, 600);
    try testing.expect(shown(&f) != null);
    // A press hides it while the pointer stays.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 60, .y = 60 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 60, .y = 60 } });
    f = try tip(&t, 700);
    try testing.expectEqual(null, shown(&f));
    f = try tip(&t, 2000);
    try testing.expectEqual(null, shown(&f));
    // Out and back: the wait starts over.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 200 } });
    f = try tip(&t, 2100);
    try testing.expectEqual(null, f.redraw_in);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try tip(&t, 2200);
    try testing.expectEqual(null, shown(&f));
    f = try tip(&t, 2700);
    try testing.expect(shown(&f) != null);
}

test "a tooltip doesn't take the widget's hover or clicks" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const button = @import("button.zig").button;
    const Two = struct {
        fn build(f: *Ui.Frame) !bool {
            const clicked = try button(f, @src(), target, "Save", .{});
            try tooltip(f, @src(), target, "Save the file", .{});
            try f.end();
            return clicked;
        }
    };
    var f = try t.frame(400, 300, 1);
    _ = try Two.build(&f);
    t_ui.click(&t.ui, 60, 60);
    f = try t.frame(400, 300, 1);
    try testing.expect(try Two.build(&f));
}

test "a clock that goes back starts the wait over" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 10_000_000_000);
    const f = try tip(&t, 0);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(500, f.redraw_in.?);
}

/// A button at `target` with its tooltip, and a second button to Tab to;
/// a popup over the first when `cover` is set.
const Keyed = struct {
    var cover: bool = false;
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        const button = @import("button.zig").button;
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        _ = try button(&f, @src(), target, "Save", .{});
        try tooltip(&f, @src(), target, "Save the file", .{});
        _ = try button(&f, @src(), .{ .x = 200, .y = 50, .w = 80, .h = 30 }, "Open", .{});
        if (cover) {
            var open = true;
            if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |_| try popup.endPopup(&f);
        }
        try f.end();
        return f;
    }
};

fn described(f: *const Ui.Frame) []const u8 {
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Save")) return n.description;
    return "";
}

test "Tab to the widget shows its tooltip after the delay; Escape or leaving hides it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t_ui.key(&t.ui, .tab); // focuses Save
    var f = try Keyed.build(&t, 100);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(500, f.redraw_in.?);
    f = try Keyed.build(&t, 600);
    try testing.expect(shown(&f) != null);
    // Escape hides it, and it stays hidden while the focus stays.
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 700);
    try testing.expectEqual(null, shown(&f));
    f = try Keyed.build(&t, 2000);
    try testing.expectEqual(null, shown(&f));
    // Away and back: the wait starts over.
    t_ui.key(&t.ui, .tab);
    f = try Keyed.build(&t, 2100);
    try testing.expectEqual(null, shown(&f));
    t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    f = try Keyed.build(&t, 2200);
    try testing.expectEqual(null, shown(&f));
    f = try Keyed.build(&t, 2700);
    try testing.expect(shown(&f) != null);
}

test "focus from a click doesn't show it: that's the pointer's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t_ui.click(&t.ui, 210, 60); // focuses Open; the pointer stays there
    _ = try Keyed.build(&t, 100);
    const f = try Keyed.build(&t, 5000);
    try testing.expectEqual(null, shown(&f));
}

test "the widget's semantic node is described by the tooltip's text, shown or not" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    const f = try Keyed.build(&t, 0);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqualStrings("Save the file", described(&f));
}

test "a popup over the widget hides its tooltip, though the pointer is over the widget's rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = true;
    defer Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } }); // under the popup
    _ = try Keyed.build(&t, 100);
    const f = try Keyed.build(&t, 5000);
    try testing.expectEqual(null, shown(&f));
}

test "Escape hides a keyboard-focus tooltip though the pointer is on the widget; the next Escape goes on (a dialog closes)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 0);
    t_ui.key(&t.ui, .tab);
    var f = try Keyed.build(&t, 100);
    f = try Keyed.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
    try testing.expect(f.escape_taken);
    f = try Keyed.build(&t, 3000);
    try testing.expectEqual(null, shown(&f));
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 3100);
    try testing.expect(!f.escape_taken);
}

test "a popup over a keyboard-focused widget hides its tooltip too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = true;
    defer Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t_ui.key(&t.ui, .tab);
    _ = try Keyed.build(&t, 100);
    const f = try Keyed.build(&t, 5000);
    try testing.expectEqual(null, shown(&f));
}

test "#465: a tooltip shown describes its widget by relation too; hidden, only by text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t_ui.key(&t.ui, .tab); // focuses Save
    var f = try Keyed.build(&t, 100);
    const Id_ = @import("../core/id.zig").Id;
    var save: ?@import("../core/semantics.zig").Node = null;
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Save")) {
        save = n;
    };
    try testing.expectEqual(Id_.none, save.?.described_by);
    f = try Keyed.build(&t, 600);
    var tip_id: Id_ = .none;
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) {
        tip_id = n.id;
    };
    try testing.expect(tip_id != .none);
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Save")) try testing.expectEqual(tip_id, n.described_by);
}

/// A tooltip on a picture (no widget at its rect), a popup over it
/// when `cover`, the picture clipped away when `clipped`.
const Picture = struct {
    var cover = false;
    var clipped = false;
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        if (clipped) try f.add(.{ .push_clip = .{ .x = 0, .y = 0, .w = 40, .h = 40 } });
        try tooltip(&f, @src(), target, "A picture", .{});
        if (clipped) try f.add(.pop_clip);
        if (cover) {
            var open = true;
            if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |_| try popup.endPopup(&f);
        }
        try f.end();
        return f;
    }
};

test "#586: a picture's tooltip doesn't show through a popup over it, nor where it is clipped away" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    defer Picture.cover = false;
    defer Picture.clipped = false;
    for ([_][2]bool{ .{ true, false }, .{ false, true }, .{ false, false } }) |c| {
        Picture.cover = c[0];
        Picture.clipped = c[1];
        _ = try Picture.build(&t, 0);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } }); // under the popup
        _ = try Picture.build(&t, 100);
        const f = try Picture.build(&t, 5000);
        if (c[0] or c[1]) try testing.expectEqual(null, shown(&f)) else try testing.expect(shown(&f) != null);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
        _ = try Picture.build(&t, 5100);
    }
}

/// A picture's tooltip (no delay) under a popup built in the frame
/// before only: `extra` base widgets before it, at `scale`.
fn pictureAfterPopup(t: *t_ui.TestUi, scale: f32, extra: usize, at: Rect, pointer: @import("../platform/event.zig").Event.Point) !Ui.Frame {
    var f = try t.frame(400, 300, 1);
    var open = true;
    if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |_| try popup.endPopup(&f);
    try f.end();
    t.ui.addEvent(.{ .pointer_motion = pointer });
    f = try t.frame(400, 300, scale);
    for (0..extra) |i| _ = try f.interact(.of(.none, @src(), i), .{ .x = 300, .y = 250, .w = 5, .h = 5 }, .{ .click = true });
    try tooltip(&f, @src(), at, "A picture", .{ .delay_ms = 0 });
    try f.end();
    return f;
}

test "review of #589: a popup over a picture last frame hides its tooltip whatever was built before it this frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for (0..3) |extra| {
        const f = try pictureAfterPopup(&t, 1, extra, target, .{ .x = 60, .y = 60 });
        try testing.expectEqual(null, shown(&f));
    }
}

test "review of #589: after a scale change the popup over a picture still hides its tooltip" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const at2: Rect = .{ .x = target.x * 2, .y = target.y * 2, .w = target.w * 2, .h = target.h * 2 };
    const f = try pictureAfterPopup(&t, 2, 0, at2, .{ .x = 120, .y = 120 });
    try testing.expectEqual(null, shown(&f));
}
