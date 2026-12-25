// SPDX-License-Identifier: MIT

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
const Radii = @import("../render/DrawList.zig").Radii;
const Color = @import("../render/color.zig").Color;

/// How much a button stands out.
pub const Kind = enum {
    normal,
    /// The action a dialog or form is for: drawn in the accent.
    primary,
};

/// How a button is drawn (#699): filled, an outline, or flat until
/// hovered (libadwaita's `.flat`). Its `Kind` picks the color: the
/// text's and the border's for `normal`, the accent for `primary` (a
/// destructive button: primary with a red accent, a style).
pub const Variant = enum {
    /// A filled background: `control`, or the accent for primary.
    filled,
    /// No fill: a 1 px edge and the label in the kind's color (`border`
    /// and `text`, or the accent); hovered, filled with `control`.
    outline,
    /// No fill or edge until hovered, then `control`; the label in the
    /// kind's color (`text`, or the accent).
    flat,
};

/// How a button is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// and its look (#952): `background` for its fill, `border` for its
    /// edge, `shadows`, `outline` for its focus ring (dropped in high
    /// contrast, but the outline's width and offset).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// An icon button's icon points a way (back, next): mirrored in a
    /// right-to-left frame (`icon.Options.directional`).
    directional: bool = false,
    kind: Kind = .normal,
    variant: Variant = .filled,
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
    const id = f.id(src, opts.key);
    const i = try route(f, id, rect, opts);
    const st = try common.beginStyled(f, id, rect, opts.style, common.stateOf(f, i, opts.disabled, false), .{ .text = fgRoles(opts.kind, opts.variant), .paint = fillRole(opts.kind, opts.variant) });
    defer st.end();
    const pressed, const fg = try base(f, id, i, rect, text, opts, st.look);
    try label.draw(f, rect, text, .{ .@"align" = .center, .color = fg });
    return pressed;
}

/// A button showing `what`, a vector icon (`zui.icons.Icon`) or a code
/// point, as `icon` takes them; `text` says what it does (for the
/// semantic tree, as a tooltip would).
pub fn iconButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, what: anytype, text: []const u8, opts: Options) error{OutOfMemory}!bool {
    const id = f.id(src, opts.key);
    const i = try route(f, id, rect, opts);
    const st = try common.beginStyled(f, id, rect, opts.style, common.stateOf(f, i, opts.disabled, false), .{ .text = fgRoles(opts.kind, opts.variant), .paint = fillRole(opts.kind, opts.variant) });
    defer st.end();
    const pressed, const fg = try base(f, id, i, rect, text, opts, st.look);
    try icon.icon(f, rect, what, .{ .size = f.theme.text_sizes.title, .color = fg, .directional = opts.directional });
    return pressed;
}

/// A button's routing: none while disabled.
fn route(f: *Ui.Frame, id: @import("../core/id.zig").Id, rect: Rect, opts: Options) error{OutOfMemory}!@import("../core/input.zig").Interaction {
    return if (opts.disabled) .{} else f.interact(id, rect, .{ .click = true, .focus = true });
}

/// The part both buttons share: background, focus ring and the
/// semantic node. Returns whether it was pressed and the color for what
/// it shows.
fn base(f: *Ui.Frame, id: @import("../core/id.zig").Id, i: @import("../core/input.zig").Interaction, rect: Rect, text: []const u8, opts: Options, look: common.Look) error{OutOfMemory}!struct { bool, Color } {
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .button, .label = text, .bounds = rect, .disabled = opts.disabled, .busy = opts.busy });
    const radius = f.theme.radii.md * f.scale;
    const fg = try paint(f, id, i, rect, .all(radius), opts.kind, opts.variant, opts.disabled, look);
    return .{ !opts.disabled and common.activated(f, id, i), fg };
}

/// The color role a button's label is drawn in: on_accent on a filled
/// primary button, the accent on an outline or flat one, else the
/// text's.
pub fn fgRole(kind: Kind, variant: Variant) @import("../core/theme.zig").Theme.Role {
    return if (kind == .primary) (if (variant == .filled) .on_accent else .accent) else .text;
}

/// `fgRole` as `Theme.StyleUse.text` takes it.
/// A button's own fill as a plain role (`StyleUse.paint`): a filled
/// one's `control`, a primary one's `accent`; an outline or flat one
/// none.
pub fn fillRole(kind: Kind, variant: Variant) ?@import("../core/theme.zig").Theme.Role {
    return if (variant == .filled) (if (kind == .primary) .accent else .control) else null;
}

pub fn fgRoles(kind: Kind, variant: Variant) []const @import("../core/theme.zig").Theme.Role {
    return switch (fgRole(kind, variant)) {
        .on_accent => &.{.on_accent},
        .accent => &.{.accent},
        else => &.{.text},
    };
}

/// A button's background, edge and focus ring for `kind` and `variant`
/// (menu buttons' too); hover and press fade the fill in and out. A
/// style's `look` (#952, `common.paintBox`) takes the fill's place
/// with its background (hover and press then change nothing until its
/// states, #953), the edge's with its border, and adds its shadows and
/// its outline; disabled, the theme's disabled fill shows instead of its
/// background, so a disabled button looks it. Returns the color for
/// what it shows.
pub fn paint(f: *Ui.Frame, id: @import("../core/id.zig").Id, i: @import("../core/input.zig").Interaction, rect: Rect, radii: Radii, kind: Kind, variant: Variant, disabled: bool, look: common.Look) error{OutOfMemory}!Color {
    const c = f.theme.colors;
    const role: Color = if (kind == .primary) c.accent else c.text;
    const box = look.unless(disabled);
    switch (variant) {
        .filled => {
            const bg = if (disabled) c.control else switch (kind) {
                .normal => try common.hoverFill(f, id, i),
                .primary => c.accent,
            };
            try common.paintBox(f, rect, radii, box, bg);
        },
        .outline, .flat => {
            const t = if (disabled) 0 else try common.transition(f, .of(id, @src(), 0), i.hovered or i.active);
            try common.paintBox(f, rect, radii, box, if (t > 0) c.control.fade(t) else null);
            if (variant == .outline and look.border == null) {
                const edge = if (disabled or kind == .normal) c.border else c.accent;
                try f.draw(.{ .border = .{ .bounds = rect, .color = edge, .width = @max(1, @round(f.scale)), .radius = radii } });
            }
        },
    }
    if (i.focused) try common.focusOutline(f, rect, f.theme.radii.md * f.scale, look.outline);
    return if (disabled) c.text_muted else if (variant == .filled and kind == .primary) c.on_accent else role;
}

/// A button's size for layout: its label with the theme's large spacing
/// on each side, a control high (`common.controlHeight`).
pub fn content(f: *Ui.Frame, text: []const u8) error{OutOfMemory}!layout.Content {
    const w = if (f.faces.len > 0) measure.width(f.faces, text, f.theme.text_sizes.body * f.scale) else 0;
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
    try testing.expectEqual(at, bg.bounds);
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
    try testing.expectEqual(t.sans.glyphIndex('+'), t_ui.first(&f, .glyph).?.id);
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

test "#699: an outline button: no fill, a 1 px edge and its label in its kind's color; hovered, filled with control" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const c = t.ui.theme.colors;
    for ([_]Kind{ .normal, .primary }, [_]@import("../render/color.zig").Color{ c.border, c.accent }, [_]@import("../render/color.zig").Color{ c.text, c.accent }) |kind, edge, fg| {
        var f = try t.frame(200, 100, 2);
        _ = try ok(&f, .{ .kind = kind, .variant = .outline });
        try testing.expectEqual(null, t_ui.first(&f, .rect));
        const b = t_ui.first(&f, .border).?;
        try testing.expectEqual(at, b.bounds);
        try testing.expectEqual(edge, b.color);
        try testing.expectEqual(2, b.width); // 1 px at scale 2
        try testing.expectEqual(fg, t_ui.first(&f, .glyph).?.color);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
        f = try t.frame(200, 100, 2);
        _ = try ok(&f, .{ .kind = kind, .variant = .outline });
        try testing.expectEqual(c.control, t_ui.first(&f, .rect).?.color);
        try testing.expectEqual(edge, t_ui.first(&f, .border).?.color);
        try testing.expectEqual(fg, t_ui.first(&f, .glyph).?.color);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 190, .y = 90 } });
        f = try t.frame(200, 100, 2);
        _ = try ok(&f, .{ .kind = kind, .variant = .outline });
    }
}

test "#699: a flat button: no fill or edge until hovered; pressed by a click and keys as any" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const c = t.ui.theme.colors;
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{ .kind = .primary, .variant = .flat });
    try testing.expectEqual(null, t_ui.first(&f, .rect));
    try testing.expectEqual(null, t_ui.first(&f, .border));
    try testing.expectEqual(c.accent, t_ui.first(&f, .glyph).?.color);
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try ok(&f, .{ .variant = .flat }));
    try testing.expectEqual(c.control, t_ui.first(&f, .rect).?.color); // under the pointer
    try testing.expectEqual(c.text, t_ui.first(&f, .glyph).?.color);
    try testing.expectEqual(null, t_ui.first(&f, .border)); // no focus ring after a click (#960)
    try testing.expectEqual(.button, f.semantics.nodes.items[0].role);
}

test "#699: a disabled outline or flat button: muted label, no fill; the outline's edge the border color" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const c = t.ui.theme.colors;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    var f = try t.frame(200, 100, 1);
    _ = try ok(&f, .{ .kind = .primary, .variant = .outline, .disabled = true });
    _ = try button(&f, @src(), .{ .x = 100, .y = 10, .w = 80, .h = 30 }, "No", .{ .variant = .flat, .disabled = true });
    try testing.expectEqual(null, t_ui.first(&f, .rect));
    try testing.expectEqual(c.border, t_ui.first(&f, .border).?.color);
    var muted: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .glyph) {
        try testing.expectEqual(c.text_muted, cmd.glyph.color);
        muted += 1;
    };
    try testing.expectEqual(4, muted);
    var borders: usize = 0;
    for (f.list.commands.items) |cmd| borders += @intFromBool(cmd == .border);
    try testing.expectEqual(1, borders);
}

test "#699: an icon button takes the variant: an outline's icon in the accent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try iconButton(&f, @src(), .{ .x = 0, .y = 0, .w = 30, .h = 30 }, @import("../icons/icons.zig").lucide.plus, "Add", .{ .kind = .primary, .variant = .outline });
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .path).?.paint.solid);
    try testing.expectEqual(f.theme.colors.accent, t_ui.first(&f, .border).?.color);
    try testing.expectEqual(null, t_ui.first(&f, .rect));
}

/// Every variant in each kind (normal, primary, a red primary), the
/// second row hovered.
fn variants(f: *Ui.Frame) !void {
    // libadwaita's destructive red, lighter on dark.
    const red: Ui.Style = .{ .colors = .{ .accent = if (f.theme.scheme == .dark) .hex(0xff7b63) else .hex(0xc01c28) } };
    inline for (.{ Variant.filled, Variant.outline, Variant.flat }, 0..) |v, row| {
        inline for (.{ .{ "Open", Kind.normal, Ui.Style{} }, .{ "Save", Kind.primary, Ui.Style{} }, .{ "Reload", Kind.primary, red } }, 0..) |b, col| {
            const r: Rect = .{ .x = 10 + 95 * @as(f32, col), .y = 10 + 40 * @as(f32, row), .w = 85, .h = 28 };
            _ = try button(f, @src(), r, b[0], .{ .kind = b[1], .variant = v, .style = b[2], .key = row * 3 + col });
        }
    }
}

test "golden: #699 button variants, filled, outline and flat in each kind, one hovered; dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "button_variants_dark", "button_variants_light", "button_variants_high_contrast_dark", "button_variants_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 150, .y = 64 } }); // the outline Save
        for (0..2) |frame| {
            var f = try t.frame(300, 130, 1);
            try variants(&f);
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "review of #953: a filled button's own fill is audited under a state's opacity: a hover of 0.3 with no background a finding" {
    const Theme = @import("../core/theme.zig").Theme;
    const style: Ui.Style = .{ .states = .{ .hover = .{ .opacity = 0.3 } } };
    var buf: [16]Theme.StyleFinding = undefined;
    for ([_]Kind{ .normal, .primary }) |kind| {
        const use: Theme.StyleUse = .{ .text = fgRoles(kind, .filled), .paint = fillRole(kind, .filled) };
        try std.testing.expect(Theme.dark.auditStyle(style, use, &buf).len > 0);
    }
    try std.testing.expectEqual(null, fillRole(.normal, .outline));
}
