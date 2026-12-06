// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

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
};

/// The menu `id` while `open`: a popup with `items`, highlighted by the
/// pointer or Up/Down/Home/End, chosen by a click or Enter/Space (which
/// closes it). It takes the keyboard while open and gives it back after.
// ponytail: no scrolling: a menu taller than the window has rows past its
// edge. A scroll view in the popup, keeping the highlight in view, when
// menus that long show up.
fn menuPopup(f: *Ui.Frame, id: Id, open: *bool, items: []const Item, o: Open) !Result {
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
        switch (e.key.key) {
            .down => st.highlight = step(items, st.highlight, 1),
            .up => st.highlight = step(items, st.highlight, -1),
            .home => st.highlight = step(items, null, 1),
            .end => st.highlight = step(items, null, -1),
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
    const in = try popup.beginPopup(f, @src(), open, o.anchor, w, h, .{ .side = o.side, .role = .menu, .label = o.label, .value = value }) orelse {
        f.popId();
        try close(f, id, st, o);
        return .{};
    };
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
    var y = in.y;
    for (items, 0..) |it, k| {
        if (it.separator) {
            const ly = @round(y + sep_h / 2) + 0.5;
            try f.add(.{ .line = .{ .from = .{ .x = in.x, .y = ly }, .to = .{ .x = in.x + in.w, .y = ly }, .width = @max(1, @round(s)), .color = c.border } });
            try f.describe(.{ .role = .separator, .bounds = .{ .x = in.x, .y = y, .w = in.w, .h = sep_h } });
            y += sep_h;
            continue;
        }
        const row: Rect = .{ .x = in.x, .y = y, .w = in.w, .h = row_h };
        y += row_h;
        const item_id = itemId(f, k);
        const i = try f.interact(item_id, row, .{ .click = !it.disabled });
        const has_sub = subs and it.items.len > 0;
        const sub_shown = st.sub == k and st.sub_open;
        try f.describe(.{ .id = if (it.disabled) .none else item_id, .role = .menuitem, .label = it.label, .bounds = row, .disabled = it.disabled, .checked = it.checked orelse false, .expanded = sub_shown });
        if (i.clicked and !it.disabled) {
            if (has_sub) {
                try openSub(f, id, st, k, null, false);
            } else res.chosen = k;
        }
        const lit = st.highlight == k and !it.disabled;
        if (lit) try f.add(.{ .rect = .{ .rect = row, .color = c.accent, .radius = .all(f.theme.radii.sm * s) } });
        const fg: Color = if (it.disabled) c.text_muted else if (lit) c.on_accent else c.text;
        if (it.checked orelse false) try checkMark(f, .{ .x = row.x, .y = row.y, .w = check_w, .h = row_h }, fg);
        const text: Rect = .{ .x = row.x + check_w, .y = row.y, .w = @max(0, row.w - check_w - gap), .h = row_h };
        if (has_sub) {
            try chevron(f, .{ .x = text.x + text.w - gap, .y = row.y, .w = gap, .h = row_h }, fg);
            try label.draw(f, .{ .x = text.x, .y = text.y, .w = @max(0, text.w - 2 * gap), .h = text.h }, it.label, .{ .color = fg });
        } else if (it.shortcut.len > 0) {
            const sw = @ceil(measure.width(f.faces, it.shortcut, f.theme.text.small * s));
            try label.draw(f, text, it.shortcut, .{ .size = f.theme.text.small, .color = if (lit) c.on_accent else c.text_muted, .@"align" = .end });
            try label.draw(f, .{ .x = text.x, .y = text.y, .w = @max(0, text.w - sw - gap), .h = text.h }, it.label, .{ .color = fg });
        } else try label.draw(f, text, it.label, .{ .color = fg });
        // Its submenu, inside this popup: a press in it keeps this open.
        if (st.sub == k and !it.disabled and has_sub) {
            const sid = subId(id, k);
            const r = try menuPopup(f, sid, &st.sub_open, it.items, .{ .anchor = row, .label = it.label, .start = st.sub_start, .focus_back = id, .side = .right, .nested = true });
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
    try popup.endPopup(f);
    f.popId();
    if (enter) if (enter_at) |k| if (k < items.len and !items[k].disabled and !items[k].separator) {
        res.chosen = k;
    };
    if (res.chosen != null) {
        open.* = false;
        try close(f, id, st, o);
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
        if (!items[k].disabled and !items[k].separator) return k;
    }
    return from;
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
        var w = measure.width(f.faces, it.label, f.theme.text.body * s);
        if (it.items.len > 0) w += 2 * gap else if (it.shortcut.len > 0) w += 2 * gap + measure.width(f.faces, it.shortcut, f.theme.text.small * s);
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
    try f.add(.{ .line = .{ .from = .{ .x = cx - 1.5 * u, .y = cy }, .to = .{ .x = cx - 0.5 * u, .y = cy + u }, .width = lw, .color = color } });
    try f.add(.{ .line = .{ .from = .{ .x = cx - 0.5 * u, .y = cy + u }, .to = .{ .x = cx + 1.5 * u, .y = cy - u }, .width = lw, .color = color } });
}

/// A chevron pointing right, centered in `box`: the item opens a submenu.
fn chevron(f: *Ui.Frame, box: Rect, color: Color) !void {
    const u = @round(4 * f.scale);
    const cx = @round(box.x + box.w / 2 - u / 4);
    const cy = @round(box.y + box.h / 2);
    const lw = @max(1, @round(1.5 * f.scale));
    try f.add(.{ .line = .{ .from = .{ .x = cx - u / 2, .y = cy - u }, .to = .{ .x = cx + u / 2, .y = cy }, .width = lw, .color = color } });
    try f.add(.{ .line = .{ .from = .{ .x = cx + u / 2, .y = cy }, .to = .{ .x = cx - u / 2, .y = cy + u }, .width = lw, .color = color } });
}

const ContextState = struct { open: bool = false, at: [2]f32 = .{ 0, 0 } };

/// A menu that a right click in `area` opens at the pointer. Returns the
/// item chosen (and its submenu's item), in the frame it is.
// ponytail: opened by the pointer only; the Menu key and Shift+F10 would
// open it at the focused widget (#339).
pub fn contextMenu(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, area: Rect, items: []const Item, opts: Options) !?Pick {
    const id = f.id(src, opts.key);
    const st = try f.state(ContextState, id);
    // Right presses routed here: not those on an overlay (a dialog, a
    // popup) over the area.
    _ = try f.interact(id, area, .{ .context = true });
    for (f.events, 0..) |e, n| if (e == .pointer_button) {
        const b = e.pointer_button;
        if (b.button == .right and b.pressed and n < f.targets.len and f.targets[n] == id) st.* = .{ .open = true, .at = .{ b.x, b.y } };
    };
    const anchor: Rect = .{ .x = st.at[0], .y = st.at[1], .w = 1, .h = 1 };
    const r = try menuPopup(f, Id.of(id, @src(), 0), &st.open, items, .{ .anchor = anchor, .label = opts.label });
    return .{ .item = r.chosen orelse return null, .sub = r.sub };
}

const DropState = struct { open: bool = false };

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
    try f.describe(.{ .id = id, .role = .combobox, .label = opts.label, .value = current, .bounds = rect });
    // A click toggles it (the open menu leaves its anchor's clicks alone).
    if (common.activated(f, id, i) or common.keyPressed(f, id, i, &.{.down}, false)) st.open = !st.open or !i.clicked;

    const c = f.theme.colors;
    const s = f.scale;
    const radius = f.theme.radii.md * s;
    try f.add(.{ .rect = .{ .rect = rect, .color = if (i.hovered or i.active) c.control_hover else c.control, .radius = .all(radius) } });
    if (i.focused) try common.focusRing(f, rect, radius);
    const pad = @round(f.theme.spacing.md * s);
    const arrow = @round(4 * s);
    try label.draw(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 3 * pad - 2 * arrow), .h = rect.h }, current, .{});
    // A chevron pointing down at the right.
    const ax = rect.x + rect.w - pad - arrow;
    const ay = @round(rect.y + rect.h / 2 - arrow / 2);
    const lw = @max(1, @round(1.5 * s));
    try f.add(.{ .line = .{ .from = .{ .x = ax - arrow, .y = ay }, .to = .{ .x = ax, .y = ay + arrow }, .width = lw, .color = c.text } });
    try f.add(.{ .line = .{ .from = .{ .x = ax, .y = ay + arrow }, .to = .{ .x = ax + arrow, .y = ay }, .width = lw, .color = c.text } });

    const items = try f.arena.alloc(Item, options.len);
    for (options, items, 0..) |o, *it, k| it.* = .{ .label = o, .checked = k == selected.* };
    const r = try menuPopup(f, Id.of(id, @src(), 0), &st.open, items, .{ .anchor = rect, .min_w = rect.w, .label = opts.label, .start = selected.*, .focus_back = id });
    const chosen = r.chosen orelse return false;
    const changed = chosen != selected.*;
    selected.* = chosen;
    return changed;
}

const BarState = struct {
    open: ?usize = null,
    /// Who had the keyboard before a menu opened.
    focus_before: Id = .none,
};

/// A row of menu titles across `rect`, each opening its menu below it:
/// a click opens or closes one; while one is open, pointing at another
/// title or pressing Left or Right opens that one instead. Returns what
/// was chosen, in the frame it is.
// ponytail: no keyboard way into the bar (F10, Alt) until shortcuts are
// the app's to bind (#339).
pub fn menuBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, menus_: []const Menu, opts: Options) !?Choice {
    const id = f.id(src, opts.key);
    const st = try f.state(BarState, id);
    if (st.open) |k| if (k >= menus_.len) {
        st.open = null;
    };
    const was = st.open;
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const c = f.theme.colors;
    try f.beginNode(.{ .id = .none, .role = .menubar, .label = opts.label, .bounds = rect });
    try f.pushId(id);
    const titles = try f.arena.alloc(Rect, menus_.len);
    const moved = if (f.pointer) |pt| if (f.pointer_before) |q| pt.x != q.x or pt.y != q.y else true else false;
    var x = rect.x;
    for (menus_, titles, 0..) |m, *t, k| {
        const w = @ceil(measure.width(f.faces, m.label, f.theme.text.body * s)) + 2 * pad;
        t.* = .{ .x = x, .y = rect.y, .w = @min(w, @max(0, rect.x + rect.w - x)), .h = rect.h };
        x += w;
        const tid = f.id(@src(), k);
        const i = try f.interact(tid, t.*, .{ .click = true });
        try f.describe(.{ .id = tid, .role = .menuitem, .label = m.label, .bounds = t.* });
        if (i.clicked) {
            st.open = if (st.open == k) null else k;
        } else if (i.hovered and moved and st.open != null) st.open = k;
        const lit = st.open == k or i.hovered;
        if (lit) try f.add(.{ .rect = .{ .rect = t.*, .color = if (st.open == k) c.control_hover else c.control, .radius = .all(f.theme.radii.md * s) } });
        try label.draw(f, t.*, m.label, .{ .@"align" = .center });
    }
    f.endNode();
    if (was == null and st.open != null) st.focus_before = f.input.?.focused;
    var chosen: ?Choice = null;
    var was_id: Id = .none;
    for (menus_, titles, 0..) |m, t, k| {
        const mid = f.id(@src(), k);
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
        const r = try menuPopup(f, mid, &open, m.items, .{ .anchor = t, .label = m.label, .focus_back = st.focus_before });
        if (r.chosen) |item| chosen = .{ .menu = k, .item = item, .sub = r.sub };
        if (!open) {
            st.open = null;
        } else if (r.move != 0 and menus_.len > 0) {
            const n: isize = @intCast(menus_.len);
            st.open = @intCast(@mod(@as(isize, @intCast(k)) + r.move, n));
            f.redraw = true; // the menu beside may come before: the next frame builds it

        }
    }
    f.popId();
    if (was != null and st.open == null and chosen == null) giveBack(f, was_id, st.focus_before);
    return chosen;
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
            if (try dialog.beginDialog(f, @src(), &app.open, 200, 120, .{ .title = "Rename" })) |_| try dialog.endDialog(f);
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
