// SPDX-License-Identifier: MIT

//! Shortcut label: keys drawn as key caps.
//!
//!     try zui.widgets.shortcutLabel(f, rect, &.{.{ .key = .s, .mods = .{ .ctrl = true, .shift = true } }}, .{});
//!
//! As GTK's `GtkShortcutLabel`: each key of a `zui.action.Shortcut` in a
//! cap of its own (Ctrl, Shift, S), a `+` between them; several
//! shortcuts for one thing with "or" between. The key names are
//! `Shortcut.format`'s, as menus show them. Read by screen readers as
//! one `label`, the modifiers spelled out as Orca and GTK speak them
//! ("Control+Shift+S"). Drawn from the start of its rect, centred
//! across; `content` gives its size for layout.
//!
//! Spec: https://docs.gtk.org/gtk4/class.ShortcutLabel.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const layout = @import("../core/layout.zig");
const action = @import("../core/action.zig");
const Shortcut = action.Shortcut;
const common = @import("common.zig");
const label = @import("label.zig");
const measure = @import("../text/measure.zig");

pub const Options = struct {
    /// Drawn muted, as in a disabled menu item.
    disabled: bool = false,
    /// #1044: the shortcuts are one chord's strokes, pressed one after
    /// another ("Ctrl+K, Ctrl+S"), not alternatives ("or").
    chord: bool = false,
    /// Described as a `label` node; off for a widget whose own node says
    /// the keys (a shortcut field).
    describe: bool = true,
};

/// `shortcuts` as key caps in `rect`, "or" between them.
pub fn shortcutLabel(f: *Ui.Frame, rect: Rect, shortcuts: []const Shortcut, opts: Options) !void {
    const m = metrics(f);
    const y = @round(rect.y + (rect.h - m.cap_h) / 2);
    const w = try walk(f, shortcuts, m, .{ .x = rect.x, .y = y, .muted = opts.disabled }, opts.chord);
    if (opts.describe) try f.describe(.{ .id = .none, .role = .label, .label = try spokenAs(f.arena, shortcuts, opts.chord), .bounds = .{ .x = rect.x, .y = y, .w = w, .h = m.cap_h } });
}

/// The size of `shortcutLabel` for layout: its caps' width, a cap high.
pub fn content(f: *Ui.Frame, shortcuts: []const Shortcut) !layout.Content {
    const m = metrics(f);
    return common.fixedContent(f, try walk(f, shortcuts, m, null, false), m.cap_h);
}

/// #1044: the width `shortcutLabel` draws `shortcuts` at, in pixels.
pub fn width(f: *Ui.Frame, shortcuts: []const Shortcut, chord: bool) !f32 {
    return walk(f, shortcuts, metrics(f), null, chord);
}

/// Sizes at the frame's scale, whole pixels.
const Metrics = struct { size: f32, cap_h: f32, pad: f32, gap: f32 };

fn metrics(f: *const Ui.Frame) Metrics {
    const s = f.scale;
    const size = f.theme.text_sizes.caption * s;
    const line = if (f.faces.len > 0) measure.lineMetrics(f.faces[0].font, size).height else size * 1.25;
    return .{ .size = size, .cap_h = @ceil(line + 2 * f.theme.spacing.xs * s), .pad = @round(f.theme.spacing.sm * s), .gap = @round(f.theme.spacing.xs * s) };
}

/// Where to draw: null only measures.
const At = struct { x: f32, y: f32, muted: bool };

/// Lays out (and draws, given `at`) every cap, plus and "or"; returns
/// the width.
fn walk(f: *Ui.Frame, shortcuts: []const Shortcut, m: Metrics, at: ?At, chord: bool) !f32 {
    var x: f32 = 0;
    for (shortcuts, 0..) |sc, i| {
        if (i > 0) x += try word(f, if (chord) ", " else " or ", m, at, x);
        var keys: [5][]const u8 = undefined;
        var n: usize = 0;
        const mods = sc.effective();
        for ([_]struct { bool, []const u8 }{ .{ mods.ctrl, "Ctrl" }, .{ mods.alt, "Alt" }, .{ mods.shift, "Shift" }, .{ mods.super, "Super" } }) |mod| if (mod[0]) {
            keys[n] = mod[1];
            n += 1;
        };
        keys[n] = action.keyName(sc.key);
        n += 1;
        for (keys[0..n], 0..) |k, j| {
            if (j > 0) x += try word(f, "+", m, at, x);
            x += try cap(f, k, m, at, x);
        }
    }
    return x;
}

fn textWidth(f: *const Ui.Frame, text: []const u8, size: f32) f32 {
    return if (f.faces.len > 0) @ceil(measure.width(f.faces, text, size)) else 0;
}

/// A key in a cap at `x` from the start; its width.
fn cap(f: *Ui.Frame, key: []const u8, m: Metrics, at: ?At, x: f32) !f32 {
    const w = @max(m.cap_h, textWidth(f, key, m.size) + 2 * m.pad);
    if (at) |a| {
        const c = f.theme.colors;
        const r: Rect = .{ .x = a.x + x, .y = a.y, .w = w, .h = m.cap_h };
        const radius = f.theme.radii.md * f.scale;
        try f.draw(.{ .rect = .{ .bounds = r, .color = c.control, .radius = .all(radius) } });
        try f.draw(.{ .border = .{ .bounds = r, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
        try label.draw(f, r, key, .{ .size = f.theme.text_sizes.caption, .@"align" = .center, .color = if (a.muted) c.text_muted else c.text });
    }
    return w;
}

/// A "+" or " or " between caps; its width with a gap each side.
fn word(f: *Ui.Frame, text: []const u8, m: Metrics, at: ?At, x: f32) !f32 {
    const w = textWidth(f, text, m.size) + 2 * m.gap;
    if (at) |a| try label.draw(f, .{ .x = a.x + x, .y = a.y, .w = w, .h = m.cap_h }, text, .{ .size = f.theme.text_sizes.caption, .@"align" = .center, .color = f.theme.colors.text_muted });
    return w;
}

/// What a screen reader says: "Control+Shift+S or F3", or (#1044) a
/// chord's strokes: "Control+K, Control+S".
pub fn spokenAs(arena: std.mem.Allocator, shortcuts: []const Shortcut, chord: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (shortcuts, 0..) |sc, i| {
        if (i > 0) try w.writeAll(if (chord) ", " else " or ");
        const mods = sc.effective();
        if (mods.ctrl) try w.writeAll("Control+");
        if (mods.alt) try w.writeAll("Alt+");
        if (mods.shift) try w.writeAll("Shift+");
        if (mods.super) try w.writeAll("Super+");
        try w.writeAll(action.keyName(sc.key));
    }
    return out.written();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;

const save: Shortcut = .{ .key = .s, .mods = .{ .ctrl = true, .shift = true } };
const f3: Shortcut = .{ .key = .f3 };
const area: Rect = .{ .x = 10, .y = 10, .w = 400, .h = 30 };

test "#681: a screen reader gets one label, the modifiers spelled out" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(500, 60, 1);
    try shortcutLabel(&f, area, &.{save}, .{});
    const n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len);
    try testing.expectEqual(.label, n[0].role);
    try testing.expectEqualStrings("Control+Shift+S", n[0].label);
    // Several: "or" between them; every modifier in its order.
    f = try t.frame(500, 60, 1);
    try shortcutLabel(&f, area, &.{ save, f3, .{ .key = .enter, .mods = .{ .alt = true, .super = true } } }, .{});
    try testing.expectEqualStrings("Control+Shift+S or F3 or Alt+Super+Enter", f.semantics.nodes.items[0].label);
}

test "#681: a cap per key, a plus between keys, or between shortcuts" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(500, 60, 1);
    try shortcutLabel(&f, area, &.{ save, f3 }, .{});
    var caps: usize = 0;
    for (f.list.commands.items) |c| if (c == .border) {
        caps += 1;
    };
    try testing.expectEqual(4, caps); // Ctrl, Shift, S, F3
    // The caps go left to right from the rect's start, within it, set
    // apart (a plus or "or" between), each as wide as its key's name.
    var last: f32 = area.x - 1;
    var widths: [4]f32 = undefined;
    var k: usize = 0;
    for (f.list.commands.items) |c| if (c == .border) {
        try testing.expect(c.border.bounds.x > last and c.border.bounds.x >= area.x);
        try testing.expect(c.border.bounds.y >= area.y and c.border.bounds.y + c.border.bounds.h <= area.y + area.h);
        last = c.border.bounds.x + c.border.bounds.w;
        widths[k] = c.border.bounds.w;
        k += 1;
    };
    try testing.expect(widths[1] > widths[2]); // Shift, S
    try testing.expect(widths[1] >= measure.width(&t.faces, "Shift", 12));
}

test "#681: content is the drawn width, a cap high; more keys are wider" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(500, 60, 1);
    const one = try content(&f, &.{f3});
    const two = try content(&f, &.{ save, f3 });
    try testing.expect(one.min_width > 0 and two.min_width > one.min_width);
    const h = one.height(one.ctx, one.min_width);
    try testing.expect(h > 0 and h <= 30);
    try shortcutLabel(&f, area, &.{ save, f3 }, .{});
    // The last cap ends where content says.
    var end: f32 = 0;
    for (f.list.commands.items) |c| if (c == .border) {
        end = @max(end, c.border.bounds.x + c.border.bounds.w);
    };
    try testing.expectApproxEqAbs(area.x + two.min_width, end, 1);
    // Twice the scale, twice as wide (within rounding).
    var g = try t.frame(500, 60, 2);
    const big = try content(&g, &.{f3});
    try testing.expectApproxEqAbs(2 * one.min_width, big.min_width, 4);
}

test "golden: shortcut labels, dark, light and high contrast" {
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "shortcut_label_dark", "shortcut_label_light", "shortcut_label_high_contrast" }, 0..) |name, k| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = themes[k];
        var f = try t.frame(300, 76, 1);
        try shortcutLabel(&f, .{ .x = 8, .y = 8, .w = 284, .h = 26 }, &.{ save, f3 }, .{});
        try shortcutLabel(&f, .{ .x = 8, .y = 42, .w = 284, .h = 26 }, &.{.{ .key = .page_down, .mods = .{ .ctrl = true } }}, .{ .disabled = true });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}
