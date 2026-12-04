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
// hyphenation; a break inside a ligature measures from its first glyph.

const std = @import("std");
const Run = @import("run.zig").Run;
const Glyph = @import("run.zig").Glyph;
const linebreak = @import("linebreak.zig");
const grapheme = @import("grapheme.zig");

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
/// as an editor shows; empty text is one empty line.
pub fn wrap(gpa: std.mem.Allocator, run: *const Run, text: []const u8, max_width: f32, out: *std.ArrayList(Line)) error{OutOfMemory}!void {
    var start: usize = 0;
    // The last opportunity that fit on the current line.
    var fit: ?usize = null;
    var it: linebreak.Iterator = .{ .bytes = text };
    var pending = it.next();
    while (pending) |b| {
        if (visibleWidth(run, text, start, b.at) <= max_width) {
            if (b.mandatory) {
                try out.append(gpa, line(run, text, start, b.at));
                start = b.at;
                fit = null;
            } else fit = b.at;
            pending = it.next();
            continue;
        }
        // Too wide: end the line at the last fit, or cut the word.
        const end = fit orelse emergency(run, text, start, b.at, max_width);
        try out.append(gpa, line(run, text, start, end));
        start = end;
        fit = null;
        // `b` is looked at again against the new line, unless the line
        // ended there.
        if (end == b.at) pending = it.next();
    }
    if (start < text.len or text.len == 0 or endsInNewline(text)) try out.append(gpa, line(run, text, start, text.len));
}

fn line(run: *const Run, text: []const u8, start: usize, end: usize) Line {
    return .{ .start = start, .end = end, .width = visibleWidth(run, text, start, end) };
}

/// Width of `text[start..end]` without its trailing spaces and newlines.
fn visibleWidth(run: *const Run, text: []const u8, start: usize, end: usize) f32 {
    var e = end;
    while (e > start and isTrailing(text[e - 1])) e -= 1;
    return xAt(run, e) - xAt(run, start);
}

fn isTrailing(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn endsInNewline(text: []const u8) bool {
    return text.len > 0 and (text[text.len - 1] == '\n' or text[text.len - 1] == '\r');
}

/// Where to cut `text[start..end]`, too wide for a line: after as many
/// grapheme clusters as fit, at least one.
fn emergency(run: *const Run, text: []const u8, start: usize, end: usize, max_width: f32) usize {
    var g: grapheme.Iterator = .{ .bytes = text[0..end], .i = start };
    _ = g.next();
    var cut = g.i;
    while (g.next()) |_| {
        if (visibleWidth(run, text, start, g.i) > max_width) break;
        cut = g.i;
    }
    return cut;
}

/// The x of a caret before byte `at`: the first glyph at or after it, the
/// run's width past the last.
fn xAt(run: *const Run, at: usize) f32 {
    const Ctx = struct {
        fn before(b: usize, g: Glyph) std.math.Order {
            return std.math.order(b, g.byte);
        }
    };
    const i = std.sort.lowerBound(Glyph, run.glyphs, at, Ctx.before);
    return if (i < run.glyphs.len) run.glyphs[i].x else run.width;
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
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, text, 10);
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
