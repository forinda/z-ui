// SPDX-License-Identifier: MIT

//! What interactive widgets share: keyboard activation, the focus ring,
//! the height of a control, fixed sizes for layout, and transitions.
//!
//! Transitions are GNOME's: libadwaita's stylesheet gives its buttons,
//! checks and switches `background 200ms $ease-out-quad`
//! (`animate.transition`). They change only what's drawn: input goes
//! where it would without them, from the first frame. Under reduced
//! motion (`Frame.reduceMotion`) they snap, and once there they ask for
//! no frames.
//!
//! Spec: https://gitlab.gnome.org/GNOME/libadwaita/-/blob/main/src/stylesheet/_common.scss

// ponytail: things fade in, never out: a popup, menu, tooltip or toast
// is gone the frame it closes (GTK's popovers close at once too), as
// fading out would mean drawing it after it's gone, with no input. A
// list's disclosure chevron and menu items' highlight don't move (GNOME
// highlights menu items at once). Fading draws the popup through an
// offscreen group for those 200 ms. Add fade-outs with a "closing" state
// kept by the popup when one is asked for.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Interaction = @import("../core/input.zig").Interaction;
const Key = @import("../platform/key.zig").Key;
const Id = @import("../core/id.zig").Id;
const fuzzy = @import("../text/fuzzy.zig");
const zui_utf8 = @import("../text/utf8.zig");
const text_run = @import("../text/run.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const animate = @import("../core/animate.zig");
const Color = @import("../render/color.zig").Color;

/// Two presses closer than this (ms) are a double click: the desktop's
/// time (`Frame.system.double_click_ms`), else GTK's default, 400.
pub fn doubleClickMs(f: *const Ui.Frame) u32 {
    return f.system.double_click_ms orelse 400;
}

/// Whether event `k` of the frame was sent to widget `id`: it was
/// focused when the event came (`Frame.targets`). In a frame built by
/// hand, without targets, whether the widget is focused now (`i`).
pub fn sentTo(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    if (f.targets.len != f.events.len) return i.focused;
    return id != .none and f.targets[k] == id;
}

/// Makes `sel` (the text from byte `at` of a field's) the primary
/// selection when it is a new selection: `last` (the field's state) is
/// a hash of the one offered last, 0 for none. An empty selection sets
/// nothing (the primary selection stays, as GTK's) but resets `last`, so
/// selecting the same text again offers it again.
pub fn offerPrimary(f: *Ui.Frame, last: *u64, sel: []const u8, at: usize) error{OutOfMemory}!void {
    if (sel.len == 0) {
        last.* = 0;
        return;
    }
    const h = std.hash.Wyhash.hash(at, sel) | 1;
    if (h == last.*) return;
    last.* = h;
    _ = try f.copyPrimary(sel);
}

/// Whether event `k`, a middle press, landed on widget `id` (a
/// middle-click paste): it was the press's target. In a frame built by
/// hand, without targets, whether the widget is hovered (`i`).
pub fn middlePressed(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    const b = switch (f.events[k]) {
        .pointer_button => |b| b,
        else => return false,
    };
    if (b.button != .middle or !b.pressed) return false;
    if (f.targets.len != f.events.len) return i.hovered;
    return id != .none and f.targets[k] == id;
}

/// Whether one of `keys` went down this frame, sent to `id` (`sentTo`),
/// with no Ctrl, Alt or Super held. Repeats of a held key count only
/// with `repeat`.
pub fn keyPressed(f: *const Ui.Frame, id: Id, i: Interaction, keys: []const Key, repeat: bool) bool {
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and (repeat or !e.key.repeat) and sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        for (keys) |k| if (e.key.sym == k) return true;
    };
    return false;
}

/// Clicked, or Space or Enter while focused (WAI-ARIA's button keys),
/// once per press: holding the key doesn't repeat it.
pub fn activated(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{ .space, .enter }, false);
}

/// Clicked, or Space while focused (a checkbox's, a switch's keys), once
/// per press.
pub fn toggled(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{.space}, false);
}

/// Draws the focus ring: the accent, 2 logical pixels wide, just outside
/// `rect`, its corners following `radius` (pixels); only once the
/// keyboard is in use (`Frame.focusVisible`, #960).
pub fn focusRing(f: *Ui.Frame, rect: Rect, radius: f32) error{OutOfMemory}!void {
    if (!f.focusVisible()) return;
    try focusEdge(f, rect, radius);
}

/// The focus ring drawn whatever brought the focus: a text control's
/// focused edge, kept after a click as GTK's entries keep theirs (#960).
pub fn focusEdge(f: *Ui.Frame, rect: Rect, radius: f32) error{OutOfMemory}!void {
    const w = @round(2 * f.scale);
    const r: Rect = .{ .x = rect.x - w, .y = rect.y - w, .w = rect.w + 2 * w, .h = rect.h + 2 * w };
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.accent, .width = w, .radius = .all(radius + w) } });
}

/// The smallest target a control takes, in logical px: WCAG 2.2's 2.5.8
/// (AA), which `zui.testing.audit` checks.
pub const min_target = 24;

/// The height of a one-line control (button, text field): a line of body
/// text and the theme's small spacing above and below, whole pixels;
/// taller when the theme's `control_height` says (#841).
pub fn controlHeight(f: *const Ui.Frame) f32 {
    const size = f.theme.text_sizes.body * f.scale;
    const line = if (f.faces.len > 0) measure.lineMetrics(f.faces[0].font, size).height else size * 1.25;
    return @max(@ceil(line + 2 * f.theme.spacing.sm * f.scale), @round(f.theme.control_height * f.scale));
}

/// Content of a fixed size, for layout (`layout.Content`).
pub fn fixedContent(f: *Ui.Frame, w: f32, h: f32) error{OutOfMemory}!layout.Content {
    const c = try f.arena.create(f32);
    c.* = h;
    return .{ .ctx = c, .max_width = w, .min_width = w, .height = heightOf };
}

fn heightOf(ctx: *const anyopaque, _: f32) f32 {
    return @as(*const f32, @ptrCast(@alignCast(ctx))).*;
}

/// 0..1, gliding toward 1 while `on` and 0 while not, on the kit's
/// transition (`animate.transition`): a hover color fading, a check
/// coming. `key` is an id of its own (`Id.of(id, @src(), n)`).
pub fn transition(f: *Ui.Frame, key: Id, on: bool) error{OutOfMemory}!f32 {
    return glide(f, key, if (on) 1 else 0);
}

/// `target`, reached on the kit's transition from where the value was
/// (a place sliding: a tab's underline). `key` as for `transition`.
pub fn glide(f: *Ui.Frame, key: Id, target: f32) error{OutOfMemory}!f32 {
    return f.animate(key, target, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
}

/// A control's background: control, fading to control_hover while it's
/// under the pointer or held (`transition`). `id` is the control's.
pub fn hoverFill(f: *Ui.Frame, id: Id, i: Interaction) error{OutOfMemory}!Color {
    const c = f.theme.colors;
    return c.control.mix(c.control_hover, try transition(f, .of(id, @src(), 0), i.hovered or i.active));
}

/// 0 the first frame `key` is asked for, rising to 1 on the kit's
/// transition: what's just appeared fading in (`beginFade`). Asked for
/// every frame it shows; left out a frame, it starts over.
pub fn appear(f: *Ui.Frame, key: Id) error{OutOfMemory}!f32 {
    return f.animateFrom(key, 0, 1, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable,
    };
}

/// Draws what comes until its `end` at opacity `t` (0..1), within
/// `area`: a group (`push_group`) while `t` is short of 1, nothing at 1,
/// so a settled widget draws as it would without it.
pub fn beginFade(f: *Ui.Frame, area: Rect, t: f32) error{OutOfMemory}!Fade {
    if (t >= 1) return .{ .f = f, .began = false };
    const k = if (t > 0) t else 0;
    try f.draw(.{ .push_group = .{ .bounds = area, .opacity = @intFromFloat(@round(255 * k)) } });
    return .{ .f = f, .began = true };
}

/// A fade `beginFade` started.
pub const Fade = struct {
    f: *Ui.Frame,
    /// Whether a group was pushed (`t` short of 1).
    began: bool,

    /// Ends the fade.
    pub fn end(d: Fade) error{OutOfMemory}!void {
        if (d.began) try d.f.draw(.pop_group);
    }
};

/// `r` grown by `d` on every side: a shadow's reach.
pub fn grow(r: Rect, d: f32) Rect {
    return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
}

/// Draws a disclosure chevron centred on `cx`, `cy` (pixels): pointing
/// right (`>`) at `t` 0, turned a quarter clockwise to point down (`v`)
/// at 1 (a list's tree rows, an expander's header). In a right-to-left
/// frame it points left (`<`) at 0 and turns the other way.
pub fn chevron(f: *Ui.Frame, cx: f32, cy: f32, t: f32, color: Color) error{OutOfMemory}!void {
    const d = @round(3 * f.scale);
    const width = @max(1, @round(1.5 * f.scale));
    // Exact at the ends: a settled chevron lands on the same pixels.
    const q = if (t > 0) @min(t, 1) else 0; // NaN is 0
    const cos: f32 = if (q == 0) 1 else if (q == 1) 0 else @cos(q * std.math.pi / 2);
    const sin: f32 = if (q == 0) 0 else if (q == 1) 1 else @sin(q * std.math.pi / 2);
    const ends = [3][2]f32{ .{ -d / 2, -d }, .{ d / 2, 0 }, .{ -d / 2, d } };
    // Right to left: pointing left, turning the other way, so open it
    // points down the same.
    const m: f32 = if (f.direction == .rtl) -1 else 1;
    var p: [3]@import("../render/DrawList.zig").Point = undefined;
    for (ends, &p) |e, *pt| pt.* = .{ .x = cx + m * (e[0] * cos - e[1] * sin), .y = cy + e[0] * sin + e[1] * cos };
    // Past half way drawn from the other end: as a list drew its open
    // chevron, pixel for pixel.
    if (q > 0.5) std.mem.swap(@TypeOf(p[0]), &p[0], &p[2]);
    for (0..2) |k| try f.draw(.{ .line = .{ .from = p[k], .to = p[k + 1], .width = width, .color = color } });
}

/// The letters of `text` that `query` matches (`fuzzy.positions`), in
/// the accent, for a label's `highlight`: what the palette and the
/// combobox show of a filter. Empty when it doesn't match; in the arena.
pub fn matched(f: *Ui.Frame, query: []const u8, text: []const u8) error{OutOfMemory}![]const text_run.Colored {
    const at = try fuzzy.positions(f.arena, query, text) orelse return &.{};
    const lit = try f.arena.alloc(text_run.Colored, at.len);
    for (at, lit) |b, *h| h.* = .{ .start = @intCast(b), .end = @intCast(b + zui_utf8.decode(text[b..]).len), .color = f.theme.colors.accent };
    return lit;
}

/// The part of `rect` that shows: in the window (in a popup on a surface
/// of its own, its box where the system put it, which may pass the
/// window's edge) and in the clip drawing is cut to now (in a layer,
/// its own clips); null when none does.
pub fn visible(f: *const Ui.Frame, rect: Rect) ?Rect {
    var x0: f32 = 0;
    var y0: f32 = 0;
    var x1 = f.width;
    var y1 = f.height;
    const open = f.open_layers.items;
    const from = if (open.len > 0) open[open.len - 1].clips_from else 0;
    if (open.len > 0) {
        const key = f.layers.items[open[open.len - 1].index].popup;
        if (key != 0) if (f.popupPlace(key)) |pl| {
            const b = pl.box orelse return null; // closed, or not placed yet
            x0 = b.x;
            y0 = b.y;
            x1 = b.x + b.w;
            y1 = b.y + b.h;
        };
    }
    if (f.clips.items.len > from) {
        const c = f.clips.items[f.clips.items.len - 1];
        x0 = @max(x0, c.x);
        y0 = @max(y0, c.y);
        x1 = @min(x1, c.x + c.w);
        y1 = @min(y1, c.y + c.h);
    }
    x0 = @max(x0, rect.x);
    y0 = @max(y0, rect.y);
    x1 = @min(x1, rect.x + rect.w);
    y1 = @min(y1, rect.y + rect.h);
    if (!(x0 < x1 and y0 < y1)) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Whether `rect`, its node just described, shows: in the window, not
/// clipped away. Off it, nothing that moves or changes with time asks
/// for frames: scrolled back, it is built again anyway.
pub fn onScreen(f: *const Ui.Frame, rect: Rect) bool {
    const nodes = f.semantics.nodes.items;
    if (nodes.len > 0 and nodes[nodes.len - 1].state.clipped) return false;
    return visible(f, rect) != null;
}

/// How long a caret blinks after the last input (ms) before it holds
/// still, as GTK's `gtk-cursor-blink-timeout` (10 s): an idle window
/// asks for no frames.
// ponytail: GTK's default, not the desktop's `cursor-blink-timeout`;
// read it with the other settings if someone changes theirs.
pub const blink_timeout_ms = 10_000;
/// One blink, on and off (ms), when the desktop doesn't say: GTK's
/// `gtk-cursor-blink-time`.
pub const blink_ms = 1200;

/// A caret's blink, kept by its widget across frames (in its state):
/// zui's text fields and text areas use it, and so can an app drawing
/// its own caret (`caretBlink`).
pub const CaretBlink = struct {
    /// When the blink started (`Frame.time_ms`): focus or the last
    /// input. Null while unfocused.
    from: ?i64 = null,

    /// Each frame: whether the caret is there (`focused`) and whether
    /// the frame took input for it (the blink starts over, on).
    pub fn track(b: *CaretBlink, f: *const Ui.Frame, focused: bool, input: bool) void {
        if (!focused) {
            b.from = null;
        } else if (input or b.from == null) b.from = f.time_ms;
    }

    /// Whether the caret shows now, focused: it blinks (`Frame.system`'s
    /// caret blink and time; GTK's defaults when the desktop doesn't
    /// say) for `blink_timeout_ms` after `from`, the window focused and
    /// nothing `selected`; else it holds still. Asks for a frame at the
    /// next change. GTK 4 blinks under reduced motion too (gtktext.c
    /// reads only `gtk-cursor-blink`), and so does this: turning blinking
    /// off is its own setting.
    pub fn shown(b: CaretBlink, f: *Ui.Frame, selected: bool) bool {
        const from = b.from orelse f.time_ms;
        const period: i64 = f.system.caret_blink_ms orelse blink_ms;
        const half = @divTrunc(period, 2);
        if (!(f.system.caret_blink orelse true) or !f.focused or selected or half <= 0) return true;
        const elapsed = @max(0, f.time_ms - from);
        if (elapsed >= blink_timeout_ms) return true;
        const next: u32 = @intCast(@min(half - @mod(elapsed, half), blink_timeout_ms - elapsed));
        f.redrawIn(next);
        return @mod(@divTrunc(elapsed, half), 2) == 0;
    }
};

/// `b.track` then, when `focused`, `b.shown`: whether to draw the caret
/// this frame, blinking as zui's text fields do. Call it once a frame
/// for a caret an app draws itself; `input` when the frame took typing,
/// a key or a click for it, `selected` while text is selected.
pub fn caretBlink(f: *Ui.Frame, b: *CaretBlink, focused: bool, input: bool, selected: bool) bool {
    b.track(f, focused, input);
    return focused and b.shown(f, selected);
}

test "#642: an app's own caret blinks as a text field's: on at input, half a period each way, still after 10 s or unfocused" {
    const testing = std.testing;
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.caret_blink_ms = 1000;
    var b: CaretBlink = .{};
    const at = struct {
        fn frame(tt: *t_ui.TestUi, bl: *CaretBlink, ms: i64, focused: bool, input: bool, selected: bool) !struct { bool, ?u32 } {
            tt.ui.clock_ms = ms;
            var f = try tt.frame(100, 100, 1);
            defer f.end() catch {};
            const on = caretBlink(&f, bl, focused, input, selected);
            return .{ on, f.redraw_in };
        }
    }.frame;
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 10_000, true, true, false));
    try testing.expectEqual(.{ false, 500 }, try at(&t, &b, 10_500, true, false, false));
    try testing.expectEqual(.{ false, 300 }, try at(&t, &b, 10_700, true, false, false));
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 10_800, true, true, false)); // input: on again
    try testing.expectEqual(.{ true, null }, try at(&t, &b, 20_800, true, false, false)); // 10 s idle: still
    try testing.expectEqual(.{ true, null }, try at(&t, &b, 20_900, true, true, true)); // a selection: still
    try testing.expectEqual(.{ false, null }, try at(&t, &b, 21_000, false, false, false)); // unfocused: none
    try testing.expectEqual(null, b.from);
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 30_000, true, false, false)); // focused again: from now
}

test "#440: a chevron points right closed, left in a right-to-left frame; down open either way" {
    const testing = std.testing;
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    for ([_]@TypeOf(t.ui.direction){ .ltr, .rtl }) |dir| {
        t.ui.direction = dir;
        var f = try t.frame(100, 100, 1);
        try chevron(&f, 50, 50, 0, black);
        try chevron(&f, 50, 50, 1, black);
        const c = f.list.commands.items;
        // Closed: the tip is the first line's end.
        const tip = c[0].line.to;
        try testing.expectEqual(dir == .rtl, tip.x < 50);
        try testing.expectApproxEqAbs(50, tip.y, 0.01);
        // Open: pointing down.
        try testing.expect(c[2].line.to.y > 50);
        try testing.expectApproxEqAbs(50, c[2].line.to.x, 0.01);
        try f.end();
    }
}

test "#841: the theme's control height sets every control's height; a style sets it for a region; 0 keeps it from the text" {
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 2);
    const from_text = controlHeight(&f);
    try std.testing.expect(from_text < 2 * 36);
    try f.pushStyle(.{ .control_height = 36 });
    try std.testing.expectEqual(2 * 36, controlHeight(&f));
    f.pop();
    try std.testing.expectEqual(from_text, controlHeight(&f));
    // Never shorter than the text's line.
    try f.pushStyle(.{ .control_height = 4 });
    try std.testing.expectEqual(from_text, controlHeight(&f));
    f.pop();
    try f.end();
}

/// #960's scene: a control of each family, a text field and a button
/// after them.
const FocusScene = struct {
    t: @import("test_ui.zig").TestUi = undefined,
    f: Ui.Frame = undefined,
    tab: usize = 0,
    seg: usize = 0,
    checked: bool = false,
    row: usize = 0,
    day: ?@import("../time/time.zig").PlainDate = .{ .year = 2026, .month = 12, .day = 9 },
    text: std.ArrayList(u8) = .empty,
    /// Given the focus by the app (`Frame.focus`) at the frame's end.
    focus_to: ?Id = null,

    fn init(s: *FocusScene) !void {
        s.* = .{};
        try s.t.init();
        s.t.ui.reduced_motion = true;
    }

    fn deinit(s: *FocusScene) void {
        s.text.deinit(std.testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *FocusScene) !void {
        const w = @import("widgets.zig");
        s.f = try s.t.frame(800, 600, 1);
        const f = &s.f;
        _ = try w.button(f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 24 }, "One", .{});
        _ = try w.button(f, @src(), .{ .x = 10, .y = 40, .w = 80, .h = 24 }, "Two", .{});
        _ = try w.tabs(f, @src(), .{ .x = 10, .y = 80, .w = 200, .h = 30 }, &.{ "Tab A", "Tab B" }, &s.tab, .{});
        _ = try w.segmented(f, @src(), .{ .x = 10, .y = 120, .w = 200, .h = 30 }, &.{ "Seg A", "Seg B" }, &s.seg, .{});
        _ = try w.checkbox(f, @src(), .{ .x = 10, .y = 160, .w = 200, .h = 24 }, "Wrap", &s.checked, .{});
        var l = try w.beginList(f, @src(), .{ .x = 10, .y = 200, .w = 200, .h = 100 }, 3, &s.row, .{});
        while (try l.next()) |r| try f.describe(.{ .role = .label, .label = "Row", .bounds = r.rect });
        _ = try l.end();
        _ = try w.calendar(f, @src(), .{ .x = 300, .y = 10, .w = 300, .h = 300 }, &s.day, .{ .today = .{ .year = 2026, .month = 12, .day = 9 } });
        _ = try w.textInput(f, @src(), .{ .x = 10, .y = 320, .w = 200, .h = 30 }, std.testing.allocator, &s.text, .{ .label = "Name" });
        if (s.focus_to) |id| f.focus(id);
        s.focus_to = null;
        try f.end();
    }

    fn bounds(s: *const FocusScene, role: @import("../core/semantics.zig").Role, label: []const u8) Rect {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.bounds;
        std.debug.panic("no {t} {s}", .{ role, label });
    }

    fn clickOn(s: *FocusScene, r: Rect) void {
        @import("test_ui.zig").click(&s.t.ui, r.x + r.w / 2, r.y + r.h / 2);
    }

    /// Whether the focused node is `label`.
    fn focusedIs(s: *const FocusScene, label: []const u8) bool {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return std.mem.eql(u8, n.label, label);
        return false;
    }
};

test "#960: a click focuses a button without its ring; Tab shows it on the next; a click hides it again" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "Two")));
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
}

test "#960: tabs, segments, checkboxes, list rows and calendar days: no ring after a click, a ring after a key, none after a click again" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const Case = struct { role: @import("../core/semantics.zig").Role, label: []const u8 };
    const cases = [_]Case{
        .{ .role = .tab, .label = "Tab A" },
        .{ .role = .radio, .label = "Seg A" },
        .{ .role = .checkbox, .label = "Wrap" },
        .{ .role = .label, .label = "Row" }, // in the first row
        .{ .role = .gridcell, .label = "Wednesday 9 December 2026" },
    };
    for (cases) |c| {
        const r = s.bounds(c.role, c.label);
        s.clickOn(r);
        try s.frame();
        std.testing.expect(!t_ui.ringed(&s.f, null)) catch |e| {
            std.debug.print("{s}: ringed after a click\n", .{c.label});
            return e;
        };
        // A key that moves nothing (Escape): the keyboard is in use.
        t_ui.key(&s.t.ui, .escape);
        try s.frame();
        std.testing.expect(t_ui.ringed(&s.f, r)) catch |e| {
            std.debug.print("{s}: no ring after a key\n", .{c.label});
            return e;
        };
        s.clickOn(r);
        try s.frame();
        try std.testing.expect(!t_ui.ringed(&s.f, null));
    }
}

test "#960: a modifier pressed alone keeps the ring hidden; the app moving the focus keeps the flag as it is" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const one = s.bounds(.button, "One");
    s.clickOn(one);
    try s.frame();
    for ([_]Key{ .shift_left, .control_right, .alt_left, .super_left, .alt_gr }) |k| {
        t_ui.key(&s.t.ui, k);
        try s.frame();
        try std.testing.expect(!t_ui.ringed(&s.f, null));
    }
    // The app gives the focus to Two (after a click): still hidden.
    s.focus_to = s.f.semantics.nodes.items[1].id;
    try s.frame();
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    // After a key, an app's move shows it.
    t_ui.key(&s.t.ui, .escape);
    s.focus_to = s.f.semantics.nodes.items[0].id;
    try s.frame();
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(t_ui.ringed(&s.f, one));
}

test "#960: two events in one frame: a click then Tab shows the ring, Tab then a click hides it" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const one = s.bounds(.button, "One");
    s.clickOn(one);
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "Two")));
    t_ui.key(&s.t.ui, .tab);
    s.clickOn(one);
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    // A right press (a context menu's) hides it too, the focus kept.
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try std.testing.expect(t_ui.ringed(&s.f, one));
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = 700, .y = 500 } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = 700, .y = 500 } });
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
}

test "#960: a text field keeps its focused edge after a click" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const r = s.bounds(.text_input, "Name");
    s.clickOn(r);
    try s.frame();
    try std.testing.expect(s.focusedIs("Name"));
    try std.testing.expect(t_ui.ringed(&s.f, r));
}

test "#960: Ui.focus_visible always: the ring shows after a click too" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    s.t.ui.focus_visible = .always;
    try s.frame();
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "One")));
}
