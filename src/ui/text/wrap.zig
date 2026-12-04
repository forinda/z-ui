// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Wrapping: a shaped run cut into lines no wider than a width. Lines end
//! at line break opportunities (linebreak.zig, UAX #14), taking as many
//! words as fit (greedy, as browsers and editors do); a newline always
//! ends one. Spaces at a line's end hang past the width: they don't
//! count. A word wider than the whole width is cut between grapheme
//! clusters (an emergency break, UAX #14 section 3), at least one cluster
//! per line so wrapping always moves on.
//!
//! Spec: https://www.unicode.org/reports/tr14/tr14-55.html#Introduction
//! (break opportunities and emergency breaks).
// ponytail: greedy, not optimal-fit (Knuth-Plass) paragraphs; no
// hyphenation (a dictionary per language); a break inside a ligature
// counts the whole ligature before it.

const std = @import("std");
const Run = @import("run.zig").Run;
const Glyph = @import("run.zig").Glyph;
const linebreak = @import("linebreak.zig");
const grapheme = @import("grapheme.zig");
const utf8 = @import("utf8.zig");

/// One line of wrapped text: `text[start..end]`, its trailing spaces and
/// newline included, so the lines put together are the text again.
pub const Line = struct {
    start: usize,
    end: usize,
    /// Width of what shows: the line without its trailing spaces and
    /// newline.
    width: f32,
};

/// Cuts `run` (shaped from `text`) into lines at most `max_width` wide,
/// appended to `out`. Text ending in a newline gets an empty last line,
/// as an editor shows; empty text is one empty line. Widths are sums of
/// advances, so they hold for right-to-left text too.
pub fn wrap(gpa: std.mem.Allocator, run: *const Run, text: []const u8, max_width: f32, out: *std.ArrayList(Line)) error{OutOfMemory}!void {
    // prefix[k]: the advances of the first k glyphs.
    const prefix = try gpa.alloc(f32, run.glyphs.len + 1);
    defer gpa.free(prefix);
    prefix[0] = 0;
    for (run.glyphs, 0..) |g, k| prefix[k + 1] = prefix[k] + g.advance;
    const m: Measure = .{ .run = run, .text = text, .prefix = prefix };

    var start: usize = 0;
    // The last opportunity that fit on the current line.
    var fit: ?usize = null;
    // Where what shows of the line so far ends, and how far it was looked
    // at: each byte is scanned once per line it may end.
    var shown: usize = 0;
    var scanned: usize = 0;
    var it: linebreak.Iterator = .{ .bytes = text };
    var pending = it.next();
    while (pending) |b| {
        shown = m.shownEnd(scanned, b.at, shown);
        scanned = b.at;
        if (m.width(start, shown) <= max_width) {
            if (b.mandatory) {
                try out.append(gpa, m.line(start, b.at));
                start = b.at;
                shown = b.at;
                fit = null;
            } else fit = b.at;
            pending = it.next();
            continue;
        }
        // Too wide: end the line at the last fit, or cut the word.
        const end = fit orelse m.emergency(start, b.at, max_width);
        try out.append(gpa, m.line(start, end));
        start = end;
        fit = null;
        // `b` is looked at again against the new line, unless the line
        // ended there.
        shown = start;
        scanned = start;
        if (end == b.at) pending = it.next();
    }
    if (text.len == 0 or endsInNewline(text)) try out.append(gpa, m.line(text.len, text.len));
}

const Measure = struct {
    run: *const Run,
    text: []const u8,
    prefix: []const f32,

    fn line(m: Measure, start: usize, end: usize) Line {
        return .{ .start = start, .end = end, .width = m.width(start, m.shownEnd(start, end, start)) };
    }

    /// The advances of the glyphs from byte `start` up to byte `end`.
    fn width(m: Measure, start: usize, end: usize) f32 {
        return m.prefix[glyphAt(m.run, end)] - m.prefix[glyphAt(m.run, start)];
    }

    /// Where what shows ends, going on from `shown` over `text[from..to]`:
    /// past the last code point that isn't a space or a newline.
    fn shownEnd(m: Measure, from: usize, to: usize, shown: usize) usize {
        var end = shown;
        var i = from;
        while (i < to) {
            const d = utf8.decode(m.text[i..to]);
            i += d.len;
            if (!hangs(d.cp)) end = i;
        }
        return end;
    }

    /// Where to cut `text[start..end]`, too wide for a line: after as
    /// many grapheme clusters as fit, at least one.
    fn emergency(m: Measure, start: usize, end: usize, max_width: f32) usize {
        var g: grapheme.Iterator = .{ .bytes = m.text[0..end], .i = start };
        _ = g.next();
        var cut = g.i;
        var shown = m.shownEnd(start, g.i, start);
        var at = g.i;
        while (g.next()) |_| {
            shown = m.shownEnd(at, g.i, shown);
            at = g.i;
            if (m.width(start, shown) > max_width) break;
            cut = g.i;
        }
        return cut;
    }
};

/// Characters that hang past a line's end: spaces (Zs, but not the
/// no-break ones, which never end a line) and newlines.
fn hangs(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', 0x0B, 0x0C, '\r', 0x85, 0x1680, 0x2000...0x2006, 0x2008...0x200A, 0x2028, 0x2029, 0x205F, 0x3000 => true,
        else => false,
    };
}

fn endsInNewline(text: []const u8) bool {
    var i: usize = 0;
    var last: u21 = 0;
    // The last code point; at most 4 bytes back.
    i = text.len -| 4;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        last = d.cp;
        i += d.len;
    }
    return linebreak.isNewline(last);
}

/// The index of the first glyph at or after byte `at`.
fn glyphAt(run: *const Run, at: usize) usize {
    const Ctx = struct {
        fn before(b: usize, g: Glyph) std.math.Order {
            return std.math.order(b, g.byte);
        }
    };
    return std.sort.lowerBound(Glyph, run.glyphs, at, Ctx.before);
}

const testing = std.testing;
const Font = @import("../font/Font.zig");
const TestFont = @import("../font/test_font.zig").TestFont;
const shape = @import("run.zig").shape;

// Test font at 10 px: 'A' 'B' 'C' advance 6, anything else 5.

fn wrapped(text: []const u8, max_width: f32) ![]Line {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, text, 10, null);
    defer testing.allocator.free(run.glyphs);
    var out: std.ArrayList(Line) = .empty;
    errdefer out.deinit(testing.allocator);
    try wrap(testing.allocator, &run, text, max_width, &out);
    return out.toOwnedSlice(testing.allocator);
}

fn expectLines(want: []const Line, text: []const u8, max_width: f32) !void {
    const got = try wrapped(text, max_width);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Line, want, got);
}

test "words go on while they fit; trailing spaces hang" {
    // "AAA " is 18 wide without its space; "AAA BBB" would be 41.
    try expectLines(&.{
        .{ .start = 0, .end = 4, .width = 18 },
        .{ .start = 4, .end = 8, .width = 18 },
        .{ .start = 8, .end = 11, .width = 18 },
    }, "AAA BBB CCC", 20);
    try expectLines(&.{
        .{ .start = 0, .end = 8, .width = 41 },
        .{ .start = 8, .end = 11, .width = 18 },
    }, "AAA BBB CCC", 45);
    // Wide enough: one line.
    try expectLines(&.{.{ .start = 0, .end = 11, .width = 64 }}, "AAA BBB CCC", 100);
}

test "newlines end lines; a final newline leaves an empty line" {
    try expectLines(&.{
        .{ .start = 0, .end = 3, .width = 12 },
        .{ .start = 3, .end = 5, .width = 12 },
    }, "AA\nBB", 100);
    try expectLines(&.{
        .{ .start = 0, .end = 3, .width = 12 },
        .{ .start = 3, .end = 3, .width = 0 },
    }, "AA\n", 100);
    try expectLines(&.{.{ .start = 0, .end = 0, .width = 0 }}, "", 100);
}

test "a word wider than the line is cut between clusters, at least one per line" {
    try expectLines(&.{
        .{ .start = 0, .end = 3, .width = 18 },
        .{ .start = 3, .end = 6, .width = 18 },
    }, "AAAAAA", 20);
    // Nothing fits: one cluster per line, still moving on.
    try expectLines(&.{
        .{ .start = 0, .end = 1, .width = 6 },
        .{ .start = 1, .end = 2, .width = 6 },
    }, "AB", 0);
    // The newline stays on the line it ends.
    try expectLines(&.{
        .{ .start = 0, .end = 2, .width = 12 },
        .{ .start = 2, .end = 5, .width = 12 },
        .{ .start = 5, .end = 6, .width = 6 },
    }, "AAAA\nB", 13);
    // A combining accent stays with its letter.
    try expectLines(&.{
        .{ .start = 0, .end = 3, .width = 11 },
        .{ .start = 3, .end = 4, .width = 6 },
    }, "A\u{301}B", 0);
}

test "lines put together are the text" {
    var prng: std.Random.DefaultPrng = .init(162);
    const r = prng.random();
    const alphabet = "AB C\n.-";
    var text: [40]u8 = undefined;
    for (0..300) |_| {
        const len = r.uintAtMost(usize, text.len);
        for (text[0..len]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const got = try wrapped(text[0..len], @floatFromInt(r.uintAtMost(u32, 60)));
        defer testing.allocator.free(got);
        var at: usize = 0;
        for (got) |l| {
            try testing.expectEqual(at, l.start);
            try testing.expect(l.end > l.start or l.end == len);
            at = l.end;
        }
        try testing.expectEqual(len, at);
    }
}

test "other newlines and spaces: U+2028 ends a line, U+3000 hangs" {
    // "AA" U+2028 "BB": the separator ends the first line and doesn't count.
    try expectLines(&.{
        .{ .start = 0, .end = 5, .width = 12 },
        .{ .start = 5, .end = 7, .width = 12 },
    }, "AA\u{2028}BB", 100);
    try expectLines(&.{
        .{ .start = 0, .end = 5, .width = 12 },
        .{ .start = 5, .end = 5, .width = 0 },
    }, "AA\u{2028}", 100);
    // An ideographic space at a line's end hangs like a space.
    try expectLines(&.{
        .{ .start = 0, .end = 5, .width = 12 },
        .{ .start = 5, .end = 7, .width = 12 },
    }, "AA\u{3000}BB", 15);
}

test "a long run of spaces that can't break wraps in linear time" {
    // "x", 200k spaces, ")": no break before the ")" (LB13), so the run is
    // cut by emergency breaks; quadratic work would take minutes.
    const text = try testing.allocator.alloc(u8, 200_002);
    defer testing.allocator.free(text);
    @memset(text, ' ');
    text[0] = 'x';
    text[text.len - 1] = ')';
    const got = try wrapped(text, 20);
    defer testing.allocator.free(got);
    try testing.expectEqual(text.len, got[got.len - 1].end);
}
