// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A buffer's syntax tree, kept in step with its edits (#253).
//!
//! The buffer logs every change as an op (`Buffer.Op`: what was removed
//! where, and what was inserted). `update` takes the ops logged since
//! the tree was last brought up to date, tells the tree about each
//! (`Tree.edit`: byte offsets, and row/column points from the rope's
//! line index, zero while lines are still being counted; see
//! `ts.InputEdit` on why zero is harmless), and reparses
//! with the edited tree, which reuses what didn't change. Undo, redo and
//! remote edits are ops in the same log, so they take the same path.
//!
//! It reports where the tree changed: the ranges whose syntax changed
//! (`ts_tree_get_changed_ranges`) together with the text that was
//! edited, since a token whose text changed but whose kind didn't isn't
//! a syntax change and may still highlight differently (`#eq?`).
//!
//! The report is not every place whose highlighting may differ.
//! tree-sitter's changed ranges follow structure, not roles: deleting
//! `2, {` from `{"a": 2, {"b": null}}` turns `"b"` from a key into a
//! value, a string over the same bytes, and that isn't in them (nor in
//! the edit, which ends where `"b"` starts). So highlights aren't cached
//! across edits from this report; they are queried again for what's on
//! screen (#255), which is cheap (well under a millisecond).
//!
//! tree-sitter: https://tree-sitter.github.io/tree-sitter/using-parsers/3-advanced-parsing.html

const std = @import("std");
const ts = @import("tree_sitter.zig");
const Buffer = @import("../Buffer.zig");
const Rope = @import("../rope.zig").Rope;

const Syntax = @This();

parser: ts.Parser,
tree: ts.Tree,
/// The text `tree` is the tree of.
text: Rope,
/// How many of the buffer's ops `text` reflects (`update`).
seen: usize = 0,
/// `tree` isn't the tree of `text`: the text grew past `limit`.
stale: bool = false,
/// The longest text parsed: what tree-sitter's 32-bit offsets reach.
/// Lowered by tests only.
limit: usize = std.math.maxInt(u32),

/// Parses `buffer` as it is now.
pub fn init(language: ts.Language, buffer: *const Buffer) (error{IncompatibleLanguage} || ts.Parser.Error)!Syntax {
    var text = buffer.snapshot();
    errdefer text.deinit();
    var s = try fromText(language, text, null);
    s.seen = buffer.log.items.len;
    return s;
}

/// Parses `text`, which it takes on success, asking `progress` whether
/// to stop (then `error.Cancelled`); `progress` stays for every later
/// parse. For a parse away from the buffer (#254): see `apply`.
pub fn fromText(language: ts.Language, text: Rope, progress: ?ts.Parser.Progress) (error{IncompatibleLanguage} || ts.Parser.Error)!Syntax {
    var parser = try ts.Parser.init(language);
    errdefer parser.deinit();
    parser.progress = progress;
    const tree = try parser.parse(&text, null);
    return .{ .parser = parser, .tree = tree, .text = text };
}

/// Frees the tree, the parser and the text held.
pub fn deinit(s: *Syntax) void {
    s.tree.deinit();
    s.parser.deinit();
    s.text.deinit();
}

/// Brings the tree up to date with `buffer`'s ops since the last update
/// and returns the byte ranges of the new text whose highlights may
/// differ: `apply` with those ops and the buffer's text.
pub fn update(s: *Syntax, gpa: std.mem.Allocator, buffer: *const Buffer) (error{OutOfMemory} || ts.Parser.Error)![]ts.Range {
    if (s.seen == buffer.log.items.len and !s.stale) return &.{};
    const n = buffer.log.items.len;
    const out = s.apply(gpa, buffer.log.items[s.seen..], buffer.snapshot()) catch |e| {
        if (e == error.TooBig) s.seen = n; // the text was taken
        return e;
    };
    s.seen = n;
    return out;
}

/// Brings the tree up to date with `ops`, the buffer's ops since the
/// text last applied, which made `now` (taken, whatever happens). Returns
/// the byte ranges of `now` whose highlights may differ (sorted, merged;
/// owned by the caller, freed with `gpa`).
///
/// Text past `limit` (4 GiB) can't be parsed: an op that takes the text
/// past it, even midway, can't be told to the tree, so the whole text is
/// parsed again (reported as one range). When even that is too big, the
/// tree stays the last one that fit, the text is taken, `error.TooBig`
/// is returned, and every later call parses the whole text until it
/// fits again. On other errors (`Cancelled`) nothing changed: call
/// again with these ops and those after.
pub fn apply(s: *Syntax, gpa: std.mem.Allocator, ops: []const Buffer.Op, now_text: Rope) (error{OutOfMemory} || ts.Parser.Error)![]ts.Range {
    var now = now_text;
    defer now.deinit(); // swapped with the old text on success
    if (ops.len == 0 and !s.stale) return &.{};
    if (!s.stale) {
        if (try s.incremental(gpa, ops, &now)) |out| return out;
    }

    if (now.len() > s.limit) {
        std.mem.swap(Rope, &s.text, &now);
        s.stale = true;
        return error.TooBig;
    }
    var tree = try s.parser.parse(&now, null);
    errdefer tree.deinit();
    const out = try gpa.dupe(ts.Range, &.{.{ .start = 0, .end = now.len() }});
    s.tree.deinit();
    s.tree = tree;
    std.mem.swap(Rope, &s.text, &now);
    s.stale = false;
    return out;
}

/// `ops` told to a copy of the tree, a reparse with it, and what
/// changed; null when an op passes `limit` and the tree can't be edited
/// through it.
fn incremental(s: *Syntax, gpa: std.mem.Allocator, ops: []const Buffer.Op, now: *Rope) (error{OutOfMemory} || ts.Parser.Error)!?[]ts.Range {
    // The edits, on a copy of the tree: the old one stays whole until
    // the reparse is in.
    var edited = s.tree.copy();
    defer edited.deinit();
    var dirty: std.ArrayList(ts.Range) = .empty;
    defer dirty.deinit(gpa);
    var text = s.text.clone();
    defer text.deinit();
    for (ops) |op| {
        const longest = @max(op.at + op.removed.len, op.at + op.inserted.len, text.len() - op.removed.len + op.inserted.len);
        if (longest > s.limit) return null;
        edited.edit(editOf(&text, op));
        // Spans edited before move with this op; this op's is new.
        for (dirty.items) |*r| r.* = moved(r.*, op);
        try dirty.append(gpa, .{ .start = op.at, .end = op.at + op.inserted.len });
        const next = try text.replace(op.at, op.at + op.removed.len, op.inserted);
        text.deinit();
        text = next;
    }

    std.debug.assert(now.len() == text.len());
    var tree = try s.parser.parse(now, &edited);
    errdefer tree.deinit();
    try ts.Tree.changedRanges(&edited, &tree, gpa, &dirty);
    const out = try merge(gpa, dirty.items);

    s.tree.deinit();
    s.tree = tree;
    std.mem.swap(Rope, &s.text, now);
    return out;
}

/// The tree-sitter edit for `op`, applied to `text` (the text before
/// it).
fn editOf(text: *const Rope, op: Buffer.Op) ts.InputEdit {
    const start = pointAt(text, op.at);
    return .{
        .start = op.at,
        .old_end = op.at + op.removed.len,
        .new_end = op.at + op.inserted.len,
        .start_point = start,
        .old_end_point = if (start) |p| advance(p, op.removed) else null,
        .new_end_point = if (start) |p| advance(p, op.inserted) else null,
    };
}

/// Row and byte column of `at`; null while `text`'s lines are still
/// being counted.
fn pointAt(text: *const Rope, at: usize) ?ts.Point {
    const row = text.lineOf(at) orelse return null;
    return .{ .row = row, .column = at - text.lineStartAt(at) };
}

/// Where `p` ends up after `inserted`.
fn advance(p: ts.Point, inserted: []const u8) ts.Point {
    const lines = std.mem.count(u8, inserted, "\n");
    if (lines == 0) return .{ .row = p.row, .column = p.column + inserted.len };
    const last = std.mem.lastIndexOfScalar(u8, inserted, '\n').?;
    return .{ .row = p.row + lines, .column = inserted.len - last - 1 };
}

/// Moves `ranges` (offsets in the text before `ops`) to where they are
/// after them.
pub fn moveRanges(ranges: []ts.Range, ops: []const Buffer.Op) void {
    for (ops) |op| for (ranges) |*r| {
        r.* = moved(r.*, op);
    };
}

/// Where range `r` goes through `op` (a range inside removed text
/// shrinks to where it was).
fn moved(r: ts.Range, op: Buffer.Op) ts.Range {
    return .{ .start = movedPos(r.start, op), .end = movedPos(r.end, op) };
}

fn movedPos(pos: usize, op: Buffer.Op) usize {
    if (pos <= op.at) return pos;
    const end = op.at + op.removed.len;
    if (pos >= end) return pos - op.removed.len + op.inserted.len;
    return op.at + op.inserted.len;
}

/// `ranges` sorted (in place) and merged, in a new slice.
pub const mergeRanges = merge;

/// `ranges` sorted (in place) and merged, in a new slice.
fn merge(gpa: std.mem.Allocator, ranges: []ts.Range) error{OutOfMemory}![]ts.Range {
    std.mem.sort(ts.Range, ranges, {}, struct {
        fn less(_: void, a: ts.Range, b: ts.Range) bool {
            return a.start < b.start;
        }
    }.less);
    var out: std.ArrayList(ts.Range) = .empty;
    errdefer out.deinit(gpa);
    for (ranges) |r| {
        if (out.items.len > 0 and r.start <= out.items[out.items.len - 1].end) {
            const last = &out.items[out.items.len - 1];
            last.end = @max(last.end, r.end);
        } else try out.append(gpa, r);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;
const Bytes = @import("../regex/input.zig").Bytes;

/// Every node, depth first: kind, start, end.
fn collect(gpa: std.mem.Allocator, n: ts.Node, out: *std.ArrayList(Seen)) !void {
    const p = ts.c.ts_node_start_point(n.raw);
    try out.append(gpa, .{ .kind = n.kind(), .start = n.start(), .end = n.end(), .row = p.row, .column = p.column });
    for (0..n.childCount()) |i| try collect(gpa, n.child(i).?, out);
}
const Seen = struct { kind: []const u8, start: usize, end: usize, row: u32 = 0, column: u32 = 0 };

/// The tree equals a fresh parse of the buffer's text, node by node;
/// rows and columns too when the lines were counted all along.
fn expectFresh(gpa: std.mem.Allocator, s: *const Syntax) !void {
    return expectFreshPoints(gpa, s, true);
}

fn expectFreshPoints(gpa: std.mem.Allocator, s: *const Syntax, points: bool) !void {
    var p = try ts.Parser.init(.json());
    defer p.deinit();
    var fresh = try p.parse(&s.text, null);
    defer fresh.deinit();
    var a: std.ArrayList(Seen) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(Seen) = .empty;
    defer b.deinit(gpa);
    try collect(gpa, s.tree.root(), &a);
    try collect(gpa, fresh.root(), &b);
    try testing.expectEqual(b.items.len, a.items.len);
    for (a.items, b.items) |x, y| {
        try testing.expectEqualStrings(y.kind, x.kind);
        try testing.expectEqual(y.start, x.start);
        try testing.expectEqual(y.end, x.end);
        if (points) {
            try testing.expectEqual(y.row, x.row);
            try testing.expectEqual(y.column, x.column);
        }
    }
}

test "an edit reparses: the new tree, and what may need redrawing" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[1, 2, 3]");
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 3), s.tree.root().namedChild(0).?.namedChildCount());

    // "2" becomes "true": its kind changes.
    try b.edit(Buffer.local, &.{.{ .from = 4, .to = 5, .text = "true" }});
    const dirty = try s.update(gpa, &b);
    defer gpa.free(dirty);
    try expectFresh(gpa, &s);
    const array = s.tree.root().namedChild(0).?;
    try testing.expectEqualStrings("true", array.namedChild(1).?.kind());
    try testing.expect(dirty.len >= 1);
    try testing.expect(dirty[0].start <= 4 and dirty[dirty.len - 1].end >= 8);

    // Nothing new: nothing to do.
    const none = try s.update(gpa, &b);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "a token's text changing without its kind is still reported" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[\"ab\", 1]");
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    try b.edit(Buffer.local, &.{.{ .from = 3, .to = 3, .text = "x" }}); // "axb"
    const dirty = try s.update(gpa, &b);
    defer gpa.free(dirty);
    try testing.expect(dirty.len == 1 and dirty[0].start <= 3 and dirty[0].end >= 4);
}

test "undo and redo go through the same path" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "{\"a\": 1}");
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    try b.edit(Buffer.local, &.{.{ .from = 7, .to = 7, .text = ", \"b\": [2]" }});
    gpa.free(try s.update(gpa, &b));
    try testing.expectEqual(@as(usize, 2), s.tree.root().namedChild(0).?.namedChildCount());
    try testing.expect(try b.undo(Buffer.local));
    gpa.free(try s.update(gpa, &b));
    try expectFresh(gpa, &s);
    try testing.expectEqual(@as(usize, 1), s.tree.root().namedChild(0).?.namedChildCount());
    try testing.expect(try b.redo(Buffer.local));
    gpa.free(try s.update(gpa, &b));
    try expectFresh(gpa, &s);
    try testing.expectEqual(@as(usize, 2), s.tree.root().namedChild(0).?.namedChildCount());
}

test "after edits across lines the tree matches a fresh parse, rows and columns included" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '[');
    for (0..200) |i| try text.print(gpa, "  {{\"n\": {d}}},\n", .{i});
    try text.appendSlice(gpa, "  0]\n");
    var b = try Buffer.init(gpa, 1, text.items);
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    // Lines added and removed near the top, a line split mid-way: every
    // node below moves by rows, those after the split by columns too.
    try b.edit(Buffer.local, &.{.{ .from = 30, .to = 30, .text = "\n\n  {\"x\": [1,\n 2]},\n" }});
    gpa.free(try s.update(gpa, &b));
    try expectFresh(gpa, &s);
    try b.edit(Buffer.local, &.{.{ .from = 5, .to = 60, .text = "" }});
    gpa.free(try s.update(gpa, &b));
    try expectFresh(gpa, &s);
    try b.edit(Buffer.local, &.{.{ .from = 100, .to = 100, .text = "\n    " }});
    gpa.free(try s.update(gpa, &b));
    try expectFresh(gpa, &s);
}

test "an op becomes an edit with points from the line index" {
    var text = try Rope.init(testing.allocator, "ab\ncd\n");
    defer text.deinit();
    // "d\n" at 4 (row 1, column 1) becomes three lines.
    const e = editOf(&text, .{ .id = .{ .replica = 1, .clock = 1 }, .author = 0, .group = 0, .at = 4, .removed = "d\n", .inserted = "x\ny\nzz" });
    try testing.expectEqual(@as(usize, 4), e.start);
    try testing.expectEqual(@as(usize, 6), e.old_end);
    try testing.expectEqual(@as(usize, 10), e.new_end);
    try testing.expectEqual(ts.Point{ .row = 1, .column = 1 }, e.start_point.?);
    try testing.expectEqual(ts.Point{ .row = 2, .column = 0 }, e.old_end_point.?);
    try testing.expectEqual(ts.Point{ .row = 3, .column = 2 }, e.new_end_point.?);
    // Inserting on one line moves only the column.
    const f = editOf(&text, .{ .id = .{ .replica = 1, .clock = 2 }, .author = 0, .group = 0, .at = 1, .removed = "", .inserted = "123" });
    try testing.expectEqual(ts.Point{ .row = 0, .column = 4 }, f.new_end_point.?);
    // While lines are being counted, no points.
    @import("../rope.zig").forgetCounts(&text);
    try testing.expectEqual(@as(?ts.Point, null), editOf(&text, .{ .id = .{ .replica = 1, .clock = 3 }, .author = 0, .group = 0, .at = 4, .removed = "", .inserted = "" }).start_point);
}

test "past the size limit: a whole parse when the text fits again, the error until then" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[1, 2]");
    defer b.deinit();
    var s = try Syntax.init(.json(), &b);
    defer s.deinit();
    s.limit = 10;
    // An op passing the limit midway, then one bringing it back: the
    // tree can't be edited through it, so the whole text is parsed.
    try b.edit(Buffer.local, &.{.{ .from = 5, .to = 5, .text = ", 3, 4, 5" }});
    try b.edit(Buffer.local, &.{.{ .from = 5, .to = 14, .text = ", 3" }});
    const all = try s.update(gpa, &b);
    defer gpa.free(all);
    try testing.expectEqualSlices(ts.Range, &.{.{ .start = 0, .end = 9 }}, all);
    try expectFresh(gpa, &s);
    // Too big to parse: an error, and the tree that fit stays.
    try b.edit(Buffer.local, &.{.{ .from = 8, .to = 8, .text = ", 4, 5" }});
    try testing.expectError(error.TooBig, s.update(gpa, &b));
    try testing.expectEqual(@as(usize, 3), s.tree.root().namedChild(0).?.namedChildCount());
    try testing.expectError(error.TooBig, s.update(gpa, &b));
    // Small again: parsed whole, though the op that shrank it is small.
    try b.edit(Buffer.local, &.{.{ .from = 8, .to = 14, .text = "" }});
    const again = try s.update(gpa, &b);
    defer gpa.free(again);
    try testing.expectEqualSlices(ts.Range, &.{.{ .start = 0, .end = 9 }}, again);
    try expectFresh(gpa, &s);
}

test "random edits: the tree equals a fresh parse, and every edit is reported" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(253);
    const rand = prng.random();
    const tokens = [_][]const u8{ "1", "-2.5e+3", ",", "[", "]", "{", "}", "\"k\"", ":", "true", "null", " ", "\n", "\"é\"", "\"", ",\n  7" };
    for (0..60) |round| {
        var b = try Buffer.init(gpa, 1, "{\"a\": [1, 2, {\"b\": null}],\n \"c\": \"d\"}\n");
        defer b.deinit();
        // Every few rounds, lines aren't counted yet: points are zero.
        if (round % 3 == 0) @import("../rope.zig").forgetCounts(&b.text);
        var s = try Syntax.init(.json(), &b);
        defer s.deinit();
        for (0..40) |_| {
            // A few edits between updates, sometimes an undo or a redo.
            for (0..rand.intRangeAtMost(usize, 1, 3)) |_| {
                const len = b.len();
                switch (rand.uintLessThan(u8, 10)) {
                    0 => _ = b.undo(Buffer.local) catch false,
                    1 => _ = b.redo(Buffer.local) catch false,
                    else => {
                        const from = rand.uintAtMost(usize, len);
                        const to = @min(len, from + rand.uintAtMost(usize, 4));
                        const t = if (rand.boolean()) tokens[rand.uintLessThan(usize, tokens.len)] else "";
                        try b.edit(Buffer.local, &.{.{ .from = from, .to = to, .text = t }});
                    },
                }
            }
            // The edits' spans in the final text.
            var spans: std.ArrayList(ts.Range) = .empty;
            defer spans.deinit(gpa);
            for (b.log.items[s.seen..]) |op| {
                for (spans.items) |*r| r.* = moved(r.*, op);
                try spans.append(gpa, .{ .start = op.at, .end = op.at + op.inserted.len });
            }
            const dirty = try s.update(gpa, &b);
            defer gpa.free(dirty);
            try expectFreshPoints(gpa, &s, round % 3 != 0);
            // Every edit is in the report, in the new text's offsets.
            for (spans.items) |sp| {
                const in = for (dirty) |r| {
                    if (r.start <= sp.start and sp.end <= r.end) break true;
                } else false;
                try testing.expect(in);
            }
        }
    }
}
