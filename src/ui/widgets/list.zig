// SPDX-License-Identifier: MIT

//! A list of rows, any number of them, only those in view built: the
//! command palette's matches, project search's results, a file tree.
//!
//!     var l = try zui.widgets.beginList(f, @src(), rect, items.len, &app.selected, .{ .label = "Files" });
//!     while (try l.next()) |row| try zui.widgets.label(f, row.rect, items[row.index], .{});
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
//! `Result.collapse`); the caller changes its tree. With `Options.tree`
//! the list is a `tree` of `treeitem`s in the semantic tree, a row with
//! children `expandable`, and `expanded` while open.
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
const Color = @import("../render/color.zig").Color;

/// How a list is built: which one, what it holds, its rows' height,
/// and whether it's a tree.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// its look (#952) each row's: `background`, `border`, `shadows`
    /// (a selected or hovered row keeps the theme's fill), `outline` the
    /// focused row's ring.
    style: Ui.Style = .{},
    /// Tells apart lists built by the same call (in a loop).
    key: u64 = 0,
    /// What the list holds, for the semantic tree.
    label: []const u8 = "",
    /// Each row's height in logical pixels; null: the control height.
    row_h: ?f32 = null,
    /// Right and Left open and close rows (`Result.expand`, `.collapse`).
    tree: bool = false,
    /// Where a range of rows starts: with one, Shift+click and Shift with
    /// the keys select the rows from it to the selected one; a click or
    /// key without Shift moves it to the selection. Null: one row.
    anchor: ?*usize = null,
    /// How wide the rows are, in logical pixels; wider than the list,
    /// they scroll sideways. Null: as wide as the list.
    content_w: ?f32 = null,
    /// Room left at the top for a header the caller draws (a table's),
    /// in logical pixels: rows start below it.
    header_h: f32 = 0,
    /// Described as a `grid` of `row`s (a table), not a `list`.
    grid: bool = false,
    /// Rows are dragged to new places (`Result.moved`; the caller moves
    /// them): a row held and moved drags, a line shows where it lands.
    /// The drag holds the row by its index: keep the rows' order (and
    /// count) as it is while a drag is on (`Frame.dragged`), or `moved`
    /// may name another row.
    reorder: bool = false,
    /// Takes focus and keys (a Tab stop). Off, only clicks: a list a
    /// field drives (a combobox's), the focus staying in the field.
    focusable: bool = true,
    /// No row is selected, drawn or described: `selected` only names the
    /// row kept in view (a combobox's list before an option is active).
    none_selected: bool = false,
};

/// A row dragged to a new place: `from` is its index now, `to` its
/// index once moved (the rows between shift by one).
pub const Move = struct { from: usize, to: usize };

/// The drag kind of a list's rows: only lists take it, each its own.
const row_kind = "zui/list-row";

/// What a row drag carries: which list, which row.
const RowDrag = extern struct { list: u64, row: u64 };

/// What happened to the list this frame.
pub const Result = struct {
    /// The selection moved (or, with an anchor, its range changed).
    changed: bool = false,
    /// Enter on the selected row.
    activated: ?usize = null,
    /// The row a press went down on (now selected).
    pressed: ?usize = null,
    /// Tree: Right on the selected row: open it, or, already open, select
    /// its first child (the caller knows which; treeview's keys).
    expand: ?usize = null,
    /// Tree: Left on the selected row: close it, or, closed or a leaf,
    /// select its parent.
    collapse: ?usize = null,
    /// Tree: a row's arrow was pressed.
    toggle: ?usize = null,
    /// Reorder: a row was dropped in a new place.
    moved: ?Move = null,
};

/// A row being built.
pub const Row = struct {
    list: *List,
    index: usize,
    /// The whole row; a tree row's content goes where `disclosure` says.
    rect: Rect,
    selected: bool,
    /// The row's semantic node (its index in `Frame.semantics.nodes`).
    node: usize,

    /// The row less the part the vertical scrollbar lies over while the
    /// rows don't all fit: where right-aligned content (a shortcut) goes.
    pub fn inner(r: Row) Rect {
        const l = r.list;
        const bar: f32 = if (l.bounds.content_h > l.rect.h) l.bounds.bar else 0;
        const right = @min(r.rect.x + r.rect.w, l.rect.x + l.rect.w - bar);
        return .{ .x = r.rect.x, .y = r.rect.y, .w = @max(0, right - r.rect.x), .h = r.rect.h };
    }

    /// Whether a tree row has children, and if they show.
    pub const Node = enum { leaf, closed, open };

    /// Makes the row a tree node at `depth` (0: a root): indents it and
    /// draws its arrow (none for a leaf); returns the content's part of
    /// the row. A press on the arrow is `Result.toggle`.
    pub fn disclosure(r: Row, depth: usize, node: Node) error{OutOfMemory}!Rect {
        const l = r.list;
        const f = l.f;
        const indent = @as(f32, @floatFromInt(@min(depth, 64))) * @round(16 * f.scale);
        const arrow_w = @round(16 * f.scale);
        const arrow: Rect = .{ .x = r.rect.x + indent, .y = r.rect.y, .w = arrow_w, .h = r.rect.h };
        const content_x = @min(arrow.x + arrow.w, r.rect.x + r.rect.w);
        const content: Rect = .{ .x = content_x, .y = r.rect.y, .w = @max(0, r.rect.x + r.rect.w - content_x), .h = r.rect.h };
        if (node == .leaf) return content;
        const row_node = &f.semantics.nodes.items[r.node];
        row_node.state.expandable = true;
        row_node.state.expanded = node == .open;
        if (l.press) |p| if (p.row == r.index and p.x >= arrow.x and p.x < arrow.x + arrow.w) {
            l.result.toggle = r.index;
        };
        // A chevron: > closed, v open.
        try common.chevron(f, arrow.x + arrow.w / 2, arrow.y + arrow.h / 2, if (node == .open) 1 else 0, f.theme.colors.text_muted);
        return content;
    }
};

/// A list being built: `next` until null, then `end`. Lives where
/// `beginList` put it (rows point at it).
pub const List = struct {
    f: *Ui.Frame,
    /// The list's style (`Options.style`), begun by `beginList` (#952);
    /// each row's look is its own in the row's state (#953).
    style: Ui.Style = .{},
    styled: ?common.Styled = null,
    /// The row being built's style, in its state.
    row_style: ?common.Styled = null,
    /// A press is held on the list.
    active: bool = false,
    id: Id,
    scroll_id: Id,
    rect: Rect,
    count: usize,
    selected: usize,
    grid: bool,
    tree: bool,
    /// How wide each row is (pixels).
    row_w: f32,
    /// The rows selected: from `low` to `high`, both in.
    low: usize,
    high: usize,
    row_h: f32,
    scroll: Scroll,
    bounds: Scroll.Bounds,
    focused: bool,
    hovered: bool,
    /// The first row in view, and how far its top is above the list's.
    first: usize,
    offset: f32,
    /// The next row `next` gives, and the end of those in view.
    at: usize,
    last: usize,
    /// A press on a row this frame (for a tree row's arrow).
    press: ?struct { row: usize, x: f32 } = null,
    /// A row's node is open in the semantic tree.
    in_row: bool = false,
    /// Reorder: the gap (0 to `count`) a dragged row would land in.
    gap: ?usize = null,
    result: Result = .{},

    /// The next row in view, drawn selected or hovered; null after the last.
    pub fn next(l: *List) error{OutOfMemory}!?Row {
        const f = l.f;
        l.endRow();
        if (l.at >= l.last) return null;
        const k = l.at;
        l.at += 1;
        const rect: Rect = .{ .x = l.rect.x - @as(f32, @floatCast(l.scroll.x)), .y = l.top(k), .w = l.row_w, .h = l.row_h };
        const selected = k >= l.low and k <= l.high;
        var under = false;
        if (l.hovered) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| if (p.x >= rect.x and p.x < rect.x + rect.w and p.y >= rect.y and p.y < rect.y + rect.h and p.y >= l.rect.y and p.y < l.rect.y + l.rect.h) {
            under = true;
        };
        // Its style in its state (#953): chosen is checked; the row the
        // keyboard is on focused.
        const part = try common.beginPart(f, .of(l.id, @src(), k), rect, l.style, .{
            .hover = under,
            .pressed = under and l.active,
            .checked = selected,
            .focused = k == l.selected and l.focused and f.focusVisible(),
        });
        l.row_style = part;
        const c = f.theme.colors;
        var fill: ?Color = null;
        if (selected) {
            fill = if (f.focused and l.focused) c.selection else c.selection_unfocused;
        } else if (under) fill = c.control;
        try common.paintBox(f, rect, .{}, part.look.unless(fill != null), fill);
        try f.beginNode(.{ .role = if (l.grid) .row else if (l.tree) .treeitem else .list_item, .bounds = rect, .selected = selected });
        l.in_row = true;
        const open = f.semantics.open.items;
        return .{ .list = l, .index = k, .rect = rect, .selected = selected, .node = open[open.len - 1] };
    }

    /// Where row `k` (in view, or the selection) starts on screen. Rows
    /// are placed from the first in view, so even a list too long for an
    /// f64 to tell its rows apart lays out the ones it shows evenly.
    fn top(l: *const List, k: usize) f32 {
        const from_first: f32 = if (k >= l.first) @floatFromInt(@min(k - l.first, 1 << 20)) else -@as(f32, @floatFromInt(@min(l.first - k, 1 << 20)));
        return l.rect.y + from_first * l.row_h - l.offset;
    }

    /// The row built last: its node, then its style.
    fn endRow(l: *List) void {
        if (l.in_row) {
            // Named by the first label built in it, when nothing named it
            // (#1018): a screen reader reads the item, not its parts.
            const sem = &l.f.semantics;
            const at = sem.open.items[sem.open.items.len - 1];
            const nodes = sem.nodes.items;
            if (nodes[at].label.len == 0) for (nodes[at + 1 ..]) |n| {
                if ((n.role == .label or n.role == .heading) and n.label.len > 0) {
                    nodes[at].label = n.label;
                    break;
                }
            };
            l.f.endNode();
            l.in_row = false;
        }
        if (l.row_style) |p| p.end();
        l.row_style = null;
    }

    /// Ends the list: its scrollbar, and what happened. Call it once,
    /// even when building the rows failed: it ends `Options.style`.
    pub fn end(l: *List) Store.Error!Result {
        const f = l.f;
        defer if (l.styled) |st| st.end(); // beginList's style
        l.endRow();
        if (l.gap) |g| {
            const y = if (g < l.count) l.top(g) else l.top(l.count - 1) + l.row_h;
            const thick = @max(2, @round(2 * f.scale));
            try f.draw(.{ .rect = .{ .bounds = .{ .x = l.rect.x, .y = @round(y - thick / 2), .w = l.rect.w, .h = thick }, .color = f.theme.colors.accent } });
        }
        if (l.focused and l.count > 0) {
            const y = l.top(l.selected);
            const in = @round(2 * f.scale);
            // The selected row's ring, as its focused state says.
            const ring = common.Look.of(f, l.style.resolve(.{ .focused = f.focusVisible(), .checked = l.low <= l.selected and l.selected <= l.high }).style).outline;
            try common.focusOutline(f, .{ .x = l.rect.x + in, .y = y + in, .w = @max(0, l.rect.w - 2 * in), .h = @max(0, l.row_h - 2 * in) }, f.theme.radii.sm * f.scale, ring);
        }
        f.popInputClip();
        try f.draw(.pop_clip);
        f.endNode();
        try l.scroll.bars(f, l.scroll_id, l.bounds, f.theme.scrollbar());
        (try f.state(Scroll, l.scroll_id)).* = l.scroll;
        return l.result;
    }
};

/// Starts a list of `count` rows over `rect`; `selected` is the selected
/// row's index (pulled back inside the list). Takes the keys and clicks
/// of this frame: the rows `next` gives already show their effect.
pub fn beginList(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect_in: Rect, count: usize, selected: *usize, opts: Options) Store.Error!List {
    // The style holds for the rows built until `end`, which pops it.
    const sty = try common.beginStyled(f, .none, rect_in, opts.style, .{}, .{ .text = &.{ .text, .text_muted } });
    errdefer sty.end();
    const whole: Rect = .{ .x = rect_in.x, .y = rect_in.y, .w = @max(0, rect_in.w), .h = @max(0, rect_in.h) };
    // The rows' part: below the header, if any.
    const header = @min(whole.h, @max(0, @round(opts.header_h * f.scale)));
    const rect: Rect = .{ .x = whole.x, .y = whole.y + header, .w = whole.w, .h = whole.h - header };
    const row_w = if (opts.content_w) |w| @max(rect.w, @round(w * f.scale)) else rect.w;
    const id = f.id(src, opts.key);
    const scroll_id = Id.of(id, @src(), 0);
    const row_h = @max(1, if (opts.row_h) |h| @round(h * f.scale) else common.controlHeight(f));
    const old = selected.*;
    const old_anchor = if (opts.anchor) |a| a.* else 0;
    selected.* = @min(selected.*, count -| 1);
    var scroll = (try f.state(Scroll, scroll_id)).*;
    const bounds: Scroll.Bounds = .{
        .hit = rect,
        .view = rect,
        .content_w = row_w,
        .content_h = @as(f64, @floatFromInt(count)) * row_h,
        .step = 3 * row_h,
        .bar = @round(10 * f.scale),
    };
    // The scroll region under the list's: wheel events pass down to it.
    try scroll.update(f, scroll_id, bounds);
    const i = try f.interact(id, rect, .{ .click = true, .focus = opts.focusable });

    var result: Result = .{};
    var press: @FieldType(List, "press") = null;
    // A selection the caller moved since last frame (keys in a field
    // above, a folder folded) is brought into view, as keys here do; so
    // is the one a field's list first shows with (a combobox opened on
    // its value, #845).
    const seen = try f.state(?usize, Id.of(id, @src(), 1));
    var moved = if (seen.*) |was| was != selected.* else !opts.focusable and selected.* > 0;
    // On the press, as list boxes do: where it went down is known only then.
    // In the space the list is laid out in (review of #997: a transform).
    if (i.pressed and count > 0) if (f.layoutPoint(i.pressed_at)) |at| {
        const k = index(@floor((@as(f64, at.y - rect.y) + scroll.y) / row_h), count);
        if (k < count) {
            selected.* = k;
            press = .{ .row = k, .x = at.x };
            result.pressed = k;
            if (opts.anchor) |a| if (!pressShift(f)) {
                a.* = k;
            };
        }
    };
    const page: usize = @max(1, @as(usize, @intFromFloat(@floor(rect.h / row_h))));
    for (f.events, 0..) |e, n| if (count > 0 and e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        const s = selected.*;
        switch (e.key.sym) {
            .down => selected.* = @min(s + 1, count - 1),
            .up => selected.* = s -| 1,
            .page_down => selected.* = s + @min(page, count - 1 - s),
            .page_up => selected.* = s -| page,
            .home => selected.* = 0,
            .end => selected.* = count - 1,
            // Once per press: holding these doesn't repeat them.
            .enter => if (e.key.repeat) continue else {
                result.activated = s;
            },
            .right => if (!opts.tree or e.key.repeat) continue else {
                result.expand = s;
            },
            .left => if (!opts.tree or e.key.repeat) continue else {
                result.collapse = s;
            },
            else => continue,
        }
        moved = true;
        // A move without Shift starts the range over; Enter and the
        // tree's keys leave it.
        const moves = switch (e.key.sym) {
            .enter, .right, .left => false,
            else => true,
        };
        if (opts.anchor) |a| if (moves and !m.shift) {
            a.* = selected.*;
        };
    };
    // Keys move the view to the selection; a press is on a row in view.
    // No room for a row yet (a first frame laid out short): later.
    const room = rect.h >= row_h;
    if (moved and room) {
        const y = @as(f64, @floatFromInt(selected.*)) * row_h;
        if (y < scroll.y) scroll.y = y;
        if (y + row_h > scroll.y + rect.h) scroll.y = y + row_h - rect.h;
        scroll.y = std.math.clamp(scroll.y, 0, @max(0, bounds.content_h - rect.h));
    }
    // Reorder: the row pressed drags (kept from the press: keys may move
    // the selection before the drag begins); the list takes its own
    // rows' drags, between two rows.
    var gap: ?usize = null;
    if (opts.reorder and count > 0) {
        const held_row = try f.state(?usize, Id.of(id, @src(), 2));
        if (press) |p| held_row.* = p.row;
        const row = @min(held_row.* orelse selected.*, count - 1);
        const mine: RowDrag = .{ .list = @backingInt(id), .row = row };
        // Only a press on a row arms a drag (not one below the last).
        var held = i;
        if (press == null) held.pressed = false;
        _ = try f.dragSource(id, held, .{ .kind = row_kind, .data = std.mem.asBytes(&mine) });
        // Another list's rows aren't taken: not even shown as taken.
        const ours = if (f.dragged()) |p| p.data.len == @sizeOf(RowDrag) and std.mem.eql(u8, p.kind, row_kind) and std.mem.bytesToValue(RowDrag, p.data).list == @backingInt(id) else false;
        if (ours) if (f.dropTarget(rect, &.{row_kind})) |d| {
            const r = std.mem.bytesToValue(RowDrag, d.payload.data);
            if (r.row < count) {
                const g = index(@round((@as(f64, d.at.y - rect.y) + scroll.y) / row_h), count);
                gap = g;
                if (d.dropped) {
                    gap = null;
                    const from: usize = @intCast(r.row);
                    const to = if (g > from) g - 1 else g;
                    if (to != from) {
                        result.moved = .{ .from = from, .to = to };
                        selected.* = to;
                        if (opts.anchor) |a| a.* = to;
                    }
                }
            }
        };
    }
    result.changed = selected.* != old;
    if (opts.anchor) |a| if (@min(a.*, count -| 1) != old_anchor) {
        result.changed = true;
    };
    if (room or !moved) seen.* = selected.*;
    const anchor = if (opts.anchor) |a| blk: {
        a.* = @min(a.*, count -| 1);
        break :blk a.*;
    } else selected.*;
    // None selected: an empty range (low past high).
    const low, const high = if (opts.none_selected) .{ 1, 0 } else .{ @min(anchor, selected.*), @max(anchor, selected.*) };

    // ponytail: past 2^53 / row_h rows an f64 offset can't name every
    // row; scrolling there moves in steps of several rows.
    const first = index(@floor(scroll.y / row_h), count);
    const offset: f32 = @floatCast(scroll.y - @as(f64, @floatFromInt(first)) * row_h);
    const in_view: usize = @intFromFloat(@ceil((rect.h + @max(0, offset)) / row_h));
    const last = first + @min(in_view, count - first);
    try f.beginNode(.{ .id = id, .role = if (opts.grid) .grid else if (opts.tree) .tree else .list, .label = opts.label, .bounds = whole });
    try f.draw(.{ .push_clip = rect });
    // #1124: the rows' regions and nodes held to it too, as drawing is: a row
    // partly in view takes no pointer past the list, and screen readers are
    // told its shown part (`Node.shown`).
    try f.pushInputClip(rect);
    return .{
        .f = f,
        .style = opts.style,
        .styled = sty,
        .active = i.active,
        .id = id,
        .scroll_id = scroll_id,
        .rect = rect,
        .count = count,
        .selected = selected.*,
        .grid = opts.grid,
        .tree = opts.tree,
        .row_w = row_w,
        .low = low,
        .high = high,
        .row_h = row_h,
        .scroll = scroll,
        .bounds = bounds,
        .focused = i.focused,
        .hovered = i.hovered,
        .first = first,
        .offset = offset,
        .at = first,
        .last = last,
        .press = press,
        .gap = gap,
        .result = result,
    };
}

/// Whether Shift was held for this frame's left press.
fn pressShift(f: *const Ui.Frame) bool {
    var shift = false;
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left) {
        shift = e.pointer_button.mods.shift;
    };
    return shift;
}

/// A row index from an f64, at most `count` (none, NaN and below 0: 0).
fn index(x: f64, count: usize) usize {
    if (!(x > 0)) return 0;
    if (x >= @as(f64, @floatFromInt(count))) return count;
    return @intFromFloat(x);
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
    while (try l.next()) |row| {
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

test "#465: a tree list is a tree of tree items; folders say whether they are open" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 2;
    var f = try t.frame(200, 100, 1);
    var l = try beginList(&f, @src(), view, 3, &sel, .{ .row_h = test_row_h, .tree = true, .label = "Files" });
    const kinds = [_]Row.Node{ .open, .leaf, .closed };
    while (try l.next()) |row| _ = try row.disclosure(0, kinds[row.index]);
    _ = try l.end();
    try f.end();
    var rows: usize = 0;
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .tree => try testing.expectEqualStrings("Files", n.label),
        .treeitem => {
            try testing.expectEqual(rows == 2, n.state.selected);
            try testing.expectEqual(kinds[rows] != .leaf, n.state.expandable);
            try testing.expectEqual(kinds[rows] == .open, n.state.expanded);
            rows += 1;
        },
        .list, .list_item => return error.TestNotATree,
        else => {},
    };
    try testing.expectEqual(3, rows);
}

test "#1018: a row's item is named by the first label built in it; one named already keeps its name" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(200, 100, 1);
    var l = try beginList(&f, @src(), view, 3, &sel, .{ .row_h = test_row_h, .tree = true, .label = "Layers" });
    const names = [_][]const u8{ "Frame 1", "Rectangle", "" };
    while (try l.next()) |row| {
        _ = try row.disclosure(0, .leaf);
        if (names[row.index].len > 0) try @import("label.zig").label(&f, row.rect, names[row.index], .{});
    }
    _ = try l.end();
    try f.end();
    var got: [3][]const u8 = undefined;
    var rows: usize = 0;
    for (f.semantics.nodes.items) |n| if (n.role == .treeitem) {
        got[rows] = n.label;
        rows += 1;
    };
    try testing.expectEqual(3, rows);
    try testing.expectEqualStrings("Frame 1", got[0]);
    try testing.expectEqualStrings("Rectangle", got[1]);
    // Nothing in it to name it: left for the audit to find.
    try testing.expectEqualStrings("", got[2]);
}

test "#1046 review: a row holding only a heading label is named by it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(200, 100, 1);
    var l = try beginList(&f, @src(), view, 1, &sel, .{ .row_h = test_row_h, .label = "Sections" });
    while (try l.next()) |row| try @import("label.zig").label(&f, row.rect, "Network", .{ .role = .heading });
    _ = try l.end();
    try f.end();
    for (f.semantics.nodes.items) |n| if (n.role == .list_item) try testing.expectEqualStrings("Network", n.label);
}

test "disclosure marks the row's node, even with a group begun inside the row" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(200, 100, 1);
    var l = try beginList(&f, @src(), view, 1, &sel, .{ .row_h = test_row_h, .tree = true });
    while (try l.next()) |row| {
        try f.beginNode(.{ .role = .group, .bounds = row.rect });
        _ = try row.disclosure(0, .closed);
        f.endNode();
    }
    _ = try l.end();
    try f.end();
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .treeitem => try testing.expect(n.state.expandable),
        .group => try testing.expect(!n.state.expandable),
        else => {},
    };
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
    try testing.expectEqual(2, x.result.pressed.?);
    // Again: no change, but a press all the same.
    t_ui.click(&x.t.ui, 50, 45);
    try x.frame(10, .{});
    try testing.expect(!x.result.changed);
    try testing.expectEqual(2, x.result.pressed.?);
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

test "the semantic tree: a list of items, the selected one selected" {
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
            try testing.expectEqual(items == 1, n.state.selected);
            try testing.expect(!n.state.checked);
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
            while (try l.next()) |row| {
                xs[row.index] = (try row.disclosure(depths[row.index], nodes[row.index])).x;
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

test "a press selects its row even when the release comes in a later frame" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(10, .{});
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 65 } });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 65 } });
    try x.frame(10, .{});
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 65 } });
    try x.frame(10, .{});
    try testing.expectEqual(3, x.sel);
}

test "review of #997: a list moved by a transform selects and hovers the row drawn under the pointer" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var built: std.ArrayList(usize) = .empty;
    defer built.deinit(testing.allocator);
    var hovered: ?f32 = null;
    for (0..3) |k| {
        if (k == 1) {
            // Row 1 is drawn at 120..140 down.
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 110, .y = 125 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 110, .y = 125 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 110, .y = 125 } });
        }
        var f = try t.frame(300, 300, 1);
        try f.pushTransform(.translation(100, 100));
        var l = try beginList(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 60 }, 3, &sel, .{ .row_h = test_row_h });
        while (try l.next()) |_| {}
        _ = try l.end();
        try f.popTransform();
        try f.end();
        // The hovered row's fill (row 1 is selected: row 2 then).
        hovered = null;
        for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.control) and c.rect.bounds.w == 100) {
            hovered = c.rect.bounds.y;
        };
        if (k == 1) {
            try testing.expectEqual(1, sel);
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 110, .y = 145 } });
        }
    }
    try testing.expectEqual(1, sel);
    try testing.expectEqual(@as(?f32, 40), hovered);
}

test "odd sizes don't panic: a negative height, the most rows there can be" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(200, 100, 1);
    var l = try beginList(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = -5 }, 10, &sel, .{});
    while (try l.next()) |_| return error.TestUnexpectedRow;
    _ = try l.end();
    try f.end();
    for (0..3) |_| {
        t_ui.key(&t.ui, .tab);
        t_ui.key(&t.ui, .end);
        f = try t.frame(200, 100, 1);
        l = try beginList(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 100 }, std.math.maxInt(usize), &sel, .{});
        while (try l.next()) |_| {}
        _ = try l.end();
        try f.end();
    }
    try testing.expectEqual(std.math.maxInt(usize) - 1, sel);
}

test "held Enter activates once; Right and Left do nothing in a plain list" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(100, .{});
    t_ui.key(&x.t.ui, .tab);
    try x.frame(100, .{});
    x.t.ui.addEvent(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true, .repeat = true } });
    try x.frame(100, .{});
    try testing.expectEqual(null, x.result.activated);
    // Scrolled away from the selection: Right and Left leave the view be.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 50 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 400, .source = .finger } });
    try x.frame(100, .{});
    t_ui.key(&x.t.ui, .right);
    t_ui.key(&x.t.ui, .left);
    try x.frame(100, .{});
    try testing.expectEqual(20, x.built.items[0]);
}

test "rows don't light up under the pointer when something covers the list" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 4; // not the row under the pointer (2)
    const control = @import("../core/theme.zig").Theme.dark.colors.control;
    for (0..2) |_| {
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 50 } });
        var f = try t.frame(200, 100, 1);
        var l = try beginList(&f, @src(), view, 10, &sel, .{ .row_h = test_row_h });
        while (try l.next()) |_| {}
        _ = try l.end();
        // A cover over the list, as a popup is.
        _ = try f.interact(f.id(@src(), 0), view, .{ .click = true, .block = true });
        for (f.list.commands.items) |c| if (c == .rect and c.rect.bounds.y == 2 * test_row_h and std.meta.eql(c.rect.color, control)) return error.TestRowLit;
        try f.end();
    }
}

test "a selection moved by the caller (a field's keys, a tree folding) is brought into view" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(1000, .{});
    x.sel = 500;
    try x.frame(1000, .{});
    try testing.expect(std.mem.indexOfScalar(usize, x.built.items, 500) != null);
    // The wheel still scrolls away from it: only a change brings it back.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 50 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 200, .source = .finger } });
    try x.frame(1000, .{});
    try testing.expect(std.mem.indexOfScalar(usize, x.built.items, 500) == null);
}

test "a selection pulled back because the list emptied is a change" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.sel = 7;
    try x.frame(10, .{});
    try x.frame(0, .{});
    try testing.expectEqual(0, x.sel);
    try testing.expect(x.result.changed);
    try testing.expectEqual(null, x.result.activated);
}

test "with an anchor, Shift+click and Shift+arrows select a range; a plain move starts over" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var anchor: usize = 0;
    var picked: std.ArrayList(usize) = .empty;
    defer picked.deinit(testing.allocator);
    const B = struct {
        fn build(f: *Ui.Frame, s: *usize, a: *usize, out: *std.ArrayList(usize)) !void {
            out.clearRetainingCapacity();
            var l = try beginList(f, @src(), view, 10, s, .{ .row_h = test_row_h, .anchor = a });
            while (try l.next()) |row| if (row.selected) try out.append(testing.allocator, row.index);
            _ = try l.end();
            try f.end();
        }
    };
    var f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    t_ui.click(&t.ui, 50, 25); // row 1
    f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 65, .mods = .{ .shift = true } } }); // row 3
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 65, .mods = .{ .shift = true } } });
    f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, picked.items);
    try testing.expectEqual(1, anchor);
    try testing.expectEqual(3, sel);
    t_ui.keyWith(&t.ui, .down, .{ .shift = true });
    f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4 }, picked.items);
    t_ui.keyWith(&t.ui, .up, .{ .shift = true });
    t_ui.keyWith(&t.ui, .up, .{ .shift = true });
    t_ui.keyWith(&t.ui, .up, .{ .shift = true });
    t_ui.keyWith(&t.ui, .up, .{ .shift = true }); // past the anchor: the range turns over
    f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, picked.items);
    t_ui.key(&t.ui, .down);
    f = try t.frame(200, 100, 1);
    try B.build(&f, &sel, &anchor, &picked);
    try testing.expectEqualSlices(usize, &.{1}, picked.items);
    try testing.expectEqual(1, anchor);
}

test "reorder: a row dragged between two others says where it moves; a gap line shows where" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 25 } }); // row 1
    try x.frame(10, .{ .reorder = true });
    try testing.expectEqual(1, x.sel);
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 78 } }); // near the gap above row 4
    var f = try x.t.frame(200, 100, 1);
    x.result = try build(&f, 10, &x.sel, .{ .reorder = true }, &x.built);
    try testing.expect(f.dragged() != null);
    var line_y: ?f32 = null;
    for (f.list.commands.items) |c| if (c == .rect and c.rect.bounds.h <= 2 and c.rect.bounds.w == view.w) {
        line_y = c.rect.bounds.y;
    };
    try f.end();
    try testing.expect(line_y != null and @abs(line_y.? - 80) <= 2);
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 78 } });
    try x.frame(10, .{ .reorder = true });
    try testing.expectEqual(@as(?Move, .{ .from = 1, .to = 3 }), x.result.moved);
    try testing.expectEqual(3, x.sel); // the selection follows the row
    // Dropped where it was: no move.
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 65 } }); // row 3
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 75 } });
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 75 } });
    try x.frame(10, .{ .reorder = true });
    try testing.expectEqual(null, x.result.moved);
}

test "reorder: a press below the last row drags nothing" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(3, .{ .reorder = true }); // rows 0..2 at y 0..60; row 0 selected
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 90 } }); // empty
    try x.frame(3, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 40 } });
    var f = try x.t.frame(200, 100, 1);
    x.result = try build(&f, 3, &x.sel, .{ .reorder = true }, &x.built);
    try testing.expectEqual(null, f.dragged());
    try f.end();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 40 } });
    try x.frame(3, .{ .reorder = true });
    try testing.expectEqual(null, x.result.moved);
}

test "reorder: the row pressed drags, though keys moved the selection before the drag began" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 25 } }); // row 1
    try x.frame(10, .{ .reorder = true });
    t_ui.key(&x.t.ui, .down); // selection: row 2
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 78 } });
    try x.frame(10, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 50, .y = 78 } });
    try x.frame(10, .{ .reorder = true });
    try testing.expectEqual(@as(?Move, .{ .from = 1, .to = 3 }), x.result.moved);
}

test "reorder: another list's row over this one isn't taken (the cursor says no)" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sa: usize = 0;
    var sb: usize = 0;
    const Two = struct {
        fn build(f: *Ui.Frame, a: *usize, b: *usize) !void {
            var la = try beginList(f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 100 }, 5, a, .{ .row_h = test_row_h, .reorder = true, .key = 1 });
            while (try la.next()) |_| {}
            _ = try la.end();
            var lb = try beginList(f, @src(), .{ .x = 100, .y = 0, .w = 100, .h = 100 }, 5, b, .{ .row_h = test_row_h, .reorder = true, .key = 2 });
            while (try lb.next()) |_| {}
            _ = try lb.end();
        }
    };
    var f = try t.frame(200, 100, 1);
    try Two.build(&f, &sa, &sb);
    try f.end();
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 25 } });
    f = try t.frame(200, 100, 1);
    try Two.build(&f, &sa, &sb);
    try f.end();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 150, .y = 25 } });
    f = try t.frame(200, 100, 1);
    try Two.build(&f, &sa, &sb);
    try f.end();
    try testing.expect(f.dragged() != null);
    try testing.expectEqual(.no_drop, f.cursor);
}

test "reorder: the gap after the last row of the longest list a usize counts" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    const n = std.math.maxInt(usize);
    x.sel = n - 1;
    try x.frame(n, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 5 } });
    try x.frame(n, .{ .reorder = true });
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 40 } });
    try x.frame(n, .{ .reorder = true });
}

test "#427: a list a field drives takes no focus: a click picks a row, the field keeps the keys, Tab passes it by" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var field: Id = .none;
    var after: Id = .none;
    var pressed: ?usize = null;
    const Build = struct {
        fn run(tu: *t_ui.TestUi, s: *usize, fld: *Id, aft: *Id, p: *?usize) !void {
            var f = try tu.frame(200, 200, 1);
            fld.* = f.id(@src(), 0);
            _ = try f.interact(fld.*, .{ .x = 0, .y = 150, .w = 100, .h = 20 }, .{ .click = true, .focus = true });
            var l = try beginList(&f, @src(), view, 5, s, .{ .row_h = test_row_h, .focusable = false });
            while (try l.next()) |_| {}
            p.* = (try l.end()).pressed;
            aft.* = f.id(@src(), 1);
            _ = try f.interact(aft.*, .{ .x = 100, .y = 150, .w = 100, .h = 20 }, .{ .click = true, .focus = true });
            try f.end();
        }
    };
    try Build.run(&t, &sel, &field, &after, &pressed);
    t_ui.click(&t.ui, 10, 160); // the field
    try Build.run(&t, &sel, &field, &after, &pressed);
    try testing.expectEqual(field, t.ui.input.focused);
    t_ui.click(&t.ui, 50, 45); // row 2
    try Build.run(&t, &sel, &field, &after, &pressed);
    try testing.expectEqual(2, pressed.?);
    try testing.expectEqual(field, t.ui.input.focused);
    t_ui.key(&t.ui, .tab);
    try Build.run(&t, &sel, &field, &after, &pressed);
    try testing.expectEqual(after, t.ui.input.focused);
}

test "#427: with none_selected no row is drawn or described selected, yet the one named is kept in view" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var built: std.ArrayList(usize) = .empty;
    defer built.deinit(testing.allocator);
    for (0..2) |k| {
        if (k == 1) sel = 8; // moved by the field's keys
        built.clearRetainingCapacity();
        var f = try t.frame(200, 100, 1);
        var l = try beginList(&f, @src(), view, 10, &sel, .{ .row_h = test_row_h, .none_selected = true });
        while (try l.next()) |row| {
            try testing.expect(!row.selected);
            try built.append(testing.allocator, row.index);
        }
        _ = try l.end();
        try f.end();
        for (f.semantics.nodes.items) |n| try testing.expect(!n.state.selected);
        for (f.list.commands.items) |c| if (c == .rect) try testing.expect(!std.meta.eql(c.rect.color, f.theme.colors.selection) and !std.meta.eql(c.rect.color, f.theme.colors.selection_unfocused));
    }
    try testing.expect(std.mem.indexOfScalar(usize, built.items, 8) != null);
}

test "#845 review: a field's list first laid out with no height scrolls to its selection once it has room" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 3;
    var built: std.ArrayList(usize) = .empty;
    defer built.deinit(testing.allocator);
    for ([_]f32{ 0, 100 }) |h| {
        built.clearRetainingCapacity();
        var f = try t.frame(200, 200, 1);
        var l = try beginList(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = h }, 10, &sel, .{ .row_h = test_row_h, .focusable = false });
        while (try l.next()) |row| try built.append(testing.allocator, row.index);
        _ = try l.end();
        try f.end();
    }
    try testing.expectEqual(0, built.items[0]); // from the top: row 3 shows
    try testing.expect(std.mem.indexOfScalar(usize, built.items, 3) != null);
}
