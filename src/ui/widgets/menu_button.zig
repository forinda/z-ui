// SPDX-License-Identifier: MIT

//! Menu button and split button.
//!
//!     if (try zui.widgets.menuButton(f, @src(), rect, "Sort", &sort_items, .{})) |p| sortBy(p.item);
//!     const r = try zui.widgets.splitButton(f, @src(), rect, "Save", &save_items, .{});
//!     if (r.pressed) save();
//!     if (r.pick) |p| saveAs(p.item);
//!
//! A menu button (GTK's `GtkMenuButton`, WinUI's `DropDownButton`) is a
//! button with a chevron that opens a menu under it: a click, or Space,
//! Enter or Down while focused. A split button (`AdwSplitButton`, WinUI's
//! `SplitButton`) is two: the main part acts as a button; the arrow part
//! is a menu button with more choices. Two Tab stops, as GTK's; Alt+Down
//! on the main part opens the menu too. Both are `button`s for screen
//! readers, the menu's opener `has_popup` and `expanded` while it shows.
//! The menus are `menu.zig`'s: the keys, the focus coming back to the
//! opener, items' actions fired when chosen.
//!
//! See: https://www.w3.org/WAI/ARIA/apg/patterns/menu-button/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Icon = @import("../icons/icons.zig").Icon;
const common = @import("common.zig");
const label = @import("label.zig");
const icon_mod = @import("icon.zig");
const menu = @import("menu.zig");
const button = @import("button.zig");
const measure = @import("../text/measure.zig");
const Item = menu.Item;
const Pick = menu.Pick;

pub const Options = struct {
    /// Overrides for the theme's tokens and its look (#952), as
    /// `button.Options.style`: both parts of a split button, each its
    /// box (their shadows each their own). Its menu keeps the theme.
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// An icon before the text; with empty text, the button is the icon
    /// alone (the text then is `label`, what it's called).
    icon: ?Icon = null,
    /// What the button is called when it shows no text, and the menu's
    /// name.
    label: []const u8 = "",
    /// Shown, but takes no clicks, keys or focus.
    disabled: bool = false,
    /// What a split button's arrow is called.
    arrow_label: []const u8 = "More Options",
    /// Filled, an outline or flat (#699), as `button.Options.variant`:
    /// both parts of a split button.
    variant: button.Variant = .filled,
    /// Normal or primary (the accent), as `button.Options.kind`: both
    /// parts of a split button.
    kind: button.Kind = .normal,
};

/// Kept per opener: whether its menu shows.
const State = struct {
    open: bool = false,
    /// A split button's menu opened by Alt+Down on its main part: the
    /// focus goes back there.
    by_main: bool = false,
};

/// A button showing `text` (and `opts.icon`) with a chevron, opening
/// `items` in a menu under it. Returns the item chosen (its action
/// fired), in the frame it is.
pub fn menuButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, items: []const Item, opts: Options) !?Pick {
    const id = f.id(src, opts.key);
    const name = if (text.len > 0) text else opts.label;
    {
        const st = try common.beginStyled(f, id, rect, opts.style, common.stateOf(f, f.interaction(id), opts.disabled, false), .{ .text = button.fgRoles(opts.kind, opts.variant), .paint = button.fillRole(opts.kind, opts.variant) });
        defer st.end();
        const fg = try opener(f, id, rect, name, .all(f.theme.radii.md * f.scale), .{ opts.kind, opts.variant, st.look }, opts.disabled);
        const s = f.scale;
        const pad = @round(f.theme.spacing.md * s);
        const arrow = @round(4 * s);
        // The chevron at the end; the icon and text centered in the rest.
        try common.chevron(f, rect.x + rect.w - pad - arrow, rect.y + rect.h / 2, 1, fg);
        try face(f, .{ .x = rect.x, .y = rect.y, .w = @max(0, rect.w - pad - 2 * arrow), .h = rect.h }, text, opts.icon, fg);
    }
    // Under the button as drawn: its style's own transform, closed now.
    return menuOf(f, id, try f.state(State, id), common.closedThrough(f, id, rect), items, menuName(text, opts));
}

/// What a split button did this frame.
pub const SplitResult = struct {
    /// The main part was pressed.
    pressed: bool = false,
    /// An item of the arrow's menu was chosen (its action fired).
    pick: ?Pick = null,
};

/// A split button in `rect`: the main part, `text` (and `opts.icon`),
/// a button; the arrow at its end opens `items` in a menu under it.
pub fn splitButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, items: []const Item, opts: Options) !SplitResult {
    const id = f.id(src, opts.key);
    const arrow_id: Id = .of(id, @src(), 0);
    // The whole control's style: its own transform, disabled; each part
    // its own state's look (`beginPart`), the disabled one's transform
    // and opacity left to the whole.
    const sty = try common.beginStyled(f, id, rect, opts.style, .{ .disabled = opts.disabled }, .{ .text = button.fgRoles(opts.kind, opts.variant), .paint = button.fillRole(opts.kind, opts.variant) });
    var styled = true;
    var part = opts.style;
    if (part.states.disabled) |*v| {
        v.transform = null;
        v.opacity = null;
    }
    defer if (styled) sty.end();
    const r = f.theme.radii.md * f.scale;
    const arrow_w = @min(rect.w / 2, @round(rect.h * 0.9));
    const main: Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w - arrow_w, .h = rect.h };
    const end: Rect = .{ .x = main.x + main.w, .y = rect.y, .w = arrow_w, .h = rect.h };
    var res: SplitResult = .{};

    // The main part: a button; Alt+Down there opens the menu too.
    const i = if (opts.disabled) Interaction{} else try f.interact(id, main, .{ .click = true, .focus = true });
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .button, .label = if (text.len > 0) text else opts.label, .bounds = main, .disabled = opts.disabled });
    {
        const ps = try common.beginPart(f, .of(id, @src(), 1), main, part, common.stateOf(f, i, opts.disabled, false));
        defer ps.end();
        const fg = try fill(f, id, i, main, .{ .top_left = r, .bottom_left = r }, .{ opts.kind, opts.variant, ps.look }, opts.disabled);
        try face(f, main, text, opts.icon, fg);
    }
    res.pressed = common.activated(f, id, i);
    const st = try f.state(State, arrow_id);
    if (!opts.disabled and altDown(f, id, i)) {
        st.open = true;
        st.by_main = true;
    }

    // The arrow: a menu button; a line parts it from the main part.
    {
        const ps = try common.beginPart(f, .of(id, @src(), 2), end, part, common.stateOf(f, f.interaction(arrow_id), opts.disabled, false));
        defer ps.end();
        const afg = try opener(f, arrow_id, end, opts.arrow_label, .{ .top_right = r, .bottom_right = r }, .{ opts.kind, opts.variant, ps.look }, opts.disabled);
        const line = @max(1, @round(f.scale));
        try f.draw(.{ .rect = .{ .bounds = .{ .x = end.x, .y = end.y + @round(rect.h / 4), .w = line, .h = rect.h - 2 * @round(rect.h / 4) }, .color = f.theme.colors.border } });
        try common.chevron(f, end.x + end.w / 2, end.y + end.h / 2, 1, afg);
    }
    styled = false;
    sty.end();
    // The menu under the whole button as drawn; the focus comes back on
    // the part that opened it.
    res.pick = try menuOf(f, if (st.by_main) id else arrow_id, st, common.closedThrough(f, id, rect), items, menuName(text, opts));
    return res;
}

const Interaction = @import("../core/input.zig").Interaction;
const Radii = @import("../render/DrawList.zig").Radii;

/// A menu opener's routing, background, focus ring and node; toggles its
/// menu on a click, Space, Enter or Down. Returns the color to draw on it.
fn opener(f: *Ui.Frame, id: Id, rect: Rect, name: []const u8, radii: Radii, look: Look, disabled: bool) !@import("../render/color.zig").Color {
    const st = try f.state(State, id);
    const i = if (disabled) Interaction{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    // A click toggles it (the open menu leaves its opener's clicks alone).
    if (!disabled and (common.activated(f, id, i) or common.keyPressed(f, id, i, &.{.down}, false))) {
        st.open = !st.open or !i.clicked;
        st.by_main = false;
    }
    if (disabled) st.open = false;
    try f.describe(.{ .id = if (disabled) .none else id, .role = .button, .label = name, .bounds = rect, .disabled = disabled, .has_popup = true, .expanded = st.open });
    return fill(f, id, i, rect, radii, look, disabled);
}

/// A part's kind, variant and its style's look.
const Look = struct { button.Kind, button.Variant, common.Look };

/// A part's background and focus ring; the color for what it shows.
fn fill(f: *Ui.Frame, id: Id, i: Interaction, rect: Rect, radii: Radii, look: Look, disabled: bool) !@import("../render/color.zig").Color {
    return button.paint(f, id, i, rect, radii, look[0], look[1], disabled, look[2]);
}

/// The icon and text, together centered in `rect`.
fn face(f: *Ui.Frame, rect: Rect, text: []const u8, ic: ?Icon, fg: @import("../render/color.zig").Color) !void {
    const s = f.scale;
    const size = f.theme.text_sizes.title;
    const icon_w: f32 = if (ic != null) @round(size * s) else 0;
    const gap: f32 = if (ic != null and text.len > 0) @round(f.theme.spacing.sm * s) else 0;
    const text_w: f32 = if (text.len > 0 and f.faces.len > 0) @ceil(measure.width(f.faces, text, f.theme.text_sizes.body * s)) else 0;
    const x = @round(rect.x + @max(0, rect.w - icon_w - gap - text_w) / 2);
    if (ic) |what| try icon_mod.icon(f, .{ .x = x, .y = rect.y, .w = icon_w, .h = rect.h }, what, .{ .size = size, .color = fg });
    if (text.len > 0) try label.draw(f, .{ .x = x + icon_w + gap, .y = rect.y, .w = @max(0, rect.x + rect.w - (x + icon_w + gap)), .h = rect.h }, text, .{ .color = fg });
}

/// Alt+Down sent to `id`: open its menu (WAI-ARIA's combobox key, GTK's
/// split button).
fn altDown(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and !e.key.repeat and e.key.sym == .down and e.key.mods.alt and !e.key.mods.ctrl and common.sentTo(f, n, id, i)) return true;
    return false;
}

fn menuName(text: []const u8, opts: Options) []const u8 {
    return if (opts.label.len > 0) opts.label else text;
}

/// `items` under `anchor` while `st` says open; the focus back on
/// `owner` as it closes.
fn menuOf(f: *Ui.Frame, owner: Id, st: *State, anchor: Rect, items: []const Item, name: []const u8) !?Pick {
    return menu.popupMenu(f, owner, anchor, &st.open, items, .{ .label = name });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Role = @import("../core/semantics.zig").Role;
const Node = @import("../core/semantics.zig").Node;
const Theme = @import("../core/theme.zig").Theme;
const Action = @import("../core/action.zig").Action;
const lucide = @import("../icons/lucide.zig");

const sort_items = [_]Item{ .{ .label = "Name" }, .{ .label = "Date" }, .{ .label = "Size", .disabled = true } };
const at: Rect = .{ .x = 10, .y = 10, .w = 120, .h = 30 };

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    split: bool = false,
    pick: ?Pick = null,
    pressed: bool = false,
    acts: []const Item = &sort_items,
    opts: Options = .{},

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(300, 300, 1);
        if (s.split) {
            const r = try splitButton(&s.f, @src(), at, "Save", s.acts, s.opts);
            s.pressed = r.pressed;
            s.pick = r.pick;
        } else {
            s.pick = try menuButton(&s.f, @src(), at, "Sort", s.acts, s.opts);
        }
        try s.f.end();
    }

    fn node(s: *const Scene, role: Role, text: []const u8) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, text)) return n;
        return null;
    }

    fn clickOn(s: *Scene, role: Role, text: []const u8) !void {
        const b = (s.node(role, text) orelse return error.NoSuchNode).bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
        try s.frame();
    }

    fn menuShown(s: *const Scene) bool {
        for (s.f.semantics.nodes.items) |n| if (n.role == .menu) return true;
        return false;
    }
};

test "#699: menu and split buttons take the variant: an outline draws no fill, an edge per part, its text in the text color" {
    for ([_]bool{ false, true }) |split| {
        var s: Scene = .{ .split = split, .opts = .{ .variant = .outline } };
        try s.t.init();
        defer s.t.deinit();
        try s.frame();
        const c = s.f.theme.colors;
        var edges: usize = 0;
        for (s.f.list.commands.items) |cmd| switch (cmd) {
            .rect => |r| try testing.expect(r.bounds.w <= 2), // only a split button's dividing line
            .border => |b| {
                try testing.expectEqual(c.border, b.color);
                edges += 1;
            },
            .glyph => |g| try testing.expectEqual(c.text, g.color),
            else => {},
        };
        try testing.expectEqual(@as(usize, if (split) 2 else 1), edges);
    }
}

test "review of #710: menu and split buttons take the kind: a primary outline's edges and text in the accent" {
    for ([_]bool{ false, true }) |split| {
        var s: Scene = .{ .split = split, .opts = .{ .variant = .outline, .kind = .primary } };
        try s.t.init();
        defer s.t.deinit();
        try s.frame();
        const c = s.f.theme.colors;
        var edges: usize = 0;
        for (s.f.list.commands.items) |cmd| switch (cmd) {
            .border => |b| {
                try testing.expectEqual(c.accent, b.color);
                edges += 1;
            },
            .glyph => |g| try testing.expectEqual(c.accent, g.color),
            else => {},
        };
        try testing.expectEqual(@as(usize, if (split) 2 else 1), edges);
    }
}

test "#679: a menu button is a button with a popup; a click opens its menu, expanded" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    const b = s.node(.button, "Sort").?;
    try testing.expect(b.state.has_popup and !b.state.expanded);
    try s.clickOn(.button, "Sort");
    try s.frame();
    try testing.expect(s.menuShown());
    try testing.expect(s.node(.button, "Sort").?.state.expanded);
    try testing.expect(s.node(.menuitem, "Date") != null);
    // A click on the button again closes it.
    try s.clickOn(.button, "Sort");
    try s.frame();
    try testing.expect(!s.menuShown());
}

test "#679: choosing an item gives it, closes the menu and fires its action; the focus comes back" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    const act: Action = .{ .name = "sort-date", .label = "Date" };
    const with_action = [_]Item{ .{ .label = "Name" }, .{ .action = &act } };
    s.acts = &with_action;
    try s.frame();
    try s.clickOn(.button, "Sort");
    try s.frame();
    try s.clickOn(.menuitem, "Date");
    try testing.expectEqual(Pick{ .item = 1 }, s.pick.?);
    var fired = false;
    for (s.f.fired.items) |n| fired = fired or std.mem.eql(u8, n, "sort-date");
    try testing.expect(fired);
    try s.frame();
    try s.frame();
    try testing.expect(!s.menuShown());
    try testing.expect(s.node(.button, "Sort").?.state.focused);
}

test "#679: Space, Enter and Down on the focused menu button open its menu; Escape closes it" {
    inline for (.{ .space, .enter, .down }) |k| {
        var s: Scene = .{};
        try s.t.init();
        defer s.t.deinit();
        try s.frame();
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        t_ui.key(&s.t.ui, k);
        try s.frame();
        try s.frame();
        try testing.expect(s.menuShown());
        t_ui.key(&s.t.ui, .escape);
        try s.frame();
        try s.frame();
        try testing.expect(!s.menuShown());
        try testing.expect(s.node(.button, "Sort").?.state.focused);
    }
}

test "#679: a split button's main part acts; its arrow opens the menu; two Tab stops" {
    var s: Scene = .{ .split = true };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    const main = s.node(.button, "Save").?;
    const arrow = s.node(.button, "More Options").?;
    try testing.expect(!main.state.has_popup);
    try testing.expect(arrow.state.has_popup and !arrow.state.expanded);
    try testing.expect(main.bounds.x + main.bounds.w <= arrow.bounds.x);
    try s.clickOn(.button, "Save");
    try testing.expect(s.pressed);
    try s.frame();
    try testing.expect(!s.menuShown());
    try s.clickOn(.button, "More Options");
    try testing.expect(!s.pressed);
    try s.frame();
    try testing.expect(s.menuShown());
    try testing.expect(s.node(.button, "More Options").?.state.expanded);
    try s.clickOn(.menuitem, "Name");
    try testing.expectEqual(Pick{ .item = 0 }, s.pick.?);
    // Tab: the main part, then the arrow.
    var t: Scene = .{ .split = true };
    try t.t.init();
    defer t.t.deinit();
    try t.frame();
    t_ui.key(&t.t.ui, .tab);
    try t.frame();
    try testing.expect(t.node(.button, "Save").?.state.focused);
    t_ui.key(&t.t.ui, .tab);
    try t.frame();
    try testing.expect(t.node(.button, "More Options").?.state.focused);
}

test "#679: Alt+Down on a split button's main part opens the menu; Space presses it" {
    var s: Scene = .{ .split = true };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    t_ui.keyWith(&s.t.ui, .down, .{ .alt = true });
    try s.frame();
    try testing.expect(!s.pressed);
    try s.frame();
    try testing.expect(s.menuShown());
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(s.pressed);
}

test "#679: disabled, neither opens nor acts, and neither is a Tab stop" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for (0..3) |_| {
        var f = try t.frame(300, 100, 1);
        try testing.expectEqual(Id.none, f.input.?.focused);
        try testing.expectEqual(null, try menuButton(&f, @src(), at, "Sort", &sort_items, .{ .disabled = true }));
        const r = try splitButton(&f, @src(), .{ .x = 140, .y = 10, .w = 120, .h = 30 }, "Save", &sort_items, .{ .disabled = true });
        try testing.expect(!r.pressed and r.pick == null);
        for (f.semantics.nodes.items) |n| try testing.expect(n.state.disabled);
        try testing.expectEqual(3, f.semantics.nodes.items.len);
        t_ui.click(&t.ui, 20, 20);
        t_ui.key(&t.ui, .tab);
    }
}

test "#679: an icon-only menu button is called by its label" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 100, 1);
    _ = try menuButton(&f, @src(), .{ .x = 10, .y = 10, .w = 48, .h = 30 }, "", &sort_items, .{ .icon = lucide.menu, .label = "Main Menu" });
    try testing.expectEqualStrings("Main Menu", f.semantics.nodes.items[0].label);
}

test "golden: a menu button and a split button, dark, light and high contrast" {
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "menu_button_dark", "menu_button_light", "menu_button_high_contrast" }, 0..) |name, k| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = themes[k];
        for (0..2) |frame| {
            if (frame == 1) t_ui.key(&t.ui, .tab); // the menu button focused
            var f = try t.frame(300, 50, 1);
            _ = try menuButton(&f, @src(), .{ .x = 8, .y = 10, .w = 100, .h = 30 }, "Sort", &sort_items, .{ .icon = lucide.arrow_down_up });
            _ = try splitButton(&f, @src(), .{ .x = 120, .y = 10, .w = 100, .h = 30 }, "Save", &sort_items, .{});
            _ = try menuButton(&f, @src(), .{ .x = 232, .y = 10, .w = 48, .h = 30 }, "", &sort_items, .{ .icon = lucide.menu, .label = "Main Menu" });
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "review of #954: a menu button moved by its style opens its menu under where it's drawn, a split button's too" {
    for ([_]bool{ false, true }) |split| {
        var s: Scene = .{ .split = split, .opts = .{ .style = .{ .transform = .{ .translate = .{ 100, 100 } } } } };
        try s.t.init();
        defer s.t.deinit();
        try s.frame();
        const b = s.node(.button, if (split) "More Options" else "Sort").?.bounds;
        try testing.expect(b.y >= 110); // drawn where it's moved
        try s.clickOn(.button, if (split) "More Options" else "Sort");
        try s.frame();
        var m: ?Node = null;
        for (s.f.semantics.nodes.items) |n| if (n.role == .menu) {
            m = n;
        };
        try testing.expect(m.?.bounds.y >= 140);
    }
}

test "review of #953: a split button's parts take their own states: the arrow hovered, the main part not" {
    const base: @import("../render/color.zig").Color = .hex(0x313244);
    const hovered: @import("../render/color.zig").Color = .hex(0x45475a);
    var s: Scene = .{ .split = true, .opts = .{ .style = .{ .background = .{ .solid = base }, .states = .{ .hover = .{ .background = .{ .solid = hovered } } } } } };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 116, .y = 25 } });
    try s.frame();
    const end = s.node(.button, "More Options").?.bounds;
    const main = s.node(.button, "Save").?.bounds;
    var main_fill: ?@import("../render/color.zig").Color = null;
    var end_fill: ?@import("../render/color.zig").Color = null;
    for (s.f.list.commands.items) |cmd| if (cmd == .rect) {
        if (std.meta.eql(cmd.rect.bounds, main)) main_fill = cmd.rect.color;
        if (std.meta.eql(cmd.rect.bounds, end)) end_fill = cmd.rect.color;
    };
    try testing.expectEqual(hovered, end_fill.?);
    try testing.expectEqual(base, main_fill.?);
}
