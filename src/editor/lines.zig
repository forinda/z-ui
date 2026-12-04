// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Virtualized lines: what swala needs to draw only the visible part of
//! a file, however big. `Lines` finds lines in the rope: by number once
//! its newlines are counted, by estimate (bytes per line at the file's
//! start) until then, so a huge file scrolls while it is being counted.
//! A line is read only as far as the view needs (`text`). `visible` turns
//! a scroll offset into a range of lines.
//!
//! Columns count grapheme clusters (one per malformed subpart too, as
//! zui's UTF-8 decoder sees them), with tabs to the next multiple of
//! the tab width (`tabWidth`, a setting: `tab_width` in config.json).

const std = @import("std");
const grapheme = @import("zui").grapheme;
const rope = @import("rope.zig");
const Rope = rope.Rope;

/// Columns between tab stops; read from any thread (the line counter's
/// widest line).
// ponytail: one for the process, as swala has one document; per
// document (each language's) when it opens several.
var tab_width: std.atomic.Value(u8) = .init(4);

/// Columns between tab stops.
pub fn tabWidth() usize {
    return tab_width.load(.monotonic);
}

/// Sets the columns between tab stops, clamped to 1..16.
pub fn setTabWidth(n: usize) void {
    tab_width.store(@intCast(std.math.clamp(n, 1, 16)), .monotonic);
}

/// Bytes at the start of a text sampled for the bytes-per-line estimate.
const sample = 64 << 10;

/// Most bytes read looking for a line's end before lines are counted:
/// past it, a row starts provisionally where the search stopped.
pub const scan_budget = 256 << 10;

/// Lines of a rope. Lines end at '\n'; a trailing "\r" is not part of the
/// line.
pub const Lines = struct {
    rope: *const Rope,
    /// Bytes per line at the text's start, for estimates.
    per_line: usize,

    pub fn init(r: *const Rope) Lines {
        var buf: [sample]u8 = undefined;
        const head = r.copy(0, &buf);
        const newlines = std.mem.count(u8, head, "\n");
        return .{ .rope = r, .per_line = @max(1, head.len / @max(1, newlines)) };
    }

    /// Whether lines are counted: `count` and `start` are exact.
    pub fn known(l: *const Lines) bool {
        return l.rope.linesKnown();
    }

    /// Number of lines, or an estimate until counted.
    pub fn count(l: *const Lines) usize {
        return l.rope.lineCount() orelse l.rope.len() / l.per_line + 1;
    }

    /// Where line `i` starts, or (until counted) the first line start at
    /// or after the byte the estimate puts it at: scrolling down never
    /// shows an earlier line. With no line start within `scan_budget`
    /// (the estimate landed in a long line), the row starts there,
    /// provisionally. `len` past the last line.
    pub fn start(l: *const Lines, i: usize) usize {
        if (l.rope.lineStart(i)) |at| return at;
        const at = @min(std.math.mul(usize, i, l.per_line) catch l.rope.len(), l.rope.len());
        if (at == 0 or l.rope.byteAt(at - 1) == '\n') return at;
        // `+ 1`: a newline right at the budget still ends the line.
        return l.rope.nextLineStartBefore(at, at +| scan_budget +| 1) orelse l.boundary(at);
    }

    /// Start of the row after the one starting at `at`: the next line,
    /// or (until counted, past `scan_budget` without a newline) where
    /// the search stopped, so a gigabyte line costs a budget per row, not
    /// its length. Null on the last.
    pub fn next(l: *const Lines, at: usize) ?usize {
        // Counted: newline-free blocks are skipped by their counts.
        if (l.known()) return l.rope.nextLineStart(at);
        const limit = at +| scan_budget;
        if (l.rope.nextLineStartBefore(at, limit +| 1)) |n| return n;
        if (limit >= l.rope.len()) return null;
        return l.boundary(limit);
    }

    /// Where a row ends, given where the next starts (`next`): before
    /// its '\n' (`breaks`), or, for a row the budget cut, where the next
    /// starts.
    pub const RowEnd = struct { at: usize, breaks: bool };

    pub fn rowEnd(l: *const Lines, next_start: ?usize) RowEnd {
        const n = next_start orelse return .{ .at = l.rope.len(), .breaks = false };
        if (n > 0 and l.rope.byteAt(n - 1) == '\n') return .{ .at = n - 1, .breaks = true };
        return .{ .at = n, .breaks = false };
    }

    /// `at`, moved forward to the start of a UTF-8 sequence (at most 3
    /// bytes): a provisional row never starts inside a character.
    fn boundary(l: *const Lines, at: usize) usize {
        var i = at;
        while (i < l.rope.len() and i < at + 3 and l.rope.byteAt(i) & 0xc0 == 0x80) i += 1;
        return i;
    }

    /// The line starting at `at`, without its ending, copied into
    /// `arena`: read to its end, or (for a long line) until it holds
    /// `width` + 2 grapheme clusters, enough to fill a view that many
    /// columns wide (a cluster takes at least a column, combining marks
    /// none). So a short line costs its length, a long one what shows.
    // ponytail: zero-width clusters (U+200B alone) count as a column, so
    // a line full of them can stop short of the view's edge.
    pub fn text(l: *const Lines, arena: std.mem.Allocator, at: usize, width: usize) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var pos = at;
        var check: usize = 4 * (width + 2); // no fewer bytes can hold the clusters
        const budget = bytesFor(width);
        while (pos < l.rope.len()) {
            if (out.items.len >= budget) {
                try l.finishScalar(arena, &out, pos);
                return out.items;
            }
            const bytes, const leaf_start = l.rope.leafAt(pos);
            const rest = bytes[pos - leaf_start ..];
            const piece = rest[0..@min(rest.len, 4096, budget - out.items.len)];
            if (std.mem.indexOfScalar(u8, piece, '\n')) |nl| {
                try out.appendSlice(arena, piece[0..nl]);
                if (out.items.len > 0 and out.items[out.items.len - 1] == '\r') out.items.len -= 1;
                return out.items;
            }
            try out.appendSlice(arena, piece);
            pos += piece.len;
            if (out.items.len >= check) {
                // Enough: cut a character the piece split (its rest is
                // in the next piece, unread).
                if (clusters(out.items) >= width + 2) {
                    try l.finishScalar(arena, &out, pos);
                    return out.items;
                }
                check = 2 * out.items.len;
            }
        }
        return out.items;
    }

    /// Reads the bytes after `pos` that finish `out`'s last character, if
    /// the read stopped inside one; up to a newline, bytes that don't
    /// continue it stay unread (then it was malformed in the file).
    fn finishScalar(l: *const Lines, arena: std.mem.Allocator, out: *std.ArrayList(u8), pos: usize) error{OutOfMemory}!void {
        var at = pos;
        var n = missing(out.items);
        while (n > 0 and at < l.rope.len()) : (n -= 1) {
            var b: [1]u8 = undefined;
            const byte = l.rope.copy(at, &b)[0];
            if (byte & 0xc0 != 0x80) return;
            try out.append(arena, byte);
            at += 1;
        }
    }
};

/// Bytes of `bytes`' last UTF-8 sequence, if it is cut short (0 when
/// whole or malformed).
fn partialTail(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(3, bytes.len)) : (back += 1) {
        const b = bytes[bytes.len - back];
        if (b & 0xc0 == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return if (need > back) back else 0;
    }
    return 0;
}

/// Bytes still missing from the last UTF-8 sequence of `bytes` (0 when
/// it is whole, or malformed: then the decoder draws it as it is).
fn missing(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(3, bytes.len)) : (back += 1) {
        const b = bytes[bytes.len - back];
        if (b & 0xc0 == 0x80) continue; // a continuation byte: look further back
        const need = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return need -| back;
    }
    return 0;
}

/// Most bytes `text` reads for a view `width` columns wide: 64 a
/// column, plenty for text heavy with combining marks. One cluster of
/// more (a letter with a million accents) is cut there, drawn as far as
/// it was read.
pub fn bytesFor(width: usize) usize {
    return 64 *| (width +| 2) +| 4096;
}

fn clusters(bytes: []const u8) usize {
    var it: grapheme.Iterator = .{ .bytes = bytes };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// Columns of the widest line of `r`, read whole (only for texts that fit
/// in memory twice).
pub fn widest(gpa: std.mem.Allocator, r: *const Rope) error{OutOfMemory}!usize {
    const all = try r.dupe(gpa, 0, r.len());
    defer gpa.free(all);
    var most: usize = 0;
    var it = std.mem.splitScalar(u8, all, '\n');
    while (it.next()) |line| {
        // "\r\n" ends a line; a "\r" at the very end is text, as `text` reads it.
        const ended = it.index != null;
        const text = if (ended and std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        most = @max(most, columns(text));
    }
    return most;
}

/// Grapheme clusters of a rope span, read a window at a time: nothing
/// allocated, however long the line. Start it at a cluster boundary (a
/// caret, a line start): clusters don't depend on what comes before.
// ponytail: a cluster longer than `keep` bytes that straddles a window's
// end is split there.
pub const Clusters = struct {
    rope: *const Rope,
    /// Where the next cluster starts.
    pos: usize,
    /// Where to stop.
    end: usize,
    buf: [window]u8 = undefined,
    have: []const u8 = &.{},
    /// Offset of `have[0]`.
    have_at: usize = 0,

    const window = 16 << 10;
    /// Fewer bytes left in the window than this, and more text: refill,
    /// so a cluster isn't cut at the window's end.
    const keep = 1024;

    pub fn init(r: *const Rope, from: usize, end: usize) Clusters {
        return .{ .rope = r, .pos = from, .end = @min(end, r.len()) };
    }

    /// The next cluster (a slice valid until the next call), or null at
    /// `end`. `pos` is then just past it.
    pub fn next(c: *Clusters) ?[]const u8 {
        if (c.pos >= c.end) return null;
        const off = c.pos - c.have_at;
        if (c.have.len == 0 or off >= c.have.len or
            (c.have.len - off < keep and c.have_at + c.have.len < c.end))
        {
            c.have_at = c.pos;
            c.have = c.rope.copy(c.pos, c.buf[0..@min(window, c.end - c.pos)]);
            // More text after the window: end it between characters, so
            // a cut character isn't taken for a malformed one.
            if (c.have_at + c.have.len < c.end) c.have.len -= partialTail(c.have);
        }
        var it: grapheme.Iterator = .{ .bytes = c.have, .i = c.pos - c.have_at };
        const g = it.next().?;
        c.pos = c.have_at + it.i;
        return g;
    }
};

/// Lines [first, end).
pub const Range = struct { first: usize, end: usize };

/// Lines [first, end) that intersect a viewport `view_h` pixels tall
/// scrolled down by `scroll_y`, when line i spans
/// [top + i * line_h, top + (i + 1) * line_h).
pub fn visible(scroll_y: f64, view_h: f32, top: f32, line_h: f32, count: usize) Range {
    if (count == 0 or !(view_h > 0) or !(line_h > 0)) return .{ .first = 0, .end = 0 };
    // f64, then clamped as integers: f32 can't hold every count above 2^24.
    const n: f64 = @floatFromInt(count);
    const first: usize = @intFromFloat(std.math.clamp(@floor((scroll_y - top) / line_h), 0, n));
    const end: usize = @intFromFloat(std.math.clamp(@ceil((scroll_y + view_h - top) / line_h), 0, n));
    return .{ .first = @min(first, count), .end = @min(@max(end, first), count) };
}

/// Width of `line` in columns: one per grapheme cluster (a letter and
/// its combining marks are one), tabs to the next multiple of
/// `tabWidth`; as selections count columns.
pub fn columns(line: []const u8) usize {
    return columnsFrom(0, line);
}

/// The column after `text` placed at column `col` (tab stops counted from
/// the line's start).
pub fn columnsFrom(col: usize, text: []const u8) usize {
    var n = col;
    var it: grapheme.Iterator = .{ .bytes = text };
    while (it.next()) |g| n = advance(n, g);
    return n;
}

/// The column after cluster `g` placed at column `n`.
pub fn advance(n: usize, g: []const u8) usize {
    const w = tabWidth();
    return if (std.mem.eql(u8, g, "\t")) (n / w + 1) * w else n + 1;
}

/// The byte in `line` nearest column `col`, between grapheme clusters
/// (where a click at that column puts the caret).
pub fn byteAtColumn(line: []const u8, col: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = line };
    var n: usize = 0;
    var at: usize = 0;
    while (it.next()) |g| {
        const next = advance(n, g);
        // Before this cluster if col is nearer its start than its end.
        if (2 * col <= n + next) return at;
        n = next;
        at = it.i;
    }
    return line.len;
}

const testing = std.testing;

/// Line i of `l`, as drawn: copied up to `cap` bytes.
fn testLine(l: *const Lines, i: usize, buf: []u8) []const u8 {
    var fba: std.heap.FixedBufferAllocator = .init(buf);
    return l.text(fba.allocator(), l.start(i), 64) catch unreachable;
}

test "lines are found by index, without their line endings" {
    var r = try Rope.init(testing.allocator, "ab\r\n\ncd\nlast");
    defer r.deinit();
    const l: Lines = .init(&r);
    var buf: [256]u8 = undefined;
    try testing.expect(l.known());
    try testing.expectEqual(4, l.count());
    try testing.expectEqualStrings("ab", testLine(&l, 0, &buf));
    try testing.expectEqualStrings("", testLine(&l, 1, &buf));
    try testing.expectEqualStrings("cd", testLine(&l, 2, &buf));
    try testing.expectEqualStrings("last", testLine(&l, 3, &buf));
    try testing.expectEqual(8, l.next(5));
    try testing.expectEqual(null, l.next(8));
}

test "a line is read to its end, or until enough characters for the view" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var long: [20_000]u8 = undefined;
    @memset(&long, 'x');
    var r = try Rope.init(testing.allocator, "short\n" ++ long ++ "\nz");
    defer r.deinit();
    const l: Lines = .init(&r);
    // A short line costs its own length, however wide the view.
    try testing.expectEqualStrings("short", try l.text(a, 0, 5000));
    // A long one is read only as far as the view reaches.
    const cut = try l.text(a, 6, 10);
    try testing.expect(cut.len >= 12 and cut.len < 8192);
    // Combining marks take no cell: enough is read to fill the view.
    var marked: std.ArrayList(u8) = .empty;
    defer marked.deinit(testing.allocator);
    for (0..100) |_| try marked.appendSlice(testing.allocator, "e\u{301}\u{302}\u{303}");
    var m = try Rope.init(testing.allocator, marked.items);
    defer m.deinit();
    const lm: Lines = .init(&m);
    const got = try lm.text(a, 0, 80);
    try testing.expect(got.len >= 82 * 7 or got.len == marked.items.len);
}

test "widest line in columns, \\r ignored" {
    var r = try Rope.init(testing.allocator, "ab\n\tcd\r\nxyz");
    defer r.deinit();
    try testing.expectEqual(6, try widest(testing.allocator, &r));
}

test "a trailing newline makes one more, empty line; empty text is one line" {
    var r = try Rope.init(testing.allocator, "a\n");
    defer r.deinit();
    const l: Lines = .init(&r);
    var buf: [256]u8 = undefined;
    try testing.expectEqual(2, l.count());
    try testing.expectEqualStrings("", testLine(&l, 1, &buf));
    var e = try Rope.init(testing.allocator, "");
    defer e.deinit();
    const le: Lines = .init(&e);
    try testing.expectEqual(1, le.count());
    try testing.expectEqualStrings("", testLine(&le, 0, &buf));
}

test "until lines are counted, counts and starts are estimated from bytes" {
    // 100 lines of 10 bytes ("123456789\n").
    var text: [1000]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 10 == 9) '\n' else '1' + @as(u8, @intCast(i % 10));
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit();
    rope.forgetCounts(&r); // as a mapped file is while its count runs
    const l: Lines = .init(&r);
    try testing.expect(!l.known());
    // The estimate comes from the start of the text: 10 bytes a line.
    try testing.expectEqual(101, l.count());
    // A start is always a real line start, near where the estimate says.
    try testing.expectEqual(500, l.start(50));
    try testing.expectEqual(990, l.start(99));
    try testing.expectEqual(1000, l.start(500)); // clamped to the end
}

test "an estimated line never starts inside an earlier line" {
    // One long line, then short ones: the sample says 3 bytes a line.
    var r = try Rope.init(testing.allocator, "MMMMMMMMMM\n\n\n\n\n");
    defer r.deinit();
    rope.forgetCounts(&r);
    const l: Lines = .init(&r);
    try testing.expectEqual(11, l.start(3)); // byte 9 is in line 0: the next start
    try testing.expectEqual(12, l.start(4)); // byte 12 starts a line
}

test "visible lines stay within the count however many there are" {
    const count: usize = (1 << 24) + 3; // f32 can't hold it exactly
    const line_h: f32 = 10;
    const bottom = @as(f32, @floatFromInt(count)) * line_h - 25;
    const r = visible(bottom, 25, 0, line_h, count);
    try testing.expect(r.end <= count and r.first < r.end);
}

test "visible lines follow the scroll offset" {
    // Lines 10 px tall from y = 4; a 25 px viewport.
    try testing.expectEqual(Range{ .first = 0, .end = 3 }, visible(0, 25, 4, 10, 100)); // 4..34
    try testing.expectEqual(Range{ .first = 1, .end = 4 }, visible(15, 25, 4, 10, 100)); // 19..44
    try testing.expectEqual(Range{ .first = 9, .end = 10 }, visible(95, 25, 4, 10, 10)); // past the end
    try testing.expectEqual(Range{ .first = 0, .end = 0 }, visible(0, 25, 4, 10, 0));
    try testing.expectEqual(Range{ .first = 0, .end = 0 }, visible(0, 0, 4, 10, 5)); // no height
}

test "columns count code points and expand tabs to the next stop" {
    try testing.expectEqual(0, columns(""));
    try testing.expectEqual(5, columns("héllo"));
    try testing.expectEqual(4, columns("\t"));
    try testing.expectEqual(5, columns("ab\tc"));
    try testing.expectEqual(8, columns("abcd\t"));
}

test "malformed UTF-8 counts like the decoder draws it" {
    try testing.expectEqual(7, columns("\x80\x80\x80\x80abc")); // each lone byte is a U+FFFD
    try testing.expectEqual(2, columns("\xc0\xaf")); // overlong: two
    try testing.expectEqual(3, columns("\xed\xa0\x80")); // surrogate: three
}

test "a column maps back to the nearest place between characters" {
    try testing.expectEqual(0, byteAtColumn("abc", 0));
    try testing.expectEqual(2, byteAtColumn("abc", 2));
    try testing.expectEqual(3, byteAtColumn("abc", 9)); // past the end
    try testing.expectEqual(3, byteAtColumn("héllo", 2)); // é is 2 bytes
    // A tab spans columns 1..4: nearer its start, or past it.
    try testing.expectEqual(1, byteAtColumn("a\tb", 2));
    try testing.expectEqual(2, byteAtColumn("a\tb", 3));
}

test "a column never maps inside a grapheme cluster" {
    try testing.expectEqual(3, byteAtColumn("e\u{301}x", 1)); // after é, not between e and its accent
}

test "a long line cut for the view never ends inside a character" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(arena, 'a', 4095);
    for (0..10) |_| try text.appendSlice(arena, "é");
    var r = try Rope.init(testing.allocator, text.items);
    defer r.deinit();
    const l: Lines = .init(&r);
    const got = try l.text(arena, 0, 1022); // the first 4096 bytes are enough
    try testing.expect(std.unicode.utf8ValidateSlice(got));
}

test "widest measures a last line's \\r as the view reads it (kept)" {
    var r = try Rope.init(testing.allocator, "a\r");
    defer r.deinit();
    const l: Lines = .init(&r);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(columns(try l.text(arena_state.allocator(), 0, 80)), try widest(testing.allocator, &r));
}

test "malformed bytes at the cut stay as the decoder draws them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A lead byte at the piece's end whose next byte isn't a continuation:
    // malformed in the file, not split by the read.
    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(arena, 'a', 4095);
    try text.append(arena, 0xc3);
    try text.appendNTimes(arena, 'b', 4096);
    var r = try Rope.init(testing.allocator, text.items);
    defer r.deinit();
    const l: Lines = .init(&r);
    const got = try l.text(arena, 0, 1022);
    try testing.expectEqual(0xc3, got[4095]);
    // Stray continuation bytes and bytes that never start a character.
    for ([_]u8{ 0x80, 0xff }) |b| {
        var bad: std.ArrayList(u8) = .empty;
        try bad.appendNTimes(arena, b, 8192);
        var rb = try Rope.init(testing.allocator, bad.items);
        defer rb.deinit();
        const lb: Lines = .init(&rb);
        try testing.expectEqual(4096, (try lb.text(arena, 0, 1022)).len);
    }
}

test "until counted, finding a line's start or the next row reads a bounded span" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // files read whole there
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = 64 << 20; // one line of 64 MiB, then a short one
    {
        const f = try tmp.dir.createFile(testing.io, "f", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, size);
        try f.writePositionalAll(testing.io, "a\nb\n", 0); // short lines first: a small estimate
        try f.writePositionalAll(testing.io, "\nlast", size - 5);
    }
    const file = try tmp.dir.openFile(testing.io, "f", .{});
    var r = try Rope.fromFile(testing.allocator, testing.io, file, .never);
    defer r.deinit();
    file.close(testing.io);
    const l: Lines = .init(&r);
    try testing.expect(!l.known());
    // The estimate for line 1000 lands deep in the long line: no newline
    // within the budget, so the row starts there (provisionally).
    const s = l.start(1000);
    try testing.expect(s < size - 5);
    // The next row is at most a budget further, never the line's end
    // tens of megabytes away.
    const n = l.next(s).?;
    try testing.expect(n > s and n - s <= scan_budget + 4);
}

test "one cluster of a million combining marks is read up to a byte budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.append(arena, 'e');
    for (0..1 << 20) |_| try text.appendSlice(arena, "\u{301}");
    var r = try Rope.init(testing.allocator, text.items);
    defer r.deinit();
    const l: Lines = .init(&r);
    const got = try l.text(arena, 0, 80);
    try testing.expect(got.len <= bytesFor(80) + 4);
    try testing.expect(std.unicode.utf8ValidateSlice(got));
}

test "a row cut by the budget ends where the next starts, with no line break" {
    const text = try testing.allocator.alloc(u8, 2 * scan_budget);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    text[0] = '\n';
    var r = try Rope.init(testing.allocator, text);
    defer r.deinit();
    rope.forgetCounts(&r);
    const l: Lines = .init(&r);
    try testing.expectEqual(Lines.RowEnd{ .at = 0, .breaks = true }, l.rowEnd(1));
    const n = l.next(1).?;
    try testing.expectEqual(Lines.RowEnd{ .at = n, .breaks = false }, l.rowEnd(n));
    try testing.expectEqual(Lines.RowEnd{ .at = r.len(), .breaks = false }, l.rowEnd(null));
}

test "a newline right at the scan budget ends the row: no empty row after it" {
    const text = try testing.allocator.alloc(u8, scan_budget + 2);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    text[scan_budget] = '\n';
    var r = try Rope.init(testing.allocator, text);
    defer r.deinit();
    rope.forgetCounts(&r);
    const l: Lines = .init(&r);
    try testing.expectEqual(scan_budget + 1, l.next(0).?);
}

test "visible lines past 16M pixels are exact: line 100,000,001 is not line 100,000,000" {
    const r = visible(1_700_000_017, 100, 0, 17, 200_000_000);
    try testing.expectEqual(100_000_001, r.first);
}

test "cluster windows end between characters, never inside one" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // U+0D4E (prepend, 3 bytes) over and over: a 16 KiB window ends
    // inside one.
    for (0..5462) |_| try text.appendSlice(gpa, "\u{D4E}");
    try text.append(gpa, 'x');
    var r = try Rope.init(gpa, text.items);
    defer r.deinit();
    var c: Clusters = .init(&r, 0, r.len());
    while (c.next()) |_| try testing.expect(c.pos == r.len() or r.byteAt(c.pos) & 0xc0 != 0x80);
}

test "the tab width is a setting: tab stops move with it" {
    defer setTabWidth(4);
    try std.testing.expectEqual(5, columns("\tx"));
    setTabWidth(2);
    try std.testing.expectEqual(2, tabWidth());
    try std.testing.expectEqual(3, columns("\tx"));
    try std.testing.expectEqual(3, columns("a\tb"));
    try std.testing.expectEqual(1, byteAtColumn("\tx", 2)); // before the x
    setTabWidth(0); // out of range: clamped
    try std.testing.expectEqual(1, tabWidth());
}
