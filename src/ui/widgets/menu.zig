// SPDX-License-Identifier: MIT

//! Menus: a list of items in a popup (popup.zig), chosen by click or
//! keys; an item with `items` opens a submenu beside it (hovered, or
//! Right/Enter; Left or Escape closes it). Three ways to open one: `contextMenu` (a right click in an
//! area), `dropdown` (a control showing one choice of several) and
//! `menuBar` (a row of titles, each opening its menu). Keyboard behavior
//! follows the WAI-ARIA menu and listbox patterns:
//! https://www.w3.org/WAI/ARIA/apg/patterns/menubar/
//! https://www.w3.org/WAI/ARIA/apg/patterns/combobox/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Id = @import("../core/id.zig").Id;
const Key = @import("../platform/key.zig").Key;
const measure = @import("../text/measure.zig");
const common = @import("common.zig");
const label = @import("label.zig");
const popup = @import("popup.zig");
const Action = @import("../core/action.zig").Action;
const Scroll = @import("../core/scroll.zig").Scroll;

/// One entry of a menu.
pub const Item = struct {
    label: []const u8 = "",
    /// The keys that do the same, shown at the right ("Ctrl+S").
    shortcut: []const u8 = "",
    /// Shown, but not chosen by click or keys.
    disabled: bool = false,
    /// A check mark beside it when true; null for an item that is never
    /// checked.
    checked: ?bool = null,
    /// A line between groups of items instead of an item.
    separator: bool = false,
    /// A submenu: the item shows a chevron and opens these beside it,
    /// instead of being chosen itself.
    // ponytail: one level: a submenu's items don't open submenus of their
    // own (their `items` are ignored). A path in `Pick` would lift it.
    items: []const Item = &.{},
    /// The action this item runs (fired when chosen, `Frame.fire`): its
    /// label, shortcut text, enabled and checked state stand for this
    /// item's own. Borrowed for the frame.
    action: ?*const Action = null,
    /// #1037: a line saying more, or why it's disabled: its node's
    /// description (an action's `tooltip` stands for it).
    // ponytail: read, not drawn: menu items show no tooltip (GTK's draw
    // none either); a drawn one beside the highlighted item if asked.
    tooltip: []const u8 = "",
};

/// What was chosen in a context menu: the item, and the one in its
/// submenu when it has one.
pub const Pick = struct {
    item: usize,
    /// The index in `items[item].items`; null for an item without.
    sub: ?usize = null,
};

/// One menu of a menu bar: its title and items.
pub const Menu = struct {
    label: []const u8,
    items: []const Item,
};

/// What was chosen in a menu bar: the menu, its item, and the one in
/// the item's submenu when it has one.
pub const Choice = struct { menu: usize, item: usize, sub: ?usize = null };

/// Options every menu opener takes.
pub const Options = struct {
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// What it is called in the semantic tree (the menu's name).
    label: []const u8 = "",
    /// The keyboard's ways in: F10, Alt alone and Alt+letter (a title's
    /// `&` mnemonic) for a menu bar; the Menu key and Shift+F10 for a
    /// context menu. Off when the app binds those keys itself.
    keys: bool = true,
    /// F10 opens the menu bar (when `keys`). Off when the app binds F10
    /// itself (a debugger's Step Over): Alt alone and Alt+letter still
    /// reach the bar. A context menu's Shift+F10 is `keys`'s alone.
    f10: bool = true,
    /// A menu bar (#1043) not drawn and taking no room until F10, Alt
    /// alone or Alt+letter shows it over what's below (a popup layer at
    /// its rect), hiding again once the keyboard leaves it.
    hidden: bool = false,
};

const MenuState = struct {
    /// Open last frame.
    was_open: bool = false,
    highlight: ?usize = null,
    /// Who had the keyboard before it opened: given back when it closes.
    focus_before: Id = .none,
    /// The item whose submenu is open, and its open flag (`menuPopup`'s
    /// `open` for the submenu: false once it closes itself).
    sub: ?usize = null,
    sub_open: bool = false,
    /// The submenu's item highlighted when it opens (by keys: its first).
    sub_start: ?usize = null,
};

const Result = struct {
    chosen: ?usize = null,
    /// The item chosen in `chosen`'s submenu.
    sub: ?usize = null,
    /// Left (-1) or Right (+1) pressed in it: a menu bar moves to the
    /// menu beside; Left in a submenu closes it.
    move: i2 = 0,
};

/// Opening a menu, for `menuPopup`.
const Open = struct {
    anchor: Rect,
    /// Its least width (a dropdown's).
    min_w: f32 = 0,
    label: []const u8,
    /// The item highlighted when it opens.
    start: ?usize = null,
    /// Where the focus goes when it closes, instead of where it was.
    focus_back: ?Id = null,
    /// Which side of the anchor: a submenu goes right of its item.
    side: popup.Side = .below,
    /// A submenu: its items open no submenus, it takes the keyboard only
    /// when opened by keys (`openSub`), and its menu (`focus_back`)
    /// having the keyboard keeps it open.
    nested: bool = false,
    /// What it is to the system (#936): only the menu off a bar or a
    /// button drops down; a submenu is a menu (GTK 3's types).
    kind: popup.Kind = .menu,
};

/// The menu `id` while `open`: a popup with `items`, highlighted by the
/// pointer or Up/Down/Home/End, chosen by a click or Enter/Space (which
/// closes it). It takes the keyboard while open and gives it back after.
/// Taller than the room `popup.place` leaves it, it scrolls, as GTK 4's
/// GtkPopoverMenu does (its items in a scrolled window): the wheel, an
/// overlay scrollbar, and the highlight kept in view as it opens and as
/// keys move it.
fn menuPopup(f: *Ui.Frame, id: Id, open: *bool, items_in: []const Item, o: Open) !Result {
    const items = try resolve(f.arena, items_in);
    const st = try f.state(MenuState, id);
    // The focus went elsewhere (a click on another control, Tab): it
    // closes, and the focus stays where it went. Its submenu having it
    // is still its own.
    const focused = f.input.?.focused;
    const in_sub = if (st.sub) |k| focused == subId(id, k) else false;
    const in_parent = o.nested and focused == o.focus_back;
    if (open.* and st.was_open and focused != id and focused != .none and !in_sub and !in_parent) open.* = false;
    if (!open.*) {
        if (st.was_open) try close(f, id, st, o);
        return .{};
    }
    // Opening, or keys moving the highlight: it is scrolled into view.
    var reveal = !st.was_open;
    if (!st.was_open) {
        st.* = .{ .was_open = true, .highlight = o.start, .focus_before = f.input.?.focused };
        if (!o.nested) f.focus(id);
    }
    const subs = !o.nested;
    var res: Result = .{};
    // The item highlighted when Enter came: keys after it move on.
    var enter = false;
    var enter_at: ?usize = null;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, f.interaction(id))) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        switch (e.key.sym) {
            .down, .up, .home, .end => |k| {
                st.highlight = switch (k) {
                    .down => step(items, st.highlight, 1),
                    .up => step(items, st.highlight, -1),
                    .home => step(items, null, 1),
                    else => step(items, null, -1),
                };
                reveal = true;
            },
            .enter, .space => if (!e.key.repeat) {
                if (subOf(subs, items, st.highlight)) |k| {
                    try openSub(f, id, st, k, step(items[k].items, null, 1), true);
                } else if (!enter) {
                    enter = true;
                    enter_at = st.highlight;
                }
            },
            .left => res.move = -1,
            .right => if (subOf(subs, items, st.highlight)) |k| {
                try openSub(f, id, st, k, step(items[k].items, null, 1), true);
            } else {
                res.move = 1;
            },
            else => {},
        }
    };
    // Keys moved off the item whose submenu is open: it closes.
    if (st.sub) |k| if (st.highlight != k) try closeSub(f, id, st);

    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s); // beginPopup's
    const row_h = common.controlHeight(f);
    const sep_h = @round(f.theme.spacing.md * s);
    var h = 2 * pad;
    for (items) |it| h += if (it.separator) sep_h else row_h;
    const w = @max(o.min_w, width(f, items) + 2 * pad);
    const value = if (st.highlight) |k| try std.fmt.allocPrint(f.arena, "{d}", .{k}) else "";
    try f.pushId(id);
    const pop = try popup.beginPopup(f, @src(), open, o.anchor, w, h, .{ .side = o.side, .role = .menu, .label = o.label, .value = value, .kind = o.kind }) orelse {
        f.popId();
        try close(f, id, st, o);
        return .{};
    };
    const in = pop.rect;
    // Taller than the room it got: its items scroll in `in`.
    const scroll_id = Id.of(id, @src(), 0);
    const sc = try f.state(Scroll, scroll_id);
    const bounds: Scroll.Bounds = .{ .hit = in, .view = in, .content_w = in.w, .content_h = h - 2 * pad, .step = 3 * row_h, .bar = @round(10 * s) };
    const scrolls = bounds.content_h > in.h;
    if (!scrolls or !st.was_open) sc.* = .{};
    if (scrolls) {
        try sc.update(f, scroll_id, bounds);
        if (reveal) if (st.highlight) |k| if (k < items.len) {
            var top: f64 = 0;
            for (items[0..k]) |it| top += if (it.separator) sep_h else row_h;
            if (top < sc.y) sc.y = top;
            if (top + row_h > sc.y + in.h) sc.y = top + row_h - in.h;
        };
    }
    // The menu itself takes the keyboard (its items don't).
    _ = try f.interact(id, .{ .x = in.x - pad, .y = in.y - pad, .w = in.w + 2 * pad, .h = in.h + 2 * pad }, .{ .focus = true });
    const moved = if (f.pointer) |p| if (f.pointer_before) |q| p.x != q.x or p.y != q.y else true else false;
    const checks = for (items) |it| {
        if (it.checked != null) break true;
    } else false;
    const c = f.theme.colors;
    const gap = @round(f.theme.spacing.md * s);
    const check_w = if (checks) row_h else gap;
    // Pointing at an item highlights it and opens its submenu, or closes
    // the one open, before any is built: no stale submenu this frame.
    if (moved) for (items, 0..) |it, k| {
        if (it.separator or it.disabled or !f.interaction(itemId(f, k)).hovered) continue;
        st.highlight = k;
        if (subs and it.items.len > 0) {
            try openSub(f, id, st, k, null, false);
        } else try closeSub(f, id, st);
    };
    if (scrolls) try sc.begin(f, in);
    var y = in.y - @as(f32, @floatCast(sc.y));
    for (items, 0..) |it, k| {
        if (it.separator) {
            const ly = @round(y + sep_h / 2) + 0.5;
            try f.draw(.{ .line = .{ .from = .{ .x = in.x, .y = ly }, .to = .{ .x = in.x + in.w, .y = ly }, .width = @max(1, @round(s)), .color = c.border } });
            try f.describe(.{ .role = .separator, .bounds = .{ .x = in.x, .y = y, .w = in.w, .h = sep_h } });
            y += sep_h;
            continue;
        }
        const row: Rect = .{ .x = in.x, .y = y, .w = in.w, .h = row_h };
        y += row_h;
        const item_id = itemId(f, k);
        // Rows scrolled out take nothing; one half out, presses on its
        // part in view.
        const top = @max(row.y, in.y);
        const bottom = @min(row.y + row.h, in.y + in.h);
        const i = if (!scrolls) try f.interact(item_id, row, .{ .click = !it.disabled }) else if (bottom > top) try f.interact(item_id, .{ .x = row.x, .y = top, .w = row.w, .h = bottom - top }, .{ .click = !it.disabled }) else @import("../core/input.zig").Interaction{};
        const has_sub = subs and it.items.len > 0;
        const sub_shown = st.sub == k and st.sub_open;
        const at = f.semantics.nodes.items.len;
        try f.describe(.{ .id = if (it.disabled) .none else item_id, .role = .menuitem, .label = it.label, .bounds = row, .disabled = it.disabled, .checked = it.checked orelse false, .checkable = it.checked != null, .expanded = sub_shown, .expandable = has_sub, .has_popup = has_sub, .shortcut = it.shortcut });
        if (it.tooltip.len > 0 and f.semantics.nodes.items.len > at) f.semantics.nodes.items[at].description = try f.arena.dupe(u8, it.tooltip);
        if (i.clicked and !it.disabled) {
            if (has_sub) {
                try openSub(f, id, st, k, null, false);
            } else res.chosen = k;
        }
        const lit = st.highlight == k and !it.disabled;
        if (lit) try f.draw(.{ .rect = .{ .bounds = row, .color = c.accent, .radius = .all(f.theme.radii.sm * s) } });
        const fg: Color = if (it.disabled) c.text_muted else if (lit) c.on_accent else c.text;
        if (it.checked orelse false) try checkMark(f, .{ .x = row.x, .y = row.y, .w = check_w, .h = row_h }, fg);
        const text: Rect = .{ .x = row.x + check_w, .y = row.y, .w = @max(0, row.w - check_w - gap), .h = row_h };
        if (has_sub) {
            try chevron(f, .{ .x = text.x + text.w - gap, .y = row.y, .w = gap, .h = row_h }, fg);
            try label.draw(f, .{ .x = text.x, .y = text.y, .w = @max(0, text.w - 2 * gap), .h = text.h }, it.label, .{ .color = fg });
        } else if (it.shortcut.len > 0) {
            const sw = @ceil(measure.width(f.faces, it.shortcut, f.theme.text_sizes.caption * s));
            try label.draw(f, text, it.shortcut, .{ .size = f.theme.text_sizes.caption, .color = if (lit) c.on_accent else c.text_muted, .@"align" = .end });
            try label.draw(f, .{ .x = text.x, .y = text.y, .w = @max(0, text.w - sw - gap), .h = text.h }, it.label, .{ .color = fg });
        } else try label.draw(f, text, it.label, .{ .color = fg });
        // Its submenu, inside this popup: a press in it keeps this open.
        if (st.sub == k and !it.disabled and has_sub) {
            const sid = subId(id, k);
            const r = try menuPopup(f, sid, &st.sub_open, it.items, .{ .anchor = row, .label = it.label, .start = st.sub_start, .focus_back = id, .side = .right, .nested = true, .kind = .menu });
            if (r.chosen) |c_| {
                res.chosen = k;
                res.sub = c_;
            } else if (r.move < 0 or !st.sub_open) {
                try closeSub(f, id, st);
            } else if (r.move > 0) {
                try closeSub(f, id, st);
                res.move = 1; // a menu bar moves on
            }
        }
    }
    if (scrolls) {
        try sc.end(f);
        try sc.bars(f, scroll_id, bounds, f.theme.scrollbar());
    }
    try pop.end();
    f.popId();
    if (enter) if (enter_at) |k| if (k < items.len and !items[k].disabled and !items[k].separator) {
        res.chosen = k;
    };
    if (res.chosen) |k| {
        open.* = false;
        try close(f, id, st, o);
        // The submenu's resolved items: `resolve` did both levels.
        const picked = if (res.sub) |j| items[k].items[j] else items[k];
        if (!o.nested) if (picked.action) |a| try f.fire(a.name);
    }
    return res;
}

fn close(f: *Ui.Frame, id: Id, st: *MenuState, o: Open) !void {
    try closeSub(f, id, st);
    st.was_open = false;
    giveBack(f, id, o.focus_back orelse st.focus_before);
}

/// The id of menu `id`'s submenu at item `k`.
fn subId(id: Id, k: usize) Id {
    return Id.of(id, @src(), k);
}

/// The id of item `k` of the menu whose id scope is pushed.
fn itemId(f: *Ui.Frame, k: usize) Id {
    return f.id(@src(), k);
}

/// The highlighted item when it has a submenu (and `subs`, the menu
/// opens them).
fn subOf(subs: bool, items: []const Item, highlight: ?usize) ?usize {
    if (!subs) return null;
    const k = highlight orelse return null;
    return if (k < items.len and items[k].items.len > 0 and !items[k].disabled) k else null;
}

/// Opens item `k`'s submenu (closing another), highlighting `start`.
/// Opened by keys (`keyed`), it takes the keyboard; by the pointer, the
/// keyboard stays with the menu (WAI-ARIA, as GTK and Qt menus do).
fn openSub(f: *Ui.Frame, id: Id, st: *MenuState, k: usize, start: ?usize, keyed: bool) !void {
    const sid = subId(id, k);
    if (st.sub == k and st.sub_open) {
        if (keyed) {
            const sub = try f.state(MenuState, sid);
            if (sub.highlight == null) sub.highlight = start;
            f.focus(sid);
        }
        return;
    }
    try closeSub(f, id, st);
    (try f.state(MenuState, sid)).* = .{}; // built fresh
    st.sub = k;
    st.sub_open = true;
    st.sub_start = start;
    if (keyed) f.focus(sid);
}

/// Closes the open submenu, if any; the keyboard comes back to menu `id`
/// if the submenu had it.
fn closeSub(f: *Ui.Frame, id: Id, st: *MenuState) !void {
    const k = st.sub orelse return;
    const sid = subId(id, k);
    (try f.state(MenuState, sid)).was_open = false;
    if (f.input.?.focused == sid) f.focus(id);
    st.sub = null;
    st.sub_open = false;
}

/// Gives the focus to `to` if the menu `menu` still has it (or nobody
/// does): a click that closed the menu may have focused something else.
fn giveBack(f: *Ui.Frame, menu: Id, to: Id) void {
    const now = f.input.?.focused;
    if (now == menu or now == .none) f.focus(to);
}

/// The next item from `from` (none: before the first, or after the last
/// going up) that can be chosen, `by` 1 or -1, wrapping; null if none can.
fn step(items: []const Item, from: ?usize, by: i2) ?usize {
    const n = items.len;
    if (n == 0) return from;
    var k: usize = from orelse if (by > 0) n - 1 else 0;
    for (0..n) |_| {
        k = if (by > 0) (k + 1) % n else (k + n - 1) % n;
        if (usable(items[k])) return k;
    }
    return from;
}

/// Whether `it` can be chosen: not a separator, not disabled, not an
/// action disabled (before `resolve`).
fn usable(it: Item) bool {
    const off = if (it.action) |a| !a.enabled else it.disabled;
    return !off and !it.separator;
}

/// `items` with each action's label, shortcut text and state in its
/// item's fields, a submenu's items too (in `arena`); `items` itself
/// when none has an action.
fn resolve(arena: std.mem.Allocator, items: []const Item) error{OutOfMemory}![]const Item {
    if (!hasAction(items)) return items;
    const out = try arena.dupe(Item, items);
    for (out) |*it| {
        if (it.items.len > 0) it.items = try resolve(arena, it.items);
        const a = it.action orelse continue;
        it.label = if (a.label.len > 0) a.label else a.icon; // icon-only: its name
        it.shortcut = if (a.shortcut) |sc| try std.fmt.allocPrint(arena, "{f}", .{sc}) else "";
        it.disabled = !a.enabled;
        it.checked = a.checked;
        if (a.tooltip.len > 0) it.tooltip = a.tooltip;
    }
    return out;
}

fn hasAction(items: []const Item) bool {
    for (items) |it| if (it.action != null or hasAction(it.items)) return true;
    return false;
}

/// The widest item: label, shortcut and the room between, a check
/// column when any item has one.
fn width(f: *const Ui.Frame, items: []const Item) f32 {
    const s = f.scale;
    const gap = @round(f.theme.spacing.md * s);
    const row_h = common.controlHeight(f);
    var widest: f32 = 0;
    var checks = false;
    for (items) |it| {
        if (it.separator) continue;
        checks = checks or it.checked != null;
        var w = measure.width(f.faces, it.label, f.theme.text_sizes.body * s);
        if (it.items.len > 0) w += 2 * gap else if (it.shortcut.len > 0) w += 2 * gap + measure.width(f.faces, it.shortcut, f.theme.text_sizes.caption * s);
        widest = @max(widest, w);
    }
    return @ceil(widest + (if (checks) row_h else gap) + gap);
}

/// A check mark drawn with two lines, centered in `box`.
fn checkMark(f: *Ui.Frame, box: Rect, color: Color) !void {
    const u = @round(3 * f.scale);
    const cx = box.x + box.w / 2;
    const cy = box.y + box.h / 2;
    const lw = @max(1, @round(1.5 * f.scale));
    try f.draw(.{ .line = .{ .from = .{ .x = cx - 1.5 * u, .y = cy }, .to = .{ .x = cx - 0.5 * u, .y = cy + u }, .width = lw, .color = color } });
    try f.draw(.{ .line = .{ .from = .{ .x = cx - 0.5 * u, .y = cy + u }, .to = .{ .x = cx + 1.5 * u, .y = cy - u }, .width = lw, .color = color } });
}

/// A chevron pointing right, centered in `box`: the item opens a submenu.
fn chevron(f: *Ui.Frame, box: Rect, color: Color) !void {
    const u = @round(4 * f.scale);
    const cx = @round(box.x + box.w / 2 - u / 4);
    const cy = @round(box.y + box.h / 2);
    const lw = @max(1, @round(1.5 * f.scale));
    try f.draw(.{ .line = .{ .from = .{ .x = cx - u / 2, .y = cy - u }, .to = .{ .x = cx + u / 2, .y = cy }, .width = lw, .color = color } });
    try f.draw(.{ .line = .{ .from = .{ .x = cx + u / 2, .y = cy }, .to = .{ .x = cx - u / 2, .y = cy + u }, .width = lw, .color = color } });
}

const ContextState = struct {
    open: bool = false,
    /// Where it opens: the pointer (a point), or the focused widget.
    anchor: Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
    /// Opened by keys: its first item highlighted.
    start: ?usize = null,
};

/// A menu that a right click in `area` opens at the pointer, or the Menu
/// key or Shift+F10 below the focused widget when that is in `area`
/// (`Options.keys`; at its first item). Returns the item chosen (and its
/// submenu's item), in the frame it is.
// ponytail: areas nested in one another all open on the Menu key; the
// innermost should, when apps nest them.
pub fn contextMenu(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, area: Rect, items: []const Item, opts: Options) !?Pick {
    const id = f.id(src, opts.key);
    const st = try f.state(ContextState, id);
    // Right presses routed here: not those on an overlay (a dialog, a
    // popup) over the area.
    _ = try f.interact(id, area, .{ .context = true });
    for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |b| if (b.button == .right and b.pressed and n < f.targets.len and f.targets[n] == id) {
            st.* = .{ .open = true, .anchor = .{ .x = b.x, .y = b.y, .w = 1, .h = 1 } };
        },
        // Not when a modal dialog is over the area (its backdrop traps).
        .key => |k| if (opts.keys and k.pressed and !k.repeat and !st.open and isMenuKey(k) and f.input.?.inTrap(id)) {
            // The widget the key went to, where it was last frame.
            const to = if (n < f.targets.len) f.targets[n] else f.input.?.focused;
            if (regionOf(f, to)) |r| if (inside(r, area)) {
                st.* = .{ .open = true, .anchor = r, .start = step(items, null, 1) };
            };
        },
        else => {},
    };
    const r = try menuPopup(f, Id.of(id, @src(), 0), &st.open, items, .{ .anchor = st.anchor, .label = opts.label, .start = st.start });
    return .{ .item = r.chosen orelse return null, .sub = r.sub };
}

/// The Menu key, or Shift+F10: open a context menu.
fn isMenuKey(k: @import("../platform/event.zig").Event.Key) bool {
    const m = k.mods;
    if (m.ctrl or m.alt or m.super) return false;
    return (k.sym == .menu and !m.shift) or (k.sym == .f10 and m.shift);
}

/// Widget `id`'s area last frame, if it had one.
fn regionOf(f: *const Ui.Frame, id: Id) ?Rect {
    if (id == .none) return null;
    for (f.input.?.regions.items) |r| if (r.id == id) return r.rect;
    return null;
}

/// Whether `r`'s middle is in `area`.
fn inside(r: Rect, area: Rect) bool {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    return x >= area.x and x < area.x + area.w and y >= area.y and y < area.y + area.h;
}

/// The menu of a control drawn by its caller (`owner`: a toolbar's
/// more button): `items` in a popup below `anchor` while `open.*`, its
/// first item highlighted; the keyboard goes back to `owner` when it
/// closes. The owner opens it by setting `open`. Returns the item
/// chosen (its action fired), in the frame it is. On a surface of its
/// own it is a dropdown menu (#936), as a menu bar's, even opened by a
/// command or a key: it drops from its anchor all the same.
pub fn popupMenu(f: *Ui.Frame, owner: Id, anchor: Rect, open: *bool, items: []const Item, opts: Options) !?Pick {
    const r = try menuPopup(f, Id.of(owner, @src(), opts.key), open, items, .{ .anchor = anchor, .label = opts.label, .start = step(items, null, 1), .focus_back = owner, .kind = .dropdown_menu });
    return .{ .item = r.chosen orelse return null, .sub = r.sub };
}

const DropState = struct { open: bool = false };

/// The menu of a control choosing one of `options` (`owner`: a
/// dropdown, a combo row): the options below `anchor`, at least as wide,
/// while `open.*`, `selected` checked and highlighted; the keyboard goes
/// back to `owner` when it closes. Returns the option chosen, in the
/// frame it is (closing the menu).
pub fn optionsMenu(f: *Ui.Frame, owner: Id, anchor: Rect, open: *bool, options: []const []const u8, selected: usize, name: []const u8) !?usize {
    const items = try f.arena.alloc(Item, options.len);
    for (options, items, 0..) |o, *it, k| it.* = .{ .label = o, .checked = k == selected };
    const r = try menuPopup(f, Id.of(owner, @src(), 0), open, items, .{ .anchor = anchor, .min_w = anchor.w, .label = name, .start = selected, .focus_back = owner, .kind = .combo });
    return r.chosen;
}

/// A control showing `options[selected.*]` that opens the options in a
/// menu below it, the current one checked: a click, or Space, Enter or
/// Down when focused. Choosing one sets `selected`; true when that
/// changed it.
pub fn dropdown(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, options: []const []const u8, selected: *usize, opts: Options) !bool {
    const id = f.id(src, opts.key);
    const st = try f.state(DropState, id);
    if (selected.* >= options.len) selected.* = 0;
    const current = if (options.len > 0) options[selected.*] else "";
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });
    // A click toggles it (the open menu leaves its anchor's clicks alone).
    if (common.activated(f, id, i) or common.keyPressed(f, id, i, &.{.down}, false)) st.open = !st.open or !i.clicked;
    try f.describe(.{ .id = id, .role = .combobox, .label = opts.label, .value = current, .bounds = rect, .expanded = st.open, .has_popup = true });

    const c = f.theme.colors;
    const s = f.scale;
    const radius = f.theme.radii.md * s;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = try common.hoverFill(f, id, i), .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    const pad = @round(f.theme.spacing.md * s);
    const arrow = @round(4 * s);
    try label.draw(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 3 * pad - 2 * arrow), .h = rect.h }, current, .{});
    // A chevron pointing down at the right.
    const ax = rect.x + rect.w - pad - arrow;
    const ay = @round(rect.y + rect.h / 2 - arrow / 2);
    const lw = @max(1, @round(1.5 * s));
    try f.draw(.{ .line = .{ .from = .{ .x = ax - arrow, .y = ay }, .to = .{ .x = ax, .y = ay + arrow }, .width = lw, .color = c.text } });
    try f.draw(.{ .line = .{ .from = .{ .x = ax, .y = ay + arrow }, .to = .{ .x = ax + arrow, .y = ay }, .width = lw, .color = c.text } });

    const chosen = try optionsMenu(f, id, rect, &st.open, options, selected.*, opts.label) orelse return false;
    const changed = chosen != selected.*;
    selected.* = chosen;
    return changed;
}

const BarState = struct {
    open: ?usize = null,
    /// Who had the keyboard before a menu opened, or the bar took it.
    focus_before: Id = .none,
    /// The title with the keyboard (F10, Alt): the bar driven by keys.
    keyed: ?usize = null,
    /// The open menu was opened by keys: Escape in it goes back to its
    /// title.
    by_keys: bool = false,
    /// The item highlighted when the next menu opens.
    start: ?usize = null,
    /// Alt is down, and nothing else was pressed since (its release then
    /// toggles the bar).
    alt_down: bool = false,
    alt_alone: bool = false,
};

/// A row of menu titles across `rect`, each opening its menu below it:
/// a click opens or closes one; while one is open, pointing at another
/// title or pressing Left or Right opens that one instead. From the
/// keyboard (`Options.keys`): F10, or Alt pressed and released alone,
/// puts the keyboard on the first title (again: back where it was);
/// Left and Right move along, Down, Enter or Space open, Escape leaves.
/// A `&` in a title marks the letter that Alt+letter opens it with,
/// underlined while Alt is held (`&&` is a plain `&`). Returns what was
/// chosen, in the frame it is.
// ponytail: mnemonics in titles only, ASCII letters and digits; items
// in the menus have none.
pub fn menuBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, menus_: []const Menu, opts: Options) !?Choice {
    const id = f.id(src, opts.key);
    const st = try f.state(BarState, id);
    if (st.open) |k| if (k >= menus_.len) {
        st.open = null;
    };
    if (st.keyed) |k| if (k >= menus_.len) {
        st.keyed = null;
    };
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const text_px = f.theme.text_sizes.body * s;
    const c = f.theme.colors;
    try f.pushId(id);
    const tids = try f.arena.alloc(Id, menus_.len);
    const mids = try f.arena.alloc(Id, menus_.len);
    const marks = try f.arena.alloc(Mnemonic, menus_.len);
    for (tids, mids, marks, menus_, 0..) |*tid, *mid, *mk, m, k| {
        tid.* = f.id(@src(), k);
        mid.* = f.id(@src(), k);
        mk.* = try mnemonic(f.arena, m.label);
    }
    // The keyboard left the bar (a click elsewhere, Tab): no longer keyed.
    if (st.keyed) |k| if (st.open == null and f.input.?.focused != tids[k]) {
        st.keyed = null;
    };
    // A modal dialog over the bar keeps the keyboard: its keys are off.
    const reachable = menus_.len > 0 and f.input.?.inTrap(tids[0]);
    if (opts.keys and reachable) for (f.events, 0..) |e, n| switch (e) {
        // A shortcut field recording keeps every key (#1044): no menu
        // opens, and Alt held across it isn't Alt alone after it (review).
        .key => |k| if (f.keysKept(n)) {
            st.alt_down = false;
            st.alt_alone = false;
        } else {
            if (k.sym == .alt_left or k.sym == .alt_right) {
                if (k.pressed and !k.repeat) {
                    st.alt_down = true;
                    st.alt_alone = true;
                } else if (!k.pressed) {
                    if (st.alt_down and st.alt_alone) toggle(f, st, tids, n);
                    st.alt_down = false;
                    st.alt_alone = false;
                }
                continue;
            }
            if (!k.pressed) continue;
            st.alt_alone = false;
            const m = k.mods;
            if (m.ctrl or m.super) continue;
            if (k.sym == .f10 and !m.alt and !m.shift) {
                if (opts.f10 and !k.repeat) toggle(f, st, tids, n);
                continue;
            }
            const on_title = if (st.keyed) |at| st.open == null and n < f.targets.len and f.targets[n] == tids[at] else false;
            // Alt+letter anywhere, or the letter alone on a title.
            if ((m.alt or on_title) and !m.shift) if (letter(k.sym)) |ch| {
                for (marks, 0..) |mk, at| if (mk.key == ch) {
                    openByKeys(f, st, menus_, mids, at, n, 1);
                    break;
                };
                continue;
            };
            if (!on_title or m.alt) continue;
            const at = st.keyed.?;
            switch (k.sym) {
                .left, .right => {
                    const len: isize = @intCast(menus_.len);
                    const next: usize = @intCast(@mod(@as(isize, @intCast(at)) + @as(isize, if (k.sym == .left) -1 else 1), len));
                    st.keyed = next;
                    f.focusAfter(tids[next], n);
                },
                .down, .enter, .space => if (!k.repeat) openByKeys(f, st, menus_, mids, at, n, 1),
                .up => openByKeys(f, st, menus_, mids, at, n, -1),
                .escape => {
                    f.escape_taken = true;
                    leave(f, st, tids, n);
                },
                else => {},
            }
        },
        .pointer_button => |b| if (b.pressed) {
            st.alt_alone = false;
        },
        // Alt may be released elsewhere (Alt+Tab): forget it.
        .keyboard_enter, .keyboard_leave => {
            st.alt_down = false;
            st.alt_alone = false;
        },
        else => {},
    };
    const was = st.open;
    // Hidden (#1043): drawn only while the keyboard or a menu has it,
    // then over what's below; else a region of no size keeps its keys
    // reachable (`inTrap` looks for the first title's).
    const visible = !opts.hidden or st.keyed != null or st.open != null;
    const overlay = opts.hidden and visible;
    if (!visible and menus_.len > 0) _ = try f.interact(tids[0], .{ .x = rect.x, .y = rect.y, .w = 0, .h = 0 }, .{});
    if (overlay) {
        try f.pushLayer(.popup);
        try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    }
    const titles = try f.arena.alloc(Rect, menus_.len);
    @memset(titles, rect);
    const title_nodes = try f.arena.alloc(usize, menus_.len);
    if (visible) try drawTitles(f, st, rect, opts, marks, tids, titles, title_nodes, pad, text_px);
    if (overlay) try f.popLayer();
    if (was == null and st.open != null and st.keyed == null) st.focus_before = f.input.?.focused;
    var chosen: ?Choice = null;
    var was_id: Id = .none;
    for (menus_, titles, mids, 0..) |m, t, mid, k| {
        if (was == k) was_id = mid;
        if (st.open != k) {
            // Closed, or another took over: the keyboard comes back from
            // its submenu first, so it can be given back.
            const ms = try f.state(MenuState, mid);
            try closeSub(f, mid, ms);
            ms.was_open = false;
            continue;
        }
        var open = true;
        const back = if (st.by_keys) tids[k] else st.focus_before;
        const r = try menuPopup(f, mid, &open, m.items, .{ .anchor = t, .label = marks[k].text, .start = st.start, .focus_back = back, .kind = .dropdown_menu });
        if (r.chosen) |item| chosen = .{ .menu = k, .item = item, .sub = r.sub };
        if (!open) {
            st.open = null;
        } else if (r.move != 0 and menus_.len > 0) {
            const n: isize = @intCast(menus_.len);
            const next: usize = @intCast(@mod(@as(isize, @intCast(k)) + r.move, n));
            st.open = next;
            if (st.by_keys) {
                st.keyed = next;
                st.start = step(menus_[next].items, null, 1);
            }
            f.redraw = true; // the menu beside may come before: the next frame builds it

        }
    }
    f.popId();
    if (chosen != null) {
        // A choice ends the keyboard's visit: back where it was.
        if (st.keyed) |k| giveBack(f, tids[k], st.focus_before);
        st.keyed = null;
        st.by_keys = false;
    } else if (was != null and st.open == null and !st.by_keys) giveBack(f, was_id, st.focus_before);
    // Hidden (#1043): a press outside the bar that closed its menu ends
    // the keyboard's visit too, so the bar hides; Escape in the menu
    // still goes back to its title.
    if (opts.hidden and was != null and st.open == null) if (st.keyed) |k| {
        for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
            const b = e.pointer_button;
            if (b.x < rect.x or b.x >= rect.x + rect.w or b.y < rect.y or b.y >= rect.y + rect.h) {
                giveBack(f, tids[k], st.focus_before);
                st.keyed = null;
                break;
            }
        };
    };
    if (st.open == null) st.by_keys = false;
    if (visible) for (title_nodes, 0..) |tn, k| {
        f.semantics.nodes.items[tn].state.expanded = st.open == k;
    };
    return chosen;
}

/// The bar's titles across `rect`, each a `menuitem` node (`title_nodes`
/// their indexes: `expanded` is set once the menus below are done, as a
/// hover, Left/Right or Escape there changes which one is open), under
/// a `menubar` node.
fn drawTitles(f: *Ui.Frame, st: *BarState, rect: Rect, opts: Options, marks: []const Mnemonic, tids: []const Id, titles: []Rect, title_nodes: []usize, pad: f32, text_px: f32) error{OutOfMemory}!void {
    const s = f.scale;
    const c = f.theme.colors;
    try f.beginNode(.{ .id = .none, .role = .menubar, .label = opts.label, .bounds = rect });
    const moved = if (f.pointer) |pt| if (f.pointer_before) |q| pt.x != q.x or pt.y != q.y else true else false;
    const underline = opts.keys and (st.alt_down or st.keyed != null);
    var x = rect.x;
    for (marks, titles, tids, title_nodes, 0..) |mk, *t, tid, *tn, k| {
        const w = @ceil(measure.width(f.faces, mk.text, text_px)) + 2 * pad;
        t.* = .{ .x = x, .y = rect.y, .w = @min(w, @max(0, rect.x + rect.w - x)), .h = rect.h };
        x += w;
        const i = try f.interact(tid, t.*, .{ .click = true });
        if (i.clicked) {
            st.open = if (st.open == k) null else k;
            st.by_keys = false;
            st.keyed = null;
            st.start = null;
        } else if (i.hovered and moved and st.open != null and st.open != k) {
            st.open = k;
            // Opened by keys: the menu pointed at is now the keyboard's,
            // its first item not highlighted (the pointer's to choose).
            if (st.by_keys) st.keyed = k;
            st.start = null;
        }
        tn.* = f.semantics.nodes.items.len;
        try f.describe(.{ .id = tid, .role = .menuitem, .label = mk.text, .bounds = t.*, .expandable = true, .has_popup = true });
        const keyed = st.keyed == k and st.open == null;
        const lit = st.open == k or i.hovered or keyed;
        const radius = f.theme.radii.md * s;
        if (lit) try f.draw(.{ .rect = .{ .bounds = t.*, .color = if (st.open == k) c.control_hover else c.control, .radius = .all(radius) } });
        if (keyed) try common.focusRing(f, t.*, radius);
        try label.draw(f, t.*, mk.text, .{ .@"align" = .center });
        if (underline) if (mk.key != null) {
            const tw = measure.width(f.faces, mk.text, text_px);
            const end = mk.at + @as(usize, std.unicode.utf8ByteSequenceLength(mk.text[mk.at]) catch 1);
            const ux = @round(t.x + (t.w - tw) / 2 + measure.width(f.faces, mk.text[0..mk.at], text_px));
            const uw = @max(1, @round(measure.width(f.faces, mk.text[mk.at..@min(end, mk.text.len)], text_px)));
            const uy = @round(t.y + t.h / 2 + text_px * 0.55) + 0.5;
            try f.draw(.{ .line = .{ .from = .{ .x = ux, .y = uy }, .to = .{ .x = ux + uw, .y = uy }, .width = @max(1, @round(s)), .color = c.text } });
        };
    }
    f.endNode();
}

/// F10 or Alt alone: the bar takes the keyboard at its first title, or
/// gives it back (closing its menu) when it has it.
fn toggle(f: *Ui.Frame, st: *BarState, tids: []const Id, n: usize) void {
    if (st.keyed != null or st.open != null) return leave(f, st, tids, n);
    st.focus_before = f.input.?.focused;
    st.keyed = 0;
    f.focusAfter(tids[0], n);
}

/// The bar gives the keyboard back to who had it before, its menu closed.
fn leave(f: *Ui.Frame, st: *BarState, tids: []const Id, n: usize) void {
    const now = f.input.?.focused;
    const ours = for (tids) |t| {
        if (t == now) break true;
    } else false;
    if (ours) f.focusAfter(st.focus_before, n);
    st.keyed = null;
    st.by_keys = false;
    // An open menu sees it's closed and gives the keyboard back itself.
    st.open = null;
}

/// Opens menu `k` from the keyboard, its first item (`by` 1) or last
/// (-1) highlighted: Escape in it goes back to its title.
fn openByKeys(f: *Ui.Frame, st: *BarState, menus_: []const Menu, mids: []const Id, k: usize, n: usize, by: i2) void {
    if (st.keyed == null and st.open == null) st.focus_before = f.input.?.focused;
    st.open = k;
    st.keyed = k;
    st.by_keys = true;
    st.start = step(menus_[k].items, null, by);
    f.focusAfter(mids[k], n);
}

/// A title's text without its `&`, and the letter after it (lowercase).
const Mnemonic = struct { text: []const u8, key: ?u8 = null, at: usize = 0 };

fn mnemonic(arena: std.mem.Allocator, title: []const u8) !Mnemonic {
    if (std.mem.indexOfScalar(u8, title, '&') == null) return .{ .text = title };
    const out = try arena.alloc(u8, title.len);
    var len: usize = 0;
    var m: Mnemonic = .{ .text = "" };
    var i: usize = 0;
    while (i < title.len) : (i += 1) {
        if (title[i] == '&' and i + 1 < title.len) {
            i += 1;
            if (title[i] != '&' and m.key == null and std.ascii.isAlphanumeric(title[i])) {
                m.key = std.ascii.toLower(title[i]);
                m.at = len;
            }
        }
        out[len] = title[i];
        len += 1;
    }
    m.text = out[0..len];
    return m;
}

/// The ASCII letter or digit on key `k`, lowercase.
fn letter(k: Key) ?u8 {
    const name = @tagName(k);
    return if (name.len == 1) name[0] else null;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

/// The bounds of the node labeled `name` with role `role`.
fn node(f: *const Ui.Frame, role: @import("../core/semantics.zig").Role, name: []const u8) ?Rect {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n.bounds;
    return null;
}

fn clickOn(t: *t_ui.TestUi, r: Rect) void {
    t_ui.click(&t.ui, r.x + r.w / 2, r.y + r.h / 2);
}

fn rightClick(t: *t_ui.TestUi, x: f32, y: f32) void {
    t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = x, .y = y } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = x, .y = y } });
}

const edit = [_]Item{
    .{ .label = "Cut", .shortcut = "Ctrl+X" },
    .{ .label = "Copy", .shortcut = "Ctrl+C" },
    .{ .label = "Paste", .disabled = true },
    .{ .separator = true },
    .{ .label = "Select all" },
};

const whole: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 300 };

// Each helper builds its widget last and ends the frame: the popup
// layer's regions go to input then.
fn ctx(f: *Ui.Frame) !?usize {
    const r = try contextMenu(f, @src(), whole, &edit, .{ .label = "Edit" });
    try f.end();
    return if (r) |p| p.item else null;
}

/// Builds frames with the context menu until it's open (after a right click).
fn openContext(t: *t_ui.TestUi) !Ui.Frame {
    var f = try t.frame(400, 300, 1);
    _ = try ctx(&f);
    rightClick(t, 50, 40);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(null, try ctx(&f));
    return f;
}

test "a right click opens a context menu at the pointer; a click on an item chooses it and closes" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openContext(&t);
    const menu = node(&f, .menu, "Edit").?;
    try testing.expectApproxEqAbs(50, menu.x, 1);
    try testing.expect(menu.y >= 40 and menu.y < 46);
    const copy = node(&f, .menuitem, "Copy").?;
    try testing.expect(copy.x >= menu.x and copy.y > menu.y);
    clickOn(&t, copy);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(1, (try ctx(&f)).?);
    f = try t.frame(400, 300, 1);
    _ = try ctx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Edit"));
}

test "#413: a menu still fading in takes the click on its item" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openContext(&t);
    t.ui.clock_ms = 50;
    f = try t.frame(400, 300, 1);
    _ = try ctx(&f);
    const g = t_ui.first(&f, .push_group).?;
    try testing.expect(g.opacity > 0 and g.opacity < 255);
    clickOn(&t, node(&f, .menuitem, "Copy").?);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(1, (try ctx(&f)).?);
}

test "keys: Down and Up skip separators and disabled items and wrap, Enter chooses" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try openContext(&t);
    // Down from nothing highlighted: Cut; then Copy; then (Paste disabled,
    // separator) Select all; then around to Cut.
    for ([_]usize{ 0, 1, 4, 0 }) |want| {
        t_ui.key(&t.ui, .down);
        var f = try t.frame(400, 300, 1);
        try testing.expectEqual(null, try ctx(&f));
        try testing.expectEqual(want, highlighted(&f).?);
    }
    t_ui.key(&t.ui, .up);
    var f = try t.frame(400, 300, 1);
    _ = try ctx(&f);
    try testing.expectEqual(4, highlighted(&f).?);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(4, (try ctx(&f)).?);
}

test "Enter chooses the item highlighted when it came, not after keys behind it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try openContext(&t);
    t_ui.key(&t.ui, .down); // Cut
    var f = try t.frame(400, 300, 1);
    _ = try ctx(&f);
    t_ui.key(&t.ui, .enter);
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(0, (try ctx(&f)).?);
}

test "a dialog over a context menu's area keeps its right clicks; a button beneath keeps its hover" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const dialog = @import("dialog.zig");
    const button = @import("button.zig").button;
    const App = struct {
        open: bool = false,
        fn build(app: *@This(), f: *Ui.Frame) !?usize {
            _ = try button(f, @src(), .{ .x = 10, .y = 10, .w = 60, .h = 30 }, "Beneath", .{});
            const r = try contextMenu(f, @src(), whole, &edit, .{ .label = "Edit" });
            if (try dialog.beginDialog(f, @src(), &app.open, 200, 120, .{ .title = "Rename" })) |dlg| try dlg.end();
            try f.end();
            return if (r) |p| p.item else null;
        }
    };
    var app: App = .{};
    var f = try t.frame(400, 300, 1);
    _ = try app.build(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    f = try t.frame(400, 300, 1);
    _ = try app.build(&f);
    for (f.semantics.nodes.items) |n| if (n.role == .button) try testing.expect(n.state.hovered);
    app.open = true;
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        _ = try app.build(&f);
    }
    rightClick(&t, 50, 40); // on the dimmed window, outside the dialog
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        _ = try app.build(&f);
    }
    try testing.expectEqual(null, node(&f, .menu, "Edit"));
}

/// Which item is highlighted: the menu says it as its value, the item's
/// index.
fn highlightedIn(f: *const Ui.Frame, name: []const u8) ?usize {
    for (f.semantics.nodes.items) |n| if (n.role == .menu and std.mem.eql(u8, n.label, name)) return std.fmt.parseInt(usize, n.value, 10) catch null;
    return null;
}

fn highlighted(f: *const Ui.Frame) ?usize {
    for (f.semantics.nodes.items) |n| if (n.role == .menu) return std.fmt.parseInt(usize, n.value, 10) catch null;
    return null;
}

const field_rect: Rect = .{ .x = 200, .y = 200, .w = 100, .h = 30 };

fn fieldAt(f: *Ui.Frame, text: *std.ArrayList(u8)) !@import("text_input.zig").Result {
    return @import("text_input.zig").textInput(f, @src(), field_rect, testing.allocator, text, .{});
}

test "Escape or a click outside closes the menu, choosing nothing, and gives the focus back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for ([_]bool{ true, false }) |escape| {
        var f = try t.frame(400, 300, 1);
        _ = try fieldAt(&f, &text);
        _ = try ctx(&f);
        clickOn(&t, field_rect); // focus the field
        f = try t.frame(400, 300, 1);
        _ = try fieldAt(&f, &text);
        _ = try ctx(&f);
        const focused = f.input.?.focused;
        try testing.expect(focused != .none);
        rightClick(&t, 50, 40);
        f = try t.frame(400, 300, 1);
        _ = try fieldAt(&f, &text);
        _ = try ctx(&f);
        try testing.expect(node(&f, .menu, "Edit") != null);
        if (escape) t_ui.key(&t.ui, .escape) else t_ui.click(&t.ui, 390, 290);
        f = try t.frame(400, 300, 1);
        _ = try fieldAt(&f, &text);
        try testing.expectEqual(null, try ctx(&f));
        try testing.expectEqual(null, node(&f, .menu, "Edit"));
        f = try t.frame(400, 300, 1);
        _ = try fieldAt(&f, &text);
        _ = try ctx(&f);
        try testing.expectEqual(focused, f.input.?.focused);
    }
}

test "disabled items and separators take no clicks; items say how they are" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openContext(&t);
    const paste = node(&f, .menuitem, "Paste").?;
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Paste")) try testing.expect(n.state.disabled);
    clickOn(&t, paste);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(null, try ctx(&f));
    try testing.expect(node(&f, .menu, "Edit") != null); // still open
    try testing.expect(node(&f, .separator, "") != null);
}

const sizes = [_][]const u8{ "Small", "Medium", "Large" };

fn size(f: *Ui.Frame, selected: *usize) !bool {
    const r = try dropdown(f, @src(), .{ .x = 20, .y = 20, .w = 120, .h = 30 }, &sizes, selected, .{ .label = "Size" });
    try f.end();
    return r;
}

test "a dropdown shows its choice; a click opens the choices, the current one checked; choosing changes it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var selected: usize = 1;
    var f = try t.frame(400, 300, 1);
    try testing.expect(!try size(&f, &selected));
    const box = node(&f, .combobox, "Size").?;
    for (f.semantics.nodes.items) |n| if (n.role == .combobox) try testing.expectEqualStrings("Medium", n.value);
    clickOn(&t, box);
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    const menu = node(&f, .menu, "Size").?;
    try testing.expect(menu.y >= box.y + box.h); // below it
    try testing.expect(menu.w >= box.w); // at least as wide
    try testing.expectEqual(1, highlighted(&f).?); // starts at the choice
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem) try testing.expectEqual(std.mem.eql(u8, n.label, "Medium"), n.state.checked);
    clickOn(&t, node(&f, .menuitem, "Large").?);
    f = try t.frame(400, 300, 1);
    try testing.expect(try size(&f, &selected));
    try testing.expectEqual(2, selected);
    f = try t.frame(400, 300, 1);
    try testing.expect(!try size(&f, &selected));
    try testing.expectEqual(null, node(&f, .menu, "Size"));
}

fn sizeAndField(f: *Ui.Frame, selected: *usize, text: *std.ArrayList(u8)) !void {
    _ = try fieldAt(f, text);
    _ = try size(f, selected);
}

test "a click on another control while a menu is open closes it and leaves the focus there" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var selected: usize = 0;
    var f = try t.frame(400, 300, 1);
    try sizeAndField(&f, &selected, &text);
    clickOn(&t, .{ .x = 20, .y = 20, .w = 120, .h = 30 });
    f = try t.frame(400, 300, 1);
    try sizeAndField(&f, &selected, &text);
    try testing.expect(node(&f, .menu, "Size") != null);
    clickOn(&t, field_rect);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try sizeAndField(&f, &selected, &text);
    }
    try testing.expectEqual(null, node(&f, .menu, "Size"));
    for (f.semantics.nodes.items) |n| if (n.role == .text_input) try testing.expect(n.state.focused);
}

test "Tab closes a menu and moves the focus on; a click on an open dropdown closes it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var selected: usize = 0;
    const drop: Rect = .{ .x = 20, .y = 20, .w = 120, .h = 30 };
    var f = try t.frame(400, 300, 1);
    try sizeAndField(&f, &selected, &text);
    clickOn(&t, drop);
    f = try t.frame(400, 300, 1);
    try sizeAndField(&f, &selected, &text);
    try testing.expect(node(&f, .menu, "Size") != null);
    t_ui.key(&t.ui, .tab);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try sizeAndField(&f, &selected, &text);
    }
    try testing.expectEqual(null, node(&f, .menu, "Size"));
    for (f.semantics.nodes.items) |n| if (n.role == .menu) return error.MenuStillOpen;
    try testing.expect(f.input.?.focused != .none);
    // Open again, then a click on the dropdown itself closes it.
    clickOn(&t, drop);
    f = try t.frame(400, 300, 1);
    try sizeAndField(&f, &selected, &text);
    try testing.expect(node(&f, .menu, "Size") != null);
    clickOn(&t, drop);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try sizeAndField(&f, &selected, &text);
    }
    try testing.expectEqual(null, node(&f, .menu, "Size"));
}

test "a focused dropdown opens with Space, Enter or Down; Enter on the same choice changes nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var selected: usize = 0;
    var f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    for ([_]@import("../platform/key.zig").Key{ .space, .enter, .down }) |k| {
        t_ui.key(&t.ui, k);
        f = try t.frame(400, 300, 1);
        _ = try size(&f, &selected);
        try testing.expect(node(&f, .menu, "Size") != null);
        t_ui.key(&t.ui, .enter);
        f = try t.frame(400, 300, 1);
        try testing.expect(!try size(&f, &selected)); // the same one
        try testing.expectEqual(0, selected);
        f = try t.frame(400, 300, 1);
        _ = try size(&f, &selected);
        try testing.expect(f.semantics.nodes.items[0].state.focused); // back on the dropdown
    }
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expect(try size(&f, &selected));
    try testing.expectEqual(1, selected);
}

const menus = [_]Menu{
    .{ .label = "File", .items = &.{ .{ .label = "New" }, .{ .label = "Open…" }, .{ .label = "Quit" } } },
    .{ .label = "Edit", .items = &edit },
    .{ .label = "Help", .items = &.{.{ .label = "About" }} },
};

fn fileBar(f: *Ui.Frame) !?Choice {
    const r = try menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 400, .h = 30 }, &menus, .{});
    try f.end();
    return r;
}

test "a menu bar: titles left to right; a click opens its menu below; a choice says menu and item" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    try testing.expectEqual(null, try fileBar(&f));
    const file = node(&f, .menuitem, "File").?;
    const edit_title = node(&f, .menuitem, "Edit").?;
    try testing.expect(file.x < edit_title.x and edit_title.x < node(&f, .menuitem, "Help").?.x);
    try testing.expect(node(&f, .menubar, "") != null);
    clickOn(&t, edit_title);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    const menu = node(&f, .menu, "Edit").?;
    try testing.expectApproxEqAbs(edit_title.x, menu.x, 1);
    try testing.expect(menu.y >= 30);
    clickOn(&t, node(&f, .menuitem, "Select all").?);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Choice{ .menu = 1, .item = 4 }, (try fileBar(&f)).?);
    // Clicking the open menu's title closes it.
    clickOn(&t, file);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "File") != null);
    clickOn(&t, file);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expectEqual(null, node(&f, .menu, "File"));
}

test "#648: a menu bar and its menu in a Ui with no faces don't panic" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.faces = &.{};
    var f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    clickOn(&t, node(&f, .menuitem, "Edit").?);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "Edit") != null);
}

test "a menu bar asks for a frame when Left or Right switches menus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "File") != null);
    t_ui.key(&t.ui, .left); // wraps to Help, built after File: this frame
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    t_ui.key(&t.ui, .right); // back to File, already passed: the next
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(f.redraw);
}

test "a menu bar: with a menu open, hovering a title opens it; Left and Right move between menus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    const help = node(&f, .menuitem, "Help").?;
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = help.x + 2, .y = help.y + 2 } });
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "Help") != null);
    try testing.expectEqual(null, node(&f, .menu, "File"));
    t_ui.key(&t.ui, .right); // wraps to File
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "File") != null);
    t_ui.key(&t.ui, .left);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(node(&f, .menu, "Help") != null);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Choice{ .menu = 2, .item = 0 }, (try fileBar(&f)).?);
}

const insert = [_]Item{
    .{ .label = "Text" },
    .{ .label = "Shape", .items = &.{ .{ .label = "Square" }, .{ .label = "Circle" }, .{ .label = "Star", .disabled = true } } },
    .{ .label = "Image" },
};

fn insertCtx(f: *Ui.Frame) !?Pick {
    const r = try contextMenu(f, @src(), whole, &insert, .{ .label = "Insert" });
    try f.end();
    return r;
}

fn openInsert(t: *t_ui.TestUi, x: f32, y: f32) !Ui.Frame {
    var f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    rightClick(t, x, y);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(null, try insertCtx(&f));
    return f;
}

fn hover(t: *t_ui.TestUi, r: Rect) void {
    t.ui.addEvent(.{ .pointer_motion = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
}

fn expanded(f: *const Ui.Frame, name: []const u8) bool {
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem and std.mem.eql(u8, n.label, name)) return n.state.expanded;
    return false;
}

test "hovering an item with items opens its submenu beside it; a click there chooses item and sub, and all close" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openInsert(&t, 50, 40);
    const shape = node(&f, .menuitem, "Shape").?;
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
    hover(&t, shape);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(null, try insertCtx(&f));
    const sub = node(&f, .menu, "Shape").?;
    try testing.expect(sub.x >= shape.x + shape.w); // beside it, on the right
    try testing.expectApproxEqAbs(shape.y, sub.y, 8);
    try testing.expect(expanded(&f, "Shape"));
    // Pointing at another item closes it, in that same frame.
    hover(&t, node(&f, .menuitem, "Image").?);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
    hover(&t, shape);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    clickOn(&t, node(&f, .menuitem, "Circle").?);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Pick{ .item = 1, .sub = 1 }, (try insertCtx(&f)).?);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Insert"));
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
}

test "Right or Enter opens a submenu at its first item; Left or Escape closes only it; the parent has the keys again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try openInsert(&t, 50, 40);
    for ([_]Key{ .right, .enter }) |opener| for ([_]Key{ .left, .escape }) |closer| {
        t_ui.key(&t.ui, .home);
        t_ui.key(&t.ui, .down); // Shape
        t_ui.key(&t.ui, opener);
        var f = try t.frame(400, 300, 1);
        try testing.expectEqual(null, try insertCtx(&f));
        f = try t.frame(400, 300, 1);
        _ = try insertCtx(&f);
        try testing.expect(node(&f, .menu, "Shape") != null);
        try testing.expectEqual(0, highlightedIn(&f, "Shape").?);
        t_ui.key(&t.ui, closer);
        f = try t.frame(400, 300, 1);
        _ = try insertCtx(&f);
        f = try t.frame(400, 300, 1);
        _ = try insertCtx(&f);
        try testing.expectEqual(null, node(&f, .menu, "Shape"));
        try testing.expect(node(&f, .menu, "Insert") != null);
        try testing.expectEqual(1, highlightedIn(&f, "Insert").?);
    };
    // Down then reaches the parent's items.
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .enter);
    var f = try t.frame(400, 300, 1);
    try testing.expectEqual(Pick{ .item = 2 }, (try insertCtx(&f)).?);
}

test "a submenu goes to the left when the right has no room" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openInsert(&t, 300, 40);
    const shape = node(&f, .menuitem, "Shape").?;
    hover(&t, shape);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    const sub = node(&f, .menu, "Shape").?;
    try testing.expect(sub.x + sub.w <= shape.x);
}

const bar_menus = [_]Menu{
    .{ .label = "File", .items = &insert },
    .{ .label = "Help", .items = &.{.{ .label = "About" }} },
};

fn subBar(f: *Ui.Frame) !?Choice {
    const r = try menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 400, .h = 30 }, &bar_menus, .{});
    try f.end();
    return r;
}

test "a menu bar: a choice in a submenu says menu, item and sub; Right there moves to the next menu, Left closes the submenu" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .down); // Shape
    t_ui.key(&t.ui, .right);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    try testing.expect(node(&f, .menu, "Shape") != null);
    t_ui.key(&t.ui, .left); // closes the submenu, File stays
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
    try testing.expect(node(&f, .menu, "File") != null);
    t_ui.key(&t.ui, .right); // opens it again
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    t_ui.key(&t.ui, .down); // Circle
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Choice{ .menu = 0, .item = 1, .sub = 1 }, (try subBar(&f)).?);
    // Open again: Right inside the submenu moves on to Help.
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .right);
    f = try t.frame(400, 300, 1);
    _ = try subBar(&f);
    t_ui.key(&t.ui, .right);
    for (0..3) |_| {
        f = try t.frame(400, 300, 1);
        _ = try subBar(&f);
    }
    try testing.expect(node(&f, .menu, "Help") != null);
    try testing.expectEqual(null, node(&f, .menu, "File"));
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
}

test "pointing at a later item closes the submenu at once; the next Escape closes the menu" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openInsert(&t, 50, 40);
    hover(&t, node(&f, .menuitem, "Shape").?);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    hover(&t, node(&f, .menuitem, "Image").?);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
    try testing.expect(!expanded(&f, "Shape"));
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Insert"));
}

test "a submenu opened by pointing leaves the keys with its menu; a click on its item keeps it open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openInsert(&t, 50, 40);
    const shape = node(&f, .menuitem, "Shape").?;
    hover(&t, shape);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    clickOn(&t, shape);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expect(node(&f, .menu, "Shape") != null);
    // Down moves in the menu, off Shape: its submenu closes.
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    _ = try insertCtx(&f);
    try testing.expectEqual(2, highlightedIn(&f, "Insert").?);
    try testing.expectEqual(null, node(&f, .menu, "Shape"));
}

const deep = [_]Item{
    .{ .label = "Outer", .items = &.{ .{ .label = "Plain" }, .{ .label = "Inner", .items = &.{.{ .label = "Y" }} } } },
};

fn deepCtx(f: *Ui.Frame) !?Pick {
    const r = try contextMenu(f, @src(), whole, &deep, .{ .label = "Deep" });
    try f.end();
    return r;
}

test "a submenu's items don't open submenus of their own: such an item is chosen like any" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .right); // Outer's submenu, at Plain
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    t_ui.key(&t.ui, .down); // Inner
    t_ui.key(&t.ui, .right); // nothing to open: a menu bar would move on
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Inner"));
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    hover(&t, node(&f, .menuitem, "Outer").?);
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    hover(&t, node(&f, .menuitem, "Inner").?);
    f = try t.frame(400, 300, 1);
    _ = try deepCtx(&f);
    try testing.expectEqual(null, node(&f, .menu, "Inner"));
    clickOn(&t, node(&f, .menuitem, "Inner").?);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Pick{ .item = 0, .sub = 1 }, (try deepCtx(&f)).?);
}

test "a menu bar: closing a menu by its title while its submenu has the keys gives them back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const Bar = struct {
        fn build(f: *Ui.Frame, txt: *std.ArrayList(u8)) !void {
            _ = try fieldAt(f, txt);
            _ = try menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 400, .h = 30 }, &bar_menus, .{});
            try f.end();
        }
    };
    var f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    clickOn(&t, field_rect);
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    const field_id = f.input.?.focused;
    try testing.expect(field_id != .none);
    const file = node(&f, .menuitem, "File").?;
    clickOn(&t, file);
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .right); // Shape's submenu takes the keys
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    try testing.expect(node(&f, .menu, "Shape") != null);
    clickOn(&t, file);
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    try Bar.build(&f, &text);
    try testing.expectEqual(null, node(&f, .menu, "File"));
    try testing.expectEqual(field_id, f.input.?.focused);
}

const KeyBar = struct {
    var keys_on: bool = true;
    var f10_on: bool = true;
    var hidden: bool = false;
    var menus_: []const Menu = &bar_menus;
    fn build(f: *Ui.Frame, txt: *std.ArrayList(u8)) !?Choice {
        _ = try fieldAt(f, txt);
        const r = try menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 400, .h = 30 }, menus_, .{ .keys = keys_on, .f10 = f10_on, .hidden = hidden });
        try f.end();
        return r;
    }
};

fn keyFocused(f: *const Ui.Frame, name: []const u8) bool {
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem and std.mem.eql(u8, n.label, name)) return n.state.focused;
    return false;
}

fn release(t: *t_ui.TestUi, k: Key) void {
    t.ui.addEvent(.{ .key = .{ .sym = k, .code = 0, .pressed = false } });
}

/// A frame with a text field focused and the bar.
fn keyBarStart(t: *t_ui.TestUi, txt: *std.ArrayList(u8)) !Id {
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, txt);
    clickOn(t, field_rect);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, txt);
    return f.input.?.focused;
}

test "F10 puts the keyboard on the menu bar's first title; Left and Right move; Down opens at the first item; a choice gives the keyboard back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .f10);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .right);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "Help"));
    t_ui.key(&t.ui, .right); // wraps
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(0, highlightedIn(&f, "File").?);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Choice{ .menu = 0, .item = 0 }, (try KeyBar.build(&f, &text)).?);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

test "Escape in a menu opened from the bar goes back to its title; Escape on the bar gives the keyboard back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .f10);
    t_ui.key(&t.ui, .enter);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(node(&f, .menu, "File") != null);
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(null, node(&f, .menu, "File"));
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

test "Alt pressed and released alone goes to the bar and back; Alt with another key doesn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .alt_left);
    t_ui.keyWith(&t.ui, .tab, .{ .alt = true });
    release(&t, .alt_left);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
    t_ui.key(&t.ui, .alt_left);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    release(&t, .alt_left);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .alt_right);
    release(&t, .alt_right);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

const mnemonic_menus = [_]Menu{
    .{ .label = "&File", .items = &.{.{ .label = "New" }} },
    .{ .label = "&Edit", .items = &.{ .{ .label = "Cut" }, .{ .label = "Copy" } } },
};

fn lines(f: *const Ui.Frame) usize {
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .line) {
        n += 1;
    };
    return n;
}

test "mnemonics: &Edit shows as Edit, E underlined while Alt is held, Alt+E opens it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &mnemonic_menus;
    defer KeyBar.menus_ = &bar_menus;
    _ = try keyBarStart(&t, &text);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(node(&f, .menuitem, "Edit") != null);
    const plain_lines = lines(&f);
    t_ui.key(&t.ui, .alt_left);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(plain_lines + 2, lines(&f)); // F and E underlined
    t_ui.keyWith(&t.ui, .e, .{ .alt = true });
    release(&t, .alt_left);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(node(&f, .menu, "Edit") != null);
    try testing.expectEqual(0, highlightedIn(&f, "Edit").?);
    // Alt is up: no underlines in the bar (the open menu adds none).
}

test "Options.keys off: F10 and Alt are the app's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = false;
    defer KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .f10);
    t_ui.key(&t.ui, .alt_left);
    release(&t, .alt_left);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

test "#934: Options.f10 off: F10 is the app's, Alt alone and Alt+letter still reach the bar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.f10_on = false;
    defer KeyBar.f10_on = true;
    KeyBar.menus_ = &mnemonic_menus;
    defer KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    // F10: the bar doesn't take the keyboard; the app's events still have it.
    t_ui.key(&t.ui, .f10);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    var saw_f10 = false;
    for (f.events) |e| if (e == .key and e.key.sym == .f10 and e.key.pressed) {
        saw_f10 = true;
    };
    try testing.expect(saw_f10);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
    try testing.expect(!keyFocused(&f, "File"));
    // Alt alone still goes to the bar...
    t_ui.key(&t.ui, .alt_left);
    release(&t, .alt_left);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    // ...and Alt+E opens Edit.
    t_ui.keyWith(&t.ui, .e, .{ .alt = true });
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(node(&f, .menu, "Edit") != null);
}

fn barShown(f: *const Ui.Frame) bool {
    for (f.semantics.nodes.items) |n| if (n.role == .menubar) return true;
    return false;
}

test "#1043: a hidden menu bar draws nothing; F10 shows it with the keyboard on its first title, Escape hides it and gives the keyboard back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.hidden = true;
    defer KeyBar.hidden = false;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(!barShown(&f));
    t_ui.key(&t.ui, .f10);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(barShown(&f));
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(!barShown(&f));
    try testing.expectEqual(field, f.input.?.focused);
}

test "#1043: hidden, Alt+letter shows the bar with that menu open; a choice hides it and gives the keyboard back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.hidden = true;
    defer KeyBar.hidden = false;
    KeyBar.menus_ = &mnemonic_menus;
    defer KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.keyWith(&t.ui, .e, .{ .alt = true });
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(barShown(&f));
    try testing.expect(node(&f, .menu, "Edit") != null);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expect((try KeyBar.build(&f, &text)) != null);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(!barShown(&f));
    try testing.expectEqual(field, f.input.?.focused);
}

test "#1043: hidden, Alt alone shows the bar; a press outside its open menu hides it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.hidden = true;
    defer KeyBar.hidden = false;
    KeyBar.menus_ = &bar_menus;
    _ = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .alt_left);
    release(&t, .alt_left);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(keyFocused(&f, "File"));
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(node(&f, .menu, "File") != null);
    clickOn(&t, .{ .x = 300, .y = 250, .w = 10, .h = 10 });
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expect(!barShown(&f));
    try testing.expectEqual(null, node(&f, .menu, "File"));
}

test "the Menu key or Shift+F10 opens a context menu at the focused widget in its area, at its first item" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const Ctx = struct {
        fn build(f: *Ui.Frame, txt: *std.ArrayList(u8)) !?Pick {
            _ = try fieldAt(f, txt);
            const r = try contextMenu(f, @src(), whole, &edit, .{ .label = "Edit" });
            try f.end();
            return r;
        }
    };
    var f = try t.frame(400, 300, 1);
    _ = try Ctx.build(&f, &text);
    clickOn(&t, field_rect);
    f = try t.frame(400, 300, 1);
    _ = try Ctx.build(&f, &text);
    for ([_]Key{ .menu, .f10 }) |k| {
        if (k == .f10) t_ui.keyWith(&t.ui, .f10, .{ .shift = true }) else t_ui.key(&t.ui, .menu);
        f = try t.frame(400, 300, 1);
        _ = try Ctx.build(&f, &text);
        f = try t.frame(400, 300, 1);
        _ = try Ctx.build(&f, &text);
        const m = node(&f, .menu, "Edit").?;
        try testing.expectApproxEqAbs(field_rect.x, m.x, 1);
        // Below the field, or above it when there's no room below.
        try testing.expect(m.y >= field_rect.y + field_rect.h - 1 or m.y + m.h <= field_rect.y + 1);
        try testing.expectEqual(0, highlightedIn(&f, "Edit").?);
        t_ui.key(&t.ui, .escape);
        f = try t.frame(400, 300, 1);
        _ = try Ctx.build(&f, &text);
        f = try t.frame(400, 300, 1);
        _ = try Ctx.build(&f, &text);
        try testing.expectEqual(null, node(&f, .menu, "Edit"));
    }
}

test "the Menu key with the focus outside a context menu's area opens nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const Ctx = struct {
        fn build(f: *Ui.Frame, txt: *std.ArrayList(u8)) !void {
            _ = try fieldAt(f, txt);
            _ = try contextMenu(f, @src(), .{ .x = 0, .y = 0, .w = 150, .h = 150 }, &edit, .{ .label = "Edit" });
            try f.end();
        }
    };
    var f = try t.frame(400, 300, 1);
    try Ctx.build(&f, &text);
    clickOn(&t, field_rect);
    f = try t.frame(400, 300, 1);
    try Ctx.build(&f, &text);
    t_ui.key(&t.ui, .menu);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try Ctx.build(&f, &text);
    }
    try testing.expectEqual(null, node(&f, .menu, "Edit"));
}

test "with a modal dialog up, the menu bar's keys and the Menu key open nothing beneath it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Modal = struct {
        var open = true;
        fn build(f: *Ui.Frame) !void {
            _ = try menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 400, .h = 30 }, &mnemonic_menus, .{});
            _ = try contextMenu(f, @src(), whole, &edit, .{ .label = "Ctx" });
            const dialog = @import("dialog.zig");
            if (try dialog.beginDialog(f, @src(), &open, 200, 120, .{ .title = "Rename" })) |dlg| {
                const r = dlg.rect;
                _ = try @import("button.zig").button(f, @src(), .{ .x = r.x, .y = r.y, .w = 60, .h = 30 }, "OK", .{});
                try dlg.end();
            }
            try f.end();
        }
    };
    var f = try t.frame(400, 300, 1);
    try Modal.build(&f);
    f = try t.frame(400, 300, 1);
    try Modal.build(&f);
    const in_dialog = f.input.?.focused;
    try testing.expect(in_dialog != .none);
    t_ui.keyWith(&t.ui, .e, .{ .alt = true });
    t_ui.key(&t.ui, .f10);
    t_ui.key(&t.ui, .menu);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        try Modal.build(&f);
    }
    try testing.expectEqual(null, node(&f, .menu, "Edit"));
    try testing.expectEqual(null, node(&f, .menu, "Ctx"));
    try testing.expectEqual(in_dialog, f.input.?.focused);
}

test "Alt held as the keyboard leaves the window: its release later doesn't toggle the bar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .alt_left);
    t.ui.addEvent(.keyboard_leave);
    t.ui.addEvent(.keyboard_enter);
    release(&t, .alt_left);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

test "pointing at another title while a keyed menu is open: a choice there gives the keyboard back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    KeyBar.keys_on = true;
    KeyBar.menus_ = &bar_menus;
    const field = try keyBarStart(&t, &text);
    t_ui.key(&t.ui, .f10);
    t_ui.key(&t.ui, .enter);
    var f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    const help = node(&f, .menuitem, "Help").?;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = help.x + help.w / 2, .y = help.y + help.h / 2 } });
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        _ = try KeyBar.build(&f, &text);
    }
    try testing.expect(node(&f, .menu, "Help") != null);
    clickOn(&t, node(&f, .menuitem, "About").?);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(Choice{ .menu = 1, .item = 0 }, (try KeyBar.build(&f, &text)).?);
    f = try t.frame(400, 300, 1);
    _ = try KeyBar.build(&f, &text);
    try testing.expectEqual(field, f.input.?.focused);
}

fn comboExpanded(f: *const Ui.Frame) bool {
    for (f.semantics.nodes.items) |n| if (n.role == .combobox) return n.state.expanded;
    return false;
}

test "review of #480: a dropdown says it's expanded while its choices are open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var selected: usize = 0;
    var f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    try testing.expect(!comboExpanded(&f));
    const box = node(&f, .combobox, "Size").?;
    clickOn(&t, box);
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    try testing.expect(node(&f, .menu, "Size") != null);
    try testing.expect(comboExpanded(&f));
    clickOn(&t, box); // closes it
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    try testing.expectEqual(null, node(&f, .menu, "Size"));
    try testing.expect(!comboExpanded(&f));
}

const view_items = [_]Item{
    .{ .label = "Wrap", .checked = false },
    .{ .label = "Ruler", .checked = true },
    .{ .label = "Plain" },
    .{ .label = "Zoom", .items = &.{ .{ .label = "In" }, .{ .label = "Out" } } },
};

fn viewCtx(f: *Ui.Frame) !?Pick {
    const r = try contextMenu(f, @src(), whole, &view_items, .{ .label = "View" });
    try f.end();
    return r;
}

fn stateOf(f: *const Ui.Frame, role: @import("../core/semantics.zig").Role, name: []const u8) @import("../core/semantics.zig").State {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, name)) return n.state;
    return .{ .disabled = true }; // no such node: matches nothing a test wants
}

test "#465: items that can show a check are checkable, checked or not; a submenu owner has a popup, expandable" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try viewCtx(&f);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try viewCtx(&f);
    const wrap = stateOf(&f, .menuitem, "Wrap");
    try testing.expect(wrap.checkable and !wrap.checked);
    const ruler = stateOf(&f, .menuitem, "Ruler");
    try testing.expect(ruler.checkable and ruler.checked);
    const plain = stateOf(&f, .menuitem, "Plain");
    try testing.expect(!plain.checkable and !plain.has_popup and !plain.expandable);
    const zoom = stateOf(&f, .menuitem, "Zoom");
    try testing.expect(zoom.has_popup and zoom.expandable and !zoom.expanded);
}

test "#465: a menu bar's titles have popups, expanded while theirs is open; a dropdown has one too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    const file = stateOf(&f, .menuitem, "File");
    try testing.expect(file.has_popup and file.expandable and !file.expanded);
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(stateOf(&f, .menuitem, "File").expanded);
    try testing.expect(!stateOf(&f, .menuitem, "Edit").expanded);

    var selected: usize = 0;
    f = try t.frame(400, 300, 1);
    _ = try size(&f, &selected);
    try testing.expect(stateOf(&f, .combobox, "Size").has_popup);
}

test "a menu bar: a title's expanded state is the frame's last word, after hover and Escape" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    const edit_title = node(&f, .menuitem, "Edit").?;
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    // Hovering Edit moves the open menu there: only Edit is expanded.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = edit_title.x + 2, .y = edit_title.y + 2 } });
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expect(!stateOf(&f, .menuitem, "File").expanded);
    try testing.expect(stateOf(&f, .menuitem, "Edit").expanded);
    // Escape closes the menu: no title is expanded.
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try fileBar(&f);
    try testing.expectEqual(null, node(&f, .menu, "Edit"));
    try testing.expect(!stateOf(&f, .menuitem, "Edit").expanded);
}

const action = @import("../core/action.zig");

const acts = [_]action.Action{
    .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) },
    .{ .name = "close", .label = "Close", .enabled = false },
    .{ .name = "wrap", .label = "Wrap Lines", .checked = true },
    .{ .name = "zoom_in", .label = "Zoom In", .shortcut = .ctrl(.equal) },
};

const act_items = [_]Item{
    .{ .action = &acts[0] },
    .{ .action = &acts[1] },
    .{ .action = &acts[2] },
    .{ .label = "Zoom", .items = &.{.{ .action = &acts[3] }} },
};

/// A context menu of actions, then `dispatch`: what it ran.
fn actCtx(f: *Ui.Frame, items: []const Item) ![]const usize {
    _ = try contextMenu(f, @src(), whole, items, .{ .label = "Acts" });
    const ran = try action.dispatch(f, &acts);
    try f.end();
    return ran;
}

fn nodeNamed(f: *const Ui.Frame, name: []const u8) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem and std.mem.eql(u8, n.label, name)) return n;
    return null;
}

test "an action's item shows its label, shortcut and state, and tells screen readers the shortcut" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    const save = nodeNamed(&f, "Save").?;
    try testing.expectEqualStrings("Ctrl+S", save.shortcut);
    try testing.expect(nodeNamed(&f, "Close").?.state.disabled);
    const wrap = nodeNamed(&f, "Wrap Lines").?.state;
    try testing.expect(wrap.checkable and wrap.checked);
    // Plain items' shortcuts reach screen readers too.
    f = try openContext(&t);
    try testing.expectEqualStrings("Ctrl+X", nodeNamed(&f, "Cut").?.shortcut);
}

test "#1037: an action's tooltip describes its menu item, a disabled one's too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const tipped = [_]action.Action{
        .{ .name = "save", .label = "Save", .tooltip = "Save the design" },
        .{ .name = "run", .label = "Run", .enabled = false, .tooltip = "No usable Zig" },
    };
    const items = [_]Item{ .{ .action = &tipped[0] }, .{ .action = &tipped[1] } };
    var f: Ui.Frame = undefined;
    for (0..2) |k| {
        if (k == 1) rightClick(&t, 50, 40);
        f = try t.frame(400, 300, 1);
        _ = try contextMenu(&f, @src(), whole, &items, .{ .label = "Acts" });
        try f.end();
    }
    try testing.expectEqualStrings("Save the design", nodeNamed(&f, "Save").?.description);
    try testing.expectEqualStrings("No usable Zig", nodeNamed(&f, "Run").?.description);
}

test "an action's shortcut is drawn at the right of its item" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var counts: [2]usize = undefined;
    const with = [_]Item{.{ .action = &acts[0] }};
    const without = [_]Item{.{ .label = "Save" }};
    for ([_][]const Item{ &with, &without }, &counts) |items, *n| {
        var f = try t.frame(400, 300, 1);
        _ = try actCtx(&f, items);
        rightClick(&t, 50, 40);
        f = try t.frame(400, 300, 1);
        _ = try actCtx(&f, items);
        n.* = t_ui.glyphs(&f);
        t_ui.key(&t.ui, .escape);
        f = try t.frame(400, 300, 1);
        _ = try actCtx(&f, items);
    }
    try testing.expectEqual(counts[1] + "Ctrl+S".len, counts[0]);
}

test "choosing an action's item runs it once; a disabled action's item runs nothing; a submenu's runs too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    const close_row = nodeNamed(&f, "Close").?.bounds;
    clickOn(&t, nodeNamed(&f, "Save").?.bounds);
    f = try t.frame(400, 300, 1);
    try testing.expectEqualSlices(usize, &.{0}, try actCtx(&f, &act_items));
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(0, (try actCtx(&f, &act_items)).len);

    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    clickOn(&t, close_row);
    f = try t.frame(400, 300, 1);
    try testing.expectEqual(0, (try actCtx(&f, &act_items)).len);
    // Keys: Down skips the disabled Close; Zoom's submenu, its item.
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    for ([_]Key{ .down, .down, .down, .right, .enter }) |k| t_ui.key(&t.ui, k);
    f = try t.frame(400, 300, 1);
    _ = try actCtx(&f, &act_items);
    try testing.expect(nodeNamed(&f, "Zoom In") != null);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expectEqualSlices(usize, &.{3}, try actCtx(&f, &act_items));
}

// #432: menus taller than the room they get scroll, as GTK 4's
// GtkPopoverMenu does (its content in a GtkScrolledWindow).

/// Forty options: far more than a 300 px window holds.
const many = blk: {
    var out: [40][]const u8 = undefined;
    for (&out, 0..) |*o, k| o.* = std.fmt.comptimePrint("Option {d}", .{k});
    break :blk out;
};

/// A dropdown at the window's bottom edge, its options many.
fn tall(f: *Ui.Frame, selected: *usize) !bool {
    const r = try dropdown(f, @src(), .{ .x = 20, .y = 260, .w = 120, .h = 30 }, &many, selected, .{ .label = "Many" });
    try f.end();
    return r;
}

/// Whether the item labeled `name` lies wholly inside the open menu.
fn shown(f: *const Ui.Frame, name: []const u8) bool {
    const m = node(f, .menu, "Many") orelse return false;
    const it = node(f, .menuitem, name) orelse return false;
    return it.y >= m.y and it.y + it.h <= m.y + m.h;
}

fn wheelAt(t: *t_ui.TestUi, x: f32, y: f32, steps: f32) void {
    t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = steps } });
}

test "#432: a menu taller than the window, opened by keys at its bottom edge, fits in it and keeps the highlight in view" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    t_ui.key(&t.ui, .down);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    const m = node(&f, .menu, "Many").?;
    try testing.expect(m.y >= 0 and m.y + m.h <= 260); // above the dropdown, in the window
    try testing.expect(shown(&f, "Option 0"));
    try testing.expect(!shown(&f, "Option 39"));
    // A scrollbar says there is more.
    try testing.expect(node(&f, .scrollbar, "vertical") != null);
    t_ui.key(&t.ui, .end);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    try testing.expectEqual(39, highlighted(&f).?);
    try testing.expect(shown(&f, "Option 39"));
    try testing.expect(!shown(&f, "Option 0"));
    t_ui.key(&t.ui, .down); // wraps to the first
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    try testing.expect(shown(&f, "Option 0"));
    t_ui.key(&t.ui, .up);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(400, 300, 1);
    try testing.expect(try tall(&f, &sel));
    try testing.expectEqual(39, sel);
}

test "#432: a tall menu opens with its current choice in view" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 30;
    var f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    clickOn(&t, node(&f, .combobox, "Many").?);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    try testing.expect(shown(&f, "Option 30"));
}

test "#432: the wheel scrolls a tall menu; a click chooses the item under it, not one scrolled away; rows out of view take none" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    clickOn(&t, node(&f, .combobox, "Many").?);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    const m = node(&f, .menu, "Many").?;
    const first_y = node(&f, .menuitem, "Option 0").?.y;
    wheelAt(&t, m.x + 20, m.y + 40, 2);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    try testing.expect(node(&f, .menuitem, "Option 0").?.y < first_y);
    try testing.expect(!shown(&f, "Option 0"));
    // Scrolled past the end: it stops there.
    wheelAt(&t, m.x + 20, m.y + 40, 100);
    f = try t.frame(400, 300, 1);
    _ = try tall(&f, &sel);
    const last = node(&f, .menuitem, "Option 39").?;
    try testing.expectApproxEqAbs(m.y + m.h - @round(f.theme.spacing.sm), last.y + last.h, 1);
    clickOn(&t, last);
    f = try t.frame(400, 300, 1);
    try testing.expect(try tall(&f, &sel));
    try testing.expectEqual(39, sel);
}

test "#432: a menu that fits draws no scrollbar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try openContext(&t);
    try testing.expectEqual(null, node(&f, .scrollbar, "vertical"));
}

test "#763: popupMenu through widgets: opened by the app, Enter picks its first item, the keys back to the owner" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const widgets = @import("widgets.zig");
    var open = false;
    var owner: Id = .none;
    var picked: ?Pick = null;
    const Run = struct {
        fn frame(tu: *t_ui.TestUi, o: *bool, own: *Id, got: *?Pick) !void {
            var f = try tu.frame(400, 300, 1);
            own.* = f.id(@src(), 0);
            _ = try f.interact(own.*, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, .{ .focus = true });
            if (try widgets.popupMenu(&f, own.*, .{ .x = 10, .y = 10, .w = 1, .h = 20 }, o, &edit, .{ .label = "Actions" })) |p| got.* = p;
            try f.end();
        }
    };
    try Run.frame(&t, &open, &owner, &picked);
    open = true; // a key of the app's, say
    try Run.frame(&t, &open, &owner, &picked);
    try testing.expect(open);
    t.ui.addEvent(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    release(&t, .enter);
    try Run.frame(&t, &open, &owner, &picked);
    try testing.expectEqual(@as(usize, 0), picked.?.item);
    try testing.expect(!open);
    try Run.frame(&t, &open, &owner, &picked);
    try testing.expectEqual(owner, t.ui.input.focused);
}

test "#936: on surfaces of their own each menu says what it is: a menu bar's and a popup menu's dropdown menus, a context menu and its submenu menus, an options menu a combo box's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try fileBar(&f);
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try fileBar(&f);
    try testing.expectEqual(1, f.popup_asks.items.len);
    try testing.expectEqual(popup.Kind.dropdown_menu, f.popup_asks.items[0].kind);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    var open_a = true;
    var open_b = true;
    _ = try popupMenu(&f, f.id(@src(), 0), .{ .x = 0, .y = 0, .w = 40, .h = 20 }, &open_a, &insert, .{});
    _ = try optionsMenu(&f, f.id(@src(), 1), .{ .x = 200, .y = 0, .w = 40, .h = 20 }, &open_b, &.{ "A", "B" }, 0, "Pick");
    try f.end();
    try testing.expectEqual(2, f.popup_asks.items.len);
    try testing.expectEqual(popup.Kind.dropdown_menu, f.popup_asks.items[0].kind);
    try testing.expectEqual(popup.Kind.combo, f.popup_asks.items[1].kind);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try insertCtx(&f);
    rightClick(&t, 50, 40);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try insertCtx(&f);
    hover(&t, node(&f, .menuitem, "Shape").?);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try insertCtx(&f);
    try testing.expectEqual(2, f.popup_asks.items.len);
    for (f.popup_asks.items) |a| try testing.expectEqual(popup.Kind.menu, a.kind);
    // A menu bar's submenu: a menu (GTK 3: only the menu off the bar
    // or the button drops down).
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try subBar(&f);
    clickOn(&t, node(&f, .menuitem, "File").?);
    f = try t.frame(400, 300, 1);
    f.popup_native = true;
    _ = try subBar(&f);
    t_ui.key(&t.ui, .down);
    t_ui.key(&t.ui, .down); // Shape
    t_ui.key(&t.ui, .right);
    for (0..2) |_| {
        f = try t.frame(400, 300, 1);
        f.popup_native = true;
        _ = try subBar(&f);
    }
    try testing.expectEqual(2, f.popup_asks.items.len);
    try testing.expectEqual(popup.Kind.dropdown_menu, f.popup_asks.items[0].kind);
    try testing.expectEqual(popup.Kind.menu, f.popup_asks.items[1].kind);
}
