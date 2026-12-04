// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Hit testing on a shaped run: where a caret at a place in the text is
//! drawn (`caretX`), which place a click at x lands on (`hit`), and the
//! span a selection covers (`selection`).
//!
//! Places are byte offsets at grapheme cluster boundaries (UAX #29,
//! https://www.unicode.org/reports/tr29/): a caret never goes between an
//! "e" and its combining accent, or inside an emoji sequence. A cluster
//! spans from its first glyph's x to the next cluster's (or the run's end).
//! A ligature (one glyph for several characters, see font/gsub.zig)
//! has its width split evenly between the clusters it covers, so carets
//! go between the characters it joins.
// ponytail: left to right only; bidirectional text (UAX #9) makes one
// byte two caret positions and a selection several spans.

const std = @import("std");
const Run = @import("run.zig").Run;
const Glyph = @import("run.zig").Glyph;
const grapheme = @import("grapheme.zig");

/// The x (from the run's start) of a caret before byte `at` of `text`;
/// `at` inside a cluster moves back to its start, past the end to the end.
/// `text` is the text `run` was shaped from.
pub fn caretX(run: *const Run, text: []const u8, at: usize) f32 {
    var it: grapheme.Iterator = .{ .bytes = text };
    var start: usize = 0;
    while (it.next()) |_| {
        if (at < it.i) return xOf(run, text, start);
        start = it.i;
    }
    return run.width;
}

/// The byte offset of the caret nearest `x` (from the run's start): a
/// cluster's start when `x` is in its first half, its end in the second.
pub fn hit(run: *const Run, text: []const u8, x: f32) usize {
    var it: grapheme.Iterator = .{ .bytes = text };
    var start: usize = 0;
    var x0: f32 = 0;
    while (it.next()) |_| {
        const x1 = xOf(run, text, it.i);
        if (x < (x0 + x1) / 2) return start;
        start = it.i;
        x0 = x1;
    }
    return text.len;
}

/// A horizontal span, from the run's start.
pub const Span = struct { x0: f32, x1: f32 };

/// What a selection between carets at `a` and `b` (either order) covers.
pub fn selection(run: *const Run, text: []const u8, a: usize, b: usize) Span {
    return .{ .x0 = caretX(run, text, @min(a, b)), .x1 = caretX(run, text, @max(a, b)) };
}

/// The x of a caret before `byte`: the first glyph at it. Inside a
/// ligature (a glyph covering several characters), the ligature's width
/// split evenly between the grapheme clusters it covers. The run's width
/// past the last glyph. Glyphs are in byte order, so a binary search
/// finds them.
fn xOf(run: *const Run, text: []const u8, byte: usize) f32 {
    const i = std.sort.lowerBound(Glyph, run.glyphs, byte, Ctx.before);
    const x1 = if (i < run.glyphs.len) run.glyphs[i].x else run.width;
    if (i == 0 or (i < run.glyphs.len and run.glyphs[i].byte == byte)) return x1;
    // `byte` falls inside the cluster of glyph i - 1, from `start` up to
    // the next glyph's byte (or the text's end).
    const start: usize = run.glyphs[i - 1].byte;
    const end: usize = if (i < run.glyphs.len) run.glyphs[i].byte else @min(run.len, text.len);
    if (byte >= end or start >= end) return x1;
    const x0 = run.glyphs[std.sort.lowerBound(Glyph, run.glyphs, start, Ctx.before)].x;
    var it: grapheme.Iterator = .{ .bytes = text[start..end] };
    var before: f32 = 0;
    var total: f32 = 0;
    while (it.next()) |_| {
        total += 1;
        if (start + it.i <= byte) before += 1;
    }
    return x0 + (x1 - x0) * before / total;
}

const Ctx = struct {
    fn before(b: usize, g: Glyph) std.math.Order {
        return std.math.order(b, g.byte);
    }
};

const testing = std.testing;
const Font = @import("../font/Font.zig");
const TestFont = @import("../font/test_font.zig").TestFont;
const shape = @import("run.zig").shape;

// Test font: 'A' 'B' 'C' advance 6 at 10 px, anything else 5.

fn shaped(f: *const Font, text: []const u8) !Run {
    return shape(testing.allocator, &.{.{ .font = f, .id = 0 }}, text, 10);
}

test "carets sit at glyph edges; clicks go to the nearest one" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, "ABC");
    defer testing.allocator.free(run.glyphs);
    for ([_]usize{ 0, 1, 2, 3, 9 }, [_]f32{ 0, 6, 12, 18, 18 }) |at, x| try testing.expectEqual(x, caretX(&run, "ABC", at));
    for ([_]f32{ -5, 2, 3, 4, 14, 15.5, 17, 100 }, [_]usize{ 0, 0, 1, 1, 2, 3, 3, 3 }) |x, at| try testing.expectEqual(at, hit(&run, "ABC", x));
}

test "a cluster is one place: an accent stays with its letter" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const text = "Ae\u{301}B"; // A, e + combining acute (2 bytes), B
    const run = try shaped(&f, text);
    defer testing.allocator.free(run.glyphs);
    // Glyphs at 0 (A), 6 (e), 11 (accent), 16 (B); width 22.
    try testing.expectEqual(6, caretX(&run, text, 1));
    try testing.expectEqual(6, caretX(&run, text, 2)); // inside "é": its start
    try testing.expectEqual(16, caretX(&run, text, 4));
    try testing.expectEqual(1, hit(&run, text, 10)); // "é" spans 6..16
    try testing.expectEqual(4, hit(&run, text, 12));
    try testing.expectEqual(5, hit(&run, text, 21));
}

test "a selection spans its two carets, in either order" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, "ABC");
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(Span{ .x0 = 6, .x1 = 18 }, selection(&run, "ABC", 1, 3));
    try testing.expectEqual(Span{ .x0 = 6, .x1 = 18 }, selection(&run, "ABC", 3, 1));
    try testing.expectEqual(Span{ .x0 = 12, .x1 = 12 }, selection(&run, "ABC", 2, 2));
}

test "empty and malformed text" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const empty = try shaped(&f, "");
    try testing.expectEqual(0, caretX(&empty, "", 0));
    try testing.expectEqual(0, hit(&empty, "", 7));
    const bad = try shaped(&f, "A\xff\xfeB"); // two bad bytes: a replacement each
    defer testing.allocator.free(bad.glyphs);
    try testing.expectEqual(11, caretX(&bad, "A\xff\xfeB", 2));
    try testing.expectEqual(3, hit(&bad, "A\xff\xfeB", 15));
}

test "a ligature covering several characters: carets inside it split its width" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    // Inter draws "->" as one glyph.
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "->x", 20);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    const w = run.glyphs[0].advance;
    try testing.expectEqual(0, caretX(&run, "->x", 0));
    try testing.expectEqual(w / 2, caretX(&run, "->x", 1));
    try testing.expectEqual(w, caretX(&run, "->x", 2));
    try testing.expectEqual(1, hit(&run, "->x", w / 2 + 0.1));
    try testing.expectEqual(0, hit(&run, "->x", w / 4 - 0.1));
    try testing.expectEqual(2, hit(&run, "->x", w * 3 / 4 + 0.1));
    try testing.expectEqual(Span{ .x0 = w / 2, .x1 = w }, selection(&run, "->x", 1, 2));
}

test "a ligature at the end of the run" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "x->", 20);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    const x0 = run.glyphs[1].x;
    try testing.expectEqual(x0 + (run.width - x0) / 2, caretX(&run, "x->", 2));
    try testing.expectEqual(run.width, caretX(&run, "x->", 3));
}
