// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Hit testing on a shaped run: where a caret at a place in the text is
//! drawn (`caretX`, `carets`), which place a click at x lands on (`hit`),
//! and the spans a selection covers (`selection`).
//!
//! Places are byte offsets at grapheme cluster boundaries (UAX #29,
//! https://www.unicode.org/reports/tr29/): a caret never goes between an
//! "e" and its combining accent, or inside an emoji sequence. A cluster
//! covers its glyphs on screen. A ligature (one glyph for several
//! characters, see font/gsub.zig) has its width split evenly between the
//! clusters it covers, so carets go between the characters it joins.
//!
//! Bidirectional text (bidi.zig, UAX #9, https://www.unicode.org/reports/tr9/):
//! a right-to-left cluster's leading edge is its right one. A caret
//! before a cluster sits at that cluster's leading edge; where the
//! direction changes, the trailing edge of the cluster before is a second
//! place for it (`carets`); a click says which one it lands on (`hit`
//! gives a `Place`, `caretAt` draws it). A selection of consecutive
//! characters can be several spans on screen.
// ponytail: caretX and hit walk the clusters from the run's start, O(n)
// per call, as before bidi; fine for lines, an index per run when a
// widget hit-tests long paragraphs.

const std = @import("std");
const Run = @import("run.zig").Run;
const Glyph = @import("run.zig").Glyph;
const grapheme = @import("grapheme.zig");

/// The x (from the run's start) of a caret before byte `at` of `text`:
/// the leading edge of the cluster there (its left edge left to right,
/// its right edge right to left). `at` inside a cluster moves back to its
/// start; at or past the end, the last cluster's trailing edge. `text` is
/// the text `run` was shaped from.
pub fn caretX(run: *const Run, text: []const u8, at: usize) f32 {
    return carets(run, text, at)[0];
}

/// Both places of a caret before byte `at`: `caretX`, and the trailing
/// edge of the cluster before it. The same x unless the direction
/// changes at `at`.
pub fn carets(run: *const Run, text: []const u8, at: usize) [2]f32 {
    var it: grapheme.Iterator = .{ .bytes = text };
    var start: usize = 0;
    var before: ?Span = null;
    var before_rtl = false;
    while (it.next()) |_| {
        const e = spanOf(run, text, start, it.i);
        if (at < it.i) {
            const lead = if (e.rtl) e.span.x1 else e.span.x0;
            const prev = if (before) |p| (if (before_rtl) p.x0 else p.x1) else lead;
            return .{ lead, prev };
        }
        before = e.span;
        before_rtl = e.rtl;
        start = it.i;
    }
    const end = if (before) |p| (if (before_rtl) p.x0 else p.x1) else run.width;
    return .{ end, end };
}

/// A caret's place: a byte offset, and which of its two places on screen
/// (`carets`) it shows at.
pub const Place = struct {
    at: usize,
    /// At the trailing edge of the cluster before `at` (`carets(at)[1]`),
    /// not the leading edge of the one at `at`. They differ only where
    /// the direction changes.
    trailing: bool = false,
};

/// The x of a caret at `place`: of `carets(place.at)`, the one it shows at.
pub fn caretAt(run: *const Run, text: []const u8, place: Place) f32 {
    const c = carets(run, text, place.at);
    return if (place.trailing) c[1] else c[0];
}

/// The caret nearest `x` (from the run's start): in the cluster under `x`
/// (or the nearest one), its start when `x` is in its leading half, its
/// end in the trailing half. An end is `trailing`, so `caretAt` draws it
/// on the clicked cluster's edge, where the direction changes too.
pub fn hit(run: *const Run, text: []const u8, x: f32) Place {
    var it: grapheme.Iterator = .{ .bytes = text };
    var start: usize = 0;
    var best: Place = .{ .at = 0 };
    var best_distance = std.math.inf(f32);
    while (it.next()) |_| {
        const e = spanOf(run, text, start, it.i);
        const distance = if (x < e.span.x0) e.span.x0 - x else if (x >= e.span.x1) x - e.span.x1 else -1;
        if (distance < best_distance) {
            const left_half = x < (e.span.x0 + e.span.x1) / 2;
            best = if (left_half != e.rtl) .{ .at = start } else .{ .at = it.i, .trailing = true };
            best_distance = distance;
            if (distance < 0) break;
        }
        start = it.i;
    }
    return best;
}

/// A horizontal span, from the run's start.
pub const Span = struct { x0: f32, x1: f32 };

/// What a selection between carets at `a` and `b` (either order) covers
/// on screen, left to right: one span for left-to-right text, several
/// when the selection crosses a change of direction. Caller frees.
pub fn selection(gpa: std.mem.Allocator, run: *const Run, text: []const u8, a: usize, b: usize) error{OutOfMemory}![]Span {
    const lo = @min(a, b);
    const hi = @max(a, b);
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(gpa);
    var it: grapheme.Iterator = .{ .bytes = text };
    var start: usize = 0;
    while (it.next()) |_| {
        defer start = it.i;
        if (it.i <= lo or start >= hi) continue;
        const e = spanOf(run, text, start, it.i);
        if (e.span.x1 > e.span.x0) try spans.append(gpa, e.span);
    }
    std.mem.sort(Span, spans.items, {}, struct {
        fn lt(_: void, p: Span, q: Span) bool {
            return p.x0 < q.x0;
        }
    }.lt);
    // Merge spans that touch.
    var n: usize = 0;
    for (spans.items) |sp| {
        if (n > 0 and sp.x0 <= spans.items[n - 1].x1 + 0.01) {
            spans.items[n - 1].x1 = @max(spans.items[n - 1].x1, sp.x1);
        } else {
            spans.items[n] = sp;
            n += 1;
        }
    }
    spans.shrinkRetainingCapacity(n);
    return spans.toOwnedSlice(gpa);
}

/// Where a cluster is on screen, and its direction.
const Extent = struct { span: Span, rtl: bool };

/// The extent of the cluster `text[s..e]`: its glyphs' boxes; a share of
/// a ligature's when one glyph covers it and other clusters.
fn spanOf(run: *const Run, text: []const u8, s: usize, e: usize) Extent {
    var g0 = std.sort.lowerBound(Glyph, run.glyphs, s, Ctx.before);
    const g1 = std.sort.lowerBound(Glyph, run.glyphs, e, Ctx.before);
    if (g0 == g1) {
        // No glyph starts here: inside the ligature before.
        if (g0 == 0) return .{ .span = .{ .x0 = 0, .x1 = 0 }, .rtl = false };
        g0 -= 1;
    }
    var x0 = std.math.inf(f32);
    var x1 = -std.math.inf(f32);
    for (run.glyphs[g0..g1]) |g| {
        x0 = @min(x0, g.x);
        x1 = @max(x1, g.x + g.advance);
    }
    const rtl = run.glyphs[g0].level & 1 == 1;
    // The bytes those glyphs cover: more than the cluster in a ligature.
    const cover_start: usize = run.glyphs[g0].byte;
    const cover_end: usize = if (g1 < run.glyphs.len) run.glyphs[g1].byte else @min(run.len, text.len);
    if (cover_start >= s and cover_end <= e) return .{ .span = .{ .x0 = x0, .x1 = x1 }, .rtl = rtl };
    var it: grapheme.Iterator = .{ .bytes = text[0..@max(cover_end, e)], .i = cover_start };
    var total: f32 = 0;
    var index: f32 = 0;
    var at = cover_start;
    while (it.next()) |_| {
        if (at == s) index = total;
        total += 1;
        at = it.i;
    }
    const w = (x1 - x0) / @max(total, 1);
    return .{
        .span = if (rtl) .{ .x0 = x1 - (index + 1) * w, .x1 = x1 - index * w } else .{ .x0 = x0 + index * w, .x1 = x0 + (index + 1) * w },
        .rtl = rtl,
    };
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
    return shape(testing.allocator, &.{.{ .font = f, .id = 0 }}, text, 10, null);
}

test "carets sit at glyph edges; clicks go to the nearest one" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, "ABC");
    defer testing.allocator.free(run.glyphs);
    for ([_]usize{ 0, 1, 2, 3, 9 }, [_]f32{ 0, 6, 12, 18, 18 }) |at, x| try testing.expectEqual(x, caretX(&run, "ABC", at));
    for ([_]f32{ -5, 2, 3, 4, 14, 15.5, 17, 100 }, [_]usize{ 0, 0, 1, 1, 2, 3, 3, 3 }) |x, at| try testing.expectEqual(at, hit(&run, "ABC", x).at);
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
    try testing.expectEqual(1, hit(&run, text, 10).at); // "é" spans 6..16
    try testing.expectEqual(4, hit(&run, text, 12).at);
    try testing.expectEqual(5, hit(&run, text, 21).at);
}

test "a selection spans its two carets, in either order" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, "ABC");
    defer testing.allocator.free(run.glyphs);
    try expectSpans(&.{.{ .x0 = 6, .x1 = 18 }}, &run, "ABC", 1, 3);
    try expectSpans(&.{.{ .x0 = 6, .x1 = 18 }}, &run, "ABC", 3, 1);
    try expectSpans(&.{}, &run, "ABC", 2, 2);
}

test "empty and malformed text" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const empty = try shaped(&f, "");
    try testing.expectEqual(0, caretX(&empty, "", 0));
    try testing.expectEqual(0, hit(&empty, "", 7).at);
    const bad = try shaped(&f, "A\xff\xfeB"); // two bad bytes: a replacement each
    defer testing.allocator.free(bad.glyphs);
    try testing.expectEqual(11, caretX(&bad, "A\xff\xfeB", 2));
    try testing.expectEqual(3, hit(&bad, "A\xff\xfeB", 15).at);
}

test "a ligature covering several characters: carets inside it split its width" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    // Inter draws "->" as one glyph.
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "->x", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    const w = run.glyphs[0].advance;
    try testing.expectEqual(0, caretX(&run, "->x", 0));
    try testing.expectEqual(w / 2, caretX(&run, "->x", 1));
    try testing.expectEqual(w, caretX(&run, "->x", 2));
    try testing.expectEqual(1, hit(&run, "->x", w / 2 + 0.1).at);
    try testing.expectEqual(0, hit(&run, "->x", w / 4 - 0.1).at);
    try testing.expectEqual(2, hit(&run, "->x", w * 3 / 4 + 0.1).at);
    try expectSpans(&.{.{ .x0 = w / 2, .x1 = w }}, &run, "->x", 1, 2);
}

test "a ligature at the end of the run" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "x->", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    const x0 = run.glyphs[1].x;
    try testing.expectEqual(x0 + (run.width - x0) / 2, caretX(&run, "x->", 2));
    try testing.expectEqual(run.width, caretX(&run, "x->", 3));
}

fn expectSpans(want: []const Span, run: *const Run, text: []const u8, a: usize, b: usize) !void {
    const got = try selection(testing.allocator, run, text, a, b);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Span, want, got);
}

// "AB" then Hebrew א ב (.notdef, 5 wide), then "C": shows as A B ב א C,
// x 0, 6, 12 (ב), 17 (א), 22 (C), 28.
const mixed = "AB\u{5D0}\u{5D1}C";

test "right to left: a caret goes at the leading edge of the character after it" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, mixed);
    defer testing.allocator.free(run.glyphs);
    // Bytes: A 0, B 1, א 2, ב 4, C 6, end 7.
    for ([_]usize{ 0, 1, 2, 4, 6, 7 }, [_]f32{ 0, 6, 22, 17, 22, 28 }) |at, x| try testing.expectEqual(x, caretX(&run, mixed, at));
    // At a direction change a caret has two places: also the trailing
    // edge of the character before.
    try testing.expectEqual([2]f32{ 22, 12 }, carets(&run, mixed, 2));
    try testing.expectEqual([2]f32{ 22, 12 }, carets(&run, mixed, 6));
    try testing.expectEqual([2]f32{ 17, 17 }, carets(&run, mixed, 4));
    try testing.expectEqual([2]f32{ 0, 0 }, carets(&run, mixed, 0));
}

test "right to left: a click lands on the nearer edge, in the character's direction" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, mixed);
    defer testing.allocator.free(run.glyphs);
    // ב spans 12..17: its left half is its end (6), its right half its start (4).
    for ([_]f32{ 13, 16, 18, 21, 23, 27, 100, -3 }, [_]usize{ 6, 4, 4, 2, 6, 7, 7, 0 }) |x, at| try testing.expectEqual(at, hit(&run, mixed, x).at);
}

test "right to left: a selection is a span per stretch it covers on screen" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, mixed);
    defer testing.allocator.free(run.glyphs);
    // B and א: apart on screen.
    try expectSpans(&.{ .{ .x0 = 6, .x1 = 12 }, .{ .x0 = 17, .x1 = 22 } }, &run, mixed, 1, 4);
    // א ב: together.
    try expectSpans(&.{.{ .x0 = 12, .x1 = 22 }}, &run, mixed, 2, 6);
    // All of it.
    try expectSpans(&.{.{ .x0 = 0, .x1 = 28 }}, &run, mixed, 0, 7);
}

test "right to left: a click's caret shows where it was clicked (hit and caretAt agree)" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shaped(&f, mixed);
    defer testing.allocator.free(run.glyphs);
    // Clicking ב's left half (13) is its end, byte 6, drawn at ב's
    // trailing edge (12), not C's leading edge (22).
    try testing.expectEqual(Place{ .at = 6, .trailing = true }, hit(&run, mixed, 13));
    for ([_]f32{ 1, 5, 7, 11, 13, 16, 18, 21, 23, 27 }) |x| {
        try testing.expect(@abs(caretAt(&run, mixed, hit(&run, mixed, x)) - x) <= 3);
    }
}
