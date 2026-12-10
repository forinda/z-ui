// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Button and icon button: return true in the frame they are pressed.
//!
//!     if (try zui.widgets.button(f, @src(), rect, "Save", .{ .kind = .primary })) save();
//!
//! A button is pressed by a click (press and release over it), or by
//! Space or Enter while it has focus (a click or Tab gives it focus).
//! `@src()` and `key` make its ID: buttons built by one call in a loop
//! need a different `key` each (an index, a record's id).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/button/ (keys)

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const layout = @import("../core/layout.zig");
const label = @import("label.zig");
const icon = @import("icon.zig");
const common = @import("common.zig");
const measure = @import("../text/measure.zig");

/// How much a button stands out.
pub const Kind = enum {
    normal,
    /// The action a dialog or form is for: drawn in the accent.
    primary,
};

/// How a button is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    kind: Kind = .normal,
    /// Shown, but takes no clicks, keys or focus.
    disabled: bool = false,
    /// What it does is under way (a check, a send): told to screen
    /// readers (aria-busy); it still takes presses. Nothing is drawn
    /// for it: show what's under way where it happens (a spinner in the
    /// field), with a `status` node to have it said.
    // ponytail: no spinner in the button itself (libadwaita's); one in
    // its label's color when an app needs it.
    busy: bool = false,
};

/// A button with `text` centered in `rect` (pixels). True when pressed.
pub fn button(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const pressed, const fg = try base(f, f.id(src, opts.key), rect, text, opts);
    try label.draw(f, rect, text, .{ .@"align" = .center, .color = fg });
    return pressed;
}

/// A button showing `what`, a vector icon (`zui.icons.Icon`) or a code
/// point, as `icon` takes them; `text` says what it does (for the
/// semantic tree, as a tooltip would).
pub fn iconButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, what: anytype, text: []const u8, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const pressed, const fg = try base(f, f.id(src, opts.key), rect, text, opts);
    try icon.icon(f, rect, what, .{ .size = f.theme.text.title, .color = fg });
    return pressed;
}

/// The part both buttons share: routing, background, focus ring and the
/// semantic node. Returns whether it was pressed and the color for what
/// it shows.
fn base(f: *Ui.Frame, id: @import("../core/id.zig").Id, rect: Rect, text: []const u8, opts: Options) error{OutOfMemory}!struct { bool, @import("../render/color.zig").Color } {
    const i = if (opts.disabled) @import("../core/input.zig").Interaction{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .button, .label = text, .bounds = rect, .disabled = opts.disabled, .busy = opts.busy });
    const c = f.theme.colors;
    // Hover and press fade the background in and out.
    const bg = if (opts.disabled) c.control else switch (opts.kind) {
        .normal => try common.hoverFill(f, id, i),
        .primary => c.accent,
    };
    const radius = f.theme.radii.md * f.scale;
    try f.add(.{ .rect = .{ .rect = rect, .color = bg, .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    const fg = if (opts.disabled) c.text_muted else if (opts.kind == .primary) c.on_accent else c.text;
    return .{ !opts.disabled and common.activated(f, id, i), fg };
}

/// A button's size for layout: its label with the theme's large spacing
/// on each side, a control high (`common.controlHeight`).
pub fn content(f: *Ui.Frame, text: []const u8) error{OutOfMemory}!layout.Content {
    const w = if (f.faces.len > 0) measure.width(f.faces, text, f.theme.text.body * f.scale) else 0;
    return common.fixedContent(f, @ceil(w + 2 * f.theme.spacing.lg * f.scale), common.controlHeight(f));
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const animate = @import("../core/animate.zig");

const at: Rect = .{ .x = 10, .y = 10, .w = 80, .h = 30 };

fn ok(f: *Ui.Frame, opts: Options) !bool {
    return button(f, @src(), at, "OK", opts);
}

test "a press and release over a button clicks it, once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{}));
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try ok(&f, .{}));
    f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{}));
    // A press elsewhere is not a click.
    t_ui.click(&t.ui, 150, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{}));
}

test "a focused button is pressed by Space and Enter; Tab focuses it, and its ring shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{}));
    try testing.expect(f.semantics.nodes.items[0].state.focused);
    try testing.expect(t_ui.first(&f, .border) != null); // the focus ring
    for ([_]@import("../platform/key.zig").Key{ .space, .enter }) |k| {
        t_ui.key(&t.ui, k);
        f = try t.frame(200, 100, 1);
        try testing.expect(try ok(&f, .{}));
    }
    t_ui.key(&t.ui, .a);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{}));
}

test "a button draws its background and its label centered, and says what it is" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    const bg = t_ui.first(&f, .rect).?;
    try testing.expectEqual(at, bg.rect);
    try testing.expectEqual(f.theme.colors.control, bg.color);
    const g = t_ui.first(&f, .glyph).?;
    const w = measure.width(&t.faces, "OK", 14);
    try testing.expectApproxEqAbs(at.x + (at.w - w) / 2, g.x, 0.5);
    try testing.expectEqual(f.theme.colors.text, g.color);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(1, n.len); // the label isn't a node of its own
    try testing.expectEqual(.button, n[0].role);
    try testing.expectEqualStrings("OK", n[0].label);
    // Under the pointer it lights up (fading in: #413).
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    t.ui.clock_ms += 200;
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expectEqual(f.theme.colors.control_hover, t_ui.first(&f, .rect).?.color);
}

test "#413: hover fades a button's color in linear light over GNOME's 200 ms, then asks no frames" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    const c = f.theme.colors;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expectEqual(c.control, t_ui.first(&f, .rect).?.color); // on its way
    try testing.expect(f.redraw);
    t.ui.clock_ms = 100;
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    const half = animate.transition.tween.ease.at(0.5);
    try testing.expectEqual(c.control.mix(c.control_hover, half), t_ui.first(&f, .rect).?.color);
    try testing.expect(f.redraw);
    t.ui.clock_ms = 200;
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expectEqual(c.control_hover, t_ui.first(&f, .rect).?.color);
    try testing.expect(!f.redraw); // there: the window idles
    // The pointer leaves: it fades back.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 150, .y = 90 } });
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expect(f.redraw);
    t.ui.clock_ms = 400;
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expectEqual(c.control, t_ui.first(&f, .rect).?.color);
    try testing.expect(!f.redraw);
}

test "#413: under reduced motion a button lights up at once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expectEqual(f.theme.colors.control_hover, t_ui.first(&f, .rect).?.color);
    try testing.expect(!f.redraw);
}

test "a primary button is drawn in the accent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{ .kind = .primary });
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(f.theme.colors.on_accent, t_ui.first(&f, .glyph).?.color);
}

test "a disabled button takes no clicks or focus, looks muted and says it's disabled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{ .disabled = true });
    t_ui.click(&t.ui, 20, 20);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .space);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try ok(&f, .{ .disabled = true }));
    try testing.expectEqual(f.theme.colors.text_muted, t_ui.first(&f, .glyph).?.color);
    const s = f.semantics.nodes.items[0].state;
    try testing.expect(s.disabled and !s.focused);
}

test "#532: a busy button (its action under way) says so, and still takes presses" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{ .busy = true });
    try testing.expect(f.semantics.nodes.items[0].state.busy);
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try ok(&f, .{ .busy = true }));
    f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{});
    try testing.expect(!f.semantics.nodes.items[0].state.busy);
}

test "buttons built by one call in a loop are told apart by their key" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var hits: [2]bool = undefined;
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 20, 60);
        var f = try t.frame(200, 100, 1);
        for (0..2) |k| {
            const r: Rect = .{ .x = 10, .y = 10 + 40 * @as(f32, @floatFromInt(k)), .w = 80, .h = 30 };
            hits[k] = try button(&f, @src(), r, "Row", .{ .key = k });
        }
    }
    try testing.expectEqual([2]bool{ false, true }, hits);
}

test "#534: two clicks on two buttons before a frame: each clicks its button, in order, a frame each" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var hits: [3][2]bool = undefined;
    for (0..4) |frame| {
        if (frame == 1) {
            t_ui.click(&t.ui, 20, 20);
            t_ui.click(&t.ui, 20, 60);
        }
        var f = try t.frame(200, 100, 1);
        for (0..2) |k| {
            const r: Rect = .{ .x = 10, .y = 10 + 40 * @as(f32, @floatFromInt(k)), .w = 80, .h = 30 };
            const hit = try button(&f, @src(), r, "Row", .{ .key = k });
            if (frame > 0) hits[frame - 1][k] = hit;
        }
    }
    try testing.expectEqual([3][2]bool{ .{ true, false }, .{ false, true }, .{ false, false } }, hits);
}

test "#534: two clicks before a frame go where the widgets were shown, though the first moves them" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // Rows 0..3, each a Remove button keyed by the row; removing one
    // moves the rest up. Rows 1 and 2 clicked where they showed.
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(testing.allocator);
    try rows.appendSlice(testing.allocator, &.{ 0, 1, 2, 3 });
    for (0..4) |frame| {
        if (frame == 1) {
            t_ui.click(&t.ui, 20, 60);
            t_ui.click(&t.ui, 20, 100);
        }
        var f = try t.frame(200, 200, 1);
        var k: usize = 0;
        while (k < rows.items.len) {
            const r: Rect = .{ .x = 10, .y = 10 + 40 * @as(f32, @floatFromInt(k)), .w = 80, .h = 30 };
            if (try button(&f, @src(), r, "Remove", .{ .key = rows.items[k] })) {
                _ = rows.orderedRemove(k);
            } else k += 1;
        }
    }
    try testing.expectEqualSlices(usize, &.{ 0, 3 }, rows.items);
}

test "an icon button draws its glyph and is described by its label" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try iconButton(&f, @src(), .{ .x = 0, .y = 0, .w = 30, .h = 30 }, '+', "Add", .{});
    try testing.expectEqual(t.sans.glyphIndex('+'), t_ui.first(&f, .glyph).?.glyph);
    try testing.expectEqualStrings("Add", f.semantics.nodes.items[0].label);
    try testing.expectEqual(.button, f.semantics.nodes.items[0].role);
}

test "an icon button draws a vector icon in its text color" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try iconButton(&f, @src(), .{ .x = 0, .y = 0, .w = 30, .h = 30 }, @import("../icons/icons.zig").lucide.plus, "Add", .{ .kind = .primary });
    try testing.expectEqual(f.theme.colors.on_accent, t_ui.first(&f, .path).?.paint.solid);
    try testing.expectEqual(0, t_ui.glyphs(&f));
    try testing.expectEqualStrings("Add", f.semantics.nodes.items[0].label);
}

test "a button's content: its label and padding wide, a control high" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 2);
    const c = try content(&f, "OK");
    try testing.expectEqual(@ceil(measure.width(&t.faces, "OK", 28) + 2 * 12 * 2), c.max_width);
    try testing.expectEqual(c.max_width, c.min_width);
    try testing.expectEqual(common.controlHeight(&f), c.height(c.ctx, 10));
}
