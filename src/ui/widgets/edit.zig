// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Editing text the caller owns, for the text field and the text area:
//! moves by grapheme cluster (UAX #29) and by word, cleaning text that
//! comes in (typed, pasted), and `TextHistory`, the undo and redo of
//! edits.
//!
//! Spec: https://www.unicode.org/reports/tr29/ (grapheme clusters).

const std = @import("std");
const grapheme = @import("../text/grapheme.zig");

/// What `clean` does with line breaks.
pub const Breaks = enum {
    /// Newlines and tabs become spaces: one line (a text field).
    spaces,
    /// Newlines stay ("\r\n" becomes "\n"), tabs become spaces (a text
    /// area).
    lines,
};

/// `s` without control characters: line breaks as `breaks` says (a
/// lone "\r", an old Mac line end, is one with `.lines`; with `.spaces`
/// it is Enter typed as text, which the Enter key handles: dropped), the
/// rest dropped.
pub fn clean(arena: std.mem.Allocator, s: []const u8, breaks: Breaks) error{OutOfMemory}![]u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    for (s, 0..) |b, k| {
        const keep: ?u8 = switch (b) {
            '\n' => if (breaks == .lines) '\n' else ' ',
            '\t' => ' ',
            // Before a "\n", that one counts.
            '\r' => if (breaks == .lines and (k + 1 == s.len or s[k + 1] != '\n')) '\n' else null,
            0...8, 0x0b...0x0c, 0x0e...0x1f, 0x7f => null,
            else => b,
        };
        if (keep) |kept| {
            out[n] = kept;
            n += 1;
        }
    }
    return out[0..n];
}

/// The undo and redo of a text's edits: each edit is what it removed and
/// put at a place, with the caret before it. The caller keeps it beside
/// the text (and frees it), hands it to the widget editing that text, and
/// calls `clear` when it changes the text itself.
///
/// Typing character after character is one edit, up to a space; `seal`
/// (the caret moved) ends one.
// ponytail: unbounded: every edit is kept until `clear`, fine for
// messages and notes; a byte budget dropping the oldest edits when an
// app keeps one open for days.
pub const TextHistory = struct {
    gpa: std.mem.Allocator,
    edits: std.ArrayList(Edit) = .empty,
    /// What the edits removed and put, back to back.
    bytes: std.ArrayList(u8) = .empty,
    /// Edits done (the rest can be redone).
    done: usize = 0,
    /// The next edit starts a new one, even if it could join the last.
    sealed: bool = false,

    /// The caret and the selection's other end, byte offsets.
    pub const Caret = struct { caret: usize, anchor: usize };

    const Edit = struct {
        at: usize,
        /// Where its removed then put bytes start in `bytes`.
        from: usize,
        removed: usize,
        put: usize,
        before: Caret,
    };

    /// An empty history growing with `gpa`.
    pub fn init(gpa: std.mem.Allocator) TextHistory {
        return .{ .gpa = gpa };
    }

    /// Frees the edits.
    pub fn deinit(h: *TextHistory) void {
        h.edits.deinit(h.gpa);
        h.bytes.deinit(h.gpa);
    }

    /// Forgets every edit: the text changed some other way.
    pub fn clear(h: *TextHistory) void {
        h.edits.clearRetainingCapacity();
        h.bytes.clearRetainingCapacity();
        h.done = 0;
    }

    /// Ends the edit being typed: the next starts a new one.
    pub fn seal(h: *TextHistory) void {
        h.sealed = true;
    }

    /// Notes an edit about to be made: `removed` at `at` replaced by
    /// `put`, the caret at `before`. Drops what could be redone.
    pub fn record(h: *TextHistory, at: usize, removed: []const u8, put: []const u8, before: Caret) error{OutOfMemory}!void {
        if (h.done < h.edits.items.len) {
            h.bytes.shrinkRetainingCapacity(h.edits.items[h.done].from);
            h.edits.shrinkRetainingCapacity(h.done);
        }
        defer h.sealed = false;
        if (!h.sealed and removed.len == 0 and put.len > 0 and put.len <= 4 and h.edits.items.len > 0) {
            const last = &h.edits.items[h.edits.items.len - 1];
            const typed = h.bytes.items[last.from + last.removed ..];
            const joins = last.removed == 0 and at == last.at + last.put and
                typed.len > 0 and !std.ascii.isWhitespace(typed[typed.len - 1]);
            if (joins) {
                try h.bytes.appendSlice(h.gpa, put);
                last.put += put.len;
                return;
            }
        }
        const from = h.bytes.items.len;
        try h.bytes.appendSlice(h.gpa, removed);
        try h.bytes.appendSlice(h.gpa, put);
        try h.edits.append(h.gpa, .{ .at = at, .from = from, .removed = removed.len, .put = put.len, .before = before });
        h.done = h.edits.items.len;
    }

    /// Takes the last edit back in `text`; the caret as it was before it,
    /// or null with nothing to undo. A text that no longer holds what the
    /// edit put (changed without `clear`) clears the history instead.
    pub fn undo(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8)) error{OutOfMemory}!?Caret {
        if (h.done == 0) return null;
        const e = h.edits.items[h.done - 1];
        const removed = h.bytes.items[e.from..][0..e.removed];
        const put = h.bytes.items[e.from + e.removed ..][0..e.put];
        if (!holds(text.items, e.at, put)) {
            h.clear();
            return null;
        }
        try text.replaceRange(gpa, e.at, e.put, removed);
        h.done -= 1;
        h.sealed = true;
        return e.before;
    }

    /// Makes the next undone edit again in `text`; the caret after it,
    /// or null with nothing to redo.
    pub fn redo(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8)) error{OutOfMemory}!?Caret {
        if (h.done == h.edits.items.len) return null;
        const e = h.edits.items[h.done];
        const removed = h.bytes.items[e.from..][0..e.removed];
        const put = h.bytes.items[e.from + e.removed ..][0..e.put];
        if (!holds(text.items, e.at, removed)) {
            h.clear();
            return null;
        }
        try text.replaceRange(gpa, e.at, e.removed, put);
        h.done += 1;
        h.sealed = true;
        return .{ .caret = e.at + e.put, .anchor = e.at + e.put };
    }

    fn holds(text: []const u8, at: usize, s: []const u8) bool {
        return at <= text.len and s.len <= text.len - at and std.mem.eql(u8, text[at..][0..s.len], s);
    }
};

/// `at` within `text`, moved back to the start of the character it is
/// inside of.
pub fn boundary(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and i < text.len and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

/// The grapheme cluster boundary before `at` (0 at the start).
// ponytail: walks from the text's start; fine for a line of a field.
pub fn prevCluster(text: []const u8, at: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = text };
    var last: usize = 0;
    while (it.next()) |_| {
        if (it.i >= at) break;
        last = it.i;
    }
    return last;
}

/// The grapheme cluster boundary after `at` (the end at the end).
pub fn nextCluster(text: []const u8, at: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = text, .i = at };
    _ = it.next() orelse return at;
    return it.i;
}

/// Whether `b` is part of a word: ASCII letters, digits and '_', and
/// every byte of a non-ASCII character.
// ponytail: not UAX #29 word boundaries: non-ASCII punctuation counts as
// word, as in swala's word moves.
pub fn isWord(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

/// The end of the next word after `at`.
pub fn wordRight(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and !isWord(text[i])) i += 1;
    while (i < text.len and isWord(text[i])) i += 1;
    return i;
}

/// The start of the word before `at`.
pub fn wordLeft(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and !isWord(text[i - 1])) i -= 1;
    while (i > 0 and isWord(text[i - 1])) i -= 1;
    return i;
}

/// The run of word bytes (`isWord`) holding byte `at`, or of the other
/// bytes (spaces, punctuation) when `at` is one of those: what a double
/// click selects, as start and end offsets. At the text's end, the run
/// before it.
pub fn wordAround(text: []const u8, at: usize) [2]usize {
    if (text.len == 0) return .{ 0, 0 };
    const i = @min(at, text.len - 1);
    const word = isWord(text[i]);
    var lo = i;
    while (lo > 0 and isWord(text[lo - 1]) == word) lo -= 1;
    var hi = i;
    while (hi < text.len and isWord(text[hi]) == word) hi += 1;
    return .{ lo, hi };
}

const testing = std.testing;

test "wordAround: the word, or the spaces, around a byte" {
    try testing.expectEqual([2]usize{ 6, 9 }, wordAround("hello big world", 7));
    try testing.expectEqual([2]usize{ 6, 9 }, wordAround("hello big world", 6));
    try testing.expectEqual([2]usize{ 5, 6 }, wordAround("hello big world", 5));
    try testing.expectEqual([2]usize{ 10, 15 }, wordAround("hello big world", 15));
    try testing.expectEqual([2]usize{ 2, 4 }, wordAround("ab, cd", 3));
    try testing.expectEqual([2]usize{ 0, 5 }, wordAround("héé!", 1));
    try testing.expectEqual([2]usize{ 0, 0 }, wordAround("", 0));
}

test "undo takes edits back in reverse, redo puts them again; the caret goes with them" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var h: TextHistory = .init(gpa);
    defer h.deinit();
    try text.appendSlice(gpa, "hello world");
    // "world" → "there", then "!" added.
    try h.record(6, "world", "there", .{ .caret = 11, .anchor = 6 });
    text.replaceRangeAssumeCapacity(6, 5, "there");
    try h.record(11, "", "!", .{ .caret = 11, .anchor = 11 });
    try text.appendSlice(gpa, "!");

    try testing.expectEqual(TextHistory.Caret{ .caret = 11, .anchor = 11 }, (try h.undo(gpa, &text)).?);
    try testing.expectEqualStrings("hello there", text.items);
    try testing.expectEqual(TextHistory.Caret{ .caret = 11, .anchor = 6 }, (try h.undo(gpa, &text)).?);
    try testing.expectEqualStrings("hello world", text.items);
    try testing.expectEqual(null, try h.undo(gpa, &text));
    // Redo: the caret after each edit, at the end of what it put.
    try testing.expectEqual(TextHistory.Caret{ .caret = 11, .anchor = 11 }, (try h.redo(gpa, &text)).?);
    try testing.expectEqualStrings("hello there", text.items);
    // A new edit drops what could be redone.
    try h.record(0, "hello", "", .{ .caret = 5, .anchor = 0 });
    text.replaceRangeAssumeCapacity(0, 5, "");
    try testing.expectEqual(null, try h.redo(gpa, &text));
    _ = try h.undo(gpa, &text);
    try testing.expectEqualStrings("hello there", text.items);
}

test "typing one character after another is one edit, until a space or a move" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var h: TextHistory = .init(gpa);
    defer h.deinit();
    for ("ab cd", 0..) |c, k| {
        try h.record(k, "", &.{c}, .{ .caret = k, .anchor = k });
        try text.append(gpa, c);
    }
    _ = try h.undo(gpa, &text);
    try testing.expectEqualStrings("ab ", text.items);
    _ = try h.undo(gpa, &text);
    try testing.expectEqualStrings("", text.items);
}

test "a text changed behind the history's back is never read past its end" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var h: TextHistory = .init(gpa);
    defer h.deinit();
    try h.record(0, "", "a long line", .{ .caret = 0, .anchor = 0 });
    try text.appendSlice(gpa, "a long line");
    text.clearRetainingCapacity(); // the app sent the message
    try testing.expectEqual(null, try h.undo(gpa, &text));
    try testing.expectEqualStrings("", text.items);
}

test "clean keeps or flattens line breaks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a b c d", try clean(a, "a\r\nb\tc\nd\r", .spaces));
    try testing.expectEqualStrings("a\nb c\nd\n", try clean(a, "a\r\nb\tc\nd\r", .lines));
    // Old Mac line ends: a lone "\r" is a line break in text that keeps them.
    try testing.expectEqualStrings("a\nb", try clean(a, "a\rb", .lines));
    try testing.expectEqualStrings("ab", try clean(a, "a\rb", .spaces));
}
