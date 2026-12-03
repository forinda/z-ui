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
        if (at < it.i) return xOf(run, start);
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
        const x1 = xOf(run, it.i);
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

/// The x of the first glyph at or after byte `byte`; the run's width when
/// none is. Glyphs are in byte order, so a binary search finds it.
fn xOf(run: *const Run, byte: usize) f32 {
    const Ctx = struct {
        fn before(b: usize, g: Glyph) std.math.Order {
            return std.math.order(b, g.byte);
        }
    };
    const i = std.sort.lowerBound(Glyph, run.glyphs, byte, Ctx.before);
    return if (i < run.glyphs.len) run.glyphs[i].x else run.width;
}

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
