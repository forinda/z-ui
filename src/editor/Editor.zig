// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The editor core, with no window: a buffer, each author's selections,
//! and the commands that change them. Everything that edits goes through
//! `run`: keys (once bound, #66), the command palette, tests, agents and
//! remote peers drive the same model the view draws (the Design page, "AI
//! agents and collaboration").
//!
//! A command is a name with structured arguments: a `Command` value, or
//! the same as JSON (`runJson`), `{"move": {"motion": "down", "extend":
//! true}}`, for callers outside the process (the debug server, #99).
//! Each author has their own selections, so an agent's cursors aren't the
//! user's.

const Editor = @This();
const std = @import("std");
pub const Buffer = @import("Buffer.zig");
const selection = @import("selection.zig");
const find = @import("find.zig");
const Regex = @import("regex/Regex.zig");
pub const Selections = selection.Selections;
pub const Motion = selection.Motion;

/// Every command, by name, with its arguments.
pub const Command = union(enum) {
    /// Move every caret; `extend` selects.
    move: struct { motion: Motion, extend: bool = false },
    /// Type `text` at every selection.
    insert: struct { text: []const u8 },
    /// Backspace, or Delete when `forward`.
    delete: struct { forward: bool = false },
    /// Add a cursor below the last caret, or above the first when `up`.
    add_cursor: struct { up: bool = false },
    /// Add a cursor at byte offset `at` (clamped): Alt+click.
    add_cursor_at: struct { at: usize },
    /// Keep only the first selection.
    collapse: struct {},
    /// One selection from `tail` to `head` (byte offsets, clamped).
    select: struct { tail: usize, head: usize },
    select_all: struct {},
    undo: struct {},
    redo: struct {},
    /// Look for `query` from now on (find.zig) and select the next match
    /// from the first selection's start.
    find: struct { query: []const u8, regex: bool = false, case_sensitive: bool = false, whole_word: bool = false },
    /// Select the next match after the first selection, wrapping.
    find_next: struct {},
    /// Select the match before the first selection, wrapping.
    find_previous: struct {},
    /// One selection per match.
    select_all_matches: struct {},
    /// Replace the selected match with `with` (`$1`, `${name}`: groups;
    /// `$$`: a `$`), then select the next one.
    replace: struct { with: []const u8 },
    /// Replace every match with `with`, as one undo step.
    replace_all: struct { with: []const u8 },
};

/// `InvalidPattern`: a `find` query that doesn't compile.
pub const Error = Buffer.Error || error{ Conflict, InvalidPattern };

gpa: std.mem.Allocator,
buffer: Buffer,
/// Each author's selections, made on first use (a cursor at the start).
selections: std.AutoHashMapUnmanaged(Buffer.Author, Selections) = .empty,
/// The last `find`'s matches (one query, shared by every author).
finder: find.Finder,
/// A `find_next` or `find_previous` waiting for a background search to
/// reach its match (`syncFind`).
find_pending: ?struct { author: Buffer.Author, forward: bool, step: bool } = null,

pub fn init(gpa: std.mem.Allocator, initial: []const u8) error{OutOfMemory}!Editor {
    return .{ .gpa = gpa, .buffer = try Buffer.init(gpa, 0, initial), .finder = .init(gpa) };
}

/// An editor over `initial`, which it takes (a file's mapped rope, say).
pub fn fromRope(gpa: std.mem.Allocator, initial: Buffer.Rope) Editor {
    return .{ .gpa = gpa, .buffer = .fromRope(gpa, 0, initial), .finder = .init(gpa) };
}

pub fn deinit(e: *Editor) void {
    var it = e.selections.valueIterator();
    while (it.next()) |s| s.deinit(&e.buffer);
    e.selections.deinit(e.gpa);
    e.finder.deinit();
    e.buffer.deinit();
}

/// Runs `command` as `author`. `error.Conflict`: undo or redo of a change
/// someone else has since edited over (it is dropped, see Buffer.undo).
pub fn run(e: *Editor, author: Buffer.Author, command: Command) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    // Anything but typing ends a run of typing (one undo step per run).
    if (command != .insert) b.endTyping(author);
    // A find waiting for its match is given up by any other command.
    switch (command) {
        .find, .find_next, .find_previous => {},
        else => e.find_pending = null,
    }
    switch (command) {
        .move => |m| try s.move(b, m.motion, m.extend),
        .insert => |i| try s.insert(b, author, i.text),
        .delete => |d| try s.delete(b, author, d.forward),
        .add_cursor => |a| try s.addCursor(b, a.up),
        .add_cursor_at => |a| try s.addCursorAt(b, a.at),
        .collapse => s.collapse(b),
        .select => |r| try s.set(b, r.tail, r.head),
        .select_all => try s.set(b, 0, b.len()),
        .undo => _ = try s.undo(b, author),
        .redo => _ = try s.redo(b, author),
        .find => |q| {
            e.finder.set(b, .{ .pattern = q.query, .regex = q.regex, .case_sensitive = q.case_sensitive, .whole_word = q.whole_word }, null) catch |err| {
                e.find_pending = null;
                return err;
            };
            try e.goToMatch(author, true, false);
        },
        .find_next => try e.goToMatch(author, true, true),
        .find_previous => try e.goToMatch(author, false, true),
        .select_all_matches => {
            const spans = try e.allMatches(e.gpa, false);
            defer e.gpa.free(spans);
            const ranges = try e.gpa.alloc([2]usize, spans.len);
            defer e.gpa.free(ranges);
            for (spans, ranges) |sp, *r| r.* = .{ sp.start, sp.end };
            try s.setAll(b, ranges);
        },
        .replace => |r| try e.replaceOne(author, r.with),
        .replace_all => |r| try e.replaceAll(author, r.with),
    }
}

/// Selects the next (`forward`) or previous match from `author`'s first
/// selection; `step`: past a selection that is a match already (else
/// from its start). With the search still running and its match not in
/// yet, `syncFind` selects it when it comes.
fn goToMatch(e: *Editor, author: Buffer.Author, forward: bool, step: bool) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    _ = try e.finder.sync(b);
    if (e.finder.query == null) return;
    const from, const to = s.range(b, 0);
    const on_match = step and e.finder.at(from, to) != null;
    const i = if (forward) e.finder.next(if (on_match) from + 1 else from) else e.finder.previous(from);
    // Nothing yet: wait for the search, unless it's over.
    const at = i orelse {
        e.find_pending = if (e.finder.done) null else .{ .author = author, .forward = forward, .step = step };
        return;
    };
    const m = e.finder.matches.items[at];
    e.find_pending = null;
    try s.set(b, m.start, m.end);
}

/// Brings the find matches up to date (edits, a background search's
/// results) and selects a match a `find_next` was waiting for. True when
/// the matches changed. The view calls it every frame.
pub fn syncFind(e: *Editor) Error!bool {
    const changed = try e.finder.sync(&e.buffer);
    if (changed) if (e.find_pending) |p| try e.goToMatch(p.author, p.forward, p.step);
    return changed;
}

/// Every match of the find query in the text now, in `gpa`; with
/// `captures`, `m` keeps groups (for `replaceAll`, which re-runs it).
// ponytail: searches the whole text at once, also on a huge file
// (blocking); from the background search's list once it is complete
// and the text unchanged since.
fn allMatches(e: *Editor, gpa: std.mem.Allocator, captures: bool) error{OutOfMemory}![]find.Span {
    const re = &(e.finder.re orelse return &.{});
    var m = try Regex.Matcher.init(gpa, re, .{ .captures = captures });
    defer m.deinit();
    var out: std.ArrayList(find.Span) = .empty;
    errdefer out.deinit(gpa);
    var it = m.iterator(&e.buffer.text, 0);
    while (try it.next()) |span| try out.append(gpa, span);
    return out.toOwnedSlice(gpa);
}

/// Replaces `author`'s first selection with `with` when it is a match,
/// then selects the next match.
fn replaceOne(e: *Editor, author: Buffer.Author, with: []const u8) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    _ = try e.finder.sync(b);
    const re = &(e.finder.re orelse return);
    const from, const to = s.range(b, 0);
    if (e.finder.at(from, to) != null) {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        var m = try Regex.Matcher.init(arena.allocator(), re, .{});
        defer m.deinit();
        const found = try m.find(&b.text, from);
        if (found != null and found.?.start == from and found.?.end == to) {
            const replacement = try find.expand(arena.allocator(), with, re, &m, &b.text);
            try s.set(b, from, to);
            try s.insert(b, author, replacement);
            b.endTyping(author);
        }
    }
    try e.goToMatch(author, true, false);
}

/// Replaces every match with `with`, in one edit: one undo step.
fn replaceAll(e: *Editor, author: Buffer.Author, with: []const u8) Error!void {
    const b = &e.buffer;
    const re = &(e.finder.re orelse return);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Regex.Matcher.init(a, re, .{});
    defer m.deinit();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var it = m.iterator(&b.text, 0);
    while (try it.next()) |span| {
        try edits.append(a, .{ .from = span.start, .to = span.end, .text = try find.expand(a, with, re, &m, &b.text) });
    }
    if (edits.items.len == 0) return;
    try b.edit(author, edits.items);
    _ = try e.finder.sync(b);
}

/// `run` with the command as JSON: `{"name": {arguments}}`. Anything else
/// (unknown names or fields, missing or mistyped arguments, more than one
/// command) is `error.InvalidCommand` and changes nothing.
pub fn runJson(e: *Editor, author: Buffer.Author, json: []const u8) (Error || error{InvalidCommand})!void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCommand,
    };
    return e.run(author, try commandFrom(arena.allocator(), value));
}

/// The command `value` (`{"name": {arguments}}`, untrusted) names, its
/// strings in `arena`; `InvalidCommand` for anything else. Numbers must
/// be whole, written without a fraction or exponent: std.json turns
/// `1.8446744073709552e19` into a float that passes its range check for
/// a `usize` and then fails the conversion (a panic).
pub fn commandFrom(arena: std.mem.Allocator, value: std.json.Value) error{ OutOfMemory, InvalidCommand }!Command {
    if (hasFloat(value)) return error.InvalidCommand;
    return std.json.parseFromValueLeaky(Command, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCommand,
    };
}

/// Whether `v` holds a float; commands are two objects deep, so deeper
/// values count as floats too (refused either way, without recursing far).
fn hasFloat(v: std.json.Value) bool {
    if (v != .object) return v == .float or v == .number_string;
    for (v.object.values()) |args| {
        if (args != .object) {
            if (args == .float or args == .number_string) return true;
            continue;
        }
        for (args.object.values()) |x| switch (x) {
            .float, .number_string, .object, .array => return true,
            else => {},
        };
    }
    return false;
}

/// `author`'s selections; the first time, one cursor at the start.
pub fn selectionsOf(e: *Editor, author: Buffer.Author) error{OutOfMemory}!*Selections {
    const entry = try e.selections.getOrPut(e.gpa, author);
    if (!entry.found_existing) {
        entry.value_ptr.* = Selections.init(&e.buffer, 0) catch |err| {
            e.selections.removeByPtr(entry.key_ptr);
            return err;
        };
    }
    return entry.value_ptr;
}

/// What `author` has selected, in a new allocation: each non-empty
/// selection's text, in order, one per line ("" when all are carets).
pub fn selectedText(e: *Editor, author: Buffer.Author, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const s = try e.selectionsOf(author);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..s.list.items.len) |i| {
        const from, const to = s.range(&e.buffer, i);
        if (from == to) continue;
        if (out.items.len > 0) try out.append(gpa, '\n');
        const part = try e.buffer.text.dupe(gpa, from, to);
        defer gpa.free(part);
        try out.appendSlice(gpa, part);
    }
    return out.toOwnedSlice(gpa);
}

/// The whole text, in a new allocation.
pub fn text(e: *const Editor, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    return e.buffer.text.dupe(gpa, 0, e.buffer.len());
}

test "selected text: each selection's, in order, one per line; carets give nothing" {
    var e = try Editor.init(testing.allocator, "one two\nthree four\n");
    defer e.deinit();
    const none = try e.selectedText(Buffer.local, testing.allocator);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);

    try e.run(Buffer.local, .{ .select = .{ .tail = 8, .head = 13 } }); // "three"
    try e.run(Buffer.local, .{ .add_cursor_at = .{ .at = 0 } });
    try e.run(Buffer.local, .{ .move = .{ .motion = .word_right, .extend = true } });
    const both = try e.selectedText(Buffer.local, testing.allocator);
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("one\nthree four", both); // the word move extends both
}

const testing = std.testing;

fn expectText(e: *const Editor, want: []const u8) !void {
    const got = try e.text(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "commands edit the buffer without a window" {
    var e = try Editor.init(testing.allocator, "fn main() {\n}\n");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .move = .{ .motion = .line_end } });
    try e.run(me, .{ .insert = .{ .text = "\n    run();" } });
    try expectText(&e, "fn main() {\n    run();\n}\n");
    try e.run(me, .{ .move = .{ .motion = .line_start, .extend = true } });
    try e.run(me, .{ .delete = .{} });
    try expectText(&e, "fn main() {\n\n}\n");
    try e.run(me, .{ .undo = .{} });
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "fn main() {\n}\n");
    try e.run(me, .{ .redo = .{} });
    try expectText(&e, "fn main() {\n    run();\n}\n");
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .insert = .{ .text = "x" } });
    try expectText(&e, "x");
}

test "an agent drives the editor with JSON commands and its own cursors" {
    var e = try Editor.init(testing.allocator, "a\nb\n");
    defer e.deinit();
    const agent: Buffer.Author = 7;
    try e.run(Buffer.local, .{ .move = .{ .motion = .doc_end } }); // the user's cursor at the end
    try e.runJson(agent, "{\"add_cursor\": {}}"); // the agent's: line 0 and 1
    try e.runJson(agent, "{\"insert\": {\"text\": \"// \"}}");
    try expectText(&e, "// a\n// b\n");
    try testing.expectEqual(2, (try e.selectionsOf(agent)).list.items.len);
    try testing.expectEqual(e.buffer.len(), (try e.selectionsOf(Buffer.local)).caret(&e.buffer, 0));
    try e.runJson(agent, "{\"move\": {\"motion\": \"line_end\", \"extend\": true}}");
    try e.runJson(agent, "{\"collapse\": {}}");
    try e.runJson(agent, "{\"select\": {\"tail\": 0, \"head\": 3}}");
    try e.runJson(agent, "{\"delete\": {}}");
    try expectText(&e, "a\n// b\n");
    try e.run(Buffer.local, .{ .undo = .{} }); // the user has nothing to undo
    try e.runJson(agent, "{\"undo\": {}}");
    try expectText(&e, "// a\n// b\n");
    for ([_][]const u8{ "", "{}", "{\"fly\": {}}", "{\"move\": {\"motion\": \"sideways\"}}", "{\"insert\": {}}", "[1]", "{\"undo\": {}, \"redo\": {}}" }) |bad| {
        try testing.expectError(error.InvalidCommand, e.runJson(agent, bad));
    }
    try expectText(&e, "// a\n// b\n");
}

test "an invalid selection is clamped, not trusted" {
    var e = try Editor.init(testing.allocator, "abc");
    defer e.deinit();
    try e.runJson(Buffer.local, "{\"select\": {\"tail\": 1, \"head\": 999999}}");
    try e.run(Buffer.local, .{ .insert = .{ .text = "Z" } });
    try expectText(&e, "aZ");
}

test "moving the caret ends a run of typing: undo takes back the last run" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    for ([_][]const u8{ "a", "b" }) |t| try e.run(Buffer.local, .{ .insert = .{ .text = t } });
    try e.run(Buffer.local, .{ .move = .{ .motion = .doc_start } });
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    try expectText(&e, "Xab");
    try e.run(Buffer.local, .{ .undo = .{} });
    try expectText(&e, "ab");
}

test "add_cursor_at adds a cursor where asked, also as JSON" {
    var e = try Editor.init(testing.allocator, "ab\ncd");
    defer e.deinit();
    try e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 3}}");
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    const t = try e.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Xab\nXcd", t);
}

test "an editor over a rope it takes" {
    var e: Editor = .fromRope(testing.allocator, try Buffer.Rope.init(testing.allocator, "ab"));
    defer e.deinit();
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    const t = try e.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Xab", t);
}

test "commands from untrusted JSON: a number with a fraction or exponent is refused, never a panic" {
    var e = try Editor.init(std.testing.allocator, "abc");
    defer e.deinit();
    // 2^64 as a float passes std.json's range check and fails @intFromFloat.
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 1.8446744073709552e19}}"));
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"select\": {\"tail\": 0, \"head\": 1.0}}"));
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 1e2}}"));
    try e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 2}}");
}

fn expectSelected(e: *Editor, author: Buffer.Author, want: []const [2]usize) !void {
    const s = try e.selectionsOf(author);
    try testing.expectEqual(want.len, s.list.items.len);
    for (want, 0..) |w, i| {
        const from, const to = s.range(&e.buffer, i);
        try testing.expectEqual(w, [2]usize{ from, to });
    }
}

test "find selects the next match from the caret; next and previous wrap" {
    var e = try Editor.init(testing.allocator, "cat dog cat dog");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .move = .{ .motion = .right } });
    try e.run(me, .{ .find = .{ .query = "CAT" } });
    try expectSelected(&e, me, &.{.{ 8, 11 }});
    try e.run(me, .{ .find_next = .{} });
    try expectSelected(&e, me, &.{.{ 0, 3 }}); // wrapped
    try e.run(me, .{ .find_previous = .{} });
    try expectSelected(&e, me, &.{.{ 8, 11 }});
    try e.run(me, .{ .find = .{ .query = "d.g", .regex = true } });
    try expectSelected(&e, me, &.{.{ 12, 15 }});
    try testing.expectError(error.InvalidPattern, e.run(me, .{ .find = .{ .query = "(", .regex = true } }));
}

test "a find that found nothing doesn't select text typed later" {
    var e = try Editor.init(testing.allocator, "abc ");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "zz" } });
    try e.run(me, .{ .move = .{ .motion = .doc_end } });
    try e.run(me, .{ .insert = .{ .text = "zz" } });
    _ = try e.syncFind();
    try expectSelected(&e, me, &.{.{ 6, 6 }});
}

test "select all matches: one selection each, typing edits them all" {
    var e = try Editor.init(testing.allocator, "x = 1; x = 2; xx = 3;");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "x", .whole_word = true, .case_sensitive = true } });
    try e.run(me, .{ .select_all_matches = .{} });
    try expectSelected(&e, me, &.{ .{ 0, 1 }, .{ 7, 8 } });
    try e.run(me, .{ .insert = .{ .text = "y" } });
    try expectText(&e, "y = 1; y = 2; xx = 3;");
}

test "replace: the selected match, then on to the next; replace all as one undo step, with groups" {
    var e = try Editor.init(testing.allocator, "a=1 b=2 c=3");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "(\\w)=(\\d)", .regex = true } });
    try expectSelected(&e, me, &.{.{ 0, 3 }});
    try e.run(me, .{ .replace = .{ .with = "$2:$1" } });
    try expectText(&e, "1:a b=2 c=3");
    try expectSelected(&e, me, &.{.{ 4, 7 }}); // the next
    // Not on a match: replace only moves to the next.
    try e.run(me, .{ .select = .{ .tail = 0, .head = 0 } });
    try e.run(me, .{ .replace = .{ .with = "!" } });
    try expectText(&e, "1:a b=2 c=3");
    try expectSelected(&e, me, &.{.{ 4, 7 }});
    try e.run(me, .{ .replace_all = .{ .with = "<$0>" } });
    try expectText(&e, "1:a <b=2> <c=3>");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "1:a b=2 c=3");
    // With nothing to find, they do nothing.
    var plain = try Editor.init(testing.allocator, "abc");
    defer plain.deinit();
    try plain.run(me, .{ .find_next = .{} });
    try plain.run(me, .{ .replace_all = .{ .with = "x" } });
    try expectText(&plain, "abc");
}
