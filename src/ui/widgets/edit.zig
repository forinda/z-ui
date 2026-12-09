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
/// (the caret moved) ends one. The edits of one change at several carets
/// are one step (`recordStep`), undone and redone whole, every caret
/// with it (`undoInto`, `redoInto`).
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
    pub const Caret = struct {
        caret: usize,
        anchor: usize,
        /// The main caret of several (a text area's, the one input
        /// methods and screen readers follow); one alone is.
        main: bool = true,
    };

    /// One edit of a step at several carets (`recordStep`): `removed` at
    /// `at` replaced by `put`, the caret before it `before`.
    pub const Change = struct { at: usize, removed: []const u8, put: []const u8, before: Caret };

    const Edit = struct {
        at: usize,
        /// Where its removed then put bytes start in `bytes`.
        from: usize,
        removed: usize,
        put: usize,
        before: Caret,
        /// Undone and redone with the edit before it: one step.
        joined: bool = false,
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

    /// Notes the edits of one step at several carets, about to be made
    /// in the order given, each ending at or before where the one before
    /// it starts (from the text's end, so an edit never moves the next
    /// one's offsets). Undone and redone as one; never joined with typing
    /// before or after it. One change is `record`'s. All or nothing:
    /// out of memory notes none.
    pub fn recordStep(h: *TextHistory, changes: []const Change) error{OutOfMemory}!void {
        if (changes.len == 0) return;
        if (changes.len == 1) {
            h.seal();
            try h.record(changes[0].at, changes[0].removed, changes[0].put, changes[0].before);
            h.sealed = true;
            return;
        }
        // Room first, past what's kept: nothing changes until it all fits.
        const keep = if (h.done < h.edits.items.len) h.edits.items[h.done].from else h.bytes.items.len;
        var total: usize = 0;
        for (changes) |c| total += c.removed.len + c.put.len;
        try h.edits.ensureTotalCapacity(h.gpa, h.done + changes.len);
        try h.bytes.ensureTotalCapacity(h.gpa, keep + total);
        h.bytes.shrinkRetainingCapacity(keep);
        h.edits.shrinkRetainingCapacity(h.done);
        for (changes, 0..) |c, k| {
            const from = h.bytes.items.len;
            h.bytes.appendSliceAssumeCapacity(c.removed);
            h.bytes.appendSliceAssumeCapacity(c.put);
            h.edits.appendAssumeCapacity(.{ .at = c.at, .from = from, .removed = c.removed.len, .put = c.put.len, .before = c.before, .joined = k > 0 });
        }
        h.done = h.edits.items.len;
        h.sealed = true;
    }

    /// Takes the last step back in `text` (`undo`), putting the carets
    /// before it in `out`, the main one first, as many as fit; null with
    /// nothing to undo. All or nothing: out of memory changes nothing.
    pub fn undoInto(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8), out: []Caret) error{OutOfMemory}!?[]Caret {
        if (h.done == 0) return null;
        var first = h.done - 1;
        while (first > 0 and h.edits.items[first].joined) first -= 1;
        const step = h.edits.items[first..h.done];
        // Checked in the text as it is: an edit is moved by those made
        // after it (before it in the text).
        var shift: isize = 0;
        var grow: usize = 0;
        var k = step.len;
        while (k > 0) {
            k -= 1;
            const e = step[k];
            const at = @as(isize, @intCast(e.at)) + shift;
            if (at < 0 or !holds(text.items, @intCast(at), h.putOf(e))) {
                h.clear();
                return null;
            }
            shift += @as(isize, @intCast(e.put)) - @as(isize, @intCast(e.removed));
            grow += e.removed;
        }
        try text.ensureUnusedCapacity(gpa, grow);
        // The last made first: each then sits at its own offset.
        k = step.len;
        while (k > 0) {
            k -= 1;
            const e = step[k];
            text.replaceRangeAssumeCapacity(e.at, e.put, h.removedOf(e));
        }
        h.done = first;
        h.sealed = true;
        var n: usize = 0;
        for (step) |e| n = putCaret(out, n, e.before);
        return out[0..n];
    }

    /// Makes the next undone step again in `text` (`redo`), putting the
    /// carets after it in `out`, the main one first, as many as fit;
    /// null with nothing to redo. All or nothing.
    pub fn redoInto(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8), out: []Caret) error{OutOfMemory}!?[]Caret {
        if (h.done == h.edits.items.len) return null;
        var end = h.done + 1;
        while (end < h.edits.items.len and h.edits.items[end].joined) end += 1;
        const step = h.edits.items[h.done..end];
        // Made in order, each at or before the last: none moves the next.
        var grow: usize = 0;
        for (step) |e| {
            if (!holds(text.items, e.at, h.removedOf(e))) {
                h.clear();
                return null;
            }
            grow += e.put;
        }
        try text.ensureUnusedCapacity(gpa, grow);
        for (step) |e| text.replaceRangeAssumeCapacity(e.at, e.removed, h.putOf(e));
        h.done = end;
        h.sealed = true;
        // Each caret after its edit, moved by the edits made after it.
        var n: usize = 0;
        for (step, 0..) |e, k| {
            var at: isize = @intCast(e.at + e.put);
            for (step[k + 1 ..]) |later| at += @as(isize, @intCast(later.put)) - @as(isize, @intCast(later.removed));
            const p: usize = @intCast(@max(0, at));
            n = putCaret(out, n, .{ .caret = p, .anchor = p, .main = e.before.main });
        }
        return out[0..n];
    }

    /// `c` into `out` holding `n`: the main caret first, the rest after
    /// while they fit. The new count.
    fn putCaret(out: []Caret, n: usize, c: Caret) usize {
        if (out.len == 0) return 0;
        if (c.main) {
            if (n == out.len) {
                out[n - 1] = out[0];
            } else if (n > 0) out[n] = out[0];
            out[0] = c;
            return @min(n + 1, out.len);
        }
        if (n == out.len) return n;
        out[n] = c;
        return n + 1;
    }

    fn putOf(h: *const TextHistory, e: Edit) []const u8 {
        return h.bytes.items[e.from + e.removed ..][0..e.put];
    }

    fn removedOf(h: *const TextHistory, e: Edit) []const u8 {
        return h.bytes.items[e.from..][0..e.removed];
    }

    /// Takes the last edit back in `text` (a step at several carets
    /// whole: `undoInto`); the caret as it was before it (the main one),
    /// or null with nothing to undo. A text that no longer holds what the
    /// edit put (changed without `clear`) clears the history instead.
    pub fn undo(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8)) error{OutOfMemory}!?Caret {
        var one: [1]Caret = undefined;
        return if (try h.undoInto(gpa, text, &one)) |c| c[0] else null;
    }

    /// Makes the next undone edit again in `text` (a step whole:
    /// `redoInto`); the caret after it (the main one), or null with
    /// nothing to redo.
    pub fn redo(h: *TextHistory, gpa: std.mem.Allocator, text: *std.ArrayList(u8)) error{OutOfMemory}!?Caret {
        var one: [1]Caret = undefined;
        return if (try h.redoInto(gpa, text, &one)) |c| c[0] else null;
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

/// `changes` (as `recordStep` takes them) made in `text`.
fn applyStep(text: *std.ArrayList(u8), changes: []const TextHistory.Change) !void {
    for (changes) |c| try text.replaceRange(testing.allocator, c.at, c.removed.len, c.put);
}

test "a step at several carets undoes and redoes as one, every caret with it, the main one first" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var h: TextHistory = .init(gpa);
    defer h.deinit();
    try text.appendSlice(gpa, "ab ab ab");
    // Typed before it: a step never joins it.
    try h.record(8, "", "c", .{ .caret = 8, .anchor = 8 });
    try text.append(gpa, 'c');
    // "!" at 2, 5 and 9 (main 5), from the end; "c" after 9 selected.
    const step = [_]TextHistory.Change{
        .{ .at = 8, .removed = "c", .put = "!", .before = .{ .caret = 9, .anchor = 8, .main = false } },
        .{ .at = 5, .removed = "", .put = "!", .before = .{ .caret = 5, .anchor = 5 } },
        .{ .at = 2, .removed = "", .put = "!", .before = .{ .caret = 2, .anchor = 2, .main = false } },
    };
    try h.recordStep(&step);
    try applyStep(&text, &step);
    try testing.expectEqualStrings("ab! ab! ab!", text.items);
    var buf: [4]TextHistory.Caret = undefined;
    const back = (try h.undoInto(gpa, &text, &buf)).?;
    try testing.expectEqualStrings("ab ab abc", text.items);
    try testing.expectEqualSlices(TextHistory.Caret, &.{
        .{ .caret = 5, .anchor = 5 },
        .{ .caret = 9, .anchor = 8, .main = false },
        .{ .caret = 2, .anchor = 2, .main = false },
    }, back);
    const again = (try h.redoInto(gpa, &text, &buf)).?;
    try testing.expectEqualStrings("ab! ab! ab!", text.items);
    try testing.expectEqualSlices(TextHistory.Caret, &.{
        .{ .caret = 7, .anchor = 7 },
        .{ .caret = 11, .anchor = 11, .main = false },
        .{ .caret = 3, .anchor = 3, .main = false },
    }, again);
    // Two undos: the step, then the "c" typed before it, alone.
    _ = try h.undo(gpa, &text);
    try testing.expectEqual(TextHistory.Caret{ .caret = 8, .anchor = 8 }, (try h.undo(gpa, &text)).?);
    try testing.expectEqualStrings("ab ab ab", text.items);
    // A caller with room for one gets the main caret.
    _ = try h.redo(gpa, &text);
    try testing.expectEqual(TextHistory.Caret{ .caret = 7, .anchor = 7 }, (try h.redo(gpa, &text)).?);
    // Typing after a step doesn't join it.
    try h.record(7, "", "x", .{ .caret = 7, .anchor = 7 });
    try text.insert(gpa, 7, 'x');
    _ = try h.undo(gpa, &text);
    try testing.expectEqualStrings("ab! ab! ab!", text.items);
}

test "a step whose text changed behind the history's back changes nothing and clears it" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var h: TextHistory = .init(gpa);
    defer h.deinit();
    try text.appendSlice(gpa, "a b");
    const step = [_]TextHistory.Change{
        .{ .at = 3, .removed = "", .put = "!", .before = .{ .caret = 3, .anchor = 3 } },
        .{ .at = 1, .removed = "", .put = "!", .before = .{ .caret = 1, .anchor = 1, .main = false } },
    };
    try h.recordStep(&step);
    try applyStep(&text, &step);
    text.items[4] = '?'; // the first change's "!", the one checked last
    var buf: [2]TextHistory.Caret = undefined;
    try testing.expectEqual(null, try h.undoInto(gpa, &text, &buf));
    try testing.expectEqualStrings("a! b?", text.items);
    try testing.expectEqual(0, h.edits.items.len);
}

test "a step recorded, undone or redone out of memory changes nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            var h: TextHistory = .init(gpa);
            defer h.deinit();
            try text.appendSlice(gpa, "one two");
            const step = [_]TextHistory.Change{
                .{ .at = 4, .removed = "two", .put = "2", .before = .{ .caret = 7, .anchor = 4 } },
                .{ .at = 0, .removed = "one", .put = "1", .before = .{ .caret = 3, .anchor = 0, .main = false } },
            };
            h.recordStep(&step) catch |e| {
                try testing.expectEqual(0, h.edits.items.len);
                try testing.expectEqual(0, h.bytes.items.len);
                return e;
            };
            try applyStep(&text, &step);
            var buf: [2]TextHistory.Caret = undefined;
            _ = h.undoInto(gpa, &text, &buf) catch |e| {
                try testing.expectEqualStrings("1 2", text.items);
                return e;
            };
            try testing.expectEqualStrings("one two", text.items);
            _ = h.redoInto(gpa, &text, &buf) catch |e| {
                try testing.expectEqualStrings("one two", text.items);
                return e;
            };
            try testing.expectEqualStrings("1 2", text.items);
        }
    }.run, .{});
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
