// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Virtualized lines: what swala needs to draw only the visible part of
//! a file, however big. `Lines` indexes where each line starts, so the
//! first visible line is found without walking the file; `visible` turns
//! a scroll offset into a range of lines.
//!
//! Columns count code points as zui's UTF-8 decoder sees them (one per
//! malformed subpart too), with tabs to the next multiple of `tab_width`.

const std = @import("std");
const utf8 = @import("zui").utf8;

pub const tab_width = 4;

/// Start offset of every line of a source text. Lines end at '\n'; a
/// trailing "\r" is not part of the line.
pub const Lines = struct {
    starts: []u32,

    /// Indexes `source` (at most 4 GiB).
    pub fn init(gpa: std.mem.Allocator, source: []const u8) error{OutOfMemory}!Lines {
        // swala reads at most 64 MiB, far below this.
        // ponytail: 4 bytes per line; a 64 MiB file of newlines makes a
        // 256 MiB index. Index in blocks if huge files matter.
        std.debug.assert(source.len < std.math.maxInt(u32));
        const starts = try gpa.alloc(u32, std.mem.count(u8, source, "\n") + 1);
        starts[0] = 0;
        var n: usize = 1;
        for (source, 0..) |c, i| if (c == '\n') {
            starts[n] = @intCast(i + 1);
            n += 1;
        };
        return .{ .starts = starts };
    }

    pub fn deinit(l: *Lines, gpa: std.mem.Allocator) void {
        gpa.free(l.starts);
    }

    /// Columns of the widest line.
    pub fn widest(l: *const Lines, source: []const u8) usize {
        var most: usize = 0;
        for (0..l.count()) |i| most = @max(most, columns(l.line(source, i)));
        return most;
    }

    pub fn count(l: *const Lines) usize {
        return l.starts.len;
    }

    /// Line `i` of `source` (the text `init` indexed), without its line
    /// ending.
    pub fn line(l: *const Lines, source: []const u8, i: usize) []const u8 {
        const start = l.starts[i];
        const end = if (i + 1 < l.starts.len) l.starts[i + 1] - 1 else source.len;
        const text = source[start..end];
        return if (std.mem.endsWith(u8, text, "\r")) text[0 .. text.len - 1] else text;
    }
};

/// Lines [first, end).
pub const Range = struct { first: usize, end: usize };

/// Lines [first, end) that intersect a viewport `view_h` pixels tall
/// scrolled down by `scroll_y`, when line i spans
/// [top + i * line_h, top + (i + 1) * line_h).
pub fn visible(scroll_y: f32, view_h: f32, top: f32, line_h: f32, count: usize) Range {
    if (count == 0 or !(view_h > 0) or !(line_h > 0)) return .{ .first = 0, .end = 0 };
    // f64, then clamped as integers: f32 can't hold every count above 2^24.
    const n: f64 = @floatFromInt(count);
    const first: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, scroll_y) - top) / line_h), 0, n));
    const end: usize = @intFromFloat(std.math.clamp(@ceil((@as(f64, scroll_y) + view_h - top) / line_h), 0, n));
    return .{ .first = @min(first, count), .end = @min(@max(end, first), count) };
}

/// Width of `line` in columns.
pub fn columns(line: []const u8) usize {
    var n: usize = 0;
    var it: utf8.Iterator = .{ .bytes = line };
    while (it.next()) |cp| n = if (cp == '\t') (n / tab_width + 1) * tab_width else n + 1;
    return n;
}

const testing = std.testing;

test "lines are found by index, without their line endings" {
    const src = "ab\r\n\ncd\nlast";
    var l = try Lines.init(testing.allocator, src);
    defer l.deinit(testing.allocator);
    try testing.expectEqual(4, l.count());
    try testing.expectEqualStrings("ab", l.line(src, 0));
    try testing.expectEqualStrings("", l.line(src, 1));
    try testing.expectEqualStrings("cd", l.line(src, 2));
    try testing.expectEqualStrings("last", l.line(src, 3));
}

test "widest line in columns, \\r ignored" {
    const src = "ab\n\tcd\r\nxyz";
    var l = try Lines.init(testing.allocator, src);
    defer l.deinit(testing.allocator);
    try testing.expectEqual(6, l.widest(src));
}

test "a trailing newline makes one more, empty line; empty text is one line" {
    var l = try Lines.init(testing.allocator, "a\n");
    defer l.deinit(testing.allocator);
    try testing.expectEqual(2, l.count());
    try testing.expectEqualStrings("", l.line("a\n", 1));
    var e = try Lines.init(testing.allocator, "");
    defer e.deinit(testing.allocator);
    try testing.expectEqual(1, e.count());
    try testing.expectEqualStrings("", e.line("", 0));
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
