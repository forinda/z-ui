// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cursors and selections over a `Buffer`, one or many (multi-cursor).
//!
//! A selection is two anchors: `tail`, where it was started, and `head`,
//! the caret that moves. Empty (tail = head), it is a cursor. Being
//! anchors, they follow the text when anyone edits it, an agent or a
//! remote peer included.
//!
//! `Selections` keeps them sorted and never overlapping: a move or edit
//! that makes two meet merges them. Moves step over grapheme clusters
//! (UAX #29: "é" written as e + accent is one step, as is "\r\n") and,
//! up and down, keep a goal column (tabs expanded, as swala draws them).
//! Typing, deleting, undo and redo act on every selection at once, as one
//! undo step. Other authors' edits move the anchors without asking, so
//! each edit starts by merging selections that came together.
// ponytail: no word motions, no select-by-click (the view comes with
// #90's follow-ups); undo doesn't restore the selections it was made
// with, they stay where the anchors went.

const std = @import("std");
const zui = @import("zui");
const Buffer = @import("Buffer.zig");
const lines = @import("lines.zig");

pub const Selection = struct {
    /// Where the selection started; doesn't move when it is extended.
    tail: Buffer.Anchor,
    /// The caret.
    head: Buffer.Anchor,
    /// Column up/down moves aim for, kept across them; null after any
    /// other move.
    goal: ?usize = null,
};

/// Where a move goes.
pub const Motion = enum { left, right, word_left, word_right, up, down, line_start, line_end, doc_start, doc_end };

pub const Error = Buffer.Error;

pub const Selections = struct {
    /// Sorted by position, not overlapping, never empty.
    list: std.ArrayList(Selection) = .empty,

    /// One cursor at `at`.
    pub fn init(b: *Buffer, at: usize) error{OutOfMemory}!Selections {
        var s: Selections = .{};
        const sel = try cursor(b, at);
        s.list.append(b.gpa, sel) catch |err| {
            drop(b, sel);
            return err;
        };
        return s;
    }

    pub fn deinit(s: *Selections, b: *Buffer) void {
        for (s.list.items) |sel| drop(b, sel);
        s.list.deinit(b.gpa);
    }

    /// Start and end offset of selection `i` (start <= end).
    pub fn range(s: *const Selections, b: *const Buffer, i: usize) struct { usize, usize } {
        const t = b.offset(s.list.items[i].tail);
        const h = b.offset(s.list.items[i].head);
        return .{ @min(t, h), @max(t, h) };
    }

    /// Caret offset of selection `i`.
    pub fn caret(s: *const Selections, b: *const Buffer, i: usize) usize {
        return b.offset(s.list.items[i].head);
    }

    /// Replaces every selection with one, from `tail` to `head`.
    pub fn set(s: *Selections, b: *Buffer, tail: usize, head: usize) error{OutOfMemory}!void {
        const t = try b.addAnchor(tail, .right);
        errdefer b.removeAnchor(t);
        const sel: Selection = .{ .tail = t, .head = try b.addAnchor(head, .right) };
        for (s.list.items) |old| drop(b, old);
        s.list.clearRetainingCapacity();
        s.list.appendAssumeCapacity(sel);
    }

    /// Replaces every selection with one per range (`{tail, head}`,
    /// sorted, not overlapping); none keeps them as they are.
    pub fn setAll(s: *Selections, b: *Buffer, ranges: []const [2]usize) error{OutOfMemory}!void {
        if (ranges.len == 0) return;
        var fresh: std.ArrayList(Selection) = try .initCapacity(b.gpa, ranges.len);
        errdefer {
            for (fresh.items) |sel| drop(b, sel);
            fresh.deinit(b.gpa);
        }
        for (ranges) |r| {
            const t = try b.addAnchor(r[0], .right);
            errdefer b.removeAnchor(t);
            fresh.appendAssumeCapacity(.{ .tail = t, .head = try b.addAnchor(r[1], .right) });
        }
        for (s.list.items) |old| drop(b, old);
        s.list.deinit(b.gpa);
        s.list = fresh;
        s.normalize(b);
    }

    /// Moves every caret. `extend` keeps the tails (selecting); otherwise
    /// a selection collapses, and left/right on one goes to its start/end.
    pub fn move(s: *Selections, b: *Buffer, motion: Motion, extend: bool) error{OutOfMemory}!void {
        for (s.list.items, 0..) |*sel, i| {
            const start, const end = s.range(b, i);
            const at = b.offset(sel.head);
            var goal: ?usize = null;
            const to = if (!extend and start != end and (motion == .left or motion == .right))
                (if (motion == .left) start else end)
            else switch (motion) {
                .left => try left(b, at),
                .right => try right(b, at),
                .word_left => wordLeft(b, at),
                .word_right => wordRight(b, at),
                .up, .down => blk: {
                    const col = sel.goal orelse try column(b, at);
                    goal = col;
                    const line = (if (motion == .up) above(b, at) else below(b, at)) orelse
                        break :blk if (motion == .up) 0 else b.len();
                    break :blk try atColumn(b, line, col);
                },
                .line_start => b.text.lineStartAt(at),
                .line_end => b.text.lineEndAt(at),
                .doc_start => 0,
                .doc_end => b.len(),
            };
            b.moveAnchor(sel.head, to);
            if (!extend) b.moveAnchor(sel.tail, to);
            sel.goal = goal;
        }
        s.normalize(b);
    }

    /// Adds a cursor on the line above (`up`) or below the topmost or
    /// bottommost caret, at its column.
    pub fn addCursor(s: *Selections, b: *Buffer, up: bool) error{OutOfMemory}!void {
        s.normalize(b);
        const edge = if (up) s.list.items[0] else s.list.items[s.list.items.len - 1];
        const at = b.offset(edge.head);
        const line = (if (up) above(b, at) else below(b, at)) orelse return;
        const col = edge.goal orelse try column(b, at);
        var sel = try cursor(b, try atColumn(b, line, col));
        sel.goal = col;
        s.list.append(b.gpa, sel) catch |err| {
            drop(b, sel);
            return err;
        };
        s.normalize(b);
    }

    /// Adds a cursor at `at` (clamped to the text); one that meets
    /// another merges with it.
    pub fn addCursorAt(s: *Selections, b: *Buffer, at: usize) error{OutOfMemory}!void {
        const sel = try cursor(b, @min(at, b.len()));
        s.list.append(b.gpa, sel) catch |err| {
            drop(b, sel);
            return err;
        };
        s.normalize(b);
    }

    /// Keeps only the first selection (Escape).
    pub fn collapse(s: *Selections, b: *Buffer) void {
        for (s.list.items[1..]) |sel| drop(b, sel);
        s.list.shrinkRetainingCapacity(1);
    }

    /// Types `text` at every selection, replacing what is selected; the
    /// carets end after it. Typing goes into one undo step with the
    /// typing before it, unless something replaced a selection.
    pub fn insert(s: *Selections, b: *Buffer, author: Buffer.Author, text: []const u8) Error!void {
        s.normalize(b); // others' edits may have brought selections together
        const edits = try b.gpa.alloc(Buffer.Edit, s.list.items.len);
        defer b.gpa.free(edits);
        // Heads at the ends: a replaced selection's end lands after the new
        // text, so carets do too, whichever way it was selected.
        for (s.list.items) |*sel| {
            if (b.offset(sel.head) < b.offset(sel.tail)) std.mem.swap(Buffer.Anchor, &sel.head, &sel.tail);
        }
        var merge = true;
        for (edits, 0..) |*e, i| {
            const start, const end = s.range(b, i);
            if (start != end) merge = false;
            e.* = .{ .from = start, .to = end, .text = text };
        }
        try b.editWith(author, edits, .{ .merge = merge });
        s.collapseToHeads(b);
    }

    /// Backspace (`forward` false) or Delete: removes each selection, or
    /// for a cursor the grapheme before or after it.
    pub fn delete(s: *Selections, b: *Buffer, author: Buffer.Author, forward: bool) Error!void {
        s.normalize(b);
        var edits: std.ArrayList(Buffer.Edit) = .empty;
        defer edits.deinit(b.gpa);
        for (0..s.list.items.len) |i| {
            var start, var end = s.range(b, i);
            if (start == end) {
                if (forward) end = try right(b, end) else start = try left(b, start);
            }
            if (start == end) continue; // at the start or end of the text
            // Cursors one step apart reach the same character: one edit.
            if (edits.items.len > 0 and start < edits.items[edits.items.len - 1].to) {
                edits.items[edits.items.len - 1].to = @max(end, edits.items[edits.items.len - 1].to);
                continue;
            }
            try edits.append(b.gpa, .{ .from = start, .to = end, .text = "" });
        }
        try b.edit(author, edits.items);
        s.collapseToHeads(b);
    }

    /// Reverts `author`'s last change; false when there is none.
    pub fn undo(s: *Selections, b: *Buffer, author: Buffer.Author) (Error || error{Conflict})!bool {
        defer s.normalize(b);
        return b.undo(author);
    }

    /// Applies again what `author`'s last undo reverted.
    pub fn redo(s: *Selections, b: *Buffer, author: Buffer.Author) (Error || error{Conflict})!bool {
        defer s.normalize(b);
        return b.redo(author);
    }

    fn collapseToHeads(s: *Selections, b: *Buffer) void {
        for (s.list.items) |*sel| {
            b.moveAnchor(sel.tail, b.offset(sel.head));
            sel.goal = null;
        }
        s.normalize(b);
    }

    /// Sorts, and merges selections that overlap (or cursors that meet).
    fn normalize(s: *Selections, b: *Buffer) void {
        const Ctx = struct {
            b: *const Buffer,
            fn less(c: @This(), x: Selection, y: Selection) bool {
                return @min(c.b.offset(x.tail), c.b.offset(x.head)) < @min(c.b.offset(y.tail), c.b.offset(y.head));
            }
        };
        std.mem.sort(Selection, s.list.items, Ctx{ .b = b }, Ctx.less);
        var out: usize = 0;
        for (s.list.items) |sel| {
            if (out > 0) {
                const prev = &s.list.items[out - 1];
                const p_start = @min(b.offset(prev.tail), b.offset(prev.head));
                const p_end = @max(b.offset(prev.tail), b.offset(prev.head));
                const start = @min(b.offset(sel.tail), b.offset(sel.head));
                const end = @max(b.offset(sel.tail), b.offset(sel.head));
                if (start < p_end or start == p_start) {
                    // One selection covering both, caret on the side the
                    // later one's caret was.
                    const lo = @min(p_start, start);
                    const hi = @max(p_end, end);
                    const forward = b.offset(sel.head) >= b.offset(sel.tail);
                    b.moveAnchor(prev.tail, if (forward) lo else hi);
                    b.moveAnchor(prev.head, if (forward) hi else lo);
                    drop(b, sel);
                    continue;
                }
            }
            s.list.items[out] = sel;
            out += 1;
        }
        s.list.shrinkRetainingCapacity(out);
    }
};

fn cursor(b: *Buffer, at: usize) error{OutOfMemory}!Selection {
    const tail = try b.addAnchor(at, .right);
    errdefer b.removeAnchor(tail);
    return .{ .tail = tail, .head = try b.addAnchor(at, .right) };
}

fn drop(b: *Buffer, sel: Selection) void {
    b.removeAnchor(sel.tail);
    b.removeAnchor(sel.head);
}

// Lines are found by scanning from an offset, never by number: line
// numbers wait for a big file's newlines to be counted, carets don't.

/// Start of the line above `at`'s; null on the first line.
fn above(b: *const Buffer, at: usize) ?usize {
    const start = b.text.lineStartAt(at);
    return if (start == 0) null else b.text.lineStartAt(start - 1);
}

/// Start of the line below `at`'s; null on the last line.
fn below(b: *const Buffer, at: usize) ?usize {
    return b.text.nextLineStart(at);
}

// Steps read a window of the rope around the caret, never the line:
// a line can be gigabytes long. Clusters don't depend on what precedes
// them, so reading from the caret (a boundary) finds the next one; the
// previous one is found from the line's start, or from a character
// boundary a window back on a long line.
// ponytail: a cluster longer than the window (a letter with thousands
// of accents) is stepped through in parts.

/// Bytes read before the caret to step left.
const window = 4096;

/// One grapheme left of `at`; from a line's start, the previous line's end.
fn left(b: *const Buffer, at: usize) error{OutOfMemory}!usize {
    if (at == 0) return 0;
    const from = at -| window;
    var buf: [window]u8 = undefined;
    const before = b.text.copy(from, buf[0 .. at - from]);
    if (before[before.len - 1] == '\n') {
        // At a line's start: before the previous line's "\n" or "\r\n".
        return if (before.len >= 2 and before[before.len - 2] == '\r') at - 2 else at - 1;
    }
    var i: usize = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |nl| nl + 1 else 0;
    if (i == 0 and from > 0) {
        // No line start in the window: start at a character boundary.
        while (i < before.len - 1 and before[i] & 0xc0 == 0x80) i += 1;
    }
    // Regional indicators pair from the start of their run: one more
    // before the window than the window shows pairs differently.
    if (isRegional(before[i..]) and regionalBefore(b, from + i) % 2 == 1) i += 4;
    var it: zui.grapheme.Iterator = .{ .bytes = before, .i = i };
    var last = i;
    while (it.next()) |_| {
        if (it.i >= before.len) break;
        last = it.i;
    }
    return from + last;
}

/// Whether `bytes` starts with a regional indicator (U+1F1E6..U+1F1FF,
/// F0 9F 87 A6..BF).
fn isRegional(bytes: []const u8) bool {
    return bytes.len >= 4 and bytes[0] == 0xf0 and bytes[1] == 0x9f and bytes[2] == 0x87 and bytes[3] >= 0xa6 and bytes[3] <= 0xbf;
}

/// Regional indicators right before `at`.
// ponytail: counts the whole run, a step per flag: a line of a million
// flags takes a moment per step left.
fn regionalBefore(b: *const Buffer, at: usize) usize {
    var n: usize = 0;
    var pos = at;
    var buf: [4]u8 = undefined;
    while (pos >= 4 and isRegional(b.text.copy(pos - 4, &buf))) : (pos -= 4) n += 1;
    return n;
}

/// One grapheme right of `at`; from a line's end, the next line's start.
fn right(b: *const Buffer, at: usize) error{OutOfMemory}!usize {
    var c: lines.Clusters = .init(&b.text, at, b.len());
    _ = c.next() orelse return b.len(); // "\r\n" is one cluster
    return c.pos;
}

/// Whether `c` is part of a word: ASCII letters, digits and '_', and
/// every byte of a non-ASCII character.
// ponytail: a simplification of UAX #29 word boundaries: non-ASCII
// punctuation and spaces count as word characters, and CJK runs are one
// word.
// ponytail: word moves read one byte at a time from the rope (a tree
// walk each); a word or a gap of many megabytes takes seconds.
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// End of the next word after `at`: past what isn't word, then the word.
fn wordRight(b: *const Buffer, at: usize) usize {
    var i = at;
    while (i < b.len() and !isWord(b.text.byteAt(i))) i += 1;
    while (i < b.len() and isWord(b.text.byteAt(i))) i += 1;
    return i;
}

/// Start of the word before `at`: back past what isn't word, then the word.
fn wordLeft(b: *const Buffer, at: usize) usize {
    var i = at;
    while (i > 0 and !isWord(b.text.byteAt(i - 1))) i -= 1;
    while (i > 0 and isWord(b.text.byteAt(i - 1))) i -= 1;
    return i;
}

/// The column `at` is in: graphemes and tabs before it on its line.
// ponytail: reads the line from its start to `at` (a window at a time,
// nothing kept): a caret far into a gigabyte line takes that long.
fn column(b: *const Buffer, at: usize) error{OutOfMemory}!usize {
    var c: lines.Clusters = .init(&b.text, b.text.lineStartAt(at), at);
    var n: usize = 0;
    while (c.next()) |g| n = lines.advance(n, g);
    return n;
}

/// The place on the line starting at `start` nearest column `col` without
/// passing it.
fn atColumn(b: *const Buffer, start: usize, col: usize) error{OutOfMemory}!usize {
    var c: lines.Clusters = .init(&b.text, start, b.len());
    var n: usize = 0;
    var at = start;
    while (c.next()) |g| {
        if (g[0] == '\n' or std.mem.eql(u8, g, "\r\n")) break; // the line's end
        const next = lines.advance(n, g);
        if (next > col) break;
        n = next;
        at = c.pos;
    }
    return at;
}

const testing = std.testing;

/// The buffer's text with `|` at carets and `[` `]` around selections.
fn expectView(b: *const Buffer, s: *const Selections, want: []const u8) !void {
    const text = try b.text.dupe(testing.allocator, 0, b.len());
    defer testing.allocator.free(text);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var i: usize = 0;
    for (0..s.list.items.len) |k| {
        const start, const end = s.range(b, k);
        try out.appendSlice(testing.allocator, text[i..start]);
        if (start == end) {
            try out.append(testing.allocator, '|');
        } else {
            try out.append(testing.allocator, '[');
            try out.appendSlice(testing.allocator, text[start..end]);
            try out.append(testing.allocator, ']');
        }
        i = end;
    }
    try out.appendSlice(testing.allocator, text[i..]);
    try testing.expectEqualStrings(want, out.items);
}

test "left and right step over grapheme clusters and line endings" {
    var b = try Buffer.init(testing.allocator, 0, "ae\u{301}\r\nz");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    const stops = [_]usize{ 1, 4, 6, 7, 7 }; // a | é | \r\n | z | end
    for (stops) |want| {
        try s.move(&b, .right, false);
        try testing.expectEqual(want, s.caret(&b, 0));
    }
    for ([_]usize{ 6, 4, 1, 0, 0 }) |want| {
        try s.move(&b, .left, false);
        try testing.expectEqual(want, s.caret(&b, 0));
    }
}

test "up and down keep the goal column through short lines and tabs" {
    var b = try Buffer.init(testing.allocator, 0, "abcdefgh\nab\n\tcdef");
    defer b.deinit();
    var s = try Selections.init(&b, 6); // column 6
    defer s.deinit(&b);
    try s.move(&b, .down, false);
    try expectView(&b, &s, "abcdefgh\nab|\n\tcdef"); // short line: its end
    try s.move(&b, .down, false);
    try expectView(&b, &s, "abcdefgh\nab\n\tcd|ef"); // tab is 4 columns
    try s.move(&b, .up, false);
    try s.move(&b, .up, false);
    try expectView(&b, &s, "abcdef|gh\nab\n\tcdef");
    try s.move(&b, .up, false); // first line: to the start
    try expectView(&b, &s, "|abcdefgh\nab\n\tcdef");
    try s.move(&b, .doc_end, false);
    try s.move(&b, .line_start, false);
    try expectView(&b, &s, "abcdefgh\nab\n|\tcdef");
}

test "extending selects; moving without extend collapses to the side" {
    var b = try Buffer.init(testing.allocator, 0, "hello world");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    for (0..5) |_| try s.move(&b, .right, true);
    try expectView(&b, &s, "[hello] world");
    try s.move(&b, .left, false);
    try expectView(&b, &s, "|hello world");
    try s.move(&b, .line_end, true);
    try expectView(&b, &s, "[hello world]");
    try s.move(&b, .right, false);
    try expectView(&b, &s, "hello world|");
}

test "typing at several cursors, one undo step" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc");
    defer b.deinit();
    var s = try Selections.init(&b, 1);
    defer s.deinit(&b);
    try s.addCursor(&b, false);
    try s.addCursor(&b, false);
    try expectView(&b, &s, "a|\nb|\nc|");
    for ([_][]const u8{ ";", " ", "/" }) |t| try s.insert(&b, Buffer.local, t);
    try expectView(&b, &s, "a; /|\nb; /|\nc; /|");
    try s.delete(&b, Buffer.local, false);
    try expectView(&b, &s, "a; |\nb; |\nc; |");
    try testing.expect(try s.undo(&b, Buffer.local)); // the backspace
    try testing.expect(try s.undo(&b, Buffer.local)); // all the typing
    try testing.expectEqual(5, b.len());
    try testing.expect(try s.redo(&b, Buffer.local));
    try expectView(&b, &s, "a; /|\nb; /|\nc; /|");
    s.collapse(&b);
    try expectView(&b, &s, "a; /|\nb; /\nc; /");
}

test "typing replaces selections; cursors that meet merge" {
    var b = try Buffer.init(testing.allocator, 0, "abcd");
    defer b.deinit();
    var s = try Selections.init(&b, 1);
    defer s.deinit(&b);
    try s.addCursor(&b, false); // only one line: nothing added
    try testing.expectEqual(1, s.list.items.len);
    try s.set(&b, 1, 3);
    try s.insert(&b, Buffer.local, "X");
    try expectView(&b, &s, "aX|d");

    var b2 = try Buffer.init(testing.allocator, 0, "ab\ncd");
    defer b2.deinit();
    var s2 = try Selections.init(&b2, 1);
    defer s2.deinit(&b2);
    try s2.addCursor(&b2, false); // a|b c|d
    try s2.move(&b2, .doc_start, false); // both to 0: one cursor
    try expectView(&b2, &s2, "|ab\ncd");
    try s2.delete(&b2, Buffer.local, false); // nothing before it
    try expectView(&b2, &s2, "|ab\ncd");
    try s2.delete(&b2, Buffer.local, true);
    try expectView(&b2, &s2, "|b\ncd");
}

test "backspace deletes a whole grapheme; cursors one apart delete once" {
    var b = try Buffer.init(testing.allocator, 0, "xe\u{301}y");
    defer b.deinit();
    var s = try Selections.init(&b, 4);
    defer s.deinit(&b);
    try s.delete(&b, Buffer.local, false);
    try expectView(&b, &s, "x|y");
    try s.set(&b, 1, 1);
    try s.list.append(b.gpa, try cursor(&b, 2));
    try s.delete(&b, Buffer.local, false); // "x" and "y": two edits
    try expectView(&b, &s, "|");
}

test "selections follow another author's edit" {
    var b = try Buffer.init(testing.allocator, 0, "let a = 1;");
    defer b.deinit();
    var s = try Selections.init(&b, 4);
    defer s.deinit(&b);
    try s.move(&b, .right, true);
    try b.edit(1, &.{.{ .from = 0, .to = 0, .text = "pub " }});
    try expectView(&b, &s, "pub let [a] = 1;");
}

test "cursors another author's edit brought together type once" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\n");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    try s.addCursor(&b, false); // at 0 and 2
    try b.edit(1, &.{.{ .from = 0, .to = 4, .text = "" }}); // both now at 0
    try s.insert(&b, Buffer.local, "x");
    try expectView(&b, &s, "x|c\n");
}

test "replacing a backward selection leaves the caret after the new text" {
    var b = try Buffer.init(testing.allocator, 0, "abcd");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    try s.set(&b, 3, 1); // "bc", caret at its start
    try s.insert(&b, Buffer.local, "X");
    try expectView(&b, &s, "aX|d");
    try s.insert(&b, Buffer.local, "Y");
    try expectView(&b, &s, "aXY|d");
}

test "running out of memory adding a cursor leaves no stray anchors" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var b = try Buffer.init(failing.allocator(), 0, "a\nb\nc");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    var k: usize = 0;
    while (true) : (k += 1) {
        const live = liveAnchors(&b);
        s.list.shrinkAndFree(b.gpa, s.list.items.len); // so adding to it allocates
        failing.fail_index = failing.alloc_index + k;
        if (s.addCursor(&b, false)) |_| break else |_| {}
        try testing.expectEqual(live, liveAnchors(&b));
    }
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(2, s.list.items.len);
}

fn liveAnchors(b: *const Buffer) usize {
    var n: usize = 0;
    for (b.anchors.items) |a| n += @intFromBool(a != null);
    return n;
}

test "word motions skip to the end of the next word and the start of the previous" {
    var b = try Buffer.init(testing.allocator, 0, "foo bar.baz\nqux");
    defer b.deinit();
    var s = try Selections.init(&b, 0);
    defer s.deinit(&b);
    for ([_]usize{ 3, 7, 11, 15, 15 }) |want| {
        try s.move(&b, .word_right, false);
        try testing.expectEqual(want, s.caret(&b, 0));
    }
    for ([_]usize{ 12, 8, 4, 0, 0 }) |want| {
        try s.move(&b, .word_left, false);
        try testing.expectEqual(want, s.caret(&b, 0));
    }
    try s.move(&b, .word_right, true);
    try expectView(&b, &s, "[foo] bar.baz\nqux");
}

test "a cursor added at an offset joins the others, merged if it meets one" {
    var b = try Buffer.init(testing.allocator, 0, "abcdef");
    defer b.deinit();
    var s = try Selections.init(&b, 1);
    defer s.deinit(&b);
    try s.addCursorAt(&b, 4);
    try expectView(&b, &s, "a|bcd|ef");
    try s.addCursorAt(&b, 1);
    try expectView(&b, &s, "a|bcd|ef");
    try s.addCursorAt(&b, 99); // clamped
    try expectView(&b, &s, "a|bcd|ef|");
}

test "moving on a long line copies nothing of it" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "short\n");
    for (0..1 << 20) |_| try text.appendSlice(testing.allocator, "ab\u{301}c"); // 5 MiB line
    try text.appendSlice(testing.allocator, "\r\nend");
    var b = try Buffer.init(testing.allocator, 0, text.items);
    defer b.deinit();
    const mid = 6 + 5 * 1000;
    var s = try Selections.init(&b, mid);
    defer s.deinit(&b);
    // Any allocation now fails the test: a step reads around the caret.
    const gpa = b.gpa;
    b.gpa = testing.failing_allocator;
    defer b.gpa = gpa;
    try s.move(&b, .right, false);
    try testing.expectEqual(mid + 1, s.caret(&b, 0)); // a
    try s.move(&b, .right, false);
    try testing.expectEqual(mid + 4, s.caret(&b, 0)); // b + accent
    try s.move(&b, .left, false);
    try s.move(&b, .left, false);
    try testing.expectEqual(mid, s.caret(&b, 0));
    try s.move(&b, .up, false); // column 3000 on "short": its end
    try testing.expectEqual(5, s.caret(&b, 0));
    try s.move(&b, .down, false); // back at the goal column
    try testing.expectEqual(mid, s.caret(&b, 0));
    try s.move(&b, .line_end, false);
    const end = text.items.len - 5;
    try testing.expectEqual(end, s.caret(&b, 0));
    try s.move(&b, .right, false); // over "\r\n"
    try testing.expectEqual(end + 2, s.caret(&b, 0));
    try s.move(&b, .left, false);
    try testing.expectEqual(end, s.caret(&b, 0));
    try s.move(&b, .left, false);
    try testing.expectEqual(end - 1, s.caret(&b, 0)); // c
}

test "left over a long run of flags keeps their pairs" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..1025) |_| try text.appendSlice(testing.allocator, "\u{1F1E6}"); // 1025 regional indicators
    var b = try Buffer.init(testing.allocator, 0, text.items);
    defer b.deinit();
    var s = try Selections.init(&b, 4100);
    defer s.deinit(&b);
    try s.move(&b, .left, false); // the last one is alone: one back
    try testing.expectEqual(4096, s.caret(&b, 0));
    try s.move(&b, .left, false); // then a pair
    try testing.expectEqual(4088, s.caret(&b, 0));
}
