// SPDX-License-Identifier: MIT

//! Checkbox, switch and radio: a mark and its text, flipping or choosing
//! a value the caller owns.
//!
//!     _ = try zui.widgets.checkbox(f, @src(), rect, "Wrap lines", &settings.wrap, .{});
//!     if (try zui.widgets.radio(f, @src(), rect, "Large", &size, .large, .{})) relayout();
//!
//! Each returns true in the frame it changed the value. The whole rect,
//! text included, takes the click; Space while focused does the same
//! (Enter doesn't: it submits forms).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/checkbox/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/switch/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/radio/
//!
//! Radios built inside a focus group (`Frame.beginFocusGroup` with the
//! `radio_group` role) are one Tab stop, landing on the checked one, and
//! the arrow keys move and choose at once (WAI-ARIA's radio group).
//! Outside a group each radio is a Tab stop of its own.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Color = @import("../render/color.zig").Color;
const Role = @import("../core/semantics.zig").Role;
const Interaction = @import("../core/input.zig").Interaction;
const label = @import("label.zig");
const common = @import("common.zig");
const layout = @import("../core/layout.zig");

/// How a checkbox, switch or radio is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// Shown, but takes no clicks, keys or focus.
    disabled: bool = false,
};

/// A box, ticked when `checked.*`, and `text` after it. Flips `checked`
/// and returns true when clicked or Space is pressed.
pub fn checkbox(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, checked: *bool, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const i = try route(f, id, rect, opts);
    const changed = !opts.disabled and common.toggled(f, id, i);
    if (changed) checked.* = !checked.*;
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .checkbox, .label = text, .bounds = rect, .disabled = opts.disabled, .checked = checked.* });
    const box = markRect(f, rect, 1);
    const c = f.theme.colors;
    const radius = f.theme.radii.sm * f.scale;
    // The fill and tick fade in over the outline (`common.transition`):
    // settled, one or the other.
    const t = try common.transition(f, .of(id, @src(), 0), checked.*);
    if (t < 1) try f.draw(.{ .border = .{ .bounds = box, .color = c.border, .width = edge(f), .radius = .all(radius) } });
    if (t > 0) {
        const fill = if (opts.disabled) c.border else c.accent;
        try f.draw(.{ .rect = .{ .bounds = box, .color = fill.fade(t), .radius = .all(radius) } });
        // A tick: down to a point left of center, then up to the right.
        const s = box.w;
        const w = @max(1.5, 2 * f.scale);
        const p = [3]DrawList.Point{
            .{ .x = box.x + s * 0.25, .y = box.y + s * 0.52 },
            .{ .x = box.x + s * 0.43, .y = box.y + s * 0.70 },
            .{ .x = box.x + s * 0.76, .y = box.y + s * 0.32 },
        };
        try f.draw(.{ .line = .{ .from = p[0], .to = p[1], .width = w, .color = c.on_accent.fade(t) } });
        try f.draw(.{ .line = .{ .from = p[1], .to = p[2], .width = w, .color = c.on_accent.fade(t) } });
    }
    if (i.focused) try common.focusRing(f, box, radius);
    try text_after(f, rect, box, text, opts);
    return changed;
}

/// A switch (a track with a knob, at its end when on) and `text` after
/// it. Flips `on` and returns true when clicked or Space is pressed: a
/// setting that applies at once.
pub fn toggle(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, on: *bool, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const i = try route(f, id, rect, opts);
    const changed = !opts.disabled and common.toggled(f, id, i);
    if (changed) on.* = !on.*;
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .@"switch", .label = text, .bounds = rect, .disabled = opts.disabled, .checked = on.* });
    const track = markRect(f, rect, 1.8);
    try switchFace(f, id, track, on.*, i.hovered, opts.disabled);
    if (i.focused) try common.focusRing(f, track, track.h / 2);
    try text_after(f, rect, track, text, opts);
    return changed;
}

/// A checkbox's or a switch's size for layout: the mark, a small gap and
/// its text, a control high (`common.controlHeight`); it may shrink to
/// the mark, its text ellipsized.
pub fn content(f: *Ui.Frame, text: []const u8, kind: enum { checkbox, @"switch" }) error{OutOfMemory}!layout.Content {
    const h = @round(f.theme.text_sizes.body * f.scale);
    const mark = if (kind == .checkbox) h else @round(h * 1.8);
    const text_w = (try label.content(f, text, .{})).max_width;
    var c = try common.fixedContent(f, @ceil(mark + f.theme.spacing.sm * f.scale + text_w), common.controlHeight(f));
    c.min_width = mark; // narrower, the text ellipsizes
    return c;
}

/// A circle, dotted when `current.*` is `value`, and `text` after it.
/// Sets `current.*` to `value` and returns true when clicked, Space is
/// pressed or, in a focus group, an arrow key moves to it, while it
/// isn't already.
pub fn radio(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, current: anytype, value: @TypeOf(current.*), opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const i = try route(f, id, rect, opts);
    // In a group an arrow's move decides, known before any radio is
    // built: the radio it went to is chosen, whatever came before it
    // (a Space on another), and no other shows checked, even one built
    // before the choice is made.
    // ponytail: a click after the arrow in the same frame loses to it;
    // events in order across radios would need the group to pick.
    const moved: @import("../core/id.zig").Id = if (f.focus_group) |g| g.moved else .none;
    const picked = if (moved != .none) f.focusMovedTo(id) else common.toggled(f, id, i);
    const changed = !opts.disabled and picked and !std.meta.eql(current.*, value);
    if (changed) current.* = value;
    const chosen = std.meta.eql(current.*, value) and (moved == .none or moved == id);
    if (chosen and !opts.disabled) f.focusGroupCurrent(id);
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .radio, .label = text, .bounds = rect, .disabled = opts.disabled, .checked = chosen });
    const circle = markRect(f, rect, 1);
    const c = f.theme.colors;
    const mark = if (opts.disabled) c.border else c.accent;
    // The ring takes the accent and the dot fades in (`common.transition`).
    const t = try common.transition(f, .of(id, @src(), 0), chosen);
    try f.draw(.{ .border = .{ .bounds = circle, .color = c.border.mix(mark, t), .width = edge(f), .radius = .all(circle.w / 2) } });
    if (t > 0) {
        const inset = @round(circle.w * 0.25);
        const dot: Rect = .{ .x = circle.x + inset, .y = circle.y + inset, .w = circle.w - 2 * inset, .h = circle.h - 2 * inset };
        try f.draw(.{ .rect = .{ .bounds = dot, .color = mark.fade(t), .radius = .all(dot.w / 2) } });
    }
    if (i.focused) try common.focusRing(f, circle, circle.w / 2);
    try text_after(f, rect, circle, text, opts);
    return changed;
}

/// A switch's track: its width and height (pixels), as tall as body
/// text.
pub fn switchSize(f: *const Ui.Frame) [2]f32 {
    const r = markRect(f, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 1.8);
    return .{ r.w, r.h };
}

/// Draws a switch's track and knob in `track` (pixels), on or off, for
/// a widget `id` drawing one of its own (a switch row): the knob slides
/// and the track fades to the accent (`common.transition`).
pub fn switchFace(f: *Ui.Frame, id: @import("../core/id.zig").Id, track: Rect, on: bool, hovered: bool, disabled: bool) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const t = try common.transition(f, .of(id, @src(), 0), on);
    const off_color = if (!disabled and hovered) c.control_hover else c.control;
    const track_color = if (disabled) c.control else off_color.mix(c.accent, t);
    try f.draw(.{ .rect = .{ .bounds = track, .color = track_color, .radius = .all(track.h / 2) } });
    if (t < 1) try f.draw(.{ .border = .{ .bounds = track, .color = c.border.fade(1 - t), .width = edge(f), .radius = .all(track.h / 2) } });
    const pad = @max(2, @round(2 * f.scale));
    const d = track.h - 2 * pad;
    const knob: Rect = .{ .x = track.x + pad + (track.w - 2 * pad - d) * t, .y = track.y + pad, .w = d, .h = d };
    const knob_color = if (disabled) c.text_muted else c.text.mix(c.on_accent, t);
    try f.draw(.{ .rect = .{ .bounds = knob, .color = knob_color, .radius = .all(d / 2) } });
}

fn route(f: *Ui.Frame, id: @import("../core/id.zig").Id, rect: Rect, opts: Options) error{OutOfMemory}!Interaction {
    if (opts.disabled) return .{};
    return f.interact(id, rect, .{ .click = true, .focus = true });
}

/// The mark at the start of `rect`: as high as body text, `aspect` times
/// as wide, centered in the rect's height, on whole pixels.
fn markRect(f: *const Ui.Frame, rect: Rect, aspect: f32) Rect {
    const h = @round(f.theme.text_sizes.body * f.scale);
    return .{ .x = rect.x, .y = @round(rect.y + (rect.h - h) / 2), .w = @round(h * aspect), .h = h };
}

/// An outline's width: one logical pixel, whole device pixels.
fn edge(f: *const Ui.Frame) f32 {
    return @max(1, @round(f.scale));
}

/// `text` after the mark, a small gap between them.
fn text_after(f: *Ui.Frame, rect: Rect, mark: Rect, text: []const u8, opts: Options) error{OutOfMemory}!void {
    const x = mark.x + mark.w + f.theme.spacing.sm * f.scale;
    const color: ?Color = if (opts.disabled) f.theme.colors.text_muted else null;
    try label.draw(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - x), .h = rect.h }, text, .{ .color = color });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const animate = @import("../core/animate.zig");

const at: Rect = .{ .x = 10, .y = 10, .w = 150, .h = 24 };

// One call site each: `@src()` is part of a widget's ID.
fn tick(f: *Ui.Frame, text: []const u8, on: *bool, opts: Options) !bool {
    return checkbox(f, @src(), at, text, on, opts);
}

fn sw(f: *Ui.Frame, on: *bool) !bool {
    return toggle(f, @src(), at, "Dark mode", on, .{});
}

fn choice(f: *Ui.Frame, y: f32, text: []const u8, size: anytype, value: @TypeOf(size.*)) !bool {
    return radio(f, @src(), .{ .x = 10, .y = y, .w = 100, .h = 24 }, text, size, value, .{ .key = @intFromFloat(y) });
}

test "a checkbox flips on a click and on Space, says so, and reports the change" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    try testing.expect(!try tick(&f, "Wrap lines", &on, .{}));
    try testing.expect(!f.semantics.nodes.items[0].state.checked);
    t_ui.click(&t.ui, 100, 20); // on its text: the text is part of it
    f = try t.frame(200, 100, 1);
    try testing.expect(try tick(&f, "Wrap lines", &on, .{}));
    try testing.expect(on);
    try testing.expect(f.semantics.nodes.items[0].state.checked);
    try testing.expectEqual(.checkbox, f.semantics.nodes.items[0].role);
    try testing.expectEqualStrings("Wrap lines", f.semantics.nodes.items[0].label);
    // Focused by the click: Space flips it back; Enter doesn't.
    t_ui.key(&t.ui, .enter);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try tick(&f, "Wrap lines", &on, .{}));
    t_ui.key(&t.ui, .space);
    f = try t.frame(200, 100, 1);
    try testing.expect(try tick(&f, "Wrap lines", &on, .{}));
    try testing.expect(!on);
}

test "#534: a checkbox clicked twice before a frame flips twice: it ends as it was" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try tick(&f, "Wrap lines", &on, .{});
    t_ui.click(&t.ui, 100, 20);
    t_ui.click(&t.ui, 100, 20);
    for (0..3) |_| {
        f = try t.frame(200, 100, 1);
        _ = try tick(&f, "Wrap lines", &on, .{});
    }
    try testing.expect(!on);
}

test "a checked box is filled with the accent and ticked; an unchecked one is an outline" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = true;
    var f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .rect).?.color);
    try testing.expect(t_ui.first(&f, .line) != null);
    on = false;
    f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    t.ui.clock_ms += 200; // faded out (#413)
    f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    try testing.expectEqual(f.theme.colors.border, t_ui.first(&f, .border).?.color);
    try testing.expect(t_ui.first(&f, .line) == null);
    // The box is square, as high as body text, centered in the rect's height.
    const b = t_ui.first(&f, .border).?.bounds;
    try testing.expectEqual(b.w, b.h);
    try testing.expectEqual(at.x, b.x);
    try testing.expectApproxEqAbs(at.y + at.h / 2, b.y + b.h / 2, 0.5);
}

test "#413: a check fades in and out over GNOME's 200 ms; settled, it's drawn as before" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    t_ui.click(&t.ui, 15, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try tick(&f, "A", &on, .{}));
    const c = f.theme.colors;
    // Still the outline, the fill not yet showing.
    try testing.expectEqual(c.border, t_ui.first(&f, .border).?.color);
    try testing.expect(t_ui.first(&f, .rect) == null);
    try testing.expect(f.redraw);
    t.ui.clock_ms = 100;
    f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    const half = animate.transition.tween.ease.at(0.5);
    try testing.expectEqual(c.accent.fade(half), t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(c.on_accent.fade(half), t_ui.first(&f, .line).?.color);
    t.ui.clock_ms = 200;
    f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    try testing.expectEqual(c.accent, t_ui.first(&f, .rect).?.color);
    // No outline under it, only the focus ring.
    for (f.list.commands.items) |cmd| if (cmd == .border) try testing.expect(!std.meta.eql(cmd.border.color, c.border));
    try testing.expect(!f.redraw);
}

test "#413: a radio's dot fades in; under reduced motion it's there at once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Size = enum { small, large };
    for ([_]bool{ false, true }) |reduced| {
        t.ui.reduced_motion = reduced;
        var size: Size = .small;
        var f = try t.frame(200, 100, 1);
        _ = try choice(&f, 40, "Large", &size, .large);
        t_ui.click(&t.ui, 15, 50);
        f = try t.frame(200, 100, 1);
        try testing.expect(try choice(&f, 40, "Large", &size, .large));
        if (reduced) {
            try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .rect).?.color);
            try testing.expect(!f.redraw);
        } else {
            try testing.expect(t_ui.first(&f, .rect) == null);
            try testing.expect(f.redraw);
            t.ui.clock_ms += 100;
            f = try t.frame(200, 100, 1);
            _ = try choice(&f, 40, "Large", &size, .large);
            const half = animate.transition.tween.ease.at(0.5);
            try testing.expectEqual(f.theme.colors.accent.fade(half), t_ui.first(&f, .rect).?.color);
        }
        t.ui.clock_ms += 1000; // and start over
        f = try t.frame(200, 100, 1);
        f = try t.frame(200, 100, 1);
    }
}

test "a disabled checkbox doesn't change" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{ .disabled = true });
    t_ui.click(&t.ui, 15, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try tick(&f, "A", &on, .{ .disabled = true }));
    try testing.expect(!on and f.semantics.nodes.items[0].state.disabled);
}

test "a switch flips like a checkbox, its knob moving to the end when on" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try sw(&f, &on);
    try testing.expectEqual(.@"switch", f.semantics.nodes.items[0].role);
    const off_knob = lastRect(&f).bounds;
    t_ui.click(&t.ui, 15, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try sw(&f, &on));
    try testing.expect(on and f.semantics.nodes.items[0].state.checked);
    // It slides there: where it was this frame, at its end 200 ms on
    // (GNOME's), the track fading to the accent on the way.
    try testing.expectEqual(off_knob.x, lastRect(&f).bounds.x);
    try testing.expect(f.redraw);
    t.ui.clock_ms += 100;
    f = try t.frame(200, 100, 1);
    _ = try sw(&f, &on);
    const half = animate.transition.tween.ease.at(0.5);
    const c = f.theme.colors;
    try testing.expectEqual(c.control_hover.mix(c.accent, half), t_ui.first(&f, .rect).?.color);
    try testing.expect(lastRect(&f).bounds.x > off_knob.x);
    try testing.expect(f.redraw);
    t.ui.clock_ms += 100;
    f = try t.frame(200, 100, 1);
    _ = try sw(&f, &on);
    const on_knob = lastRect(&f).bounds;
    try testing.expect(on_knob.x > off_knob.x);
    try testing.expect(!f.redraw);
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .rect).?.color); // the track
}

test "under reduced motion the switch's knob jumps to its end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.reduced_motion = true;
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try sw(&f, &on);
    const off_knob = lastRect(&f).bounds;
    t_ui.click(&t.ui, 15, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try sw(&f, &on));
    try testing.expect(lastRect(&f).bounds.x > off_knob.x); // there at once
    try testing.expect(!f.redraw);
}

fn lastRect(f: *const Ui.Frame) @FieldType(@import("../render/DrawList.zig").Command, "rect") {
    var r: ?@FieldType(@import("../render/DrawList.zig").Command, "rect") = null;
    for (f.list.commands.items) |c| if (c == .rect) {
        r = c.rect;
    };
    return r.?;
}

test "radios set the value they stand for; the chosen one is checked" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Size = enum { small, large };
    var size: Size = .small;
    var changed: [2]bool = undefined;
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 15, 50);
        var f = try t.frame(200, 100, 1);
        changed[0] = try choice(&f, 10, "Small", &size, .small);
        changed[1] = try choice(&f, 40, "Large", &size, .large);
        const n = f.semantics.nodes.items;
        try testing.expectEqual(.radio, n[0].role);
        if (frame == 0) try testing.expect(n[0].state.checked and !n[1].state.checked);
    }
    try testing.expectEqual([2]bool{ false, true }, changed);
    try testing.expectEqual(.large, size);
    // Choosing the chosen one changes nothing.
    t_ui.click(&t.ui, 15, 50);
    var f = try t.frame(200, 100, 1);
    _ = try choice(&f, 10, "Small", &size, .small);
    try testing.expect(!try choice(&f, 40, "Large", &size, .large));
}

test "Space held down flips a checkbox once, not on every repeat" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try tick(&f, "A", &on, .{});
    for (0..3) |k| {
        t.ui.addEvent(.{ .key = .{ .sym = .space, .code = 0, .pressed = true, .repeat = k > 0 } });
        f = try t.frame(200, 100, 1);
        _ = try tick(&f, "A", &on, .{});
        try testing.expect(on);
    }
}

test "Space then Tab in one frame flips the box focused when Space came" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var a = false;
    var b = false;
    for (0..3) |frame| {
        if (frame == 1) t_ui.key(&t.ui, .tab); // focuses the first
        if (frame == 2) {
            t_ui.key(&t.ui, .space);
            t_ui.key(&t.ui, .tab);
        }
        var f = try t.frame(200, 100, 1);
        _ = try checkbox(&f, @src(), .{ .x = 10, .y = 10, .w = 100, .h = 24 }, "A", &a, .{});
        _ = try checkbox(&f, @src(), .{ .x = 10, .y = 40, .w = 100, .h = 24 }, "B", &b, .{});
    }
    try testing.expect(a and !b);
}

/// Three radios in a group, with a checkbox before them.
fn sizes(t: *t_ui.TestUi, size: anytype) !Ui.Frame {
    var f = try t.frame(200, 200, 1);
    var on = false;
    _ = try tick(&f, "Before", &on, .{});
    try f.beginFocusGroup(f.id(@src(), 0), .{ .role = .radio_group, .label = "Size" });
    _ = try choice(&f, 40, "Small", size, .small);
    _ = try choice(&f, 70, "Medium", size, .medium);
    _ = try choice(&f, 100, "Large", size, .large);
    f.endFocusGroup();
    return f;
}

test "#419: in a radio group, Tab lands on the checked radio and the arrows choose" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Size = enum { small, medium, large };
    var size: Size = .medium;
    _ = try sizes(&t, &size);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    var f = try sizes(&t, &size);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.radio_group, n[1].role);
    try testing.expect(n[3].state.focused and n[3].state.checked); // Medium
    t_ui.key(&t.ui, .down);
    f = try sizes(&t, &size);
    try testing.expectEqual(.large, size);
    try testing.expect(f.semantics.nodes.items[4].state.focused);
    t_ui.key(&t.ui, .down); // wraps
    _ = try sizes(&t, &size);
    try testing.expectEqual(.small, size);
    t_ui.key(&t.ui, .end);
    _ = try sizes(&t, &size);
    try testing.expectEqual(.large, size);
    // Tab leaves the group: one stop, not three.
    t_ui.key(&t.ui, .tab);
    f = try sizes(&t, &size);
    try testing.expect(f.semantics.nodes.items[0].state.focused); // wrapped to the checkbox
}

/// How many of a `sizes` frame's radios are checked.
fn checkedRadios(f: *const Ui.Frame) usize {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| n += @intFromBool(node.role == .radio and node.state.checked);
    return n;
}

test "#499: an arrow choosing a radio built after the checked one leaves one checked, one dot drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const Size = enum { small, medium, large };
    var size: Size = .medium;
    _ = try sizes(&t, &size);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    _ = try sizes(&t, &size);
    t_ui.key(&t.ui, .down);
    const f = try sizes(&t, &size);
    try testing.expectEqual(.large, size);
    try testing.expectEqual(1, checkedRadios(&f));
    try testing.expect(f.semantics.nodes.items[4].state.checked);
    // One dot: the checkbox draws no rect unchecked.
    var dots: usize = 0;
    for (f.list.commands.items) |c| dots += @intFromBool(c == .rect);
    try testing.expectEqual(1, dots);
}

test "#499: Space then an arrow in one frame: the arrow's radio is chosen, as the keys came" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Size = enum { small, medium, large };
    var size: Size = .large;
    _ = try sizes(&t, &size);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    _ = try sizes(&t, &size);
    t_ui.key(&t.ui, .space);
    t_ui.key(&t.ui, .up);
    const f = try sizes(&t, &size);
    try testing.expectEqual(.medium, size);
    try testing.expect(f.semantics.nodes.items[3].state.focused);
    try testing.expectEqual(1, checkedRadios(&f));
}

test "#848: a checkbox's and a switch's content: the mark, a small gap and the text, a control high" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]f32{ 1, 2 }) |s| {
        var f = try t.frame(200, 100, s);
        const text_w = (try label.content(&f, "Wrap lines", .{})).max_width;
        const h = @round(f.theme.text_sizes.body * s);
        const gap = f.theme.spacing.sm * s;
        const box = try content(&f, "Wrap lines", .checkbox);
        try testing.expectEqual(@ceil(h + gap + text_w), box.max_width);
        // narrower, the text ellipsizes: the mark stays
        try testing.expectEqual(h, box.min_width);
        try testing.expectEqual(common.controlHeight(&f), box.height(box.ctx, box.max_width));
        const sw_c = try content(&f, "Wrap lines", .@"switch");
        try testing.expectEqual(@ceil(@round(h * 1.8) + gap + text_w), sw_c.max_width);
    }
}
