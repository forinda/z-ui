// SPDX-License-Identifier: MIT

//! Tooltips: a short text shown below a widget once the pointer has
//! rested on it a moment, or once the keyboard (Tab) has focused it;
//! gone when the pointer leaves or presses, the focus moves on, or Escape
//! is pressed (WCAG 2.2 SC 1.4.13, Content on Hover or Focus: dismissed
//! without moving the pointer or the focus, hoverable: the pointer may
//! move onto it, and persistent). The widget's semantic node is described by the text, so a
//! screen reader reads it with the widget, and, while it shows, by the
//! tooltip's node (`described_by`). The wait asks the frame loop
//! for a frame when it's over (`Frame.redrawIn`), so an idle window
//! stays idle. Where the window has popups of its own
//! (`Frame.popup_native`) it goes on one, with no grab, placed by the
//! system below the widget and free to pass the window's edge. Text
//! wider than `Options.max_width` (360 logical px) wraps onto more
//! lines, newlines always start one, and the box grows down (above the
//! widget when there's no room below). Text found only once the
//! pointer rests (a language server's hover) is built empty with
//! `Options.due`: it's set the frame the delay is over, and the text
//! given later shows at once.
//! WAI-ARIA tooltip pattern:
//! https://www.w3.org/WAI/ARIA/apg/patterns/tooltip/
//! https://www.w3.org/WAI/WCAG22/Understanding/content-on-hover-or-focus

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
    /// The widget it is for: its node is described by the text, and the
    /// pointer over its region (else over `rect`, when it has none)
    /// shows it. `.none`: no widget (a picture), only the pointer over
    /// `rect`. Null: the widget built with `rect` most recently.
    widget: ?Id = null,
    /// The widest it grows, logical pixels: longer text wraps onto more
    /// lines. Null: one line, however long. Newlines always start a line.
    max_width: ?f32 = 360,
    /// For text looked up once the pointer rests (a language server's
    /// hover): with `text` empty nothing shows, and this is set true the
    /// one frame the delay is over with the pointer still on the widget
    /// and nothing over it. Given its text in a later frame while the
    /// pointer stays, it shows at once.
    due: ?*bool = null,
};

/// What a tooltip shows for: the pointer over its widget, the keyboard
/// focus on it, or both.
const Cause = struct { over: bool, keyed: bool };

const State = struct {
    /// When the pointer came to rest on the widget, or the keyboard
    /// focused it (`Frame.time_ms`).
    since: ?i64 = null,
    /// Escape pressed while it showed or waited, or a press (the wheel on
    /// the tooltip) while the pointer was over it: hidden until what
    /// showed it ends (the pointer leaves, the focus moves).
    dismissed: ?Cause = null,
    /// Shown last frame (Escape then hides it, and goes no further).
    shown: bool = false,
    /// Where it showed last (last frame's pixels) when the pointer showed
    /// it (not the focus alone), kept while Escape keeps it hidden: the
    /// pointer on it (or in the gap between it and the widget) is still
    /// over the widget (#607).
    box: ?Rect = null,
    /// The scale `box` is in: at another, it's forgotten.
    box_scale: f32 = 1,
    /// `Options.due` set for this rest (#634).
    told: bool = false,
};

/// Shows `text` below `rect` (a widget's) once the pointer has been over
/// it, or the keyboard has focused it, for `delay_ms`; call it right
/// after the widget, with the widget's rect. It takes no input, so the
/// widget keeps its hover and clicks.
///
/// The widget is `opts.widget`, else the one built with that rect just
/// before; when it is interactive, "over it" means hovering it (a popup
/// on top hides the tooltip), and its semantic node gets `text` as its
/// description. A widget with no region (a picture, a label) falls back
/// to the pointer's position.
///
/// It is hoverable (WCAG 1.4.13): shown by the pointer, the pointer
/// moving off the widget onto the tooltip, across the gap between them,
/// keeps it shown, unless a popup now lies over the widget. Its box then
/// takes the hover and clicks from what's beneath it; a press or the
/// wheel on it hides it. One shown by the focus alone takes nothing, and
/// goes with the focus.
///
/// Escape hides it, shown by the pointer or the focus, until the pointer
/// leaves the widget (and the tooltip) or the focus moves (Tab back to it
/// shows it again).
/// While it shows it takes the key (`Frame.escape_taken`) only when the
/// key went to its widget; else, hidden or still waiting, the key goes on
/// to the focused widget (a popup, a dialog, a field).
// ponytail: the gap is bridged by its rows across both (widget and
// tooltip), not by a grace time: a pointer leaving the widget sideways
// before going down hides it; a short timer (Primer's) would keep it.
// ponytail: the wheel on the tooltip hides it, its first notch spent
// there; passing the wheel through needs a region sense for that.
// ponytail: a press on a tooltip reaching past a popup it's in closes
// the popup (`popup.inside` knows only its rect and nested popups).
// ponytail: a picture's (no region) is "under a popup" when its rect's
// centre is.
// ponytail: with no `opts.widget` the widget is found by its rect: a
// disabled widget (no region) gets the pointer's position and no
// description, and a picture exactly the size of an interactive region
// built before it binds to it unless given `.widget = .none`.
pub fn tooltip(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, opts: Options) (error{OutOfMemory} || Store.Error)!void {
    const tip_id = f.id(src, opts.key);
    const st = try f.state(State, tip_id);
    const in = f.input.?;
    const widget = opts.widget orelse widgetAt(in, rect);
    // Where its widget is drawn (#954): through its own transforms closed
    // already (a style's, `Styled.end`), then those open here.
    const drawn = f.drawnRect(if (widget != .none) common.closedThrough(f, widget, rect) else rect);
    if (widget != .none and text.len > 0) try f.describeBy(widget, text);
    const region = widget != .none and hasRegion(in, widget);
    const on_widget = if (region) in.hovered == widget else if (f.pointer) |p| pointerOn(f, in, rect, p) else false;
    // On the tooltip last frame showed (its box, or the gap to it).
    // Not across a scale change (`rect` is this frame's; the box is
    // forgotten, dismissed or not), nor once a popup lies over the
    // widget: for a picture, over the centre of the part that shows.
    if (st.box != null and st.box_scale != f.scale) st.box = null;
    const tip_free = if (region) !covered(in, widget, tip_id) else if (common.visible(f, rect)) |seen| pointerOn(f, in, rect, @as(@import("../platform/event.zig").Event.Point, centreOf(f.drawnRect(seen)))) else false;
    const on_tip = if (st.box) |b| if (in.inRegions(f.pointer, f.scale)) |q| in.regions_scale == f.scale and tip_free and onTip(b, drawn, q) else false else false;
    const over = on_widget or on_tip;
    const keyed = region and in.focused == widget and in.focus_by_key and !covered(in, widget, tip_id);
    // Dismissed until each cause it was shown by has ended; the focus
    // coming by key starts it over (WAI-ARIA: shown on focus).
    if (st.dismissed) |*d| {
        if (keyed and !d.keyed) {
            st.* = .{};
        } else {
            d.over = d.over and over;
            d.keyed = d.keyed and keyed;
            if (!d.over and !d.keyed) st.* = .{};
        }
    }
    if (st.dismissed == null and (over or keyed)) for (f.events, 0..) |e, i| {
        if (e != .key or !e.key.pressed or e.key.sym != .escape or e.key.repeat) continue;
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super or m.shift) continue;
        // The key went to the widget (focused), or to none in the test
        // runner's frames with no targets.
        const to_widget = !(i < f.targets.len and f.targets[i] != widget);
        if (!(keyed and to_widget) and !over) continue;
        // Escape hides it. Showing, it takes the key only when the key
        // went to its widget (a dialog it's in stays open); else the key
        // goes on to the focused widget, as GTK and Qt pass a key on.
        // One still waiting is quietly cancelled.
        if (st.shown and !f.escape_taken and to_widget and widget != .none) f.escape_taken = true;
        st.dismissed = .{ .over = over, .keyed = keyed };
        st.shown = false;
        break;
    };
    // Escape hid it: the pointer resting on the widget doesn't bring it
    // back (nor would it take the next Escape).
    if (st.dismissed != null) return;
    if (!over and !keyed) {
        st.* = .{};
        return;
    }
    // A press (the wheel on the tooltip) hides it as Escape does, the
    // focus that also showed it included; its box no longer blocks.
    if (over) for (f.events) |e| if ((e == .pointer_button and e.pointer_button.pressed) or (e == .scroll and on_tip and !on_widget)) {
        st.dismissed = .{ .over = over, .keyed = keyed };
        st.shown = false;
        return;
    };
    st.shown = false;
    st.box = null;
    if (in.active != .none) return;
    // No text yet (#634): the wait is the pointer's rest alone; the
    // focus has nothing to show, and a key starts the wait over.
    if (text.len == 0) {
        var restart = !over;
        for (f.events) |e| restart = restart or (e == .key and e.key.pressed);
        if (restart) {
            st.since = null;
            st.told = false;
        }
        if (!over) return;
    }
    // A clock that went back (a test's, a system clock set) starts over.
    const since = if (st.since) |at| if (at <= f.time_ms) at else f.time_ms else f.time_ms;
    st.since = since;
    const waited = f.time_ms - since;
    if (waited < opts.delay_ms) {
        const left: u32 = @intCast(opts.delay_ms - waited);
        f.redrawIn(left);
        return;
    }
    // No text yet: the app is told, once, to look it up.
    if (text.len == 0) {
        if (!st.told) if (opts.due) |d| {
            d.* = true;
        };
        st.told = true;
        return;
    }

    const s = f.scale;
    const size = f.theme.text_sizes.caption * s;
    const pad_x = @round(f.theme.spacing.md * s);
    const pad_y = @round(f.theme.spacing.xs * s);
    // Wrapped at `max_width` (newlines always), the box as wide as its
    // widest line and as tall as its lines.
    const wraps = opts.max_width != null;
    const lc = try label.content(f, text, .{ .size = f.theme.text_sizes.caption, .wrap = wraps });
    // Never wider than the window: placed, it would be cut to it.
    const room = @max(0, f.width - 2 * pad_x);
    const inner = @min(room, if (opts.max_width) |m| @min(lc.max_width, @round(m * s) - 2 * pad_x) else lc.max_width);
    const lines_h = if (f.faces.len == 0) 0 else lc.height(lc.ctx, inner);
    // One line at the height its lines take: the style's line height
    // when it wraps, as `label.content` measured them (#959).
    const line_height = if (wraps) f.theme.textStyle(.caption).line_height else null;
    const line = @ceil(measure.withLineHeight(measure.lineMetricsFor(f.faces, text, size), size, line_height).height);
    const one = lines_h <= line;
    const w = (if (one and !wraps) @ceil(measure.width(f.faces, text, size)) else inner) + 2 * pad_x;
    const h = @max(line, lines_h) + 2 * pad_y;
    const screen: Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    const gap = @round(f.theme.spacing.sm * s);
    // On a surface of its own (no grab: it takes no input) the system
    // places it, past the window's edge if need be.
    const key = @backingInt(tip_id);
    var box = popup.place(drawn, w, h, screen, .below, gap);
    if (f.popupPlace(key)) |p| if (p.box) |b| {
        box = b;
    };
    _ = try f.pushPopup(.tooltip, .{ .key = key, .anchor = drawn, .width = w, .height = h, .side = .below, .gap = gap });
    // It fades in each time it shows (`common.appear`).
    const fading = try common.beginFade(f, box, try common.appear(f, .of(tip_id, @src(), 0)));
    // Text on the text color: the contrast of text, in either theme.
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = box, .color = c.text, .radius = .all(f.theme.radii.md * s) } });
    if (one) {
        // Wrapping, at the style's line height the box was sized by.
        try label.draw(f, box, text, .{ .size = f.theme.text_sizes.caption, .color = c.background, .@"align" = .center, .wrap = wraps });
    } else {
        try label.draw(f, .{ .x = box.x + pad_x, .y = box.y + pad_y, .w = @max(0, box.w - 2 * pad_x), .h = @max(0, box.h - 2 * pad_y) }, text, .{ .size = f.theme.text_sizes.caption, .color = c.background, .wrap = wraps });
    }
    try fading.end();
    try f.describe(.{ .id = tip_id, .role = .tooltip, .label = text, .bounds = box });
    f.relate(widget, .described_by, tip_id);
    // Shown by the pointer, its box hides what's beneath from the
    // pointer (hoverable, #607): hovering it isn't hovering another
    // widget, and a press on it is its own. Shown by the focus alone,
    // it takes nothing.
    if (over) _ = try f.interact(tip_id, box, .{ .block = true });
    try f.popLayer();
    st.shown = true;
    st.box = if (over) box else null;
    st.box_scale = s;
}

/// Whether the pointer is on the part of `rect` (no widget's) that
/// shows: inside it and the clip, under no region that blocks what's
/// beneath (a popup, a dialog's backdrop) laid over it last frame:
/// every layer's over the base, and the base's after the count built
/// before it this frame; in a layer, those after the region built last
/// in it (a popup over a label in a dialog).
// ponytail: in the base layer a rect's place among last frame's regions
// is the count built before it; in a layer, just past the region built
// last in it. A layer with none built before the rect (or that region
// new this frame) can't place it: a popup over it isn't seen there.
fn pointerOn(f: *const Ui.Frame, in: *const Input, rect: Rect, p: anytype) bool {
    const part = f.drawnRect(common.visible(f, rect) orelse return false);
    if (!(p.x >= part.x and p.x < part.x + part.w and p.y >= part.y and p.y < part.y + part.h)) return false;
    // Last frame's regions are in last frame's scale.
    const q = in.inRegions(p, f.scale).?;
    const regions = in.regions.items;
    const from = if (f.open_layers.items.len == 0) @min(in.next.items.len, in.regions_base, regions.len) else from: {
        // In a layer (a label in a dialog): just past the region built
        // last in it, where it lay last frame.
        const open = f.open_layers.items[f.open_layers.items.len - 1];
        if (in.next.items.len == open.regions_from) return true;
        const last = in.next.items[in.next.items.len - 1].id;
        break :from for (regions, 0..) |r, i| {
            if (r.id == last) break i + 1;
        } else return true;
    };
    for (regions[from..]) |r| {
        if (r.sense.block and r.hits(.{ .x = q.x, .y = q.y })) return false;
    }
    return true;
}

/// Whether `q` is on the tooltip at `box` for the widget at `rect`: in
/// the box, or in the gap between the two, across both (a pointer going
/// down from a narrow icon button to the far side of its tooltip).
fn onTip(box: Rect, rect: Rect, q: anytype) bool {
    if (q.x >= box.x and q.x < box.x + box.w and q.y >= box.y and q.y < box.y + box.h) return true;
    const x0 = @min(box.x, rect.x);
    const x1 = @max(box.x + box.w, rect.x + rect.w);
    const y0 = @min(box.y, rect.y);
    const y1 = @max(box.y + box.h, rect.y + rect.h);
    // Above or below: the rows between them; beside: the columns.
    const rows = q.y >= @min(box.y + box.h, rect.y + rect.h) and q.y < @max(box.y, rect.y);
    const cols = q.x >= @min(box.x + box.w, rect.x + rect.w) and q.x < @max(box.x, rect.x);
    return (rows and q.x >= x0 and q.x < x1) or (cols and q.y >= y0 and q.y < y1);
}

/// Whether a region that blocks what's beneath (a popup, a dialog's
/// backdrop) lay over `widget` last frame: its tooltip stays hidden.
/// The tooltip's own region (`own`) doesn't count.
fn covered(in: *const Input, widget: Id, own: Id) bool {
    const regions = in.regions.items;
    const at = for (regions, 0..) |r, i| {
        if (r.id == widget) break i;
    } else return false;
    const w = drawnOf(regions[at]);
    for (regions[at + 1 ..]) |q| {
        if (!q.sense.block or q.id == own) continue;
        const r = drawnOf(q);
        if (r.x < w.x + w.w and w.x < r.x + r.w and r.y < w.y + w.h and w.y < r.y + r.h) return true;
    }
    return false;
}

/// A region's rect where it was drawn (#954): through its inverse's inverse.
fn drawnOf(r: @import("../core/input.zig").Region) Rect {
    const inv = r.inverse orelse return r.rect;
    const t = inv.inverse() orelse return r.rect;
    return @import("../render/transform.zig").rectThrough(t, r.rect);
}

fn centreOf(r: Rect) @import("../platform/event.zig").Event.Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

/// Whether `widget` registered a region this frame.
fn hasRegion(in: *const Input, widget: Id) bool {
    for (in.next.items) |r| if (r.id == widget) return true;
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
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;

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
        const box = t_ui.firstIn(f.native_layers.items[0].list.commands.items, .rect).?.bounds;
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
            if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |pop| try pop.end();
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
        if (clipped) try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 40, .h = 40 } });
        try tooltip(&f, @src(), target, "A picture", .{});
        if (clipped) try f.draw(.pop_clip);
        if (cover) {
            var open = true;
            if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |pop| try pop.end();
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
    if (try popup.beginPopup(&f, @src(), &open, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |pop| try pop.end();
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

test "#598: Escape hides a tooltip shown by hover, and goes on (nothing has the focus); it stays hidden while the pointer stays, and shows again once the pointer has left and come back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 600);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 700);
    try testing.expectEqual(null, shown(&f));
    try testing.expect(!f.escape_taken);
    f = try Keyed.build(&t, 3000);
    try testing.expectEqual(null, shown(&f));
    // Away and back: the wait starts over, and it shows.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 200 } });
    _ = try Keyed.build(&t, 3200);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try Keyed.build(&t, 3300);
    try testing.expectEqual(null, shown(&f));
    f = try Keyed.build(&t, 3800);
    try testing.expect(shown(&f) != null);
}

test "#598: a picture's tooltip hides on Escape too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Picture.build(&t, 0);
    var f = try Picture.build(&t, 600);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Picture.build(&t, 700);
    try testing.expectEqual(null, shown(&f));
    f = try Picture.build(&t, 3000);
    try testing.expectEqual(null, shown(&f));
}

/// A dialog holding a button at `target` with its tooltip; `open` its flag.
const InDialog = struct {
    var open = true;
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        const button = @import("button.zig").button;
        const dialog = @import("dialog.zig");
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        if (try dialog.beginDialog(&f, @src(), &open, 300, 200, .{ .title = "Dialog" })) |dlg| {
            _ = try button(&f, @src(), target, "Save", .{});
            try tooltip(&f, @src(), target, "Save the file", .{});
            try dlg.end();
        }
        try f.end();
        return f;
    }
};

test "#598: in a dialog, Escape hides a hover tooltip and the dialog stays; the next Escape closes it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    InDialog.open = true;
    _ = try InDialog.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try InDialog.build(&t, 100);
    var f = try InDialog.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try InDialog.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
    try testing.expect(InDialog.open);
    t_ui.key(&t.ui, .escape);
    _ = try InDialog.build(&t, 900);
    try testing.expect(!InDialog.open);
}

/// A button at `target` with its tooltip in the base, and a popup open
/// away from it, built after it, while `open`.
const WithPopup = struct {
    var open = true;
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        const button = @import("button.zig").button;
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        _ = try button(&f, @src(), target, "Save", .{});
        try tooltip(&f, @src(), target, "Save the file", .{});
        if (try popup.beginPopup(&f, @src(), &open, .{ .x = 250, .y = 150, .w = 10, .h = 10 }, 100, 60, .{})) |pop| try pop.end();
        try f.end();
        return f;
    }
};

test "#598: with no tooltip shown, Escape goes on to the popup; with one shown by hover beneath a popup, the popup takes it first" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]i64{ 200, 5000 }) |wait| {
        WithPopup.open = true;
        _ = try WithPopup.build(&t, 0);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
        _ = try WithPopup.build(&t, 100);
        const before = try WithPopup.build(&t, 100 + wait); // still waiting, or shown
        try testing.expectEqual(wait > 1000, shown(&before) != null);
        t_ui.key(&t.ui, .escape);
        const f = try WithPopup.build(&t, 200 + wait);
        try testing.expect(!WithPopup.open);
        try testing.expectEqual(null, shown(&f));
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
        _ = try WithPopup.build(&t, 300 + wait);
    }
}

test "#598: a picture's tooltip with no widget (`widget = .none`) binds to no widget that has its rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const button = @import("button.zig").button;
    var f = try t.frame(400, 300, 1);
    _ = try button(&f, @src(), target, "Save", .{});
    try tooltip(&f, @src(), target, "A picture", .{ .widget = .none });
    try f.end();
    try testing.expectEqualStrings("", described(&f));
}

test "#598: a tooltip given its widget's id describes it, and with no region shows by the pointer's place" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Labelled = struct {
        fn build(tt: *t_ui.TestUi, now: i64) !Ui.Frame {
            const button = @import("button.zig").button;
            tt.ui.clock_ms = now;
            var f = try tt.frame(400, 300, 1);
            _ = try button(&f, @src(), target, "Save", .{});
            const id = f.id(@src(), 0);
            try f.describe(.{ .id = id, .role = .label, .label = "Saved", .bounds = target });
            try tooltip(&f, @src(), target, "At 14:05", .{ .widget = id });
            try f.end();
            return f;
        }
    };
    _ = try Labelled.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Labelled.build(&t, 100);
    const f = try Labelled.build(&t, 700);
    try testing.expectEqualStrings("", described(&f));
    for (f.semantics.nodes.items) |n| if (n.role == .label) try testing.expectEqualStrings("At 14:05", n.description);
    try testing.expect(shown(&f) != null);
}

/// A dialog holding a row (a click region) at `target` and a label on
/// it whose tooltip names the label (no region), then, while `cover`, a
/// popup over both.
const LabelInDialog = struct {
    var cover = false;
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        const dialog = @import("dialog.zig");
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        var open = true;
        if (try dialog.beginDialog(&f, @src(), &open, 300, 200, .{ .title = "Dialog" })) |dlg| {
            _ = try f.interact(f.id(@src(), 0), target, .{ .click = true });
            const id = f.id(@src(), 0);
            try f.describe(.{ .id = id, .role = .label, .label = "5 min ago", .bounds = target });
            try tooltip(&f, @src(), target, "At 14:05", .{ .widget = id, .delay_ms = 0 });
            var up = cover;
            if (try popup.beginPopup(&f, @src(), &up, .{ .x = 50, .y = 20, .w = 10, .h = 10 }, 120, 80, .{})) |pop| try pop.end();
            try dlg.end();
        }
        try f.end();
        return f;
    }
};

test "review of #598: a label's tooltip in a dialog doesn't show through a popup over it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    defer LabelInDialog.cover = false;
    for ([_]bool{ false, true }) |cover| {
        LabelInDialog.cover = cover;
        _ = try LabelInDialog.build(&t, 0);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } }); // under the popup
        _ = try LabelInDialog.build(&t, 100);
        const f = try LabelInDialog.build(&t, 5000);
        if (cover) try testing.expectEqual(null, shown(&f)) else try testing.expect(shown(&f) != null);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
        _ = try LabelInDialog.build(&t, 5100);
    }
}

test "review of #598: Shift+Escape leaves a hover tooltip shown" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.keyWith(&t.ui, .escape, .{ .shift = true });
    f = try Keyed.build(&t, 800);
    try testing.expect(shown(&f) != null);
}

/// A button at `target` with its tooltip, then a focusable widget that
/// takes Escape sent to it (`escape_taken`, as a find bar does), built
/// after it, or before it when `first`; `got` counts what it took.
const Later = struct {
    var first = false;
    var got: usize = 0;
    const field_rect: Rect = .{ .x = 200, .y = 200, .w = 80, .h = 30 };
    fn field(f: *Ui.Frame) !void {
        const id = f.id(@src(), 0);
        _ = try f.interact(id, field_rect, .{ .click = true, .focus = true });
        for (f.events, 0..) |e, i| if (e == .key and e.key.pressed and e.key.sym == .escape and i < f.targets.len and f.targets[i] == id and !f.escape_taken) {
            f.escape_taken = true;
            got += 1;
        };
    }
    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        const button = @import("button.zig").button;
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        if (first) try field(&f);
        _ = try button(&f, @src(), target, "Save", .{});
        try tooltip(&f, @src(), target, "Save the file", .{});
        if (!first) try field(&f);
        try f.end();
        return f;
    }
};

test "review of #598: a tooltip shown by hover hides on Escape and leaves the key to the focused widget, built before it or after" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    defer Later.first = false;
    for ([_]bool{ false, true }) |first| {
        Later.first = first;
        Later.got = 0;
        _ = try Later.build(&t, 0);
        t_ui.click(&t.ui, 210, 210); // focuses the field
        _ = try Later.build(&t, 100);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
        _ = try Later.build(&t, 200);
        var f = try Later.build(&t, 800);
        try testing.expect(shown(&f) != null);
        t_ui.key(&t.ui, .escape);
        f = try Later.build(&t, 900);
        try testing.expectEqual(null, shown(&f));
        try testing.expectEqual(1, Later.got);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
        _ = try Later.build(&t, 1000);
    }
}

test "review of #598: a focus tooltip hidden by Escape stays hidden when the pointer moves off, the focus staying" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    t_ui.key(&t.ui, .tab);
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
    _ = try Keyed.build(&t, 900);
    f = try Keyed.build(&t, 3000);
    try testing.expectEqual(null, shown(&f));
}

test "review of #598: a hover tooltip hidden by Escape shows again when Tab brings the focus to its widget, the pointer staying" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
    t_ui.key(&t.ui, .tab); // focuses Save
    _ = try Keyed.build(&t, 900);
    f = try Keyed.build(&t, 1500);
    try testing.expect(shown(&f) != null);
}

fn centre(r: Rect) @import("../platform/event.zig").Event {
    return .{ .pointer_motion = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } };
}

test "#607: the pointer moving from the widget onto its tooltip keeps it shown; off both, it hides" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 600);
    const box = shown(&f).?;
    t.ui.addEvent(centre(box));
    f = try Keyed.build(&t, 700);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
    f = try Keyed.build(&t, 5000);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 380, .y = 280 } });
    f = try Keyed.build(&t, 5100);
    try testing.expectEqual(null, shown(&f));
}

test "#607: a picture's tooltip is hoverable too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 0);
    var f = try tip(&t, 600);
    const box = shown(&f).?;
    t.ui.addEvent(centre(box));
    f = try tip(&t, 700);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 380, .y = 280 } });
    f = try tip(&t, 800);
    try testing.expectEqual(null, shown(&f));
}

test "#607: the gap between the widget and its tooltip keeps it shown on the way over" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 600);
    const box = shown(&f).?;
    try testing.expect(box.y > target.y + target.h);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = (target.y + target.h + box.y) / 2 } });
    f = try Keyed.build(&t, 700);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
    t.ui.addEvent(centre(box));
    f = try Keyed.build(&t, 800);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
    // Beside the gap, past both, it hides.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = target.x + target.w + 40, .y = (target.y + target.h + box.y) / 2 } });
    f = try Keyed.build(&t, 900);
    try testing.expectEqual(null, shown(&f));
}

test "#607: Escape hides a tooltip the pointer is over, and it stays hidden there; a press on it hides it too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 600);
    const box = shown(&f).?;
    t.ui.addEvent(centre(box));
    f = try Keyed.build(&t, 700);
    try testing.expect(shown(&f) != null);
    t_ui.key(&t.ui, .escape);
    f = try Keyed.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
    f = try Keyed.build(&t, 3000);
    try testing.expectEqual(null, shown(&f));
    // Back on the widget: hidden still (the hover never ended), until it
    // has left both and come back.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try Keyed.build(&t, 3100);
    f = try Keyed.build(&t, 4000);
    try testing.expectEqual(null, shown(&f));
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 380, .y = 280 } });
    _ = try Keyed.build(&t, 4100);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(&t, 4200);
    f = try Keyed.build(&t, 4800);
    const again = shown(&f).?;
    // A press on the tooltip hides it.
    t.ui.addEvent(centre(again));
    _ = try Keyed.build(&t, 4900);
    t_ui.click(&t.ui, again.x + again.w / 2, again.y + again.h / 2);
    f = try Keyed.build(&t, 5000);
    try testing.expectEqual(null, shown(&f));
}

test "#607: the tooltip's box takes the hover and clicks from what's beneath it, and nothing past it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const button = @import("button.zig").button;
    const Under = struct {
        var box: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        fn build(tu: *t_ui.TestUi, now: i64) !struct { f: Ui.Frame, clicked: bool, beside: bool } {
            tu.ui.clock_ms = now;
            var f = try tu.frame(400, 300, 1);
            _ = try button(&f, @src(), target, "Save", .{});
            try tooltip(&f, @src(), target, "Save the file", .{});
            // A button lying under the tooltip, and one beside the gap.
            const clicked = try button(&f, @src(), box, "Under", .{});
            const beside = try button(&f, @src(), .{ .x = target.x + target.w + 40, .y = target.y + target.h, .w = 60, .h = 30 }, "Beside", .{});
            try f.end();
            return .{ .f = f, .clicked = clicked, .beside = beside };
        }
    };
    _ = try Under.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Under.build(&t, 100);
    var r = try Under.build(&t, 600);
    Under.box = shown(&r.f).?;
    r = try Under.build(&t, 700);
    t.ui.addEvent(centre(Under.box));
    r = try Under.build(&t, 800);
    try testing.expect(shown(&r.f) != null);
    t_ui.click(&t.ui, Under.box.x + Under.box.w / 2, Under.box.y + Under.box.h / 2);
    r = try Under.build(&t, 900);
    try testing.expect(!r.clicked);
    // Past its box, clicks go where they did.
    t_ui.click(&t.ui, target.x + target.w + 50, target.y + target.h + 5);
    r = try Under.build(&t, 1000);
    try testing.expect(r.beside);
}

test "#607: on a surface of its own past the window's edge, the pointer on the tooltip keeps it shown" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var places: []const @import("../platform/frame.zig").Place = &.{};
    var f: Ui.Frame = undefined;
    for ([_]i64{ 0, 100, 600, 700, 800 }) |now| {
        if (now == 100) t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
        // A popup's pointer events come at its place in the window.
        if (now == 800) t.ui.addEvent(.{ .pointer_motion = .{ .x = 320, .y = 315 } });
        t.ui.clock_ms = now;
        f = try t.frame(400, 300, 1);
        f.popup_native = true;
        f.popup_places = places;
        try tooltip(&f, @src(), target, "Save the file", .{});
        try f.end();
        if (now == 600) {
            const ask = f.popup_asks.items[0];
            places = &.{.{ .key = ask.key, .box = .{ .x = 300, .y = 305, .w = ask.width, .h = ask.height } }};
        }
    }
    try testing.expectEqual(@as(?Rect, places[0].box.?), shown(&f));
}

/// Hovers `target` in `Keyed` until its tooltip shows; returns its box.
fn hoverShown(t: *t_ui.TestUi) !Rect {
    _ = try Keyed.build(t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try Keyed.build(t, 100);
    const f = try Keyed.build(t, 600);
    return shown(&f).?;
}

test "review of #607: a popup opening over the widget hides a tooltip the pointer is on" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    defer Keyed.cover = false;
    const box = try hoverShown(&t);
    t.ui.addEvent(centre(box));
    _ = try Keyed.build(&t, 700);
    Keyed.cover = true;
    _ = try Keyed.build(&t, 800);
    const f = try Keyed.build(&t, 900);
    try testing.expectEqual(null, shown(&f));
}

test "review of #607: a tooltip shown by Tab takes no clicks: one on its box goes beneath, and it goes with the focus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    _ = try Keyed.build(&t, 0);
    t_ui.key(&t.ui, .tab); // focuses Save
    _ = try Keyed.build(&t, 100);
    var f = try Keyed.build(&t, 600);
    const box = shown(&f).?;
    for (f.input.?.regions.items) |r| try testing.expect(!std.meta.eql(r.rect, box));
    // The pointer resting where the tooltip came doesn't keep it past
    // the focus.
    t.ui.addEvent(centre(box));
    _ = try Keyed.build(&t, 700);
    t_ui.key(&t.ui, .tab); // on to Open
    _ = try Keyed.build(&t, 800);
    f = try Keyed.build(&t, 900);
    try testing.expectEqual(null, shown(&f));
}

test "review of #607: the wheel on a tooltip hides it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    const box = try hoverShown(&t);
    t.ui.addEvent(centre(box));
    _ = try Keyed.build(&t, 700);
    t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 1 } });
    const f = try Keyed.build(&t, 800);
    try testing.expectEqual(null, shown(&f));
}

test "review of #607: the gap is bridged across both, so a pointer heading for the far side of a wider tooltip keeps it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    const box = try hoverShown(&t);
    try testing.expect(box.x + box.w > target.x + target.w + 2);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = box.x + box.w - 1, .y = (target.y + target.h + box.y) / 2 } });
    const f = try Keyed.build(&t, 700);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
}

test "review of #607: a picture's tooltip stays hoverable when only part of the picture shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const S = struct {
        fn build(tt: *t_ui.TestUi, now: i64) !Ui.Frame {
            tt.ui.clock_ms = now;
            var f = try tt.frame(400, 300, 1);
            // Only the picture's left quarter shows; its centre is clipped away.
            try f.draw(.{ .push_clip = .{ .x = 50, .y = 50, .w = 20, .h = 30 } });
            try tooltip(&f, @src(), target, "A picture", .{});
            try f.draw(.pop_clip);
            try f.end();
            return f;
        }
    };
    _ = try S.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try S.build(&t, 100);
    var f = try S.build(&t, 600);
    const box = shown(&f).?;
    t.ui.addEvent(centre(box));
    f = try S.build(&t, 700);
    try testing.expectEqual(@as(?Rect, box), shown(&f));
}

/// Save with its tooltip at `scale` (rects in pixels, as frames draw).
fn scaledSave(t: *t_ui.TestUi, now: i64, scale: f32) !Ui.Frame {
    const button = @import("button.zig").button;
    t.ui.clock_ms = now;
    var f = try t.frame(400 * scale, 300 * scale, scale);
    const at: Rect = .{ .x = target.x * scale, .y = target.y * scale, .w = target.w * scale, .h = target.h * scale };
    _ = try button(&f, @src(), at, "Save", .{});
    try tooltip(&f, @src(), at, "Save the file", .{});
    try f.end();
    return f;
}

test "review of #607: after a scale change the old tooltip's place doesn't keep Escape's dismissal" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try scaledSave(&t, 0, 1);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try scaledSave(&t, 100, 1);
    var f = try scaledSave(&t, 600, 1);
    const box = shown(&f).?;
    t_ui.key(&t.ui, .escape);
    f = try scaledSave(&t, 700, 1);
    try testing.expectEqual(null, shown(&f));
    // The scale changes, the pointer on the widget all along (60, 60
    // becoming 120, 120).
    t.ui.addEvent(.{ .resize = .{ .width = 800, .height = 600, .scale = 2 } });
    _ = try scaledSave(&t, 800, 2);
    f = try scaledSave(&t, 900, 2);
    try testing.expectEqual(null, shown(&f)); // dismissed still
    // Where the tooltip was at scale 1: neither the widget nor its
    // tooltip now. The dismissal ends there.
    const old = centre(box).pointer_motion;
    try testing.expect(old.x < target.x * 2 or old.y < target.y * 2);
    t.ui.addEvent(centre(box));
    _ = try scaledSave(&t, 1000, 2);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 120 } });
    _ = try scaledSave(&t, 1100, 2);
    f = try scaledSave(&t, 1700, 2);
    try testing.expect(shown(&f) != null);
}

test "review of #607: a press or the wheel on a tooltip shown by hover and focus both hides it, and the wheel goes beneath after" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Keyed.cover = false;
    for ([_]bool{ false, true }) |wheel| {
        _ = try Keyed.build(&t, 0);
        t_ui.key(&t.ui, .tab); // focuses Save
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
        _ = try Keyed.build(&t, 100);
        var f = try Keyed.build(&t, 600);
        const box = shown(&f).?;
        t.ui.addEvent(centre(box));
        _ = try Keyed.build(&t, 700);
        if (wheel) t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 1 } }) else t_ui.click(&t.ui, box.x + box.w / 2, box.y + box.h / 2);
        f = try Keyed.build(&t, 800);
        try testing.expectEqual(null, shown(&f));
        f = try Keyed.build(&t, 3000);
        try testing.expectEqual(null, shown(&f));
        // Its box no longer takes what's beneath it.
        for (f.input.?.regions.items) |r| try testing.expect(!std.meta.eql(r.rect, box));
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 290 } });
        t_ui.key(&t.ui, .tab);
        t_ui.key(&t.ui, .tab);
        _ = try Keyed.build(&t, 3100);
        _ = try Keyed.build(&t, 3200);
    }
}

const long_tip = "Formats the whole file with the language's formatter, then saves it. Undo puts back what it changed.";

/// A tooltip on `target` (or `at`) with `text`, the pointer resting on it
/// since 0, built at `now`.
fn wrapped(t: *t_ui.TestUi, now: i64, at: Rect, text: []const u8, opts: Options) !Ui.Frame {
    var f = try unended(t, now, at, text, opts);
    try f.end();
    return f;
}

fn unended(t: *t_ui.TestUi, now: i64, at: Rect, text: []const u8, opts: Options) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 300, 1);
    try tooltip(&f, @src(), at, text, opts);
    return f;
}

fn restOn(t: *t_ui.TestUi, at: Rect, text: []const u8, opts: Options) !Ui.Frame {
    _ = try wrapped(t, 0, at, text, opts);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = at.x + 10, .y = at.y + 10 } });
    _ = try wrapped(t, 100, at, text, opts);
    return wrapped(t, 700, at, text, opts);
}

test "#626: a long tooltip wraps at its maximum width and grows down; its node keeps the whole text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const f = try restOn(&t, target, long_tip, .{ .max_width = 240 });
    const box = shown(&f).?;
    const pad = 2 * @round(f.theme.spacing.md);
    try testing.expect(box.w <= 240 + pad);
    const line = @ceil(measure.lineMetricsFor(f.faces, long_tip, f.theme.text_sizes.caption).height);
    try testing.expect(box.h >= 3 * line);
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) try testing.expectEqualStrings(long_tip, n.label);
    // Short text keeps its own width, one line.
    var t2: t_ui.TestUi = undefined;
    try t2.init();
    defer t2.deinit();
    const g = try restOn(&t2, target, "Save the file", .{ .max_width = 240 });
    try testing.expect(shown(&g).?.h < 2 * line);
}

test "#626: newlines start new lines; with no maximum width a tooltip stays on one line" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const f = try restOn(&t, target, "Save\nCtrl+S", .{});
    const line = @ceil(measure.lineMetricsFor(f.faces, "Save", f.theme.text_sizes.caption).height);
    try testing.expect(shown(&f).?.h >= 2 * line);
    var t2: t_ui.TestUi = undefined;
    try t2.init();
    defer t2.deinit();
    const g = try restOn(&t2, target, long_tip, .{ .max_width = null });
    try testing.expect(shown(&g).?.h < 2 * line);
    try testing.expect(shown(&g).?.w > 240);
}

test "#959 review: at a line height under a font's own line, two lines still draw as two lines a line height apart, inside the box" {
    const Font = @import("../font/Font.zig");
    const TestFont = @import("../font/test_font.zig").TestFont;
    var tf: TestFont = .{ .line_gap = 1500 }; // a font's line far taller than its glyphs; A..C
    defer tf.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const gap = try Font.parse(try tf.build(false));
    var faces = [_]measure.Face{.{ .font = &gap, .id = try t.ui.glyphs.addFont(gap) }};
    t.ui.faces = &faces;
    t.ui.theme.line_height = 1;
    const f = try restOn(&t, target, "A\nB", .{});
    const box = shown(&f).?;
    const size = f.theme.text_sizes.caption;
    const want = @ceil(measure.withLineHeight(measure.lineMetricsFor(&faces, "A", size), size, 1).height);
    var ys: [4]f32 = undefined;
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and n < ys.len) {
        try testing.expect(c.glyph.y > box.y and c.glyph.y < box.y + box.h);
        ys[n] = c.glyph.y;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expectEqual(want, ys[1] - ys[0]);
}

test "#626: a tall tooltip near the window's bottom shows above its widget; the pointer can move onto it and it stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const low: Rect = .{ .x = 50, .y = 250, .w = 80, .h = 30 };
    const f = try restOn(&t, low, long_tip, .{ .max_width = 160 });
    const box = shown(&f).?;
    try testing.expect(box.y + box.h <= low.y);
    try testing.expect(box.h > 40);
    // To its top, far from the widget: still shown.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = box.x + 4, .y = box.y + 4 } });
    const g = try wrapped(&t, 800, low, long_tip, .{ .max_width = 160 });
    try testing.expect(shown(&g) != null);
}

test "#626: a wrapped tooltip in dark, light and high contrast (goldens)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "tooltip_wrapped_dark", "tooltip_wrapped_light", "tooltip_wrapped_high_contrast" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        const at: i64 = k * 10_000;
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 0, .y = 0 } });
        _ = try wrapped(&t, at, target, long_tip, .{ .max_width = 240 });
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
        _ = try wrapped(&t, at + 100, target, long_tip, .{ .max_width = 240 });
        var f = try unended(&t, at + 2000, target, long_tip, .{ .max_width = 240 });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

/// A tooltip whose text isn't there yet: the app looks it up once `due`.
const TextLater = struct {
    var text: []const u8 = "";
    var due = false;
    var cover = false;

    fn build(t: *t_ui.TestUi, now: i64) !Ui.Frame {
        t.ui.clock_ms = now;
        var f = try t.frame(400, 300, 1);
        const id = f.id(@src(), 0);
        _ = try f.interact(id, target, .{ .click = true });
        due = false;
        try tooltip(&f, @src(), target, text, .{ .due = &due });
        if (cover) {
            try f.pushLayer(.popup);
            _ = try f.interact(f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 400, .h = 300 }, .{ .block = true });
            try f.popLayer();
        }
        try f.end();
        return f;
    }
};

test "#634: a tooltip with no text yet says once when the pointer has rested the delay; its text given later shows at once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    TextLater.text = "";
    defer TextLater.text = "";
    _ = try TextLater.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    var f = try TextLater.build(&t, 100);
    try testing.expect(!TextLater.due);
    try testing.expectEqual(500, f.redraw_in.?);
    f = try TextLater.build(&t, 600);
    try testing.expect(TextLater.due);
    try testing.expectEqual(null, shown(&f));
    f = try TextLater.build(&t, 700);
    try testing.expect(!TextLater.due); // once
    TextLater.text = "fn main() void";
    f = try TextLater.build(&t, 800);
    try testing.expect(shown(&f) != null);
    try testing.expect(!TextLater.due);
}

test "#634: leaving or pressing starts the wait over; a popup over the widget keeps it from coming due" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    TextLater.text = "";
    _ = try TextLater.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 100);
    _ = try TextLater.build(&t, 600);
    try testing.expect(TextLater.due);
    // Off and back: due again only after another delay.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 250 } });
    _ = try TextLater.build(&t, 700);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 800);
    try testing.expect(!TextLater.due);
    _ = try TextLater.build(&t, 1300);
    try testing.expect(TextLater.due);
    // A press: over until the pointer leaves.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 1400);
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 1500);
    _ = try TextLater.build(&t, 3000);
    try testing.expect(!TextLater.due);
    // Covered by a popup: never due.
    TextLater.cover = true;
    defer TextLater.cover = false;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 250 } });
    _ = try TextLater.build(&t, 3100);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 3200);
    _ = try TextLater.build(&t, 4000);
    try testing.expect(!TextLater.due);
}

test "review of #719: a key starts a tooltip's wait for its text over; the focus alone never makes it due" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    TextLater.text = "";
    _ = try TextLater.build(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try TextLater.build(&t, 100);
    t_ui.key(&t.ui, .a);
    _ = try TextLater.build(&t, 400);
    _ = try TextLater.build(&t, 700); // 600 since the pointer came, 300 since the key
    try testing.expect(!TextLater.due);
    _ = try TextLater.build(&t, 900);
    try testing.expect(TextLater.due);
    // Focused by Tab, the pointer elsewhere: nothing to look up.
    var u: t_ui.TestUi = undefined;
    try u.init();
    defer u.deinit();
    _ = try TextLater.build(&u, 0);
    t_ui.key(&u.ui, .tab);
    _ = try TextLater.build(&u, 100);
    _ = try TextLater.build(&u, 200);
    _ = try TextLater.build(&u, 2000);
    try testing.expect(!TextLater.due);
}

test "review of #719: in a window narrower than its maximum width a tooltip wraps at the window's width, every line shown" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const small: Rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 };
    var f: Ui.Frame = undefined;
    for ([_]i64{ 0, 100, 700 }, 0..) |now, k| {
        if (k == 1) t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
        t.ui.clock_ms = now;
        f = try t.frame(160, 400, 1);
        try tooltip(&f, @src(), small, long_tip, .{});
        try f.end();
    }
    const box = shown(&f).?;
    try testing.expect(box.w <= 160);
    const pad_x = @round(f.theme.spacing.md);
    const pad_y = @round(f.theme.spacing.xs);
    const lc = try label.content(&f, long_tip, .{ .size = f.theme.text_sizes.caption, .wrap = true });
    try testing.expect(box.h >= lc.height(lc.ctx, box.w - 2 * pad_x) + 2 * pad_y);
}

fn turnedTip(t: *t_ui.TestUi, now: i64) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 400, 1);
    try f.pushTransform(.translation(0, 150));
    try tooltip(&f, @src(), target, "Moved", .{ .widget = .none });
    try f.popTransform();
    try f.end();
    return f;
}

test "review of #954: a tooltip through a transform shows where its widget is drawn, and is placed below that" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try turnedTip(&t, 0);
    // Where it's laid out: nothing drawn there.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try turnedTip(&t, 100);
    var f = try turnedTip(&t, 5000);
    try testing.expectEqual(null, shown(&f));
    // Where it's drawn.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 210 } });
    _ = try turnedTip(&t, 5100);
    f = try turnedTip(&t, 10000);
    const r = shown(&f).?;
    try testing.expect(r.y >= target.y + 150 + target.h);
}

test "review of #959: at a line height under a font's own line, one line draws inside the box too" {
    const Font = @import("../font/Font.zig");
    const TestFont = @import("../font/test_font.zig").TestFont;
    var tf: TestFont = .{ .line_gap = 1500 };
    defer tf.deinit();
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const gap = try Font.parse(try tf.build(false));
    var faces = [_]measure.Face{.{ .font = &gap, .id = try t.ui.glyphs.addFont(gap) }};
    t.ui.faces = &faces;
    t.ui.theme.line_height = 1;
    const f = try restOn(&t, target, "A", .{});
    const box = shown(&f).?;
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        try testing.expect(c.glyph.y > box.y and c.glyph.y < box.y + box.h);
        n += 1;
    };
    try testing.expectEqual(1, n);
}

fn movedButtonTip(t: *t_ui.TestUi, now: i64) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 400, 1);
    _ = try @import("button.zig").button(&f, @src(), target, "Save", .{ .style = .{ .transform = .{ .translate = .{ 0, 150 } } } });
    try tooltip(&f, @src(), target, "Moved", .{});
    try f.end();
    return f;
}

test "review of #954: a button moved by its own style gets its tooltip below where it's drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try movedButtonTip(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 210 } });
    _ = try movedButtonTip(&t, 100);
    const f = try movedButtonTip(&t, 5000);
    try testing.expect(shown(&f).?.y >= target.y + 150 + target.h);
}

fn offPictureTip(t: *t_ui.TestUi, now: i64) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 300, 1);
    try f.pushTransform(.translation(200, 0));
    try tooltip(&f, @src(), .{ .x = -100, .y = 50, .w = 80, .h = 30 }, "Moved in", .{ .widget = .none });
    try f.popTransform();
    try f.end();
    return f;
}

test "review of #954: a picture laid out off the window and moved into it shows its tooltip" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try offPictureTip(&t, 0);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 120, .y = 60 } });
    _ = try offPictureTip(&t, 100);
    const f = try offPictureTip(&t, 5000);
    try testing.expect(shown(&f) != null);
}
