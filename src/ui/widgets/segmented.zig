// SPDX-License-Identifier: MIT

//! Segmented control, toggle button and toggle group: buttons side by
//! side on one track, choosing one of n or turning each on and off.
//!
//!     if (try zui.widgets.segmented(f, @src(), r, &.{ "Day", "Week", "Month" }, &app.span, .{ .label = "Span" })) reload();
//!     if (try zui.widgets.toggleGroup(f, @src(), r, &.{ "B", "I", "U" }, &app.style, .{ .label = "Style" })) restyle(app.style);
//!
//! A segmented control is a radio group drawn as one bar: the chosen
//! segment filled with the accent. It is one Tab stop (a focus group,
//! `Frame.beginFocusGroup`) landing on the chosen segment; the arrow
//! keys move and choose at once, Home and End to the ends, wrapping;
//! a click or Space chooses. For screen readers it is a `radio_group`
//! of `radio`s, as libadwaita's AdwToggleGroup is (its toggles are
//! GTK_ACCESSIBLE_ROLE_RADIO, checked, in a RADIO_GROUP); tabs only
//! when it switches pages (AdwInlineViewSwitcher), which `tabs` is for.
//!
//! A toggle group is a toolbar of toggle buttons on the same track: one
//! Tab stop, the arrows move focus without changing anything, and Space
//! or Enter (or a click) turns the focused one on or off, each on its
//! own (n of n). Each is a `toggle_button`, `pressed` while on (GTK's
//! GtkToggleButton: ATSPI_ROLE_TOGGLE_BUTTON with the pressed state).
//! `toggleButton` is one on its own.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/radio/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/toolbar/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/button/ (toggle button)
// ponytail: segments share the width equally (libadwaita's homogeneous
// default); sized to their labels would need a layout pass per segment.
// ponytail: text only, no icons in segments or toggles; an icon
// variant comes with `icon` codepoints in the labels' place.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Interaction = @import("../core/input.zig").Interaction;
const label = @import("label.zig");
const common = @import("common.zig");
const Color = @import("../render/color.zig").Color;
const layout = @import("../core/layout.zig");
const button = @import("button.zig");

/// How a segmented control or toggle group is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// its look (#952) the track's: `background`, `border`, `shadows`,
    /// and `outline` each segment's focus ring.
    style: Ui.Style = .{},
    /// Tells apart controls built by the same call (in a loop).
    key: u64 = 0,
    /// What it chooses or sets ("View", "Text style"), for the semantic
    /// tree.
    label: []const u8 = "",
    /// Shown, but takes no clicks, keys or focus.
    disabled: bool = false,
};

/// How a toggle button is built.
pub const ToggleOptions = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// its look (#952) the button's box while off (on, the accent's
    /// fill over it), as `button.Options.style`.
    style: Ui.Style = .{},
    /// Tells apart toggle buttons built by the same call (in a loop).
    key: u64 = 0,
    /// Shown, but takes no clicks, keys or focus.
    disabled: bool = false,
};

/// A segmented control's size for layout: equal segments, each as wide
/// as the widest label needs as a button (`button.content`), a control
/// high.
pub fn content(f: *Ui.Frame, labels: []const []const u8) error{OutOfMemory}!layout.Content {
    var widest: f32 = 0;
    for (labels) |l| widest = @max(widest, (try button.content(f, l)).max_width);
    return common.fixedContent(f, widest * @as(f32, @floatFromInt(labels.len)), common.controlHeight(f));
}

/// A segmented control across `rect` (pixels): one segment per label,
/// equally wide. `current` is the chosen segment's index (pulled back
/// inside the list); true when it changed.
pub fn segmented(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, labels: []const []const u8, current: *usize, opts: Options) error{OutOfMemory}!bool {
    const old = current.*;
    current.* = @min(current.*, labels.len -| 1);
    const gid = f.id(src, opts.key);
    const st = try common.beginStyled(f, gid, rect, opts.style, .{}, .{ .mark = .accent, .checked_mark = true, .paint = .control });
    defer st.end();
    try track(f, rect, st.look);
    try f.beginFocusGroup(gid, .{ .role = .radio_group, .label = opts.label });
    // Every segment has its say first, then all are drawn: a click on
    // the last unchooses the first, already passed. An arrow's move
    // has the last word: focus is where it went.
    var moved_to: ?usize = null;
    for (0..labels.len) |k| {
        const id = memberId(gid, k);
        const i = try route(f, id, slotOf(rect, labels.len, k), opts.disabled);
        if (opts.disabled) continue;
        if (common.toggled(f, id, i)) current.* = k;
        if (f.focusMovedTo(id)) moved_to = k;
    }
    if (moved_to) |k| current.* = k;
    // The fill slides from the segment chosen before: its place among
    // the segments glides (`common.glide`), so a bar that moves or
    // resizes takes it along at once. Settled, each segment draws its
    // own.
    const at = if (labels.len > 0) try common.glide(f, .of(gid, @src(), 0), @floatFromInt(current.*)) else 0;
    const sliding = labels.len > 0 and at != @as(f32, @floatFromInt(current.*));
    if (sliding) {
        const last: f32 = @floatFromInt(labels.len - 1);
        const p = std.math.clamp(at, 0, last);
        const k0: usize = @intFromFloat(@floor(p));
        const a = inset(f, slotOf(rect, labels.len, k0));
        const b = inset(f, slotOf(rect, labels.len, @min(k0 + 1, labels.len - 1)));
        const t = p - @floor(p);
        const r: Rect = .{ .x = a.x + (b.x - a.x) * t, .y = a.y, .w = a.w + (b.w - a.w) * t, .h = a.h };
        const c = f.theme.colors;
        try f.draw(.{ .rect = .{ .bounds = r, .color = if (opts.disabled) c.border else c.accent, .radius = .all(f.theme.radii.md * f.scale) } });
    }
    for (labels, 0..) |text, k| {
        const id = memberId(gid, k);
        const chosen = current.* == k;
        if (chosen and !opts.disabled) f.focusGroupCurrent(id);
        const slot = slotOf(rect, labels.len, k);
        try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .radio, .label = text, .bounds = slot, .disabled = opts.disabled, .checked = chosen });
        const lit: f32 = if (chosen) 1 else 0;
        // Sliding, the label's ink is for what's behind its middle: the
        // fill or the track.
        const ink: f32 = if (!sliding) lit else if (@abs(at - @as(f32, @floatFromInt(k))) < 0.5) 1 else 0;
        const i = if (opts.disabled) Interaction{} else f.interaction(id);
        // Its style in its state (#953): the chosen one checked.
        const part = try common.beginPart(f, id, slot, opts.style, common.stateOf(f, i, opts.disabled, chosen));
        defer part.end();
        try draw(f, id, slot, text, if (sliding) 0 else lit, ink, i, opts.disabled, false, part.look);
    }
    f.endFocusGroup();
    return current.* != old and labels.len > 0;
}

/// A toggle group across `rect` (pixels): one toggle button per label,
/// equally wide, button `k` on while `on[k]` (`on` as long as
/// `labels`). Returns true when any was turned on or off this frame:
/// read `on` for which (a key and a click in one frame can turn two).
pub fn toggleGroup(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, labels: []const []const u8, on: []bool, opts: Options) error{OutOfMemory}!bool {
    std.debug.assert(on.len == labels.len);
    const gid = f.id(src, opts.key);
    const st = try common.beginStyled(f, gid, rect, opts.style, .{}, .{ .mark = .accent, .checked_mark = true, .paint = .control });
    defer st.end();
    try track(f, rect, st.look);
    try f.beginFocusGroup(gid, .{ .role = .toolbar, .label = opts.label, .orientation = .horizontal });
    var flipped = false;
    for (labels, on, 0..) |text, *lit, k| {
        const id = memberId(gid, k);
        const slot = slotOf(rect, labels.len, k);
        if (try toggle(f, id, slot, text, lit, opts.disabled, opts.style, null)) flipped = true;
    }
    f.endFocusGroup();
    return flipped;
}

/// A button that stays in while `on.*`: drawn in the accent, `text`
/// centered. Flips `on` and returns true when clicked, or Space or Enter
/// is pressed while focused.
pub fn toggleButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, on: *bool, opts: ToggleOptions) error{OutOfMemory}!bool {
    const id = f.id(src, opts.key);
    const st = try common.beginStyled(f, id, rect, opts.style, common.stateOf(f, f.interaction(id), opts.disabled, on.*), .{ .mark = .accent, .checked_mark = true, .paint = if (on.*) .accent else .control });
    defer st.end();
    return toggle(f, id, rect, text, on, opts.disabled, opts.style, st.look);
}

/// One toggle button over `slot`: `alone` (with a background of its own,
/// no track behind it) its look; else a part of `style`'s group, in its
/// state (#953).
fn toggle(f: *Ui.Frame, id: Id, slot: Rect, text: []const u8, on: *bool, disabled: bool, style: Ui.Style, alone: ?common.Look) error{OutOfMemory}!bool {
    const i = try route(f, id, slot, disabled);
    const flipped = !disabled and common.activated(f, id, i);
    if (flipped) on.* = !on.*;
    try f.describe(.{ .id = if (disabled) .none else id, .role = .toggle_button, .label = text, .bounds = slot, .disabled = disabled, .pressed = on.* });
    const part: ?common.Styled = if (alone == null) try common.beginPart(f, id, slot, style, common.stateOf(f, i, disabled, on.*)) else null;
    defer if (part) |p| p.end();
    const t = try common.transition(f, .of(id, @src(), 0), on.*);
    try draw(f, id, slot, text, t, t, i, disabled, alone != null, alone orelse part.?.look);
    return flipped;
}

/// Member `k` of group `gid`: one call site, so every loop gets the
/// same id.
fn memberId(gid: Id, k: usize) Id {
    return .of(gid, @src(), k);
}

fn route(f: *Ui.Frame, id: Id, slot: Rect, disabled: bool) error{OutOfMemory}!Interaction {
    if (disabled) return .{};
    return f.interact(id, slot, .{ .click = true, .focus = true });
}

/// The group's track: a control-colored bar behind the segments, or
/// what a style's look paints (#952).
fn track(f: *Ui.Frame, rect: Rect, look: common.Look) error{OutOfMemory}!void {
    try common.paintBox(f, rect, .all(f.theme.radii.md * f.scale), look, f.theme.colors.control);
}

/// Segment `k` of `n` across `rect`, on whole pixels.
fn slotOf(rect: Rect, n: usize, k: usize) Rect {
    const w = rect.w / @as(f32, @floatFromInt(n));
    const x0 = @round(rect.x + w * @as(f32, @floatFromInt(k)));
    const x1 = @round(rect.x + w * @as(f32, @floatFromInt(k + 1)));
    return .{ .x = x0, .y = rect.y, .w = x1 - x0, .h = rect.h };
}

/// A segment drawn inside its slot, the track showing around it.
fn inset(f: *const Ui.Frame, r: Rect) Rect {
    const d = @round(f.theme.spacing.xs * f.scale);
    return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
}

/// A segment or toggle `id` in `slot`: the accent behind it while lit
/// (chosen, on), control_hover under the pointer, else the track
/// (control when `alone`), its label; each change fades
/// (`common.transition`). On a track it is inset, so the focus ring,
/// around the slot, has the track between it and an accent fill: a ring
/// touching the fill would read as a bigger fill. Toolbar buttons are
/// drawn the same way (toolbar.zig).
pub fn face(f: *Ui.Frame, id: Id, slot: Rect, text: []const u8, lit: bool, i: Interaction, disabled: bool, alone: bool) error{OutOfMemory}!void {
    const t = try common.transition(f, .of(id, @src(), 0), lit);
    try draw(f, id, slot, text, t, t, i, disabled, alone, .{});
}

/// `face` with the accent fill at `fill` (0..1: none to all) and the
/// label `ink` of the way from the text color to on_accent. Alone, the
/// box is `look`'s (#952); on a track, `look` gives only the focus ring.
fn draw(f: *Ui.Frame, id: Id, slot: Rect, text: []const u8, fill: f32, ink: f32, i: Interaction, disabled: bool, alone: bool, look: common.Look) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    const r = if (alone) slot else inset(f, slot);
    const hot = try common.transition(f, .of(id, @src(), 0), i.hovered or i.active);
    // Beneath the accent: the hover color fading in, on the track or
    // over the control's own background.
    const under: ?Color = if (alone) c.control.mix(c.control_hover, hot) else if (hot > 0) c.control_hover.fade(hot) else null;
    // A state's variant gave the fill (#953), or a transition is moving
    // it: it, not the theme's. The accent's fill stays unless the
    // checked variant gave one of its own.
    const own = look.by_state and look.background != null;
    if (own) {
        try common.paintBox(f, r, .all(radius), look, null);
    } else if (alone) {
        // Disabled, the theme's fill: it looks disabled.
        try common.paintBox(f, r, .all(radius), look.unless(disabled), if (fill < 1) under else null);
    } else if (fill < 1) if (under) |color| try f.draw(.{ .rect = .{ .bounds = r, .color = color, .radius = .all(radius) } });
    if (fill > 0 and !look.by_checked) try f.draw(.{ .rect = .{ .bounds = r, .color = (if (disabled) c.border else c.accent).fade(fill), .radius = .all(radius) } });
    if (i.focused) try common.focusOutline(f, slot, radius, look.outline);
    const fg = if (disabled) c.text_muted else if (look.by_checked) c.text else c.text.mix(c.on_accent, ink);
    try label.draw(f, r, text, .{ .@"align" = .center, .color = fg });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");

const bar: Rect = .{ .x = 10, .y = 10, .w = 180, .h = 30 };
const spans = [_][]const u8{ "Day", "Week", "Month" };

/// Whether the last `spanBar` changed the choice.
var changed = false;

/// A checkbox, then a segmented control: Tab order has something before.
fn spanBar(t: *t_ui.TestUi, span: *usize, opts: Options) !Ui.Frame {
    var f = try t.frame(200, 100, 1);
    var on = false;
    _ = try @import("check.zig").checkbox(&f, @src(), .{ .x = 10, .y = 60, .w = 80, .h = 24 }, "Before", &on, .{});
    changed = try segmented(&f, @src(), bar, &spans, span, opts);
    return f;
}

test "#426: a click chooses a segment; the chosen one is filled with the accent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var span: usize = 0;
    _ = try spanBar(&t, &span, .{ .label = "Span" });
    t_ui.click(&t.ui, 100, 20); // the middle third
    var f = try spanBar(&t, &span, .{ .label = "Span" });
    try testing.expect(changed);
    t.ui.clock_ms += 200; // the fill slid there (#413)
    f = try spanBar(&t, &span, .{ .label = "Span" });
    try testing.expectEqual(1, span);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.radio_group, n[1].role);
    try testing.expectEqualStrings("Span", n[1].label);
    for (n[2..5], 0..) |node, k| {
        try testing.expectEqual(.radio, node.role);
        try testing.expectEqual(1, node.parent.?);
        try testing.expectEqualStrings(spans[k], node.label);
        try testing.expectEqual(k == 1, node.state.checked);
    }
    // The track, then the chosen segment's fill inside the middle third.
    var rects: [4]Rect = undefined;
    var colors: [4]@import("../render/color.zig").Color = undefined;
    var k: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and k < 4) {
        rects[k] = c.rect.bounds;
        colors[k] = c.rect.color;
        k += 1;
    };
    // The checkbox draws no rect unchecked: the first is the track.
    try testing.expectEqual(bar, rects[0]);
    try testing.expectEqual(f.theme.colors.control, colors[0]);
    try testing.expectEqual(f.theme.colors.accent, colors[1]);
    try testing.expect(rects[1].x > bar.x + bar.w / 3 - 1 and rects[1].x + rects[1].w < bar.x + 2 * bar.w / 3 + 1);
    // Its label in on_accent, the others in text.
    var on_accent: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and std.meta.eql(c.glyph.color, f.theme.colors.on_accent)) {
        on_accent += 1;
    };
    try testing.expectEqual(4, on_accent); // "Week"
    // Choosing the chosen one again changes nothing.
    t_ui.click(&t.ui, 100, 20);
    _ = try spanBar(&t, &span, .{});
    try testing.expect(!changed);
}

fn fillOf(f: *const Ui.Frame) ?Rect {
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) return c.rect.bounds;
    return null;
}

test "#413: the chosen segment's fill slides to the new one over GNOME's 200 ms" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var span: usize = 0;
    var f = try spanBar(&t, &span, .{});
    const from = fillOf(&f).?;
    t_ui.click(&t.ui, 170, 20); // the last third
    f = try spanBar(&t, &span, .{});
    try testing.expectEqual(2, span);
    try testing.expectEqual(from, fillOf(&f).?); // where it was
    try testing.expect(f.redraw);
    t.ui.clock_ms = 100;
    f = try spanBar(&t, &span, .{});
    const half = @import("../core/animate.zig").transition.tween.ease.at(0.5);
    try testing.expectApproxEqAbs(from.x + 120 * half, fillOf(&f).?.x, 0.01);
    try testing.expectEqual(from.w, fillOf(&f).?.w);
    t.ui.clock_ms = 200;
    f = try spanBar(&t, &span, .{});
    try testing.expectEqual(from.x + 120, fillOf(&f).?.x);
    try testing.expect(!f.redraw);
}

test "#426: Tab lands on the chosen segment, and the arrows move and choose" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var span: usize = 2;
    _ = try spanBar(&t, &span, .{});
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    var f = try spanBar(&t, &span, .{});
    try testing.expect(f.semantics.nodes.items[4].state.focused); // Month
    try testing.expect(t_ui.first(&f, .border) != null); // the focus ring
    t_ui.key(&t.ui, .right); // wraps
    f = try spanBar(&t, &span, .{});
    try testing.expectEqual(0, span);
    try testing.expect(f.semantics.nodes.items[2].state.focused);
    t_ui.key(&t.ui, .end);
    _ = try spanBar(&t, &span, .{});
    try testing.expectEqual(2, span);
    t_ui.key(&t.ui, .left);
    _ = try spanBar(&t, &span, .{});
    try testing.expectEqual(1, span);
    // One stop: Tab leaves for the checkbox.
    t_ui.key(&t.ui, .tab);
    f = try spanBar(&t, &span, .{});
    try testing.expect(f.semantics.nodes.items[0].state.focused);
}

test "#426: a disabled segmented control takes nothing, and an index past the end is pulled in" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var span: usize = 9;
    _ = try spanBar(&t, &span, .{ .disabled = true });
    try testing.expectEqual(2, span);
    t_ui.click(&t.ui, 20, 20);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    const f = try spanBar(&t, &span, .{ .disabled = true });
    try testing.expectEqual(2, span);
    for (f.semantics.nodes.items[2..5]) |n| try testing.expect(n.state.disabled and !n.state.focused);
    // Nothing to choose from: just the track, nothing chosen.
    var none: usize = 3;
    var g = try t.frame(200, 100, 1);
    try testing.expect(!try segmented(&g, @src(), bar, &.{}, &none, .{}));
    try testing.expectEqual(0, none);
}

const styles = [_][]const u8{ "Bold", "Italic", "Underline" };

fn styleBar(t: *t_ui.TestUi, on: []bool, out: *bool) !Ui.Frame {
    var f = try t.frame(200, 100, 1);
    out.* = try toggleGroup(&f, @src(), bar, &styles, on, .{ .label = "Text style" });
    return f;
}

test "#426: a toggle group's buttons turn on and off each on their own" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = [_]bool{ false, true, false };
    var got = false;
    _ = try styleBar(&t, &on, &got);
    t_ui.click(&t.ui, 20, 20);
    var f = try styleBar(&t, &on, &got);
    try testing.expect(got);
    try testing.expectEqual([3]bool{ true, true, false }, on);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.toolbar, n[0].role);
    try testing.expectEqualStrings("Text style", n[0].label);
    for (n[1..4], 0..) |node, k| {
        try testing.expectEqual(.toggle_button, node.role);
        try testing.expectEqual(on[k], node.state.pressed);
    }
    t_ui.click(&t.ui, 80, 20);
    f = try styleBar(&t, &on, &got);
    try testing.expect(got);
    try testing.expectEqual([3]bool{ true, false, false }, on);
    f = try styleBar(&t, &on, &got);
    try testing.expect(!got);
}

test "#426: in a toggle group the arrows move focus without toggling; Space and Enter toggle" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = [_]bool{ false, false, false };
    var got = false;
    _ = try styleBar(&t, &on, &got);
    t_ui.key(&t.ui, .tab);
    var f = try styleBar(&t, &on, &got);
    try testing.expect(f.semantics.nodes.items[1].state.focused);
    t_ui.key(&t.ui, .right);
    f = try styleBar(&t, &on, &got);
    try testing.expect(f.semantics.nodes.items[2].state.focused);
    try testing.expectEqual([3]bool{ false, false, false }, on);
    try testing.expect(!got);
    t_ui.key(&t.ui, .space);
    _ = try styleBar(&t, &on, &got);
    try testing.expectEqual([3]bool{ false, true, false }, on);
    t_ui.key(&t.ui, .enter);
    _ = try styleBar(&t, &on, &got);
    try testing.expectEqual([3]bool{ false, false, false }, on);
    try testing.expect(got);
    // Tab leaves and comes back to the one focused last.
    t_ui.key(&t.ui, .tab);
    _ = try styleBar(&t, &on, &got);
    t_ui.key(&t.ui, .tab);
    f = try styleBar(&t, &on, &got);
    try testing.expect(f.semantics.nodes.items[2].state.focused);
}

fn wrapButton(f: *Ui.Frame, on: *bool, opts: ToggleOptions) !bool {
    return toggleButton(f, @src(), bar, "Wrap", on, opts);
}

test "#426: a toggle button on its own: in and drawn in the accent while on" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = false;
    var f = try t.frame(200, 100, 1);
    try testing.expect(!try wrapButton(&f, &on, .{}));
    try testing.expectEqual(f.theme.colors.control, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(f.theme.colors.text, t_ui.first(&f, .glyph).?.color);
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try wrapButton(&f, &on, .{}));
    try testing.expect(on);
    t.ui.clock_ms += 200; // faded in (#413)
    f = try t.frame(200, 100, 1);
    _ = try wrapButton(&f, &on, .{});
    const n = f.semantics.nodes.items[0];
    try testing.expectEqual(.toggle_button, n.role);
    try testing.expectEqualStrings("Wrap", n.label);
    try testing.expect(n.state.pressed);
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(f.theme.colors.on_accent, t_ui.first(&f, .glyph).?.color);
    // Disabled: no change, muted, not pressed by a click.
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try wrapButton(&f, &on, .{ .disabled = true }));
    try testing.expect(on and f.semantics.nodes.items[0].state.disabled);
}

/// The three on one canvas: a segmented control with a badge on its
/// chosen segment, a toggle group, toggle buttons with badges.
fn showcase(f: *Ui.Frame) !void {
    const badge = @import("badge.zig").badge;
    const r = struct {
        fn at(x: f32, y: f32, w: f32, h: f32) Rect {
            return .{ .x = x, .y = y, .w = w, .h = h };
        }
    }.at;
    var span: usize = 1;
    _ = try segmented(f, @src(), r(10, 10, 280, 28), &spans, &span, .{ .label = "Span" });
    _ = try badge(f, r(103, 10, 89, 28), .{ .count = 4 }, .{ .on_accent = true, .attach = false });
    var on = [_]bool{ true, false, true };
    _ = try toggleGroup(f, @src(), r(10, 46, 280, 28), &styles, &on, .{ .label = "Text style" });
    var wrap = false;
    var live = true;
    _ = try toggleButton(f, @src(), r(10, 82, 130, 28), "Inbox", &wrap, .{});
    _ = try badge(f, r(10, 82, 124, 28), .{ .count = 120 }, .{ .label = "unread" });
    _ = try toggleButton(f, @src(), r(150, 82, 140, 28), "Live", &live, .{});
    _ = try badge(f, r(150, 82, 130, 28), .dot, .{ .on_accent = true, .label = "New" });
}

test "golden: segmented control, toggle group and badges, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "segmented_dark", "segmented_light", "segmented_high_contrast_dark", "segmented_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        for (0..2) |frame| {
            if (k == 0 and frame == 1) t_ui.key(&t.ui, .tab); // the chosen segment focused
            var f = try t.frame(300, 120, 1);
            try showcase(&f);
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "#426: out of memory anywhere in two frames of all three comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..2) |k| {
                if (k == 1) t_ui.click(&ui, 120, 20);
                var f = try ui.begin(300, 120, 1);
                try showcase(&f);
                try f.end();
            }
        }
    }.run, .{});
}

test "#499: a click and an arrow in one frame: the arrow's segment is chosen, where focus is" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var span: usize = 0;
    _ = try spanBar(&t, &span, .{});
    t_ui.click(&t.ui, 170, 20); // Month, focused by the click
    t_ui.key(&t.ui, .right); // then on to Day, wrapping
    const f = try spanBar(&t, &span, .{});
    try testing.expectEqual(0, span);
    try testing.expect(f.semantics.nodes.items[2].state.focused);
}

test "#499: while the fill slides, each label is drawn for what is behind it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.high_contrast = true;
    var span: usize = 0;
    _ = try spanBar(&t, &span, .{});
    t_ui.click(&t.ui, 100, 20); // Week; the fill still on Day
    const f = try spanBar(&t, &span, .{});
    try testing.expectEqual(1, span);
    var on_accent: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and std.meta.eql(c.glyph.color, f.theme.colors.on_accent)) {
        on_accent += 1;
    };
    try testing.expectEqual(3, on_accent); // "Day", over the fill
}

test "#499: a key and a click turning two toggles in one frame both show in what it returns" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var on = [_]bool{ false, false, false };
    var got = false;
    _ = try styleBar(&t, &on, &got);
    t_ui.key(&t.ui, .tab); // Bold
    _ = try styleBar(&t, &on, &got);
    t_ui.key(&t.ui, .space);
    t_ui.click(&t.ui, 80, 20); // Italic
    _ = try styleBar(&t, &on, &got);
    try testing.expect(got);
    try testing.expectEqual([3]bool{ true, true, false }, on);
}

test "#848: a segmented control's content: equal segments as wide as the widest label with padding, a control high" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 100, 1);
    const labels = [_][]const u8{ "Day", "Week", "Month" };
    var widest: f32 = 0;
    for (labels) |l| widest = @max(widest, (try button.content(&f, l)).max_width);
    const c = try content(&f, &labels);
    try testing.expectEqual(3 * widest, c.max_width);
    try testing.expectEqual(common.controlHeight(&f), c.height(c.ctx, c.max_width));
}
