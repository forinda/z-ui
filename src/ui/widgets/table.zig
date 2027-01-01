// SPDX-License-Identifier: MIT

//! A table: a header row of columns over rows, any number of them, only
//! those in view built (a list, see `list.zig`).
//!
//!     const columns = [_]zui.widgets.Column{
//!         .{ .label = "Name", .width = .{ .grow = 1 } },
//!         .{ .label = "Size", .width = .{ .fixed = 80 } },
//!     };
//!     var t = try zui.widgets.beginTable(f, @src(), rect, &columns, files.len, &app.selection, &app.sort, .{ .label = "Files" });
//!     while (try t.next()) |row| {
//!         try zui.widgets.label(f, try row.cell(0), files[row.index].name, .{});
//!         try zui.widgets.label(f, try row.cell(1), files[row.index].size, .{});
//!     }
//!     const r = try t.end();
//!     if (r.sorted) app.sortBy(app.sort.?);
//!
//! Columns are fixed, as wide as their title (`fit`), or share what is
//! left (`grow`), each within its least and most width. Dragging a
//! column's right edge in the header resizes it (kept while the table
//! is built); a click on a title sorts by it, again the other way: the
//! table says which column and direction (`Sort`), the caller sorts its
//! rows. Rows select as a list's: a click, the keys, Shift for a range
//! (`Selection`); Enter activates. Columns wider than the table scroll
//! sideways, the header with them.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/grid/ (a data grid,
//! navigated by row)
// ponytail: rows are what the keys move through, not cells; titles are
// clicked, not focused (no sorting from the keyboard); widths share
// what's left in one pass, so a grow column held at its least or most
// doesn't give the difference to the others; the wheel scrolls over
// the rows, not the header.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Store = @import("../core/store.zig").Store;
const Rect = @import("../render/DrawList.zig").Rect;
const measure = @import("../text/measure.zig");
const list = @import("list.zig");
const label = @import("label.zig");
const Event = @import("../platform/event.zig").Event;

/// How wide a column is.
pub const Width = union(enum) {
    /// This many logical pixels.
    fixed: f32,
    /// As wide as its title.
    fit,
    /// A share of what the other columns leave: its weight.
    grow: f32,
};

/// One column: its title and width.
pub const Column = struct {
    label: []const u8,
    width: Width = .fit,
    /// The narrowest and widest it gets, in logical pixels (dragging
    /// included).
    min: f32 = 40,
    max: f32 = std.math.inf(f32),
    /// A click on its title sorts by it.
    sortable: bool = true,
};

/// The column the rows are sorted by, and which way.
pub const Sort = struct {
    column: usize,
    descending: bool = false,
};

/// The rows selected: from `anchor` to `at`, both in (one row when they
/// are the same). `at` is the row the keys move.
pub const Selection = struct {
    at: usize = 0,
    anchor: usize = 0,

    /// Whether row `i` is selected.
    pub fn contains(s: Selection, i: usize) bool {
        return i >= @min(s.at, s.anchor) and i <= @max(s.at, s.anchor);
    }
};

/// Which table, what it holds, its rows' height.
pub const Options = struct {
    /// Tells apart tables built by the same call (in a loop).
    key: u64 = 0,
    /// What the table holds, for the semantic tree.
    label: []const u8 = "",
    /// Each row's height, the header's too, in logical pixels; null: the
    /// control height.
    row_h: ?f32 = null,
};

/// What happened to the table this frame.
pub const Result = struct {
    /// The selection moved.
    changed: bool = false,
    /// Enter on the row `Selection.at`.
    activated: ?usize = null,
    /// The row a press went down on.
    pressed: ?usize = null,
    /// A title was clicked: `sort` changed, the rows are to be sorted.
    sorted: bool = false,
    /// The column being resized by a drag.
    resized: ?usize = null,
};

/// A column's place: x from the rows' left edge (unscrolled), and width,
/// in pixels.
const Place = struct { x: f32, w: f32 };

/// A table being built: `next` until null, then `end`. Lives where
/// `beginTable` put it (rows point at it).
pub const Table = struct {
    f: *Ui.Frame,
    id: Id,
    columns: []const Column,
    places: []const Place,
    list: list.List,
    sort: ?Sort,
    /// The header, and how far the columns are scrolled.
    header: Rect,
    scroll_x: f32,
    /// A cell's node and clip are open.
    in_cell: bool = false,
    result: Result,

    /// The next row in view; null after the last.
    pub fn next(t: *Table) error{OutOfMemory}!?Row {
        try t.closeCell();
        const r = try t.list.next() orelse return null;
        return .{ .table = t, .index = r.index, .rect = r.rect, .selected = r.selected };
    }

    fn closeCell(t: *Table) error{OutOfMemory}!void {
        if (!t.in_cell) return;
        try t.f.draw(.pop_clip);
        t.f.endNode();
        t.in_cell = false;
    }

    /// Ends the table: draws the header and the scrollbars; what
    /// happened.
    pub fn end(t: *Table) Store.Error!Result {
        try t.closeCell();
        const lr = try t.list.end();
        t.result.changed = lr.changed;
        t.result.activated = lr.activated;
        t.result.pressed = lr.pressed;
        try t.drawHeader();
        return t.result;
    }

    fn drawHeader(t: *Table) error{OutOfMemory}!void {
        const f = t.f;
        const c = f.theme.colors;
        const h = t.header;
        if (h.h <= 0) return;
        try f.draw(.{ .push_clip = h });
        try f.draw(.{ .rect = .{ .bounds = h, .color = c.surface } });
        const pad = @round(f.theme.spacing.md * f.scale);
        const line = @max(1, @round(f.scale));
        for (t.columns, t.places, 0..) |col, p, k| {
            const x = h.x + p.x - t.scroll_x;
            const sorted = if (t.sort) |s| s.column == k else false;
            const arrow_w: f32 = if (col.sortable) @round(12 * f.scale) else 0;
            const text: Rect = .{ .x = x + pad, .y = h.y, .w = @max(0, p.w - 2 * pad - arrow_w), .h = h.h };
            try label.draw(f, text, col.label, .{ .color = if (sorted) c.text else c.text_muted });
            if (sorted) try sortArrow(f, x + p.w - pad - arrow_w / 2, h.y + h.h / 2, t.sort.?.descending);
            const hot = edgeHot(f, t.id, k);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x + p.w - line, .y = h.y + if (hot) 0 else @round(h.h / 4), .w = line, .h = if (hot) h.h else h.h - 2 * @round(h.h / 4) }, .color = if (hot) c.accent else c.border } });
        }
        try f.draw(.{ .rect = .{ .bounds = .{ .x = h.x, .y = h.y + h.h - line, .w = h.w, .h = line }, .color = c.border } });
        try f.draw(.pop_clip);
    }
};

/// A row being built.
pub const Row = struct {
    table: *Table,
    index: usize,
    /// The whole row (as wide as the columns, scrolled with them).
    rect: Rect,
    selected: bool,

    /// Column `k`'s cell in this row, padded, for the caller to draw
    /// into: clipped to the cell until the next `cell` or row.
    pub fn cell(r: Row, k: usize) error{OutOfMemory}!Rect {
        const t = r.table;
        const f = t.f;
        try t.closeCell();
        const p = if (k < t.places.len) t.places[k] else Place{ .x = 0, .w = 0 };
        const whole: Rect = .{ .x = t.list.rect.x + p.x - t.scroll_x, .y = r.rect.y, .w = p.w, .h = r.rect.h };
        try f.beginNode(.{ .role = .gridcell, .bounds = whole });
        try f.draw(.{ .push_clip = whole });
        t.in_cell = true;
        const pad = @round(f.theme.spacing.md * f.scale);
        return .{ .x = whole.x + pad, .y = whole.y, .w = @max(0, whole.w - 2 * pad), .h = whole.h };
    }
};

/// Where a drag on a column's edge started: the pointer's x and the
/// column's width then (pixels).
/// Where a resize's press was, the column's width then, and whether the
/// edge is still held (a release in a frame's events clears `active`
/// before the widget sees the last motion: `held` takes it once more).
const Grab = struct { x: f32 = 0, w: f32 = 0, held: bool = false };

/// Starts a table of `columns` over `count` rows in `rect`; `selection`
/// and `sort` are the caller's, changed by clicks and keys this frame
/// (the rows `next` gives already show it). Sorting is the caller's:
/// when `Result.sorted`, sort the rows by `sort`.
pub fn beginTable(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, columns: []const Column, count: usize, selection: *Selection, sort: *?Sort, opts: Options) Store.Error!Table {
    const id = f.id(src, opts.key);
    const row_h = @max(1, if (opts.row_h) |h| @round(h * f.scale) else @import("common.zig").controlHeight(f));
    const header_h = @min(row_h, @max(0, rect.h));
    var result: Result = .{};

    // Widths the user dragged to, kept per column (logical pixels).
    const dragged = try f.arena.alloc(*?f32, columns.len);
    for (dragged, 0..) |*d, k| d.* = try f.state(?f32, edgeId(id, k, 1));
    var places = try solve(f, columns, dragged, rect.w);
    // A drag on an edge: the column follows the pointer.
    for (columns, 0..) |col, k| {
        const i = f.interaction(edgeId(id, k, 0));
        const grab = try f.state(Grab, edgeId(id, k, 2));
        // In the space the table is laid out in (review of #997).
        if (i.pressed) grab.held = false; // unless mapped
        if (i.pressed) if (f.layoutPoint(i.pressed_at)) |q| {
            grab.* = .{ .x = q.x, .w = places[k].w, .held = true };
            // The growing columns before it keep their widths: else they
            // would give up what it takes, and its edge wouldn't move.
            for (columns[0..k], places[0..k], dragged[0..k]) |c, p, d| if (c.width == .grow and d.* == null) {
                d.* = p.w / f.scale;
            };
        };
        // Let go: where the release was (motion after it doesn't count).
        const now: ?f32 = if (f.pointer) |p| if (f.layoutPoint(p)) |q| q.x else null else null;
        const at: ?f32 = if (i.active) (if (grab.held) now else null) else if (grab.held) (if (released(f.events)) |p| if (f.layoutPoint(p)) |q| q.x else null else now) else null;
        if (at) |px| {
            const w = std.math.clamp(grab.w + px - grab.x, col.min * f.scale, @max(col.min, col.max) * f.scale);
            dragged[k].* = w / f.scale;
            result.resized = k;
        }
        if (!i.active) grab.held = false;
    }
    if (result.resized != null) places = try solve(f, columns, dragged, rect.w);
    var content: f32 = 0;
    for (places) |p| content = @max(content, p.x + p.w);

    const l = try list.beginList(f, src, rect, count, &selection.at, .{
        .key = opts.key,
        .label = opts.label,
        .row_h = row_h / f.scale,
        .anchor = &selection.anchor,
        .content_w = content / f.scale,
        .header_h = header_h / f.scale,
        .grid = true,
    });
    const scroll_x: f32 = @floatCast(l.scroll.x);
    const header: Rect = .{ .x = rect.x, .y = rect.y, .w = @max(0, rect.w), .h = header_h };

    // The header: titles sort, edges resize (over the titles). Above the
    // rows, so outside the input clip the list holds its rows to (#1124):
    // let go for it, then taken again for the rows.
    f.popInputClip();
    try f.beginNode(.{ .role = .row, .bounds = header });
    for (columns, places, 0..) |col, p, k| {
        const cell: Rect = .{ .x = header.x + p.x - scroll_x, .y = header.y, .w = p.w, .h = header.h };
        const shown = clipX(cell, header);
        if (col.sortable) {
            const i = try f.interact(edgeId(id, k, 3), shown, .{ .click = true });
            if (i.clicked) {
                sort.* = if (sort.*) |s| if (s.column == k) .{ .column = k, .descending = !s.descending } else .{ .column = k } else .{ .column = k };
                result.sorted = true;
            }
        }
        const value: []const u8 = if (sort.*) |s| if (s.column == k) (if (s.descending) "descending" else "ascending") else "" else "";
        try f.describe(.{ .role = .columnheader, .label = col.label, .value = value, .bounds = shown });
    }
    const grab_w = @round(3 * f.scale);
    for (places, 0..) |p, k| {
        const edge = header.x + p.x + p.w - scroll_x;
        const handle = clipX(.{ .x = edge - grab_w, .y = header.y, .w = 2 * grab_w, .h = header.h }, header);
        const i = try f.interact(edgeId(id, k, 0), handle, .{ .click = true });
        if (i.hovered or i.active) f.cursor = .col_resize;
    }
    f.endNode();
    try f.pushInputClip(l.rect);
    return .{
        .f = f,
        .id = id,
        .columns = columns,
        .places = places,
        .list = l,
        .sort = sort.*,
        .header = header,
        .scroll_x = scroll_x,
        .result = result,
    };
}

/// The ids of column `k`'s edge (`part` 0), its dragged width (1), its
/// grab (2), its title (3).
fn edgeId(table: Id, k: usize, part: u64) Id {
    return Id.of(table, @src(), (@as(u64, k) << 2) | part);
}

/// Whether column `k`'s edge is under the pointer or being dragged.
fn edgeHot(f: *const Ui.Frame, table: Id, k: usize) bool {
    const i = f.interaction(edgeId(table, k, 0));
    return i.hovered or i.active;
}

/// Where the left button came up in `events`, if it did.
fn released(events: []const Event) ?Event.Point {
    for (events) |e| if (e == .pointer_button and e.pointer_button.button == .left and !e.pointer_button.pressed) return .{ .x = e.pointer_button.x, .y = e.pointer_button.y };
    return null;
}

/// `r` cut to `within`'s left and right edges.
fn clipX(r: Rect, within: Rect) Rect {
    const x0 = @max(r.x, within.x);
    const x1 = @min(r.x + r.w, within.x + within.w);
    return .{ .x = x0, .y = r.y, .w = @max(0, x1 - x0), .h = r.h };
}

/// Each column's place, in pixels: fixed, fit and dragged widths first,
/// then what's left of `view_w` shared by the grow ones' weights, each
/// within its least and most.
fn solve(f: *Ui.Frame, columns: []const Column, dragged: []const *?f32, view_w: f32) error{OutOfMemory}![]Place {
    const places = try f.arena.alloc(Place, columns.len);
    const pad = @round(f.theme.spacing.md * f.scale);
    const size = f.theme.text_sizes.body * f.scale;
    var used: f32 = 0;
    var weights: f32 = 0;
    for (columns, places, dragged) |col, *p, d| {
        const lo = @max(0, col.min) * f.scale;
        const hi = @max(lo, col.max * f.scale);
        const want: ?f32 = if (d.*) |w| w * f.scale else switch (col.width) {
            .fixed => |w| w * f.scale,
            .fit => @ceil(measure.width(f.faces, col.label, size)) + 2 * pad + if (col.sortable) @round(12 * f.scale) else 0,
            .grow => |g| blk: {
                weights += @max(0, g);
                break :blk null;
            },
        };
        p.w = if (want) |w| @round(std.math.clamp(w, lo, hi)) else -1;
        if (want != null) used += p.w;
    }
    const left = @max(0, view_w - used);
    var x: f32 = 0;
    for (columns, places) |col, *p| {
        if (p.w < 0) {
            const share = if (weights > 0) left * @max(0, col.width.grow) / weights else 0;
            const lo = @max(0, col.min) * f.scale;
            p.w = @round(std.math.clamp(share, lo, @max(lo, col.max * f.scale)));
        }
        p.x = x;
        x += p.w;
    }
    return places;
}

/// A sort arrow at (cx, cy): up ascending, down descending.
fn sortArrow(f: *Ui.Frame, cx: f32, cy: f32, descending: bool) error{OutOfMemory}!void {
    const d = @round(3 * f.scale);
    const width = @max(1, @round(1.5 * f.scale));
    const dir: f32 = if (descending) 1 else -1;
    const ends: [3][2]f32 = .{ .{ cx - d, cy - dir * d / 2 }, .{ cx, cy + dir * d / 2 }, .{ cx + d, cy - dir * d / 2 } };
    for (0..2) |k| try f.draw(.{ .line = .{
        .from = .{ .x = ends[k][0], .y = ends[k][1] },
        .to = .{ .x = ends[k + 1][0], .y = ends[k + 1][1] },
        .width = width,
        .color = f.theme.colors.text_muted,
    } });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const semantics = @import("../core/semantics.zig");

const test_columns = [_]Column{
    .{ .label = "Name", .width = .{ .grow = 1 }, .min = 60 },
    .{ .label = "Size", .width = .{ .fixed = 80 } },
    .{ .label = "Kind", .width = .fit, .sortable = false },
};
const box: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 200 };

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    sel: Selection = .{},
    sort: ?Sort = null,
    result: Result = .{},
    cols: []const Column = &test_columns,
    count: usize = 1000,
    /// The cells built last frame: (row, column) and rect.
    cells: std.ArrayList(struct { row: usize, col: usize, rect: Rect }) = .empty,
    f: Ui.Frame = undefined,
    /// The table built through this (review of #997), in a window this wide.
    moved: ?@import("../render/path.zig").Transform = null,
    win_w: f32 = 400,

    fn init(x: *Fixture) !void {
        try x.t.init();
    }
    fn deinit(x: *Fixture) void {
        x.cells.deinit(testing.allocator);
        x.t.deinit();
    }
    fn frame(x: *Fixture) !void {
        x.cells.clearRetainingCapacity();
        x.f = try x.t.frame(x.win_w, 200, 1);
        if (x.moved) |tr| try x.f.pushTransform(tr);
        var tb = try beginTable(&x.f, @src(), box, x.cols, x.count, &x.sel, &x.sort, .{ .label = "Files", .row_h = 20 });
        while (try tb.next()) |row| for (0..x.cols.len) |k| {
            try x.cells.append(testing.allocator, .{ .row = row.index, .col = k, .rect = try row.cell(k) });
        };
        x.result = try tb.end();
        if (x.moved != null) try x.f.popTransform();
        try x.f.end();
    }
    fn node(x: *const Fixture, role: semantics.Role, title: []const u8) ?semantics.Node {
        for (x.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, title)) return n;
        return null;
    }
    fn count_(x: *const Fixture, role: semantics.Role) usize {
        var n: usize = 0;
        for (x.f.semantics.nodes.items) |nd| n += @intFromBool(nd.role == role);
        return n;
    }
    fn header(x: *const Fixture, title: []const u8) Rect {
        return x.node(.columnheader, title).?.bounds;
    }
    fn cellOf(x: *const Fixture, row: usize, col: usize) ?Rect {
        for (x.cells.items) |c| if (c.row == row and c.col == col) return c.rect;
        return null;
    }
};

test "columns: fixed and fit widths, grow takes the rest; a grid of rows and cells, only those in view" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const name = x.header("Name");
    const size = x.header("Size");
    const kind = x.header("Kind");
    try testing.expectEqual(80, size.w);
    try testing.expect(kind.w > 20 and kind.w < 100); // its label's width and padding
    try testing.expectApproxEqAbs(box.w, name.w + size.w + kind.w, 1); // Name grows into the rest
    try testing.expectEqual(name.x + name.w, size.x);
    try testing.expect(x.node(.grid, "Files") != null);
    try testing.expectEqual(3, x.count_(.columnheader));
    // Rows below the header, only those in view; cells padded in their
    // column.
    const first = x.cellOf(0, 1).?;
    try testing.expect(first.x > size.x and first.x < size.x + 10 and first.x + first.w < size.x + size.w);
    try testing.expect(first.y >= name.y + name.h);
    const rows = x.count_(.row) - 1; // the header's is a row too
    try testing.expect(rows > 5 and rows < 15);
    try testing.expectEqual(rows * 3, x.count_(.gridcell));
    try testing.expect(x.cellOf(500, 0) == null);
}

test "a click on a header sorts by it, again the other way; a column that doesn't sort ignores it" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    t_ui.click(&x.t.ui, size.x + 10, size.y + size.h / 2);
    try x.frame();
    try testing.expectEqual(Sort{ .column = 1 }, x.sort.?);
    try testing.expect(x.result.sorted);
    try testing.expectEqualStrings("ascending", x.node(.columnheader, "Size").?.value);
    t_ui.click(&x.t.ui, size.x + 10, size.y + size.h / 2);
    try x.frame();
    try testing.expectEqual(Sort{ .column = 1, .descending = true }, x.sort.?);
    const kind = x.header("Kind");
    t_ui.click(&x.t.ui, kind.x + 10, kind.y + kind.h / 2);
    try x.frame();
    try testing.expectEqual(Sort{ .column = 1, .descending = true }, x.sort.?);
    try testing.expect(!x.result.sorted);
    const name = x.header("Name");
    t_ui.click(&x.t.ui, name.x + 10, name.y + name.h / 2);
    try x.frame();
    try testing.expectEqual(Sort{ .column = 0 }, x.sort.?);
}

test "dragging a column's right edge resizes it, no narrower than its least; it stays so" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    const edge = size.x + size.w - 1;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    try x.frame();
    try testing.expectEqual(.col_resize, x.f.cursor);
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 40, .y = y } });
    try x.frame();
    try testing.expectEqual(120, x.header("Size").w);
    try testing.expectEqual(1, x.result.resized.?);
    try testing.expectEqual(null, x.sort); // a drag isn't a click on the header
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge - 200, .y = y } });
    try x.frame();
    try testing.expectEqual(40, x.header("Size").w); // the default least
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge - 200, .y = y } });
    try x.frame();
    try x.frame();
    try testing.expectEqual(40, x.header("Size").w);
    try testing.expectEqual(null, x.sort);
}

test "review of #997: a table stretched by a transform resizes a column by the drag as drawn, let go where it's drawn" {
    var x: Fixture = .{ .moved = .scaling(2, 1), .win_w = 800 };
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size"); // as drawn: 160 wide
    try testing.expectEqual(160, size.w);
    const edge = size.x + size.w - 2;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 60, .y = y } });
    try x.frame();
    try testing.expectEqual(220, x.header("Size").w); // 30 laid out, 60 drawn
    // The last motion and the release in one batch: where it was let go.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 80, .y = y } });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge + 80, .y = y } });
    try x.frame();
    try testing.expectEqual(240, x.header("Size").w);
}

test "review of #997: an edge pressed where it can't be mapped (a singular transform) isn't dragged after" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    const edge = size.x + size.w - 1;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    x.moved = .scaling(0, 0);
    try x.frame();
    x.moved = null;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 40, .y = y } });
    try x.frame();
    try testing.expectEqual(size.w, x.header("Size").w);
    try testing.expectEqual(null, x.result.resized);
}

test "columns wider than the view scroll sideways, header and cells together" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    const wide = [_]Column{
        .{ .label = "A", .width = .{ .fixed = 300 } },
        .{ .label = "B", .width = .{ .fixed = 300 } },
    };
    x.cols = &wide;
    try x.frame();
    try testing.expectEqual(300, x.header("B").x);
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 100 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 50, .y = 0, .source = .finger } });
    try x.frame();
    try testing.expectEqual(250, x.header("B").x);
    try testing.expect(x.cellOf(0, 1).?.x > 250 and x.cellOf(0, 1).?.x < 260); // padded inside its column
}

test "rows select as the list's: a click, keys, Shift for a range; Enter activates" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const c = x.cellOf(2, 0).?;
    t_ui.click(&x.t.ui, c.x + 5, c.y + 5);
    try x.frame();
    try testing.expectEqual(2, x.sel.at);
    t_ui.keyWith(&x.t.ui, .down, .{ .shift = true });
    t_ui.keyWith(&x.t.ui, .down, .{ .shift = true });
    try x.frame();
    try testing.expectEqual(Selection{ .at = 4, .anchor = 2 }, x.sel);
    try testing.expect(x.sel.contains(3) and !x.sel.contains(5) and !x.sel.contains(1));
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqual(4, x.result.activated.?);
    try testing.expectEqual(Selection{ .at = 4, .anchor = 2 }, x.sel); // Enter keeps the range
    try testing.expect(!x.result.changed);
    // A plain click on the range's end leaves one row: a change.
    const end_ = x.cellOf(4, 0).?;
    t_ui.click(&x.t.ui, end_.x + 5, end_.y + 5);
    try x.frame();
    try testing.expectEqual(Selection{ .at = 4, .anchor = 4 }, x.sel);
    try testing.expect(x.result.changed);
}

test "a resize whose last motion and release come in one batch lands where it was let go" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    const edge = size.x + size.w - 1;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 40, .y = y } });
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge + 40, .y = y } });
    try x.frame();
    try testing.expectEqual(120, x.header("Size").w);
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 90, .y = y } }); // let go: no more
    try x.frame();
    try testing.expectEqual(120, x.header("Size").w);
}

test "a resize let go then followed by motion in one batch lands where it was let go" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    const edge = size.x + size.w - 1;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge + 40, .y = y } });
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 90, .y = y } });
    try x.frame();
    try testing.expectEqual(size.w + 40, x.header("Size").w);
}

test "a dragged edge follows the pointer, a growing column before it left as it was" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const size = x.header("Size");
    const edge = size.x + size.w - 1;
    const y = size.y + size.h / 2;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = y } });
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = edge + 40, .y = y } });
    try x.frame();
    const now = x.header("Size");
    try testing.expectEqual(size.x + size.w + 40, now.x + now.w);
}
