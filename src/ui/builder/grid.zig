// SPDX-License-Identifier: MIT

//! Grid auto-placement for the screen builder (#848): the cells of a
//! grid's children worked out as CSS Grid's sparse row-major auto-flow
//! does (CSS Grid Layout 1, §8.5 "Grid Item Placement Algorithm",
//! https://www.w3.org/TR/css-grid-1/#auto-placement-algo), so a child
//! names its cell only to leave the flow. `zui.layout` itself takes the
//! cells as given; the builder fills them in before it maps its tree.
//!
//! - Children with both a column and a row go where they say, first.
//! - Children with only a row take the first columns free in it, past
//!   any placed there by this step.
//! - The rest follow a cursor that never goes back: a child with only a
//!   column goes to the next row where that column is free from the
//!   cursor; one with neither to the next free cells wide enough.
//! - Rows are added as they're needed (they're `fit` tracks to the
//!   builder), at most `layout.max_tracks`.

const std = @import("std");
const layout = @import("../core/layout.zig");

/// What a child asks of the grid: a fixed column, a fixed row, either or
/// neither, and how many columns and rows it spans (0 counts as 1; a
/// span wider than the grid is cut to it).
pub const Want = struct {
    column: ?u32 = null,
    row: ?u32 = null,
    column_span: u32 = 1,
    row_span: u32 = 1,
};

/// Each child's cell (span and place; alignment left to the caller)
/// and the rows the grid has after placing them.
pub const Placed = struct { cells: []layout.Cell, rows: u32 };

pub const Error = error{ OutOfMemory, GridTooLarge };

/// The cells of `kids` on a grid of `columns` columns (0 counts as 1)
/// and at least `given_rows` rows, in `arena`.
pub fn autoPlace(arena: std.mem.Allocator, columns: u32, given_rows: u32, kids: []const Want) Error!Placed {
    const cols = @max(1, columns);
    var grid: Occupied = .{ .arena = arena, .cols = cols };
    try grid.ensure(given_rows);
    const cells = try arena.alloc(layout.Cell, kids.len);
    const done = try arena.alloc(bool, kids.len);
    @memset(done, false);
    for (kids, cells) |k, *c| c.* = .{ .column_span = @min(@max(1, k.column_span), cols), .row_span = @max(1, k.row_span) };

    // 1. Fixed in both: where they say.
    for (kids, cells, done) |k, *c, *d| {
        const col = k.column orelse continue;
        const row = k.row orelse continue;
        c.column = @min(col, cols - 1);
        c.column_span = @min(c.column_span, cols - c.column);
        c.row = row;
        try grid.take(c.*);
        d.* = true;
    }
    // 2. Only a row: its first free columns, past earlier ones of this step.
    var row_cursor: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (kids, cells, done) |k, *c, *d| {
        if (d.* or k.column != null) continue;
        const row = k.row orelse continue;
        var col = row_cursor.get(row) orelse 0;
        while (true) : (col += 1) {
            if (col + c.column_span > cols) return error.GridTooLarge; // no room left in that row
            c.column = col;
            c.row = row;
            if (try grid.free(c.*)) break;
        }
        try grid.take(c.*);
        try row_cursor.put(arena, row, col + c.column_span);
        d.* = true;
    }
    // 3. The rest, in order, behind a cursor that never goes back.
    var at_row: u32 = 0;
    var at_col: u32 = 0;
    for (kids, cells, done) |k, *c, d| {
        if (d) continue;
        if (k.column) |want| {
            c.column = @min(want, cols - 1);
            c.column_span = @min(c.column_span, cols - c.column);
            if (c.column < at_col) at_row += 1;
            c.row = at_row;
            while (!try grid.free(c.*)) c.row += 1;
        } else {
            c.column = at_col;
            c.row = at_row;
            while (true) {
                if (c.column + c.column_span > cols) {
                    c.column = 0;
                    c.row += 1;
                    continue;
                }
                if (try grid.free(c.*)) break;
                c.column += 1;
            }
        }
        try grid.take(c.*);
        at_row = c.row;
        at_col = c.column + c.column_span;
    }
    return .{ .cells = cells, .rows = @intCast(grid.rows.items.len) };
}

/// Which cells are taken, a row of `cols` flags at a time.
const Occupied = struct {
    arena: std.mem.Allocator,
    cols: u32,
    rows: std.ArrayList([]bool) = .empty,

    /// At least `n` rows, past which `GridTooLarge`.
    fn ensure(o: *Occupied, n: u64) Error!void {
        if (n > layout.max_tracks) return error.GridTooLarge;
        while (o.rows.items.len < n) {
            const r = try o.arena.alloc(bool, o.cols);
            @memset(r, false);
            try o.rows.append(o.arena, r);
        }
    }

    /// Whether `c`'s area is free (rows past the end are).
    fn free(o: *Occupied, c: layout.Cell) Error!bool {
        if (@as(u64, c.row) + c.row_span > layout.max_tracks) return error.GridTooLarge;
        var r = c.row;
        while (r < c.row + c.row_span and r < o.rows.items.len) : (r += 1) {
            for (o.rows.items[r][c.column..][0..c.column_span]) |t| if (t) return false;
        }
        return true;
    }

    /// Marks `c`'s area taken, adding rows for it.
    fn take(o: *Occupied, c: layout.Cell) Error!void {
        try o.ensure(@as(u64, c.row) + c.row_span);
        for (o.rows.items[c.row..][0..c.row_span]) |r| @memset(r[c.column..][0..c.column_span], true);
    }
};

const testing = std.testing;

fn expectCells(columns: u32, kids: []const Want, want: []const [4]u32) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try autoPlace(arena.allocator(), columns, 0, kids);
    try testing.expectEqual(want.len, p.cells.len);
    for (p.cells, want) |c, w| try testing.expectEqual(w, [4]u32{ c.column, c.row, c.column_span, c.row_span });
}

test "children fill cells row by row" {
    try expectCells(2, &.{ .{}, .{}, .{}, .{}, .{} }, &.{ .{ 0, 0, 1, 1 }, .{ 1, 0, 1, 1 }, .{ 0, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 0, 2, 1, 1 } });
}

test "a span that doesn't fit what's left of a row goes to the next, and the cursor doesn't go back" {
    // a, then b spanning 2 can't fit beside a in 2 columns: next row; c
    // follows b, not the hole beside a (sparse, not dense).
    try expectCells(2, &.{ .{}, .{ .column_span = 2 }, .{} }, &.{ .{ 0, 0, 1, 1 }, .{ 0, 1, 2, 1 }, .{ 0, 2, 1, 1 } });
    // a span wider than the grid is cut to it
    try expectCells(2, &.{.{ .column_span = 5 }}, &.{.{ 0, 0, 2, 1 }});
}

test "a row span covers the cells below, and later children go round it" {
    try expectCells(2, &.{ .{ .row_span = 2 }, .{}, .{}, .{} }, &.{ .{ 0, 0, 1, 2 }, .{ 1, 0, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 0, 2, 1, 1 } });
}

test "a child with a column and a row leaves the flow, and the others go round it" {
    try expectCells(2, &.{ .{}, .{ .column = 1, .row = 0 }, .{} }, &.{ .{ 0, 0, 1, 1 }, .{ 1, 0, 1, 1 }, .{ 0, 1, 1, 1 } });
    try expectCells(2, &.{ .{ .column = 0, .row = 0 }, .{}, .{} }, &.{ .{ 0, 0, 1, 1 }, .{ 1, 0, 1, 1 }, .{ 0, 1, 1, 1 } });
}

test "a child with only a row takes its first free column; one with only a column the next row where it's free" {
    try expectCells(3, &.{ .{ .row = 1 }, .{ .row = 1 }, .{} }, &.{ .{ 0, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 0, 0, 1, 1 } });
    // a fills (0,0); the column-1 child goes beside it; the next column-0
    // child can't go back to row 0: row 1.
    try expectCells(2, &.{ .{}, .{ .column = 1 }, .{ .column = 0 } }, &.{ .{ 0, 0, 1, 1 }, .{ 1, 0, 1, 1 }, .{ 0, 1, 1, 1 } });
}

test "rows are added as needed, past those given" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try autoPlace(arena.allocator(), 1, 2, &.{ .{}, .{}, .{} });
    try testing.expectEqual(3, p.rows);
    const q = try autoPlace(arena.allocator(), 1, 5, &.{.{}});
    try testing.expectEqual(5, q.rows);
}

test "past layout.max_tracks rows is GridTooLarge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const kids = try arena.allocator().alloc(Want, layout.max_tracks + 1);
    @memset(kids, .{});
    try testing.expectError(error.GridTooLarge, autoPlace(arena.allocator(), 1, 0, kids));
    try testing.expectError(error.GridTooLarge, autoPlace(arena.allocator(), 1, 0, &.{.{ .row = layout.max_tracks }}));
}

test "out of memory is an error, never a panic" {
    const kids: []const Want = &.{ .{}, .{ .row_span = 2 }, .{ .column = 1 }, .{ .row = 3 }, .{ .column_span = 2 } };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, k: []const Want) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try autoPlace(arena.allocator(), 3, 0, k);
        }
    }.f, .{kids});
}
