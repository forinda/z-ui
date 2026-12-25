// SPDX-License-Identifier: MIT

//! `zui.text.orientation` (#796): how a character stands in vertical
//! text (UAX #50, Vertical_Orientation): upright (CJK ideographs, kana,
//! hangul), rotated a quarter clockwise (Latin, digits, most symbols),
//! or transformed: an upright character the font may give a vertical
//! form of (`transformed_upright`: the ideographic full stop, moved to
//! the corner), or one that is rotated unless the font has one
//! (`transformed_rotated`: brackets, the long vowel mark).
//!
//! Tables in `orientation_tables.zig` (tools/gen_orientation.zig),
//! checked against the UCD's VerticalOrientation.txt.
//!
//! Spec: https://www.unicode.org/reports/tr50/

const std = @import("std");
const tables = @import("orientation_tables.zig");

/// A character's Vertical_Orientation.
pub const Orientation = enum {
    /// R: turned a quarter clockwise with the line.
    rotated,
    /// U: upright, as in horizontal text.
    upright,
    /// Tu: upright, in the font's vertical form when it has one.
    transformed_upright,
    /// Tr: the font's vertical form, upright, when it has one; else
    /// rotated.
    transformed_rotated,

    /// Whether it stands upright when the font has no vertical form of it.
    pub fn uprightAlone(o: Orientation) bool {
        return o == .upright or o == .transformed_upright;
    }
};

/// `c`'s Vertical_Orientation; past U+10FFFF rotated.
pub fn of(c: u21) Orientation {
    var lo: usize = 0;
    var hi: usize = tables.ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = tables.ranges[mid];
        if (c < r[0]) {
            hi = mid;
        } else if (c > r[1]) {
            lo = mid + 1;
        } else return switch (r[2]) {
            'u' => .upright,
            't' => .transformed_upright,
            'r' => .transformed_rotated,
            else => unreachable,
        };
    }
    return .rotated;
}

const testing = std.testing;

test "#796: Vertical_Orientation: ideographs and kana upright, Latin rotated, the full stop and brackets transformed" {
    try testing.expectEqual(.upright, of('漢'));
    try testing.expectEqual(.upright, of('あ'));
    try testing.expectEqual(.upright, of('한'));
    try testing.expectEqual(.rotated, of('A'));
    try testing.expectEqual(.rotated, of('1'));
    try testing.expectEqual(.transformed_upright, of('。'));
    try testing.expectEqual(.transformed_rotated, of('「'));
    try testing.expectEqual(.transformed_rotated, of('ー'));
    try testing.expectEqual(.rotated, of(0x10FFFF));
}

test "#796: every code point as the UCD's VerticalOrientation.txt says" {
    var in: std.Io.Reader = .fixed(@embedFile("testdata/VerticalOrientation.txt.gz"));
    var decompress: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    _ = try decompress.reader.streamRemaining(&text.writer);
    const want = try testing.allocator.alloc(Orientation, 0x110000);
    defer testing.allocator.free(want);
    @memset(want, .rotated);
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        const cps = std.mem.trim(u8, fields.next().?, " ");
        const v = std.mem.trim(u8, fields.next().?, " ");
        const o: Orientation = if (std.mem.eql(u8, v, "U")) .upright else if (std.mem.eql(u8, v, "Tu")) .transformed_upright else if (std.mem.eql(u8, v, "Tr")) .transformed_rotated else .rotated;
        const dots = std.mem.indexOf(u8, cps, "..");
        const lo = try std.fmt.parseInt(u21, cps[0 .. dots orelse cps.len], 16);
        const hi = if (dots) |d| try std.fmt.parseInt(u21, cps[d + 2 ..], 16) else lo;
        @memset(want[lo .. @as(usize, hi) + 1], o);
    }
    for (want, 0..) |o, c| try testing.expectEqual(o, of(@intCast(c)));
}
