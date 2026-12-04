// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! What a regex searches: bytes in pieces, such as a rope's leaves, never
//! copied into one buffer. A haystack is any type with
//!
//!     fn len(h) usize
//!     fn leafAt(h, pos) struct { []const u8, usize } // the piece holding pos, and where it starts
//!
//! as `Rope` has. `Bytes` is one slice, `Pieces` a list of them (tests
//! split text everywhere with it). A `Cursor` reads one code point at a
//! time from any of them, across piece boundaries; bytes that aren't
//! UTF-8 are read one at a time as `invalid` units, which nothing in a
//! pattern matches.

const std = @import("std");

/// One slice as a haystack.
pub const Bytes = struct {
    bytes: []const u8,

    /// Bytes in the slice.
    pub fn len(b: *const Bytes) usize {
        return b.bytes.len;
    }

    /// The whole slice, starting at 0.
    pub fn leafAt(b: *const Bytes, pos: usize) struct { []const u8, usize } {
        _ = pos;
        return .{ b.bytes, 0 };
    }
};

/// Slices end to end as a haystack. Empty pieces are allowed.
pub const Pieces = struct {
    pieces: []const []const u8,

    /// Bytes in all pieces.
    pub fn len(p: *const Pieces) usize {
        var n: usize = 0;
        for (p.pieces) |s| n += s.len;
        return n;
    }

    /// The piece holding `pos` (< `len`), and where it starts.
    pub fn leafAt(p: *const Pieces, pos: usize) struct { []const u8, usize } {
        var base: usize = 0;
        for (p.pieces) |s| {
            if (pos < base + s.len) return .{ s, base };
            base += s.len;
        }
        unreachable; // pos < len
    }
};

/// A code point read from a haystack, or one byte that isn't UTF-8
/// (`cp` null, `len` 1), or the end (`cp` null, `len` 0).
pub const Unit = struct {
    cp: ?u21,
    len: u3,

    /// Past the last byte.
    pub const end: Unit = .{ .cp = null, .len = 0 };
};

/// Reads a haystack of type `H` by position, keeping the piece last read.
pub fn Cursor(comptime H: type) type {
    return struct {
        const Self = @This();

        h: *const H,
        len: usize,
        leaf: []const u8 = &.{},
        base: usize = 0,
        /// Raised, `find` gives up (null) within `scan_step` bytes.
        stop: ?*const std.atomic.Value(bool) = null,

        /// The most a scan reads between looks at `stop` (a piece may be a
        /// whole mapped file).
        pub const scan_step = 1 << 20;

        /// `chunk`, at most `scan_step` long: what a scan reads at once.
        pub fn scanChunk(c: *Self, pos: usize) []const u8 {
            const piece = c.chunk(pos);
            return piece[0..@min(piece.len, scan_step)];
        }

        /// A cursor over `h`, which must outlive it.
        pub fn init(h: *const H) Self {
            return .{ .h = h, .len = h.len() };
        }

        /// The rest of the piece holding `pos` (< `len`), from `pos`.
        pub fn chunk(c: *Self, pos: usize) []const u8 {
            if (pos < c.base or pos >= c.base + c.leaf.len) {
                c.leaf, c.base = c.h.leafAt(pos);
            }
            return c.leaf[pos - c.base ..];
        }

        /// The byte at `pos` (< `len`).
        pub fn byte(c: *Self, pos: usize) u8 {
            return c.chunk(pos)[0];
        }

        /// The unit starting at `pos`.
        pub fn unitAt(c: *Self, pos: usize) Unit {
            if (pos >= c.len) return .end;
            const rest = c.chunk(pos);
            const b0 = rest[0];
            if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
            const n = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = null, .len = 1 };
            if (pos + n > c.len) return .{ .cp = null, .len = 1 };
            var buf: [4]u8 = undefined;
            const bytes = if (rest.len >= n) rest[0..n] else bytes: {
                for (0..n) |k| buf[k] = c.byte(pos + k);
                break :bytes buf[0..n];
            };
            const cp = std.unicode.utf8Decode(bytes) catch return .{ .cp = null, .len = 1 };
            return .{ .cp = cp, .len = n };
        }

        /// The unit ending at `pos`: `end` at 0.
        pub fn unitBefore(c: *Self, pos: usize) Unit {
            if (pos == 0) return .end;
            const b = c.byte(pos - 1);
            if (b < 0x80) return .{ .cp = b, .len = 1 };
            // Back over continuation bytes to a lead byte, at most 3.
            var k: usize = 1;
            while (k < 4 and k < pos and c.byte(pos - k) & 0xC0 == 0x80) k += 1;
            const u = c.unitAt(pos - k);
            if (u.cp != null and u.len == k) return u;
            return .{ .cp = null, .len = 1 };
        }

        /// Whether `needle` is at `pos`.
        pub fn startsWith(c: *Self, pos: usize, needle: []const u8) bool {
            if (pos + needle.len > c.len) return false;
            var at = pos;
            var rest = needle;
            while (rest.len > 0) {
                const piece = c.chunk(at);
                const n = @min(piece.len, rest.len);
                if (!std.mem.eql(u8, piece[0..n], rest[0..n])) return false;
                rest = rest[n..];
                at += n;
            }
            return true;
        }

        /// Where `needle` (not empty) first is at or after `from`.
        pub fn find(c: *Self, from: usize, needle: []const u8) ?usize {
            var pos = from;
            while (pos < c.len) {
                if (c.stop) |s| if (s.load(.monotonic)) return null;
                const piece = c.scanChunk(pos);
                if (std.mem.indexOf(u8, piece, needle)) |i| {
                    // A match across into the next piece may start earlier.
                    const before = pos + i;
                    if (c.acrossFrom(pos + (piece.len -| (needle.len - 1)), before, needle)) |a| return a;
                    return before;
                }
                const end = pos + piece.len;
                if (c.acrossFrom(pos + (piece.len -| (needle.len - 1)), end, needle)) |a| return a;
                pos = end;
            }
            return null;
        }

        /// The first `needle` starting in `from`..`to` that runs past the
        /// piece holding `from`.
        fn acrossFrom(c: *Self, from: usize, to: usize, needle: []const u8) ?usize {
            var s = from;
            while (s < to) : (s += 1) if (c.startsWith(s, needle)) return s;
            return null;
        }
    };
}

const testing = std.testing;

test "a cursor reads code points across pieces, and bad bytes one at a time" {
    const p: Pieces = .{ .pieces = &.{ "a\xC3", "", "\xA9\xE2\x82", "\xAC\xFFz" } }; // a é € \xFF z
    var c: Cursor(Pieces) = .init(&p);
    var pos: usize = 0;
    var got: [5]Unit = undefined;
    for (&got) |*u| {
        u.* = c.unitAt(pos);
        pos += u.len;
    }
    try testing.expectEqual(@as(?u21, 'a'), got[0].cp);
    try testing.expectEqual(@as(?u21, 0xE9), got[1].cp);
    try testing.expectEqual(@as(?u21, 0x20AC), got[2].cp);
    try testing.expectEqual(Unit{ .cp = null, .len = 1 }, got[3]);
    try testing.expectEqual(@as(?u21, 'z'), got[4].cp);
    try testing.expectEqual(Unit.end, c.unitAt(pos));
    // Backwards: € ends at 6, the bad byte at 7.
    try testing.expectEqual(@as(?u21, 0x20AC), c.unitBefore(6).cp);
    try testing.expectEqual(Unit{ .cp = null, .len = 1 }, c.unitBefore(7));
    try testing.expectEqual(Unit.end, c.unitBefore(0));
}

test "truncated and overlong sequences are bad bytes" {
    const b: Bytes = .{ .bytes = "\xE2\x82" ++ "\xC0\xAF" };
    var c: Cursor(Bytes) = .init(&b);
    try testing.expectEqual(Unit{ .cp = null, .len = 1 }, c.unitAt(0));
    try testing.expectEqual(Unit{ .cp = null, .len = 1 }, c.unitAt(2));
    try testing.expectEqual(Unit{ .cp = null, .len = 1 }, c.unitBefore(2));
}

test "find sees a needle split between pieces, and the first of two" {
    const p: Pieces = .{ .pieces = &.{ "xxab", "cxabc" } };
    var c: Cursor(Pieces) = .init(&p);
    try testing.expectEqual(@as(?usize, 2), c.find(0, "abc"));
    try testing.expectEqual(@as(?usize, 6), c.find(3, "abc"));
    try testing.expectEqual(@as(?usize, null), c.find(7, "abc"));
    try testing.expect(c.startsWith(2, "abcx"));
}

/// Test-only: one long piece (a mapped file is one) whose first read
/// raises `stop`, with a needle at its very end.
pub const testing_long_piece = struct {
    pub const Haystack = struct {
        text: []const u8,
        stop: *std.atomic.Value(bool),
        pub fn len(h: *const Haystack) usize {
            return h.text.len;
        }
        pub fn leafAt(h: *const Haystack, _: usize) struct { []const u8, usize } {
            h.stop.store(true, .monotonic);
            return .{ h.text, 0 };
        }
    };

    /// 8 MiB ending in "needle"; free with `testing.allocator`.
    pub fn text() ![]u8 {
        const big = try testing.allocator.alloc(u8, 8 << 20);
        for (big, 0..) |*b, i| b.* = "abcdefgh"[i % 8];
        @memcpy(big[big.len - 6 ..], "needle");
        return big;
    }
};

test "a stop flag raised mid-scan ends find within one long piece" {
    const big = try testing_long_piece.text();
    defer testing.allocator.free(big);
    var stop: std.atomic.Value(bool) = .init(false);
    const h: testing_long_piece.Haystack = .{ .text = big, .stop = &stop };
    var c = Cursor(testing_long_piece.Haystack).init(&h);
    c.stop = &stop;
    try testing.expectEqual(null, c.find(0, "needle"));
}
