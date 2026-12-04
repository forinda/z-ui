// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A list of rows, any number of them, only those in view built: the
//! command palette's matches, project search's results, a file tree.
//!
//!     var l = try zui.widgets.beginList(f, @src(), rect, items.len, &app.selected, .{ .label = "Files" });
//!     while (l.next()) |row| try zui.widgets.label(f, row.rect, items[row.index], .{});
//!     const r = try l.end();
//!     if (r.activated) |i| app.open(items[i]);
//!
//! Rows are all as tall (`Options.row_h`), so the rows in view come from
//! the scroll offset alone, however long the list. A click selects a
//! row; the list is one Tab stop and, focused, Up and Down move the
//! selection, Page Up and Page Down by a screenful, Home and End to the
//! ends, and the selection is scrolled into view; Enter activates it
//! (WAI-ARIA's listbox).
//!
//! A tree is a list of the rows the caller shows (its open nodes'
//! children, flattened): `Row.disclosure` indents a row by its depth and
//! draws the arrow that opens or closes it, and with `Options.tree`
//! Right and Left ask to open and close the selected row (`Result.expand`,
//! `Result.collapse`); the caller changes its tree.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/listbox/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/treeview/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Scroll = @import("../core/scroll.zig").Scroll;
const Store = @import("../core/store.zig").Store;
const Rect = @import("../render/DrawList.zig").Rect;
const common = @import("common.zig");

pub const Options = struct {
    /// Tells apart lists built by the same call (in a loop).
    key: u64 = 0,
    /// What the list holds, for the semantic tree.
    label: []const u8 = "",
    /// Each row's height in logical pixels; null: the control height.
    row_h: ?f32 = null,
    /// Right and Left open and close rows (`Result.expand`, `.collapse`).
    tree: bool = false,
};

/// What happened to the list this frame.
pub const Result = struct {
    /// The selection moved.
    changed: bool = false,
    /// Enter on the selected row.
    activated: ?usize = null,
    /// Tree: Right on the selected row (open it).
    expand: ?usize = null,
    /// Tree: Left on the selected row (close it).
    collapse: ?usize = null,
    /// Tree: a row's arrow was clicked.
    toggle: ?usize = null,
};

/// A row being built.
pub const Row = struct {
    list: *List,
    index: usize,
    /// Where the row's content goes (after `disclosure`, what's left).
    rect: Rect,
    selected: bool,

    /// Whether a tree row has children, and if they show.
    pub const Node = enum { leaf, closed, open };

    /// Makes the row a tree node at `depth` (0: a root): indents it, draws
    /// its arrow (none for a leaf) and leaves `rect` the content's part.
    /// A click on the arrow is `Result.toggle`.
    pub fn disclosure(r: *Row, depth: usize, node: Node) void {
        const l = r.list;
        const f = l.f;
        const indent = @as(f32, @floatFromInt(@min(depth, 64))) * @round(16 * f.scale);
        const arrow_w = @round(16 * f.scale);
        const arrow: Rect = .{ .x = r.rect.x + indent, .y = r.rect.y, .w = arrow_w, .h = r.rect.h };
        const content_x = @min(arrow.x + arrow.w, r.rect.x + r.rect.w);
        r.rect = .{ .x = content_x, .y = r.rect.y, .w = @max(0, r.rect.x + r.rect.w - content_x), .h = r.rect.h };
        if (node == .leaf) return;
        if (l.press) |p| if (p.row == r.index and p.x >= arrow.x and p.x < arrow.x + arrow.w) {
            l.result.toggle = r.index;
        };
        // A chevron: > closed, v open.
        const cx = arrow.x + arrow.w / 2;
        const cy = arrow.y + arrow.h / 2;
        const d = @round(3 * f.scale);
        const width = @max(1, @round(1.5 * f.scale));
        const color = f.theme.colors.text_muted;
        const ends: [3][2]f32 = if (node == .closed)
            .{ .{ cx - d / 2, cy - d }, .{ cx + d / 2, cy }, .{ cx - d / 2, cy + d } }
        else
            .{ .{ cx - d, cy - d / 2 }, .{ cx, cy + d / 2 }, .{ cx + d, cy - d / 2 } };
        for (0..2) |k| f.add(.{ .line = .{
            .from = .{ .x = ends[k][0], .y = ends[k][1] },
            .to = .{ .x = ends[k + 1][0], .y = ends[k + 1][1] },
            .width = width,
            .color = color,
        } }) catch {};
    }
};

/// A list being built: `next` until null, then `end`. Lives where
/// `beginList` put it (rows point at it).
pub const List = struct {
    f: *Ui.Frame,
    id: Id,
    scroll_id: Id,
    rect: Rect,
    count: usize,
    selected: usize,
    row_h: f32,
    scroll: Scroll,
    bounds: Scroll.Bounds,
    focused: bool,
    /// The next row `next` gives, and the end of those in view.
    at: usize,
    last: usize,
    /// A press on a row this frame (for a tree row's arrow).
    press: ?struct { row: usize, x: f32 } = null,
    /// A row's node is open in the semantic tree.
    in_row: bool = false,
    result: Result = .{},

    /// The next row in view, drawn selected or hovered; null after the last.
    pub fn next(l: *List) ?Row {
        const f = l.f;
        if (l.in_row) {
            f.endNode();
            l.in_row = false;
        }
        if (l.at >= l.last) return null;
        const k = l.at;
        l.at += 1;
        const top = l.rect.y + @as(f32, @floatCast(@as(f64, @floatFromInt(k)) * l.row_h - l.scroll.y));
        const rect: Rect = .{ .x = l.rect.x, .y = top, .w = l.rect.w, .h = l.row_h };
        const selected = k == l.selected;
        const c = f.theme.colors;
        // ponytail: drawing errors (out of memory) end up dropped here, as
        // `next` returns an optional; the frame's next add fails the same way.
        if (selected) {
            f.add(.{ .rect = .{ .rect = rect, .color = if (f.focused and l.focused) c.selection else c.selection_unfocused } }) catch {};
        } else if (f.pointer) |p| if (p.x >= rect.x and p.x < rect.x + rect.w and p.y >= rect.y and p.y < rect.y + rect.h and p.y >= l.rect.y and p.y < l.rect.y + l.rect.h) {
            f.add(.{ .rect = .{ .rect = rect, .color = c.control } }) catch {};
        };
        f.beginNode(.{ .role = .list_item, .bounds = rect, .checked = selected }) catch {};
        l.in_row = true;
        return .{ .list = l, .index = k, .rect = rect, .selected = selected };
    }

    /// Ends the list: its scrollbar, and what happened.
    pub fn end(l: *List) Store.Error!Result {
        const f = l.f;
        if (l.in_row) {
            f.endNode();
            l.in_row = false;
        }
        if (l.focused and l.count > 0) {
            const top = l.rect.y + @as(f32, @floatCast(@as(f64, @floatFromInt(l.selected)) * l.row_h - l.scroll.y));
            const in = @round(2 * f.scale);
            try common.focusRing(f, .{ .x = l.rect.x + in, .y = top + in, .w = @max(0, l.rect.w - 2 * in), .h = @max(0, l.row_h - 2 * in) }, f.theme.radii.sm * f.scale);
        }
        try f.add(.pop_clip);
        try l.scroll.bars(f, l.scroll_id, l.bounds, f.theme.scrollbar());
        f.endNode();
        (try f.state(Scroll, l.scroll_id)).* = l.scroll;
        return l.result;
    }
};

/// Starts a list of `count` rows over `rect`; `selected` is the selected
/// row's index (pulled back inside the list). Takes the keys and clicks
/// of this frame: the rows `next` gives already show their effect.
pub fn beginList(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, count: usize, selected: *usize, opts: Options) Store.Error!List {
    const id = f.id(src, opts.key);
    const scroll_id = Id.of(id, @src(), 0);
    const row_h = @max(1, if (opts.row_h) |h| @round(h * f.scale) else common.controlHeight(f));
    const old = selected.*;
    selected.* = @min(selected.*, count -| 1);
    var scroll = (try f.state(Scroll, scroll_id)).*;
    const bounds: Scroll.Bounds = .{
        .hit = rect,
        .view = rect,
        .content_w = rect.w,
        .content_h = @as(f64, @floatFromInt(count)) * row_h,
        .step = 3 * row_h,
        .bar = @round(10 * f.scale),
    };
    // The scroll region under the list's: wheel events pass down to it.
    try scroll.update(f, scroll_id, bounds);
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });

    var result: Result = .{};
    var press: @FieldType(List, "press") = null;
    var moved = false;
    if (i.clicked and count > 0) {
        const y = @as(f64, i.pressed_at.y - rect.y) + scroll.y;
        const k: usize = @intFromFloat(@max(0, @floor(y / row_h)));
        if (k < count) {
            selected.* = k;
            press = .{ .row = k, .x = i.pressed_at.x };
        }
    }
    const page: usize = @max(1, @as(usize, @intFromFloat(@floor(rect.h / row_h))));
    for (f.events, 0..) |e, n| if (count > 0 and e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        const s = selected.*;
        switch (e.key.key) {
            .down => selected.* = @min(s + 1, count - 1),
            .up => selected.* = s -| 1,
            .page_down => selected.* = @min(s + page, count - 1),
            .page_up => selected.* = s -| page,
            .home => selected.* = 0,
            .end => selected.* = count - 1,
            .enter => result.activated = s,
            .right => if (opts.tree) {
                result.expand = s;
            },
            .left => if (opts.tree) {
                result.collapse = s;
            },
            else => continue,
        }
        moved = true;
    };
    // Keys move the view to the selection; a click is on a row in view.
    if (moved) {
        const top = @as(f64, @floatFromInt(selected.*)) * row_h;
        if (top < scroll.y) scroll.y = top;
        if (top + row_h > scroll.y + rect.h) scroll.y = top + row_h - rect.h;
        scroll.y = std.math.clamp(scroll.y, 0, @max(0, bounds.content_h - rect.h));
    }
    result.changed = selected.* != old and count > 0;

    const first: usize = @intFromFloat(@max(0, @floor(scroll.y / row_h)));
    const last: usize = @min(count, @as(usize, @intFromFloat(@max(0, @ceil((scroll.y + rect.h) / row_h)))));
    try f.beginNode(.{ .id = id, .role = .list, .label = opts.label, .bounds = rect });
    try f.add(.{ .push_clip = rect });
    return .{
        .f = f,
        .id = id,
        .scroll_id = scroll_id,
        .rect = rect,
        .count = count,
        .selected = selected.*,
        .row_h = row_h,
        .scroll = scroll,
        .bounds = bounds,
        .focused = i.focused,
        .at = @min(first, last),
        .last = last,
        .press = press,
        .result = result,
    };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Key = @import("../platform/key.zig").Key;

const view: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
const test_row_h = 20;

/// Builds a list of `count` rows; the indices of the rows built.
fn build(f: *Ui.Frame, count: usize, sel: *usize, opts: Options, built: *std.ArrayList(usize)) !Result {
    built.clearRetainingCapacity();
    var o = opts;
    o.row_h = test_row_h;
    o.label = "Files";
    var l = try beginList(f, @src(), view, count, sel, o);
    while (l.next()) |row| {
        try built.append(testing.allocator, row.index);
        try testing.expectEqual(test_row_h, row.rect.h);
        try testing.expect(row.rect.y + row.rect.h > view.y and row.rect.y < view.y + view.h);
    }
    return l.end();
}

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    sel: usize = 0,
    built: std.ArrayList(usize) = .empty,
    result: Result = .{},

    fn init(x: *Fixture) !void {
        x.* = .{};
        try x.t.init();
    }

    fn deinit(x: *Fixture) void {
        x.built.deinit(testing.allocator);
        x.t.deinit();
    }

    fn frame(x: *Fixture, count: usize, opts: Options) !void {
        var f = try x.t.frame(200, 100, 1);
        x.result = try build(&f, count, &x.sel, opts, &x.built);
        try f.end();
    }
};

test "only the rows in view are built, of a million" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(1_000_000, .{});
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, x.built.items);
    // Scrolled by the wheel: further rows, half of one cut at the top.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 50 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 50, .source = .finger } });
    try x.frame(1_000_000, .{});
    try testing.expectEqualSlices(usize, &.{ 2, 3, 4, 5, 6, 7 }, x.built.items);
}

test "a click selects the row under it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(10, .{});
    t_ui.click(&x.t.ui, 50, 45); // row 2
    try x.frame(10, .{});
    try testing.expectEqual(2, x.sel);
    try testing.expect(x.result.changed);
}

test "focused, the keys move the selection and keep it in view; Enter activates" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(1000, .{});
    t_ui.key(&x.t.ui, .tab); // focus
    try x.frame(1000, .{});
    const steps = [_]struct { Key, usize }{
        .{ .down, 1 }, .{ .down, 2 }, .{ .up, 1 }, .{ .page_down, 6 }, .{ .end, 999 }, .{ .page_up, 994 }, .{ .home, 0 }, .{ .up, 0 },
    };
    for (steps) |s| {
        t_ui.key(&x.t.ui, s[0]);
        try x.frame(1000, .{});
        try testing.expectEqual(s[1], x.sel);
        try testing.expect(std.mem.indexOfScalar(usize, x.built.items, s[1]) != null); // in view
    }
    t_ui.key(&x.t.ui, .enter);
    try x.frame(1000, .{});
    try testing.expectEqual(0, x.result.activated.?);
    // An empty list: nothing to select or activate.
    t_ui.key(&x.t.ui, .enter);
    try x.frame(0, .{});
    try testing.expectEqual(null, x.result.activated);
    try testing.expectEqual(0, x.sel);
}

test "the semantic tree: a list of items, the selected one checked" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.sel = 1;
    var f = try x.t.frame(200, 100, 1);
    _ = try build(&f, 3, &x.sel, .{}, &x.built);
    try f.end();
    var items: usize = 0;
    var list_seen = false;
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .list => {
            list_seen = true;
            try testing.expectEqualStrings("Files", n.label);
        },
        .list_item => {
            try testing.expectEqual(items == 1, n.state.checked);
            items += 1;
        },
        else => {},
    };
    try testing.expect(list_seen);
    try testing.expectEqual(3, items);
}

test "a tree: rows indented by depth, the arrow toggles, Right and Left open and close" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    const depths = [_]usize{ 0, 1, 1 };
    const nodes = [_]Row.Node{ .open, .leaf, .closed };
    var content_x: [3]f32 = undefined;
    var result: Result = .{};
    const S = struct {
        fn frame(tt: *t_ui.TestUi, s: *usize, xs: *[3]f32) !Result {
            var f = try tt.frame(200, 100, 1);
            var l = try beginList(&f, @src(), view, 3, s, .{ .row_h = test_row_h, .tree = true });
            while (l.next()) |row| {
                var r = row;
                r.disclosure(depths[r.index], nodes[r.index]);
                xs[r.index] = r.rect.x;
            }
            const res = try l.end();
            try f.end();
            return res;
        }
    };
    result = try S.frame(&t, &sel, &content_x);
    try testing.expect(content_x[1] > content_x[0]); // deeper, further in
    try testing.expectEqual(content_x[1], content_x[2]);
    // The arrow sits before the content: a click on it toggles that row.
    t_ui.click(&t.ui, content_x[2] - 6, 2.5 * test_row_h);
    result = try S.frame(&t, &sel, &content_x);
    try testing.expectEqual(2, result.toggle.?);
    t_ui.key(&t.ui, .tab);
    result = try S.frame(&t, &sel, &content_x);
    t_ui.key(&t.ui, .right);
    result = try S.frame(&t, &sel, &content_x);
    try testing.expectEqual(sel, result.expand.?);
    t_ui.key(&t.ui, .left);
    result = try S.frame(&t, &sel, &content_x);
    try testing.expectEqual(sel, result.collapse.?);
}
