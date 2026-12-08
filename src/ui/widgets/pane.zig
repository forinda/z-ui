// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The workbench's frame: split panes with a draggable divider, panels
//! and a status bar.
//!
//!     const sides = try zui.widgets.split(f, @src(), rect, .row, &app.sidebar, .{ .min_a = 120 });
//!     const files = try zui.widgets.beginPanel(f, sides[0], .{ .title = "Files" });
//!     // ... the widgets in it: its children in the semantic tree
//!     zui.widgets.endPanel(f);
//!     try zui.widgets.statusBar(f, bar, &.{ "main", "UTF-8" }, &.{"Ln 12, Col 4"});
//!
//! A split's divider is a focusable window splitter (WAI-ARIA): dragged
//! with the pointer, moved with the arrows, to the panes' minimums with
//! Home and End. The fraction is the caller's, written only when the
//! divider moves, so a window too small for the minimums doesn't lose it.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/windowsplitter/
// ponytail: a split has two panes; nest splits for more. A panel's title
// has no buttons (collapse, close) yet.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Dir = @import("../core/layout.zig").Dir;
const Interaction = @import("../core/input.zig").Interaction;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const Id = @import("../core/id.zig").Id;
const semantics = @import("../core/semantics.zig");

/// How a split is built.
pub const SplitOptions = struct {
    /// Tells apart splits built by the same call (in a loop).
    key: u64 = 0,
    /// The smallest each pane gets while there is room, logical pixels:
    /// `a` is the first (left or top), `b` the second.
    min_a: f32 = 0,
    min_b: f32 = 0,
    /// What the divider separates, for the semantic tree.
    label: []const u8 = "",
};

/// Splits `rect` into two panes, side by side (`.row`) or stacked
/// (`.column`), the first taking `fraction` of the room, with a divider
/// between them; returns the panes' rects (whole pixels).
pub fn split(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, dir: Dir, fraction: *f32, opts: SplitOptions) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)![2]Rect {
    const id = f.id(src, opts.key);
    const row = dir == .row;
    const line = @max(1, @round(f.scale));
    const start = if (row) rect.x else rect.y;
    const length = if (row) rect.w else rect.h;
    const total = if (length - line > 0) length - line else 0; // NaN too
    const lo = @round(opts.min_a * f.scale);
    const hi = total - @round(opts.min_b * f.scale);
    const fr = if (std.math.isNan(fraction.*)) 0.5 else fraction.*;
    var want = fr * total;
    var moved = false;

    // The divider takes presses a little either side of its line.
    const old = place(@round(within(want, lo, hi)), total);
    const grab = @round(3 * f.scale);
    const handle: Rect = if (row)
        .{ .x = start + old - grab, .y = rect.y, .w = line + 2 * grab, .h = rect.h }
    else
        .{ .x = rect.x, .y = start + old - grab, .w = rect.w, .h = line + 2 * grab };
    const i = try f.interact(id, handle, .{ .click = true, .focus = true });
    if (i.hovered or i.active) f.cursor = if (row) .ew_resize else .ns_resize;
    // Where on the handle it was grabbed, from the line's start: the
    // line keeps that distance from the pointer, so a press alone
    // doesn't move it.
    const offset = try f.state(f32, id);
    if (i.pressed) offset.* = (if (row) i.pressed_at.x else i.pressed_at.y) - start - old;
    if (i.active) if (f.pointer) |p| {
        const to = (if (row) p.x else p.y) - start - offset.*;
        if (@round(within(to, lo, hi)) != old) {
            want = to;
            moved = true;
        }
    };
    const step = 16 * f.scale;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        want = switch (e.key.key) {
            .right, .down => within(want, lo, hi) + step,
            .left, .up => within(want, lo, hi) - step,
            .home => lo,
            .end => hi,
            else => continue,
        };
        moved = true;
    };
    const a = place(@round(within(want, lo, hi)), total);
    if (moved and total > 0) fraction.* = a / total;
    const percent: u32 = if (total > 0) @intFromFloat(@round(a / total * 100)) else 0;
    try f.describe(.{ .id = id, .role = .separator, .label = opts.label, .value = try std.fmt.allocPrint(f.arena, "{d}%", .{percent}), .bounds = handle });

    const c = f.theme.colors;
    const hot = i.active or i.focused or i.hovered;
    const bar: Rect = if (row)
        .{ .x = start + a, .y = rect.y, .w = line, .h = rect.h }
    else
        .{ .x = rect.x, .y = start + a, .w = rect.w, .h = line };
    try f.add(.{ .rect = .{ .rect = bar, .color = if (hot) c.accent else c.border } });
    const b = total - a;
    return if (row) .{
        .{ .x = rect.x, .y = rect.y, .w = a, .h = rect.h },
        .{ .x = start + a + line, .y = rect.y, .w = b, .h = rect.h },
    } else .{
        .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = a },
        .{ .x = rect.x, .y = start + a + line, .w = rect.w, .h = b },
    };
}

/// `v` within `lo`..`hi`; `lo` when they cross (the first pane's minimum
/// wins) or `v` is NaN.
fn within(v: f32, lo: f32, hi: f32) f32 {
    if (!(v >= lo)) return lo;
    return if (v > hi) @max(lo, hi) else v;
}

/// `a` within the room there is, 0 to `total`.
fn place(a: f32, total: f32) f32 {
    return within(a, 0, total);
}

/// How a panel is built.
pub const PanelOptions = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Shown at the top; empty for none. Its name in the semantic tree.
    title: []const u8 = "",
    /// Its node's id, for relations to it (a tab controls its panel:
    /// `TabsOptions.panel`); `.none` for none.
    id: Id = .none,
    /// What it is in the semantic tree: a `group`, or the `tab_panel` a
    /// tab strip shows, or a `toolbar`.
    role: semantics.Role = .group,
};

/// A panel: the theme's surface with a border and, with a title, a
/// header. Returns the rect for its content, inside its padding. Its
/// node holds nothing: `beginPanel` for one that holds its widgets.
pub fn panel(f: *Ui.Frame, rect: Rect, opts: PanelOptions) error{OutOfMemory}!Rect {
    const inner = try beginPanel(f, rect, opts);
    endPanel(f);
    return inner;
}

/// Ends the panel `beginPanel` started: the widgets built since are its
/// children in the semantic tree.
pub fn endPanel(f: *Ui.Frame) void {
    f.endNode();
    f.popTheme(); // beginPanel's style
}

/// Like `panel`, and the widgets built until `endPanel` are its children
/// in the semantic tree (a screen reader reads them as its) and draw
/// with its `style` (a sidebar in another tone).
pub fn beginPanel(f: *Ui.Frame, rect: Rect, opts: PanelOptions) error{OutOfMemory}!Rect {
    try f.pushStyle(opts.style);
    errdefer f.popTheme();
    try f.beginNode(.{ .id = opts.id, .role = opts.role, .label = opts.title, .bounds = rect });
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface, .radius = .all(radius) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    const pad = @round(f.theme.spacing.md * f.scale);
    var top = rect.y + pad;
    if (opts.title.len > 0) {
        const h = @round(f.theme.text.body * f.scale * 1.5);
        try label.draw(f, .{ .x = rect.x + pad, .y = top, .w = @max(0, rect.w - 2 * pad), .h = h }, opts.title, .{});
        top += h + @round(f.theme.spacing.sm * f.scale);
    }
    return .{ .x = rect.x + pad, .y = top, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.y + rect.h - pad - top) };
}

/// A status bar across `rect`: the `left` items from its start, the
/// `right` ones at its end, in small muted text, on the surface color
/// with a line along its top.
pub fn statusBar(f: *Ui.Frame, rect: Rect, left: []const []const u8, right: []const []const u8) error{OutOfMemory}!void {
    var all: std.ArrayList(u8) = .empty;
    for ([2][]const []const u8{ left, right }) |items| for (items) |item| {
        if (all.items.len > 0) try all.appendSlice(f.arena, "  ");
        try all.appendSlice(f.arena, item);
    };
    try f.describe(.{ .role = .status, .label = all.items, .bounds = rect });
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
    try f.add(.{ .rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(1, @round(f.scale)) }, .color = c.border } });
    if (f.faces.len == 0) return;
    const size = f.theme.text.small * f.scale;
    const pad = @round(f.theme.spacing.md * f.scale);
    const gap = @round(f.theme.spacing.lg * f.scale);
    const opts: label.Options = .{ .size = f.theme.text.small, .color = c.text_muted };
    try f.add(.{ .push_clip = rect });
    // The end's items first (the cursor's place matters more than the
    // branch); the start's get the room left, the last one cut short.
    var x = rect.x + rect.w - pad;
    var k = right.len;
    while (k > 0) {
        k -= 1;
        const w = @ceil(measure.width(f.faces, right[k], size));
        x -= w;
        try label.draw(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, right[k], opts);
        x -= gap;
    }
    const end = x;
    x = rect.x + pad;
    for (left) |item| {
        const room = end - x;
        if (room <= 0) break;
        const w = @min(@ceil(measure.width(f.faces, item, size)), room);
        try label.draw(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, item, opts);
        x += w + gap;
    }
    try f.add(.pop_clip);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Color = @import("../render/color.zig").Color;

const area: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };

fn sides(f: *Ui.Frame, fr: *f32, opts: SplitOptions) ![2]Rect {
    return split(f, @src(), area, .row, fr, opts);
}

test "a split shares its rect at the fraction, a whole-pixel divider between" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.25;
    var f = try t.frame(200, 100, 1);
    const p = try sides(&f, &fr, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 50, .h = 100 }, p[0]);
    try testing.expectEqual(Rect{ .x = 51, .y = 0, .w = 149, .h = 100 }, p[1]); // 1 px divider
    const line = t_ui.first(&f, .rect).?;
    try testing.expectEqual(Rect{ .x = 50, .y = 0, .w = 1, .h = 100 }, line.rect);
    try testing.expectEqual(f.theme.colors.border, line.color);
    const n = f.semantics.nodes.items[0];
    try testing.expectEqual(.separator, n.role);
    try testing.expectEqualStrings("25%", n.value);
    // A column split stacks its panes.
    var col: f32 = 0.5;
    f = try t.frame(200, 100, 1);
    const q = try split(&f, @src(), area, .column, &col, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 50 }, q[0]);
    try testing.expectEqual(Rect{ .x = 0, .y = 51, .w = 200, .h = 49 }, q[1]);
}

test "dragging the divider moves it with the pointer, each pane kept to its minimum" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    var f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    // The divider takes presses a little either side of its line.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 102, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 102, .y = 50 } });
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(.ew_resize, f.cursor);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 140, .y = 50 } });
    f = try t.frame(200, 100, 1);
    var p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(138, p[0].w); // pressed 2 px right of the line: it stays 2 px left of the pointer
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 199, .y = 50 } });
    f = try t.frame(200, 100, 1);
    p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(40, p[1].w); // its minimum
    t.ui.addEvent(.{ .pointer_motion = .{ .x = -50, .y = 50 } });
    f = try t.frame(200, 100, 1);
    p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(30, p[0].w);
}

test "a focused divider moves with the arrows, to the minimums with Home and End" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    var f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30 });
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30 });
    t_ui.key(&t.ui, .right); // 16 logical pixels
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(116, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w);
    t_ui.key(&t.ui, .home);
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(30, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w);
    t_ui.key(&t.ui, .end);
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(199, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w); // b at 0
}

test "minimums that don't both fit, a NaN fraction, an empty rect: no panic, panes inside the rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr = std.math.nan(f32);
    var f = try t.frame(200, 100, 1);
    var p = try sides(&f, &fr, .{ .min_a = 150, .min_b = 150 });
    try testing.expect(p[0].w >= 0 and p[1].w >= 0 and p[0].w + p[1].w <= 200);
    f = try t.frame(200, 100, 1);
    p = try split(&f, @src(), .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .row, &fr, .{});
    try testing.expect(p[0].w == 0 and p[1].w == 0);
}

test "a panel draws its surface and title, and gives the room below the title" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const inner = try panel(&f, area, .{ .title = "Files" });
    try testing.expectEqual(f.theme.colors.surface, t_ui.first(&f, .rect).?.color);
    try testing.expect(t_ui.glyphs(&f) == 5);
    try testing.expect(inner.y > area.y + 14 and inner.y + inner.h <= area.y + area.h);
    try testing.expectEqual(.group, f.semantics.nodes.items[0].role);
    try testing.expectEqualStrings("Files", f.semantics.nodes.items[0].label);
    // Without a title: the whole rect inside its padding.
    f = try t.frame(200, 100, 1);
    const plain = try panel(&f, area, .{});
    const pad = f.theme.spacing.md;
    try testing.expectEqual(Rect{ .x = pad, .y = pad, .w = 200 - 2 * pad, .h = 100 - 2 * pad }, plain);
}

test "#465: a panel begun holds what is built until it ends; a tab panel is labelled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const id = f.id(@src(), 0);
    const inner = try beginPanel(&f, area, .{ .title = "Controls", .id = id, .role = .tab_panel });
    try label.label(&f, inner, "inside", .{});
    endPanel(&f);
    try label.label(&f, inner, "after", .{});
    const n = f.semantics.nodes.items;
    try testing.expectEqual(3, n.len);
    try testing.expectEqual(.tab_panel, n[0].role);
    try testing.expectEqual(id, n[0].id);
    try testing.expectEqualStrings("Controls", n[0].label);
    try testing.expectEqual(0, n[1].parent.?);
    try testing.expectEqual(null, n[2].parent);
    // `panel` is the same panel, holding nothing.
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(inner, try panel(&f, area, .{ .title = "Controls" }));
    try label.label(&f, inner, "after", .{});
    try testing.expectEqual(null, f.semantics.nodes.items[1].parent);
}

test "a status bar puts its items at the start and the end, in small muted text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const bar: Rect = .{ .x = 0, .y = 76, .w = 200, .h = 24 };
    try statusBar(&f, bar, &.{ "main", "UTF-8" }, &.{"Ln 1"});
    var min_x: f32 = 1000;
    var max_x: f32 = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        try testing.expectEqual(f.theme.colors.text_muted, c.glyph.color);
        try testing.expectEqual(12, c.glyph.size);
        min_x = @min(min_x, c.glyph.x);
        max_x = @max(max_x, c.glyph.x);
    };
    try testing.expectEqual(f.theme.spacing.md, min_x);
    try testing.expect(max_x > 150);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.status, n[0].role);
    try testing.expectEqualStrings("main  UTF-8  Ln 1", n[0].label);
}

test "pressing the divider without moving leaves it, and its fraction, where they were" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    const wide: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 200 };
    for (0..3) |frame| {
        if (frame == 1) {
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 194, .y = 50 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 194, .y = 50 } });
        }
        if (frame == 2) t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 194, .y = 50 } });
        var f = try t.frame(400, 200, 2);
        const p = try split(&f, @src(), wide, .row, &fr, .{});
        try testing.expectEqual(199, p[0].w);
    }
    try testing.expectEqual(0.5, fr);
}

test "a narrow status bar keeps its items inside it, the end's first" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const bar: Rect = .{ .x = 0, .y = 76, .w = 80, .h = 24 };
    try statusBar(&f, bar, &.{ "main", "UTF-8", "LF" }, &.{"Ln 12"});
    const end_x = bar.w - 8 - @ceil(measure.width(&t.faces, "Ln 12", 12)); // where "Ln 12" starts
    var right_seen = false;
    for (f.list.commands.items) |c| if (c == .glyph) {
        try testing.expect(c.glyph.x < bar.x + bar.w);
        if (c.glyph.x >= end_x - 0.5) right_seen = true;
    };
    try testing.expect(right_seen);
    // The left items end before it, cut short.
    var left_end: f32 = 0;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.x < end_x - 0.5) {
        left_end = @max(left_end, c.glyph.x + 6);
    };
    try testing.expect(left_end <= end_x);
}

test "#416: a panel's style is its tone, and the widgets inside it draw with it until endPanel" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    const app = f.theme;
    const tone: Color = .hex(0x11111b);
    const inner = try beginPanel(&f, .{ .x = 0, .y = 0, .w = 150, .h = 200 }, .{ .title = "Files", .style = .{ .colors = .{ .surface = tone }, .padding = 4, .radius = 0 } });
    try testing.expectEqual(tone, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(4, inner.x); // the style's padding
    try testing.expectEqual(tone, f.theme.colors.surface); // inside: the panel's
    endPanel(&f);
    try testing.expectEqual(app, f.theme);
    try f.end();
}
