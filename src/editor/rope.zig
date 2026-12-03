// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The text of a buffer: an immutable rope. A `Rope` is a list of chunks
//! (up to `chunk_size` bytes each) with, per chunk, the byte offset and
//! the number of newlines before it, so an offset or a line is found by
//! binary search instead of walking the text.
//!
//! Edits don't change a rope: `replace` returns a new one that shares
//! every chunk the edit didn't touch (chunks are reference counted). So a
//! snapshot (`clone`) is cheap and stays valid while the buffer moves on:
//! a parser, a save or a remote peer reads it on its own time.
//!
//! Lines end at '\n'; "\r\n" counts as one line ending (`lineEnd` leaves
//! the '\r' out of the line).
// ponytail: a flat chunk list: each edit copies the list and its prefix
// sums, O(chunks) (a 64 MiB file is 64 Ki chunks, well under a
// millisecond). A balanced tree with summaries (Zed's SumTree, design.md)
// makes it O(log n) if huge files matter. Small chunks left by edits
// aren't merged with their neighbours either.

const std = @import("std");

/// Most bytes in one chunk.
pub const chunk_size = 1024;

const Chunk = struct {
    refs: u32,
    newlines: u32,
    text: []u8,

    fn create(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!*Chunk {
        const c = try gpa.create(Chunk);
        errdefer gpa.destroy(c);
        c.* = .{ .refs = 1, .newlines = @intCast(std.mem.count(u8, text, "\n")), .text = try gpa.dupe(u8, text) };
        return c;
    }

    fn release(c: *Chunk, gpa: std.mem.Allocator) void {
        c.refs -= 1;
        if (c.refs > 0) return;
        gpa.free(c.text);
        gpa.destroy(c);
    }
};

pub const Rope = struct {
    chunks: []*Chunk,
    /// Byte offset where chunk i starts; one more entry: the length.
    starts: []usize,
    /// Newlines before chunk i; one more entry: all of them.
    newlines: []usize,

    /// A rope holding `text`.
    pub fn init(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Rope {
        var list: std.ArrayList(*Chunk) = .empty;
        defer list.deinit(gpa);
        defer for (list.items) |c| c.release(gpa); // build took its own
        try appendChunks(gpa, &list, text);
        return build(gpa, list.items);
    }

    pub fn deinit(r: *Rope, gpa: std.mem.Allocator) void {
        for (r.chunks) |c| c.release(gpa);
        gpa.free(r.chunks);
        gpa.free(r.starts);
        gpa.free(r.newlines);
        r.* = undefined;
    }

    /// Another rope with the same text, sharing its chunks: a snapshot.
    pub fn clone(r: *const Rope, gpa: std.mem.Allocator) error{OutOfMemory}!Rope {
        return build(gpa, r.chunks);
    }

    /// Length in bytes.
    pub fn len(r: *const Rope) usize {
        return r.starts[r.starts.len - 1];
    }

    /// Number of lines: newlines + 1 (an empty text is one empty line).
    pub fn lineCount(r: *const Rope) usize {
        return r.newlines[r.newlines.len - 1] + 1;
    }

    /// The byte at `offset` (< `len`).
    pub fn byteAt(r: *const Rope, offset: usize) u8 {
        const i = r.chunkAt(offset);
        return r.chunks[i].text[offset - r.starts[i]];
    }

    /// Copies the bytes from `from` into `out`, as many as fit or the
    /// text has; returns the part of `out` filled.
    pub fn copy(r: *const Rope, from: usize, out: []u8) []u8 {
        if (from >= r.len()) return out[0..0];
        var n: usize = 0;
        var i = r.chunkAt(from);
        var at = from - r.starts[i];
        while (n < out.len and i < r.chunks.len) : ({
            i += 1;
            at = 0;
        }) {
            const part = r.chunks[i].text[at..];
            const k = @min(part.len, out.len - n);
            @memcpy(out[n..][0..k], part[0..k]);
            n += k;
        }
        return out[0..n];
    }

    /// The bytes `from`..`to`, in a new allocation.
    pub fn dupe(r: *const Rope, gpa: std.mem.Allocator, from: usize, to: usize) error{OutOfMemory}![]u8 {
        std.debug.assert(from <= to and to <= r.len());
        const out = try gpa.alloc(u8, to - from);
        _ = r.copy(from, out);
        return out;
    }

    /// Offset where `line` (0-based) starts; `len` past the last line.
    pub fn lineStart(r: *const Rope, line: usize) usize {
        if (line == 0) return 0;
        if (line >= r.lineCount()) return r.len();
        // The chunk holding the line's newline (the line-th one, 1-based):
        // the last whose newlines-before is under `line`.
        var lo: usize = 0;
        var hi: usize = r.chunks.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (r.newlines[mid] < line) lo = mid + 1 else hi = mid;
        }
        const i = lo - 1;
        var left = line - r.newlines[i];
        for (r.chunks[i].text, 0..) |c, k| if (c == '\n') {
            left -= 1;
            if (left == 0) return r.starts[i] + k + 1;
        };
        unreachable; // the prefix sums say the newline is in this chunk
    }

    /// Offset where `line`'s text ends: before its "\n" or "\r\n"; `len`
    /// for the last line.
    pub fn lineEnd(r: *const Rope, line: usize) usize {
        if (line + 1 >= r.lineCount()) return r.len();
        const next = r.lineStart(line + 1);
        const start = r.lineStart(line);
        var end = next - 1; // the '\n'
        if (end > start and r.byteAt(end - 1) == '\r') end -= 1;
        return end;
    }

    /// The line `offset` is on (an offset at a '\n' is on the line it ends).
    pub fn lineOf(r: *const Rope, offset: usize) usize {
        const at = @min(offset, r.len());
        if (r.chunks.len == 0) return 0;
        const i = r.chunkAt(at);
        const in = @min(at - r.starts[i], r.chunks[i].text.len);
        return r.newlines[i] + std.mem.count(u8, r.chunks[i].text[0..in], "\n");
    }

    /// A new rope with `from`..`to` replaced by `text`. Chunks outside the
    /// edit are shared with `r`, which is unchanged.
    pub fn replace(r: *const Rope, gpa: std.mem.Allocator, from: usize, to: usize, text: []const u8) error{OutOfMemory}!Rope {
        std.debug.assert(from <= to and to <= r.len());
        if (r.chunks.len == 0) return init(gpa, text);
        // Chunks first..last hold the edit; the rest are shared.
        const first = r.chunkAt(from);
        const last = r.chunkAt(to);
        const head = r.chunks[first].text[0 .. from - r.starts[first]];
        const tail = r.chunks[last].text[to - r.starts[last] ..];
        const middle = try std.mem.concat(gpa, u8, &.{ head, text, tail });
        defer gpa.free(middle);

        var list: std.ArrayList(*Chunk) = .empty;
        defer list.deinit(gpa);
        defer for (list.items) |c| c.release(gpa); // build took its own
        try list.ensureTotalCapacity(gpa, r.chunks.len + middle.len / chunk_size + 1);
        for (r.chunks[0..first]) |c| {
            c.refs += 1;
            list.appendAssumeCapacity(c);
        }
        try appendChunks(gpa, &list, middle);
        for (r.chunks[last + 1 ..]) |c| {
            c.refs += 1;
            try list.append(gpa, c);
        }
        return build(gpa, list.items);
    }

    /// The chunk holding `offset`; the last chunk for `offset == len`.
    fn chunkAt(r: *const Rope, offset: usize) usize {
        std.debug.assert(r.chunks.len > 0);
        var lo: usize = 0;
        var hi: usize = r.chunks.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (r.starts[mid] <= offset) lo = mid + 1 else hi = mid;
        }
        return @min(lo, r.chunks.len) - 1;
    }

    /// A rope over `chunks`, retaining each (the caller's references stay
    /// the caller's).
    fn build(gpa: std.mem.Allocator, chunks: []const *Chunk) error{OutOfMemory}!Rope {
        const own = try gpa.dupe(*Chunk, chunks);
        errdefer gpa.free(own);
        const starts = try gpa.alloc(usize, chunks.len + 1);
        errdefer gpa.free(starts);
        const newlines = try gpa.alloc(usize, chunks.len + 1);
        starts[0] = 0;
        newlines[0] = 0;
        for (chunks, 0..) |c, i| {
            c.refs += 1;
            starts[i + 1] = starts[i] + c.text.len;
            newlines[i + 1] = newlines[i] + c.newlines;
        }
        return .{ .chunks = own, .starts = starts, .newlines = newlines };
    }
};

/// Splits `text` into chunks of nearly equal size, at most `chunk_size`.
fn appendChunks(gpa: std.mem.Allocator, list: *std.ArrayList(*Chunk), text: []const u8) error{OutOfMemory}!void {
    if (text.len == 0) return;
    const n = (text.len + chunk_size - 1) / chunk_size;
    const each = (text.len + n - 1) / n;
    var at: usize = 0;
    while (at < text.len) : (at += each) {
        const c = try Chunk.create(gpa, text[at..@min(text.len, at + each)]);
        list.append(gpa, c) catch |e| {
            c.release(gpa);
            return e;
        };
    }
}

const testing = std.testing;

/// The rope's text, for comparing with a reference.
fn testText(r: *const Rope) ![]u8 {
    return r.dupe(testing.allocator, 0, r.len());
}

test "a rope holds its text, in chunks of at most chunk_size" {
    var text: [5000]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 50 == 49) '\n' else 'a' + @as(u8, @intCast(i % 26));
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(5000, r.len());
    try testing.expectEqual(101, r.lineCount());
    for (r.chunks) |c| try testing.expect(c.text.len <= chunk_size and c.text.len > 0);
    const got = try testText(&r);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, &text, got);

    var empty = try Rope.init(testing.allocator, "");
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(0, empty.len());
    try testing.expectEqual(1, empty.lineCount());
    try testing.expectEqual(0, empty.lineStart(0));
    try testing.expectEqual(0, empty.lineEnd(0));
    try testing.expectEqual(0, empty.lineOf(0));
}

test "lines: starts, ends without \\r\\n, and the line of an offset" {
    var r = try Rope.init(testing.allocator, "ab\r\n\ncd\nlast");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(4, r.lineCount());
    for ([_]usize{ 0, 4, 5, 8 }, [_]usize{ 2, 4, 7, 12 }, 0..) |start, end, line| {
        try testing.expectEqual(start, r.lineStart(line));
        try testing.expectEqual(end, r.lineEnd(line));
    }
    try testing.expectEqual(12, r.lineStart(4)); // past the last line
    for ([_]usize{ 0, 0, 0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3 }, 0..) |line, offset| {
        try testing.expectEqual(line, r.lineOf(offset));
    }
}

test "replace returns a new rope and leaves the old one as it was" {
    var r = try Rope.init(testing.allocator, "hello world");
    defer r.deinit(testing.allocator);
    var r2 = try r.replace(testing.allocator, 6, 11, "rope\nlines");
    defer r2.deinit(testing.allocator);
    const a = try testText(&r);
    defer testing.allocator.free(a);
    const b = try testText(&r2);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("hello world", a);
    try testing.expectEqualStrings("hello rope\nlines", b);
    try testing.expectEqual(2, r2.lineCount());
    try testing.expectEqual(11, r2.lineStart(1));
}

test "an edit shares the chunks it doesn't touch" {
    var text: [10 * chunk_size]u8 = undefined;
    @memset(&text, 'x');
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit(testing.allocator);
    var snap = try r.clone(testing.allocator);
    defer snap.deinit(testing.allocator);
    var r2 = try r.replace(testing.allocator, 5 * chunk_size + 3, 5 * chunk_size + 4, "y");
    defer r2.deinit(testing.allocator);
    var shared: usize = 0;
    for (r2.chunks) |c| {
        for (r.chunks) |o| {
            if (c == o) shared += 1;
        }
    }
    try testing.expectEqual(9, shared);
    try testing.expectEqual('y', r2.byteAt(5 * chunk_size + 3));
    try testing.expectEqual('x', snap.byteAt(5 * chunk_size + 3));
}

test "random edits agree with a plain byte array" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    var r = try Rope.init(testing.allocator, "");
    defer r.deinit(testing.allocator);
    var insert: [3000]u8 = undefined;
    for (0..400) |_| {
        const from = rand.uintAtMost(usize, want.items.len);
        const to = from + rand.uintAtMost(usize, @min(want.items.len - from, 2500));
        const n = rand.uintAtMost(usize, if (rand.boolean()) 5 else insert.len);
        for (insert[0..n]) |*c| c.* = if (rand.uintLessThan(u8, 10) == 0) '\n' else 'a' + rand.uintLessThan(u8, 26);
        try want.replaceRange(testing.allocator, from, to - from, insert[0..n]);
        const next = try r.replace(testing.allocator, from, to, insert[0..n]);
        r.deinit(testing.allocator);
        r = next;

        try testing.expectEqual(want.items.len, r.len());
        const lines = std.mem.count(u8, want.items, "\n") + 1;
        try testing.expectEqual(lines, r.lineCount());
        const line = rand.uintLessThan(usize, lines);
        var start: usize = 0;
        for (0..line) |_| start = std.mem.indexOfScalarPos(u8, want.items, start, '\n').? + 1;
        try testing.expectEqual(start, r.lineStart(line));
        try testing.expectEqual(line, r.lineOf(start));
    }
    const got = try testText(&r);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, want.items, got);
}
