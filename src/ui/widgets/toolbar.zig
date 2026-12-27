// SPDX-License-Identifier: MIT

//! Toolbar: a row of actions (`zui.Action`) as buttons, with separators
//! and spacers, and the ones that don't fit in a "more" menu.
//!
//!     const acts = [_]zui.Action{
//!         .{ .name = "open", .label = "Open", .shortcut = .ctrl(.o) },
//!         .{ .name = "wrap", .label = "Wrap", .checked = app.wrap },
//!     };
//!     try zui.widgets.toolbar(f, @src(), r, &.{ .{ .action = &acts[0] }, .separator, .{ .action = &acts[1] } }, .{ .label = "Editor" });
//!     for (try zui.action.dispatch(f, &acts)) |i| app.run(acts[i].name);
//!
//! Each button takes everything from its action: the label, enabled
//! (a disabled one is muted and takes nothing), checked (a checkable
//! action is a toggle button, drawn in the accent while on) and what
//! runs: a click, or Space or Enter while focused, fires the action's
//! name (`Frame.fire`) for `action.dispatch`. The app flips a toggle's
//! state when it runs it.
//!
//! The toolbar is one Tab stop (a focus group, `.role = .toolbar`,
//! horizontal): Left and Right move focus without running anything,
//! Home and End to the ends.
//!
//! A `style` (#952) gives it a box behind its buttons, a glass one with
//! a `backdrop` (#956); in high contrast that box is the surface.
//!
//! What fits: items are laid out in order, each a button as wide as its
//! label, a separator a line, a spacer nothing (it takes what is left
//! over, pushing what follows right). Once the next item and the "more"
//! button would pass the width, that item and the rest go into the more
//! button's menu (`menu.popupMenu`) as `menu.Item.action`s, separators
//! kept between them; separators at the cut are dropped. Screen readers
//! find the hidden actions in that menu: the toolbar node holds only
//! the items shown, and the more button (`has_popup`).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/toolbar/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/menu-button/
// ponytail: text only: a button shows its action's label, or its icon's
// name when the label is empty (`Action.icon` is a name, with no lookup
// to a `zui.icons.Icon` yet); a lookup table the app passes when asked.
// ponytail: one row, left to right in a right-to-left frame too; a
// vertical toolbar and a mirrored row when an app needs them.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Action = @import("../core/action.zig").Action;
const measure = @import("../text/measure.zig");
const Interaction = @import("../core/input.zig").Interaction;
const common = @import("common.zig");
const menu = @import("menu.zig");
const segmented = @import("segmented.zig");

/// One entry of a toolbar.
pub const Item = union(enum) {
    /// A button running this action. Borrowed for the frame.
    action: *const Action,
    /// A line between groups of buttons.
    separator,
    /// Room that grows: what follows goes to the right end.
    spacer,
};

/// How a toolbar is built.
pub const Options = struct {
    /// Tells apart toolbars built by the same call (in a loop).
    key: u64 = 0,
    /// What it is for ("Formatting"), for the semantic tree.
    label: []const u8 = "",
    /// Overrides for the theme's tokens, for it and its buttons; its
    /// look (#952) a box behind the row: `background`, `border`,
    /// `shadows`, and `backdrop` (#956: what's beneath frosted through
    /// a translucent `background`; without one, the surface). None by
    /// default: the row alone.
    style: Ui.Style = .{},
};

/// A toolbar of `items` across `rect` (pixels), each as high as `rect`.
/// What runs is fired into the frame: hear it from `action.dispatch`.
pub fn toolbar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, items: []const Item, opts: Options) !void {
    const gid = f.id(src, opts.key);
    // Its style: its tokens for its buttons, its look a box behind them.
    const sty = try common.beginStyled(f, gid, rect, opts.style, .{}, .{ .text = &.{.text}, .beneath = .surface });
    defer sty.end();
    if (!opts.style.isEmpty()) {
        var box = sty.look;
        box.backdrop = common.backdropOf(f, opts.style);
        // In high contrast its paint is dropped: the surface, opaque; so
        // too a backdrop with no paint to read text on (it shows through
        // a translucent `background` only, as a panel's).
        const boxed = opts.style.background != null or opts.style.backdrop != null;
        try common.paintBox(f, rect, .all(f.theme.radii.md * f.scale), box, if (boxed) f.theme.colors.surface else null);
    }
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const gap = @round(f.theme.spacing.xs * s);
    const more_w = rect.h;
    const widths = try f.arena.alloc(f32, items.len);
    var total: f32 = 0;
    // Up to the last action: separators and spacers after it need no
    // room of their own.
    var needed: f32 = 0;
    var last: usize = 0;
    for (items, widths, 0..) |it, *w, k| {
        w.* = switch (it) {
            .action => |a| @ceil(measure.width(f.faces, textOf(a), f.theme.text_sizes.body * s)) + 2 * pad,
            .separator => pad,
            .spacer => 0,
        };
        total += w.* + if (k > 0) gap else 0;
        if (it == .action) {
            needed = total;
            last = k + 1;
        }
    }
    // What shows: all, or the items that fit beside the more button,
    // the separators and spacers at the cut left out.
    var shown = items.len;
    if (total > rect.w and needed <= rect.w) shown = last;
    if (needed > rect.w) {
        shown = 0;
        var x: f32 = 0;
        for (widths, 0..) |w, k| {
            const next = x + (if (k > 0) gap else 0) + w;
            if (next + gap + more_w > rect.w) break;
            x = next;
            shown = k + 1;
        }
        while (shown > 0 and items[shown - 1] != .action) shown -= 1;
    }
    // The rest, as menu items: separators only between items.
    var rest: std.ArrayList(menu.Item) = .empty;
    for (items[shown..]) |it| switch (it) {
        .action => |a| try rest.append(f.arena, .{ .action = a }),
        .separator => if (rest.items.len > 0 and !rest.items[rest.items.len - 1].separator) {
            try rest.append(f.arena, .{ .separator = true });
        },
        .spacer => {},
    };
    if (rest.items.len > 0 and rest.items[rest.items.len - 1].separator) _ = rest.pop();
    const more = rest.items.len > 0;
    // Spacers share what is left over.
    var used: f32 = if (more) gap + more_w else 0;
    var spacers: f32 = 0;
    for (items[0..shown], widths[0..shown], 0..) |it, w, k| {
        used += w + if (k > 0) gap else 0;
        if (it == .spacer) spacers += 1;
    }
    const extra = if (spacers > 0) @max(0, rect.w - used) / spacers else 0;

    try f.beginFocusGroup(gid, .{ .role = .toolbar, .label = opts.label, .orientation = .horizontal });
    var x = rect.x;
    for (items[0..shown], widths[0..shown], 0..) |it, w0, k| {
        if (k > 0) x += gap;
        const w = if (it == .spacer) w0 + extra else w0;
        const slot: Rect = .{ .x = @round(x), .y = rect.y, .w = @round(x + w) - @round(x), .h = rect.h };
        x += w;
        switch (it) {
            .action => |a| try actionButton(f, Id.of(gid, @src(), k), slot, a),
            .separator => try separator(f, slot),
            .spacer => {},
        }
    }
    const more_id = Id.of(gid, @src(), 0);
    const more_slot: Rect = .{ .x = rect.x + rect.w - more_w, .y = rect.y, .w = more_w, .h = rect.h };
    var st: *MoreState = undefined;
    if (more) {
        st = try f.state(MoreState, more_id);
        const i = try f.interact(more_id, more_slot, .{ .click = true, .focus = true });
        // A click toggles it (the open menu leaves its anchor's clicks
        // alone); Space, Enter or Down open it.
        if (common.activated(f, more_id, i) or common.keyPressed(f, more_id, i, &.{.down}, false)) st.open = !st.open or !i.clicked;
        try f.describe(.{ .id = more_id, .role = .button, .label = "More", .bounds = more_slot, .expanded = st.open, .has_popup = true });
        try segmented.face(f, more_id, more_slot, "\u{2026}", false, i, false, false);
    }
    f.endFocusGroup();
    // After the group: the menu's nodes aren't the toolbar's.
    if (more) _ = try menu.popupMenu(f, more_id, more_slot, &st.open, rest.items, .{ .label = "More" });
}

const MoreState = struct { open: bool = false };

/// What an action's button shows: its label, else its icon's name.
fn textOf(a: *const Action) []const u8 {
    return if (a.label.len > 0) a.label else a.icon;
}

/// Action `a` as a button in `slot`: a toggle button when it is
/// checkable, muted and inert when disabled.
fn actionButton(f: *Ui.Frame, id: Id, slot: Rect, a: *const Action) !void {
    const disabled = !a.enabled;
    // A disabled one saying why (its tooltip) keeps a focus-only stop,
    // so the keyboard reaches its reason too (review of #1037); it
    // still runs nothing.
    const told = disabled and a.tooltip.len > 0;
    const i: Interaction = if (!disabled) try f.interact(id, slot, .{ .click = true, .focus = true }) else if (told) try f.interact(id, slot, .{ .focus = true }) else .{};
    if (!disabled and common.activated(f, id, i)) try f.fire(a.name);
    const shortcut = if (a.shortcut) |sc| try std.fmt.allocPrint(f.arena, "{f}", .{sc}) else "";
    const at = f.semantics.nodes.items.len;
    try f.describe(.{
        .id = if (disabled and !told) .none else id,
        .role = if (a.checked != null) .toggle_button else .button,
        .label = textOf(a),
        .bounds = slot,
        .disabled = disabled,
        .pressed = a.checked orelse false,
        .shortcut = shortcut,
    });
    if (a.tooltip.len > 0 and f.semantics.nodes.items.len > at) f.semantics.nodes.items[at].description = try f.arena.dupe(u8, a.tooltip);
    try segmented.face(f, id, slot, textOf(a), a.checked orelse false, i, disabled, false);
    // #1037: shown on hover (a disabled one's too: why) and keyboard focus.
    if (a.tooltip.len > 0) try @import("tooltip.zig").tooltip(f, @src(), slot, a.tooltip, .{ .key = @backingInt(id), .widget = if (disabled and !told) .none else id });
}

/// A vertical line down the middle of `slot`, a quarter in from each end.
fn separator(f: *Ui.Frame, slot: Rect) !void {
    const x = @round(slot.x + slot.w / 2) + 0.5;
    const d = @round(slot.h / 4);
    try f.draw(.{ .line = .{ .from = .{ .x = x, .y = slot.y + d }, .to = .{ .x = x, .y = slot.y + slot.h - d }, .width = @max(1, @round(f.scale)), .color = f.theme.colors.border } });
    try f.describe(.{ .role = .separator, .bounds = slot });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const action = @import("../core/action.zig");
const Node = @import("../core/semantics.zig").Node;

var acts = [_]Action{
    .{ .name = "new", .label = "New", .shortcut = .ctrl(.n) },
    .{ .name = "open", .label = "Open" },
    .{ .name = "save", .label = "Save", .enabled = false },
    .{ .name = "bold", .label = "Bold", .checked = true },
    .{ .name = "italic", .label = "Italic", .checked = false },
    .{ .name = "find", .label = "", .icon = "search" },
};

const row = [_]Item{
    .{ .action = &acts[0] },
    .{ .action = &acts[1] },
    .{ .action = &acts[2] },
    .separator,
    .{ .action = &acts[3] },
    .{ .action = &acts[4] },
    .spacer,
    .{ .action = &acts[5] },
};

const bar_h: f32 = 30;

/// The toolbar `w` pixels wide at (10, 10), then `dispatch`: what ran.
/// The frame is ended.
fn build(t: *t_ui.TestUi, w: f32, items: []const Item) !struct { Ui.Frame, []const usize } {
    var f = try t.frame(500, 300, 1);
    try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = w, .h = bar_h }, items, .{ .label = "Main" });
    const ran = try action.dispatch(&f, &acts);
    try f.end(); // the menu's layer into routing
    return .{ f, ran };
}

test "#1037: an action's tooltip describes its button, a disabled one's too (why it's disabled)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const tipped = [_]action.Action{
        .{ .name = "build", .label = "Build", .tooltip = "Build the project" },
        .{ .name = "run", .label = "Run", .enabled = false, .tooltip = "Open a project first" },
    };
    const items = [_]Item{ .{ .action = &tipped[0] }, .{ .action = &tipped[1] } };
    var f = try t.frame(500, 300, 1);
    try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = 400, .h = bar_h }, &items, .{ .label = "Main" });
    try f.end();
    try testing.expectEqualStrings("Build the project", nodeNamed(&f, "Build").?.description);
    const run = nodeNamed(&f, "Run").?;
    try testing.expect(run.state.disabled);
    try testing.expectEqualStrings("Open a project first", run.description);
}

test "review of #1037: a disabled action with a tooltip is reached by the keyboard and shows it, still not running" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const tipped = [_]action.Action{
        .{ .name = "build", .label = "Build" },
        .{ .name = "run", .label = "Run", .enabled = false, .tooltip = "Open a project first" },
    };
    const items = [_]Item{ .{ .action = &tipped[0] }, .{ .action = &tipped[1] } };
    var f: Ui.Frame = undefined;
    var ran: []const usize = &.{};
    const steps = [_]?@import("../platform/key.zig").Key{ null, .tab, .right, .enter, null };
    for (steps) |k| {
        if (k) |key| t_ui.key(&t.ui, key);
        if (k == null) t.ui.clock_ms += 2000; // the tooltip's delay
        f = try t.frame(500, 300, 1);
        try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = 400, .h = bar_h }, &items, .{ .label = "Main" });
        ran = try action.dispatch(&f, &tipped);
        try testing.expectEqual(0, ran.len); // Enter on it runs nothing
        try f.end();
    }
    const run = nodeNamed(&f, "Run").?;
    try testing.expect(run.state.focused and run.state.disabled);
    var shown = false;
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip and std.mem.eql(u8, n.label, "Open a project first")) {
        shown = true;
    };
    try testing.expect(shown);
}

/// The toolbar's node and its children, in order.
fn kids(f: *const Ui.Frame) !struct { usize, []const Node } {
    const n = f.semantics.nodes.items;
    const at = for (n, 0..) |node, k| {
        if (node.role == .toolbar) break k;
    } else return error.NoToolbar;
    var end = at + 1;
    while (end < n.len and n[end].parent != null and n[end].parent.? >= at) end += 1;
    return .{ at, n[at + 1 .. end] };
}

fn nodeNamed(f: *const Ui.Frame, name: []const u8) ?Node {
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
    return null;
}

/// The width at which the toolbar holds exactly `items[0..n]` and the
/// more button, measured off a frame.
fn widthFor(t: *t_ui.TestUi, items: []const Item) !f32 {
    // Grow until the more button goes: then all fit.
    var w: f32 = 40;
    while (w < 1000) : (w += 1) {
        const f, _ = try build(t, w, items);
        if (nodeNamed(&f, "More") == null) return w;
    }
    return error.NeverFits;
}

test "#424: wide, every item shows in order, no more button; the toolbar holds them" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const f, _ = try build(&t, 480, &row);
    const at, const k = try kids(&f);
    try testing.expectEqualStrings("Main", f.semantics.nodes.items[at].label);
    // Five buttons, a separator, the icon-named one; the spacer has no node.
    try testing.expectEqual(7, k.len);
    try testing.expectEqualStrings("New", k[0].label);
    try testing.expectEqual(.button, k[0].role);
    try testing.expectEqualStrings("Ctrl+N", k[0].shortcut);
    try testing.expect(k[2].state.disabled); // Save
    try testing.expectEqual(.separator, k[3].role);
    try testing.expectEqual(.toggle_button, k[4].role);
    try testing.expect(k[4].state.pressed); // Bold, checked
    try testing.expect(!k[5].state.pressed);
    try testing.expectEqualStrings("search", k[6].label); // the icon's name
    try testing.expect(nodeNamed(&f, "More") == null);
    // Left to right, the spacer pushing the last to the right end.
    for (k[1..], k[0 .. k.len - 1]) |b, a| try testing.expect(b.bounds.x >= a.bounds.x + a.bounds.w);
    try testing.expectEqual(10 + 480, k[6].bounds.x + k[6].bounds.w);
}

test "#424: narrow, the rest goes into the more menu; the toolbar holds only what shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const all = try widthFor(&t, &row);
    // One pixel short: the last goes, and the more button comes.
    var f, _ = try build(&t, all - 1, &row);
    _, var k = try kids(&f);
    const more = k[k.len - 1];
    try testing.expectEqualStrings("More", more.label);
    try testing.expect(more.state.has_popup and !more.state.expanded);
    try testing.expectEqual(10 + all - 1, more.bounds.x + more.bounds.w);
    for (k[0 .. k.len - 1]) |n| try testing.expect(n.bounds.x + n.bounds.w <= more.bounds.x);
    try testing.expect(nodeNamed(&f, "search") == null);
    // Narrower: room for New, Open, Save, the separator and More, so
    // the cut is right after the separator: it goes from both.
    f, _ = try build(&t, 480, &row);
    _, k = try kids(&f);
    const gap = k[1].bounds.x - (k[0].bounds.x + k[0].bounds.w);
    const cut = k[3].bounds.x + k[3].bounds.w - 10 + gap + bar_h;
    f, _ = try build(&t, cut, &row);
    _, k = try kids(&f);
    for (k) |n| try testing.expect(n.role != .separator);
    try testing.expect(nodeNamed(&f, "Bold") == null);
    // Click More: a menu of what didn't fit, the separator not first.
    const m = k[k.len - 1].bounds;
    t_ui.click(&t.ui, m.x + 2, m.y + 2);
    f, _ = try build(&t, cut, &row);
    _, k = try kids(&f);
    try testing.expect(k[k.len - 1].state.expanded);
    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(testing.allocator);
    var seps: usize = 0;
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .menuitem => try items.append(testing.allocator, n.label),
        .separator => seps += 1,
        else => {},
    };
    try testing.expectEqual(3, items.items.len); // Bold, Italic, search
    try testing.expectEqualStrings("search", items.items[items.items.len - 1]);
    const bold = nodeNamed(&f, "Bold").?;
    try testing.expectEqual(.menuitem, bold.role);
    try testing.expect(bold.state.checked and bold.state.checkable);
    try testing.expectEqual(0, seps); // only the one at the cut, dropped
    // Choosing one runs its action.
    t_ui.click(&t.ui, bold.bounds.x + 4, bold.bounds.y + 4);
    _, const ran = try build(&t, cut, &row);
    try testing.expectEqual(1, ran.len);
    try testing.expectEqualStrings("bold", acts[ran[0]].name);
}

test "#424: a separator inside the overflow stays between its items" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // Only New and More fit: New, a gap, More (as wide as high).
    var f, _ = try build(&t, 480, &row);
    _, var k = try kids(&f);
    const w = k[1].bounds.x - 10 + bar_h;
    f, _ = try build(&t, w, &row);
    _, k = try kids(&f);
    try testing.expectEqual(2, k.len);
    t_ui.click(&t.ui, k[1].bounds.x + 2, k[1].bounds.y + 2);
    f, _ = try build(&t, w, &row);
    var roles: std.ArrayList(@import("../core/semantics.zig").Role) = .empty;
    defer roles.deinit(testing.allocator);
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem or n.role == .separator) try roles.append(testing.allocator, n.role);
    try testing.expectEqualSlices(@import("../core/semantics.zig").Role, &.{ .menuitem, .menuitem, .separator, .menuitem, .menuitem, .menuitem }, roles.items);
    // Save is disabled in the menu too.
    try testing.expect(nodeNamed(&f, "Save").?.state.disabled);
}

test "#424: a click runs its action, a disabled one nothing; nothing runs twice" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f, var ran = try build(&t, 480, &row);
    _, const k = try kids(&f);
    var at: [7]Rect = undefined; // the nodes go with the next frame
    for (k, &at) |n, *r| r.* = n.bounds;
    for ([_]usize{ 1, 2, 4 }) |i| {
        t_ui.click(&t.ui, at[i].x + 2, at[i].y + 2);
        f, ran = try build(&t, 480, &row);
        if (i == 2) {
            try testing.expectEqual(0, ran.len);
        } else {
            try testing.expectEqual(1, ran.len);
            try testing.expectEqualStrings(if (i == 1) "open" else "bold", acts[ran[0]].name);
        }
    }
    f, ran = try build(&t, 480, &row);
    try testing.expectEqual(0, ran.len);
}

test "#424: one Tab stop; arrows move focus without running, Enter runs, and opens More" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try build(&t, 150, &row);
    t_ui.key(&t.ui, .tab);
    var f, var ran = try build(&t, 150, &row);
    try testing.expect(nodeNamed(&f, "New").?.state.focused);
    t_ui.key(&t.ui, .right);
    f, ran = try build(&t, 150, &row);
    try testing.expect(nodeNamed(&f, "Open").?.state.focused);
    try testing.expectEqual(0, ran.len);
    t_ui.key(&t.ui, .enter);
    f, ran = try build(&t, 150, &row);
    try testing.expectEqualStrings("open", acts[ran[0]].name);
    // Save is disabled: passed over. End goes to More.
    t_ui.key(&t.ui, .end);
    f, ran = try build(&t, 150, &row);
    try testing.expect(nodeNamed(&f, "More").?.state.focused);
    t_ui.key(&t.ui, .enter);
    f, ran = try build(&t, 150, &row);
    try testing.expect(nodeNamed(&f, "More").?.state.expanded);
    // The menu has the keyboard: Enter on its first item runs it.
    t_ui.key(&t.ui, .enter);
    f, ran = try build(&t, 150, &row);
    try testing.expectEqual(1, ran.len);
    // Closed (as `Ui.run` shows it: a frame that took input is built
    // again), and focus back on More.
    f, ran = try build(&t, 150, &row);
    try testing.expect(!nodeNamed(&f, "More").?.state.expanded);
    try testing.expect(nodeNamed(&f, "More").?.state.focused);
    try testing.expectEqual(0, ran.len);
}

test "#424: everything fits at exactly its width; nothing to show is no toolbar buttons" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const all = try widthFor(&t, &row);
    var f, _ = try build(&t, all, &row);
    _, var k = try kids(&f);
    try testing.expectEqual(7, k.len);
    // A trailing separator that doesn't fit needs no More button.
    const tail = [_]Item{ .{ .action = &acts[0] }, .separator };
    f, _ = try build(&t, 45, &tail);
    _, k = try kids(&f);
    try testing.expectEqual(1, k.len);
    f, _ = try build(&t, 200, &.{});
    _, k = try kids(&f);
    try testing.expectEqual(0, k.len);
    // Too narrow for even More: it still shows, holding everything.
    f, _ = try build(&t, 10, &row);
    _, k = try kids(&f);
    try testing.expectEqual(1, k.len);
    try testing.expectEqualStrings("More", k[0].label);
}

test "golden: a toolbar, wide and narrow with its overflow menu open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    {
        var f = try t.frame(420, 50, 1);
        try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = 400, .h = bar_h }, &row, .{ .label = "Main" });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, "toolbar_wide");
    }
    // Clicked open, then a frame as it stays.
    for (0..3) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 10 + 160 - 5, 20); // More
        if (frame == 2) t.ui.clock_ms += 1000; // the menu faded in, More's hover too (#413)
        var f = try t.frame(220, 200, 1);
        try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = 160, .h = bar_h }, &row, .{ .label = "Main" });
        if (frame < 2) {
            try f.end();
            continue;
        }
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, "toolbar_narrow");
    }
}

test "#424: out of memory anywhere in three frames with the menu open comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..3) |k| {
                if (k == 1) t_ui.click(&ui, 10 + 150 - 5, 20);
                var f = try ui.begin(300, 200, 1);
                try toolbar(&f, @src(), .{ .x = 10, .y = 10, .w = 150, .h = bar_h }, &row, .{});
                _ = try action.dispatch(&f, &acts);
                try f.end();
            }
        }
    }.run, .{});
}

test "#499: an action with a separator after it, as wide as the action, shows the action, no More" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const one = [_]Item{.{ .action = &acts[0] }};
    const tail = [_]Item{ .{ .action = &acts[0] }, .separator };
    var f, _ = try build(&t, 200, &one);
    _, var k = try kids(&f);
    const w = k[0].bounds.w;
    f, _ = try build(&t, w, &tail);
    _, k = try kids(&f);
    try testing.expectEqual(1, k.len);
    try testing.expectEqualStrings("New", k[0].label);
}
