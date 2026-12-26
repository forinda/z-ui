// SPDX-License-Identifier: MIT

//! `zui.text.khmer` (#823): what the Khmer shaper (font/khmer.zig) needs
//! from the text: each character's category (`indic.propsOf`, Khmer's
//! as HarfBuzz's gen-indic-table.py derives them: vowel signs by their
//! place, the coeng as `h`, the register shifters `robatic`, the signs
//! above and after `xgroup` and `ygroup`), its syllables (`syllableAt`:
//! HarfBuzz's Khmer grammar, longest match first), the vowel signs drawn
//! in two parts split (`split`: ើ is េ + ើ, its left part before the
//! consonant) and the combining classes its marks sort by.
//!
//! Spec: https://learn.microsoft.com/typography/script-development/khmer;
//! grammar: HarfBuzz's hb-ot-shaper-khmer-machine.rl.

const std = @import("std");
const indic = @import("indic.zig");
const shaper = @import("../font/khmer.zig");

const Category = indic.Category;
const Matcher = indic.Matcher;
const Ends = indic.Ends;

/// A syllable's kind (font/khmer.zig's): consonant, broken, non-Khmer.
pub const Kind = shaper.Kind;

/// One syllable: where it ends and what it is.
pub const Syllable = struct { end: usize, kind: Kind };

/// A match of one character of `want`.
fn single(comptime want: []const Category) fn (Matcher, Ends) Ends {
    return struct {
        fn f(m: Matcher, s: Ends) Ends {
            return m.one(s, want);
        }
    }.f;
}

// The grammar, as hb-ot-shaper-khmer-machine.rl writes it.
const c = single(&.{ .c, .ra, .v });
const joiner = single(&.{ .zwj, .zwnj });
const h = single(&.{.h});

/// cn = c ((ZWJ | ZWNJ)? Robatic)?
fn cn(m: Matcher, s: Ends) Ends {
    const after = c(m, s);
    return after | m.one(m.opt(after, joiner), &.{.robatic});
}

/// joiner* Xgroup
fn xgroupOne(m: Matcher, s: Ends) Ends {
    return m.one(m.star(s, joiner), &.{.xgroup});
}

/// xgroup = (joiner* Xgroup)*
fn xgroup(m: Matcher, s: Ends) Ends {
    return m.star(s, xgroupOne);
}

/// matra_group = VPre? xgroup VBlw? xgroup (joiner? VAbv)? xgroup VPst?
fn matraGroup(m: Matcher, s: Ends) Ends {
    var a = m.opt(s, single(&.{.v_pre}));
    a = xgroup(m, a);
    a = m.opt(a, single(&.{.v_blw}));
    a = xgroup(m, a);
    a |= m.one(m.opt(a, joiner), &.{.v_abv});
    a = xgroup(m, a);
    return m.opt(a, single(&.{.v_pst}));
}

/// H c
fn hc(m: Matcher, s: Ends) Ends {
    return c(m, h(m, s));
}

/// H cn
fn hcn(m: Matcher, s: Ends) Ends {
    return cn(m, h(m, s));
}

/// syllable_tail = xgroup matra_group xgroup (H c)? ygroup
fn syllableTail(m: Matcher, s: Ends) Ends {
    var a = xgroup(m, s);
    a = matraGroup(m, a);
    a = xgroup(m, a);
    a = m.opt(a, hc);
    return m.star(a, single(&.{.ygroup}));
}

/// broken_cluster = Robatic? (H cn)* (H | syllable_tail)
fn brokenCluster(m: Matcher, s: Ends) Ends {
    var a = m.opt(s, single(&.{.robatic}));
    a = m.star(a, hcn);
    return h(m, a) | syllableTail(m, a);
}

/// consonant_syllable = (cn | PLACEHOLDER | DOTTEDCIRCLE) broken_cluster
fn consonantSyllable(m: Matcher, s: Ends) Ends {
    return brokenCluster(m, cn(m, s) | m.one(s, &.{ .placeholder, .dotted_circle }));
}

/// The syllable starting at `at` in `cats` (each a character's
/// category): the longest the grammar matches, a consonant syllable on a
/// tie with a broken cluster, else one character on its own. A syllable
/// is at most `shaper.max_syllable` characters.
pub fn syllableAt(cats: []const Category, at: usize) Syllable {
    const m: Matcher = .{ .cats = cats[0..@min(cats.len, at + shaper.max_syllable)], .at = at };
    const consonant = indic.longest(consonantSyllable(m, 1));
    const broken = indic.longest(brokenCluster(m, 1));
    if (consonant > 0 and consonant >= broken) return .{ .end = at + consonant, .kind = .consonant };
    if (broken > 0) return .{ .end = at + broken, .kind = .broken };
    return .{ .end = at + 1, .kind = .non_khmer };
}

/// Whether HarfBuzz's normalization composes Khmer (`compose`): no, the
/// shaper always splits its two-part vowels.
pub const composes = false;

/// What composes (with `composes` false, never asked).
pub fn compose(a: u21, b: u21) ?u21 {
    _ = a;
    _ = b;
    return null;
}

/// The vowel signs drawn in two parts with no Unicode decomposition:
/// the pre-base part (U+17C1) and the sign itself (HarfBuzz's
/// decompose_khmer).
pub fn split(cp: u21) ?[2]u21 {
    return switch (cp) {
        0x17BE, 0x17BF, 0x17C0, 0x17C4, 0x17C5 => .{ 0x17C1, cp },
        else => null,
    };
}

/// The canonical combining class of a Khmer mark (UnicodeData.txt): the
/// coeng's and the atthacan's; 0 for the rest.
pub fn combiningClass(cp: u21) u8 {
    return switch (cp) {
        0x17D2 => 9,
        0x17DD => 230,
        else => 0,
    };
}

const testing = std.testing;

fn kindsOf(text: []const u21, out: []Syllable) []Syllable {
    var cats: [64]Category = undefined;
    for (text, 0..) |cp, i| cats[i] = indic.propsOf(cp)[0];
    var at: usize = 0;
    var k: usize = 0;
    while (at < text.len) : (k += 1) {
        out[k] = syllableAt(cats[0..text.len], at);
        at = out[k].end;
    }
    return out[0..k];
}

test "#823: Khmer categories as HarfBuzz derives them" {
    try testing.expectEqual(Category.c, indic.propsOf(0x1780)[0]); // ក
    try testing.expectEqual(Category.ra, indic.propsOf(0x179A)[0]); // រ
    try testing.expectEqual(Category.v, indic.propsOf(0x17A5)[0]); // ឥ
    try testing.expectEqual(Category.h, indic.propsOf(0x17D2)[0]); // coeng
    try testing.expectEqual(Category.v_pre, indic.propsOf(0x17C1)[0]); // េ
    try testing.expectEqual(Category.v_abv, indic.propsOf(0x17BE)[0]); // ើ
    try testing.expectEqual(Category.v_blw, indic.propsOf(0x17BB)[0]); // ុ
    try testing.expectEqual(Category.v_pst, indic.propsOf(0x17B6)[0]); // ា
    try testing.expectEqual(Category.robatic, indic.propsOf(0x17C9)[0]); // ៉
    try testing.expectEqual(Category.xgroup, indic.propsOf(0x17C6)[0]); // ំ
    try testing.expectEqual(Category.ygroup, indic.propsOf(0x17C7)[0]); // ះ
    try testing.expectEqual(Category.placeholder, indic.propsOf(0x17E0)[0]); // ០
}

test "#823: syllables: coengs, the coeng Ro, vowels, groups; broken clusters; others alone" {
    var buf: [16]Syllable = undefined;
    // ស្ត្រី: one syllable.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 6, .kind = .consonant }}, kindsOf(&.{ 0x179F, 0x17D2, 0x178F, 0x17D2, 0x179A, 0x17B8 }, &buf));
    // ខ្មែរ: ខ្មែ | រ
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 4, .kind = .consonant }, .{ .end = 5, .kind = .consonant } }, kindsOf(&.{ 0x1781, 0x17D2, 0x1798, 0x17C2, 0x179A }, &buf));
    // ព្រះ: a Ygroup sign after the coeng Ro.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 4, .kind = .consonant }}, kindsOf(&.{ 0x1796, 0x17D2, 0x179A, 0x17C7 }, &buf));
    // ប៉ុ: a register shifter after its consonant, then a vowel below.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 3, .kind = .consonant }}, kindsOf(&.{ 0x1794, 0x17C9, 0x17BB }, &buf));
    // ក‍៉: ZWJ between the consonant and its shifter.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 3, .kind = .consonant }}, kindsOf(&.{ 0x1780, 0x200D, 0x17C9 }, &buf));
    // ាក: a vowel sign alone is a broken cluster, then a syllable.
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 1, .kind = .broken }, .{ .end = 2, .kind = .consonant } }, kindsOf(&.{ 0x17B6, 0x1780 }, &buf));
    // A coeng alone: broken; two vowels below in a row: the second broken.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 1, .kind = .broken }}, kindsOf(&.{0x17D2}, &buf));
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 2, .kind = .consonant }, .{ .end = 3, .kind = .broken } }, kindsOf(&.{ 0x1780, 0x17BB, 0x17BB }, &buf));
    // A placeholder or dotted circle as base; Latin outside.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 2, .kind = .consonant }}, kindsOf(&.{ 0x25CC, 0x17B6 }, &buf));
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 1, .kind = .non_khmer }, .{ .end = 2, .kind = .non_khmer } }, kindsOf(&.{ 'a', ' ' }, &buf));
}

test "#823: a syllable is cut at max_syllable characters; xgroups in any number" {
    var cats: [200]Category = undefined;
    cats[0] = .c;
    @memset(cats[1..], .xgroup);
    var at: usize = 0;
    var n: usize = 0;
    while (at < cats.len) : (n += 1) {
        const s = syllableAt(&cats, at);
        try testing.expect(s.end > at and s.end - at <= shaper.max_syllable);
        at = s.end;
    }
    try testing.expect(n >= cats.len / shaper.max_syllable);
}

test "#823: two-part vowels split; the coeng's and atthacan's classes" {
    try testing.expectEqual([2]u21{ 0x17C1, 0x17BE }, split(0x17BE).?);
    try testing.expectEqual([2]u21{ 0x17C1, 0x17C5 }, split(0x17C5).?);
    try testing.expectEqual(@as(?[2]u21, null), split(0x17C1));
    try testing.expectEqual(@as(u8, 9), combiningClass(0x17D2));
    try testing.expectEqual(@as(u8, 230), combiningClass(0x17DD));
    try testing.expectEqual(@as(u8, 0), combiningClass(0x17BB));
}

// HarfBuzz's output for test/khmer/corpus.txt (expected.txt: glyph,
// cluster, advance, x and y offset per glyph), compared with zui's run
// of the same text in Noto Sans Khmer, as text/use.zig's test does. Read
// from the repo at test time, kept out of zui's package.
test "#823: Khmer shaped as HarfBuzz shapes it: words and random strings, Noto Sans Khmer" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/khmer", .{});
    defer dir.close(io);
    const expected = try dir.readFileAlloc(io, "expected.txt", gpa, .limited(1 << 20));
    defer gpa.free(expected);
    const corpus = try dir.readFileAlloc(io, "corpus.txt", gpa, .limited(1 << 20));
    defer gpa.free(corpus);
    const data = try dir.readFileAlloc(io, "NotoSansKhmer-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const f = try Font.parse(data);
    const faces = [_]@import("measure.zig").Face{.{ .font = &f, .id = 0 }};
    var inputs = std.mem.splitScalar(u8, corpus, '\n');
    var records: usize = 0;
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const tag = fields.next().?;
        const text = fields.next().?;
        const want = fields.next().?;
        const input = while (inputs.next()) |l| {
            if (l.len > 0) break l;
        } else return error.CorpusEndedEarly;
        var input_fields = std.mem.splitScalar(u8, input, '\t');
        try testing.expectEqualStrings(input_fields.next().?, tag);
        try testing.expectEqualStrings(input_fields.next() orelse "", text);
        records += 1;
        const r = try run.shape(gpa, &faces, text, @floatFromInt(f.units_per_em), null);
        defer gpa.free(r.glyphs);
        var got_buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&got_buf);
        for (r.glyphs, 0..) |g, i| {
            if (i > 0) try w.writeByte(' ');
            const dx: i32 = @intFromFloat(@round(g.dx));
            const dy: i32 = @intFromFloat(@round(-g.dy));
            try w.print("{d}@{d}+{d}{s}{d}{s}{d}", .{ g.glyph, g.byte, @as(i32, @intFromFloat(@round(g.advance))), if (dx < 0) "-" else "+", @abs(dx), if (dy < 0) "-" else "+", @abs(dy) });
        }
        if (!std.mem.eql(u8, w.buffered(), want)) {
            failed += 1;
            std.debug.print("{s} {s}\n  want {s}\n  got  {s}\n", .{ tag, text, want, w.buffered() });
        }
    }
    while (inputs.next()) |l| if (l.len > 0) return error.ExpectedEndedEarly;
    try testing.expect(records > 0);
    try testing.expectEqual(0, failed);
}

test "#823: Khmer shaping of hostile text: random signs, coengs, joiners and long clusters, any font" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/khmer", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansKhmer-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const khmr = try Font.parse(data);
    // A font with no Khmer glyphs: every glyph 0, no GSUB for them.
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var prng = std.Random.DefaultPrng.init(823);
    const r = prng.random();
    const extra = [_]u21{ 0x200C, 0x200D, 0x25CC, 0x17D2, 0x179A, 0x17C1, 0x17BE, 0x17C9, 0x17C6, 0x0020 };
    var buf: [4 * 600]u8 = undefined;
    for (0..300) |round| {
        var len: usize = 0;
        const n = if (round % 10 == 0) 600 else r.intRangeAtMost(usize, 1, 40);
        for (0..n) |k| {
            const cp: u21 = if (round % 10 == 0) extra[(k / 50 + round / 10) % extra.len] else if (r.boolean()) r.intRangeAtMost(u21, 0x1780, 0x17FF) else extra[r.uintLessThan(usize, extra.len)];
            len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
        }
        for ([_]*const Font{ &khmr, &sans }) |f| {
            const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
            const out = try run.shape(gpa, &faces, buf[0..len], 16, null);
            defer gpa.free(out.glyphs);
            for (out.glyphs) |g| try testing.expect(g.byte < len);
        }
    }
}

test "#823: Khmer shaping frees what it took when memory runs out" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/khmer", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansKhmer-Regular.ttf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const f = try Font.parse(data);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn shape(gpa: std.mem.Allocator, font: *const Font) !void {
            const faces = [_]@import("measure.zig").Face{.{ .font = font, .id = 0 }};
            // A coeng Ro, a split vowel, a broken cluster (a dotted
            // circle), a joiner before a register shifter.
            const out = try run.shape(gpa, &faces, "ស្ត្រី កើត ា ក\u{200D}៉", 16, null);
            gpa.free(out.glyphs);
        }
    }.shape, .{&f});
}

test "#823: Khmer preparation and shaping take linear time on hostile text" {
    // Broken clusters, a long run of signs, coeng Ro chains and split
    // vowels, by the thousand: four times the text takes about four
    // times as long (quadratic work would take sixteen).
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/khmer", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansKhmer-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const f = try Font.parse(data);
    const faces = [_]@import("measure.zig").Face{.{ .font = &f, .id = 0 }};
    const units = [_][]const u8{ "ា", "\u{17C6}", "ក្រ", "កើ" };
    for (units, 0..) |unit, pattern| {
        var linear = false;
        for (0..3) |_| {
            var times: [2]i96 = undefined;
            for ([_]usize{ 5_000, 20_000 }, &times) |n, *t| {
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(gpa);
                if (pattern == 1) try text.appendSlice(gpa, "ក");
                for (0..n) |_| try text.appendSlice(gpa, unit);
                var best: i96 = std.math.maxInt(i96);
                for (0..3) |_| {
                    const start = std.Io.Clock.awake.now(io);
                    const out = try run.shape(gpa, &faces, text.items, 16, null);
                    gpa.free(out.glyphs);
                    best = @min(best, start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
                }
                t.* = best;
            }
            if (times[1] < 6 * times[0]) {
                linear = true;
                break;
            }
        }
        try testing.expect(linear);
    }
}
