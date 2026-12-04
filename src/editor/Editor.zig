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
};

pub const Error = Buffer.Error || error{Conflict};

gpa: std.mem.Allocator,
buffer: Buffer,
/// Each author's selections, made on first use (a cursor at the start).
selections: std.AutoHashMapUnmanaged(Buffer.Author, Selections) = .empty,

pub fn init(gpa: std.mem.Allocator, initial: []const u8) error{OutOfMemory}!Editor {
    return .{ .gpa = gpa, .buffer = try Buffer.init(gpa, 0, initial) };
}

/// An editor over `initial`, which it takes (a file's mapped rope, say).
pub fn fromRope(gpa: std.mem.Allocator, initial: Buffer.Rope) Editor {
    return .{ .gpa = gpa, .buffer = .fromRope(gpa, 0, initial) };
}

pub fn deinit(e: *Editor) void {
    var it = e.selections.valueIterator();
    while (it.next()) |s| s.deinit(&e.buffer);
    e.selections.deinit(e.gpa);
    e.buffer.deinit();
}

/// Runs `command` as `author`. `error.Conflict`: undo or redo of a change
/// someone else has since edited over (it is dropped, see Buffer.undo).
pub fn run(e: *Editor, author: Buffer.Author, command: Command) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    // Anything but typing ends a run of typing (one undo step per run).
    if (command != .insert) b.endTyping(author);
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
    }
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
