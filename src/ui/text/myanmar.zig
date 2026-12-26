// SPDX-License-Identifier: MIT

//! `zui.text.myanmar` (#824): what the Myanmar shaper (font/myanmar.zig)
//! needs from the text: each character's category (`indic.propsOf`,
//! Myanmar's as HarfBuzz's gen-indic-table.py derives them: vowel signs
//! by their place, the asat, the medials Ya, Ra, Wa, Ha and Mon La, the
//! Pwo tones, variation selectors), its syllables (`syllableAt`:
//! HarfBuzz's Myanmar grammar, longest match first), the letter it
//! splits (U+1026, where the font lacks it) and the combining classes its marks sort by.
//!
//! Spec: https://learn.microsoft.com/typography/script-development/myanmar;
//! grammar: HarfBuzz's hb-ot-shaper-myanmar-machine.rl.

const std = @import("std");
const indic = @import("indic.zig");
const shaper = @import("../font/myanmar.zig");

const Category = indic.Category;
const Matcher = indic.Matcher;
const Ends = indic.Ends;

/// A syllable's kind (font/myanmar.zig's): consonant, broken,
/// non-Myanmar.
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

/// Any number of characters of `want`.
fn many(m: Matcher, s: Ends, comptime want: []const Category) Ends {
    return m.star(s, single(want));
}

// The grammar, as hb-ot-shaper-myanmar-machine.rl writes it: IV is `v`,
// GB `placeholder`, DB (dot below) `n`, A `a`.
const asat = single(&.{.asat});
const vs = single(&.{.vs});

/// k = Ra As H (kinzi)
fn kinzi(m: Matcher, s: Ends) Ends {
    return m.one(m.one(m.one(s, &.{.ra}), &.{.asat}), &.{.h});
}

/// (DB As?)
fn dbAs(m: Matcher, s: Ends) Ends {
    return m.opt(m.one(s, &.{.n}), asat);
}

/// medial_group = MY? As? MR? ((MW MH? ML? | MH ML? | ML) As?)?
fn medialGroup(m: Matcher, s: Ends) Ends {
    var a = m.opt(s, single(&.{.my}));
    a = m.opt(a, asat);
    a = m.opt(a, single(&.{.mr}));
    const mw = m.opt(m.opt(m.one(a, &.{.mw}), single(&.{.mh})), single(&.{.ml}));
    const mh = m.opt(m.one(a, &.{.mh}), single(&.{.ml}));
    const ml = m.one(a, &.{.ml});
    return a | m.opt(mw | mh | ml, asat);
}

/// VPre VS?
fn preVs(m: Matcher, s: Ends) Ends {
    return m.opt(m.one(s, &.{.v_pre}), vs);
}

/// main_vowel_group = (VPre VS?)* VAbv* VBlw* A* (DB As?)?
fn mainVowelGroup(m: Matcher, s: Ends) Ends {
    var a = m.star(s, preVs);
    a = many(m, a, &.{.v_abv});
    a = many(m, a, &.{.v_blw});
    a = many(m, a, &.{.a});
    return m.opt(a, dbAs);
}

/// post_vowel_group = VPst MH? ML? As* VAbv* A* (DB As?)?
fn postVowelGroup(m: Matcher, s: Ends) Ends {
    var a = m.one(s, &.{.v_pst});
    a = m.opt(a, single(&.{.mh}));
    a = m.opt(a, single(&.{.ml}));
    a = many(m, a, &.{.asat});
    a = many(m, a, &.{.v_abv});
    a = many(m, a, &.{.a});
    return m.opt(a, dbAs);
}

/// tone_group = sm | PT A* DB? As?
fn toneGroup(m: Matcher, s: Ends) Ends {
    const pt = m.opt(m.opt(many(m, m.one(s, &.{.pt}), &.{.a}), single(&.{.n})), asat);
    return m.one(s, &.{ .sm, .sm_pst }) | pt;
}

/// complex_syllable_tail = As* medial_group main_vowel_group
/// post_vowel_group* tone_group* j?
fn complexTail(m: Matcher, s: Ends) Ends {
    var a = many(m, s, &.{.asat});
    a = medialGroup(m, a);
    a = mainVowelGroup(m, a);
    a = m.star(a, postVowelGroup);
    a = m.star(a, toneGroup);
    return m.opt(a, single(&.{ .zwj, .zwnj }));
}

/// H (c|IV) VS?
fn stacked(m: Matcher, s: Ends) Ends {
    return m.opt(m.one(m.one(s, &.{.h}), &.{ .c, .ra, .v }), vs);
}

/// syllable_tail = (H (c|IV) VS?)* (H | complex_syllable_tail)
fn syllableTail(m: Matcher, s: Ends) Ends {
    const a = m.star(s, stacked);
    return m.one(a, &.{.h}) | complexTail(m, a);
}

/// consonant_syllable = (k|CS)? (c|IV|GB|DOTTEDCIRCLE) VS? syllable_tail
fn consonantSyllable(m: Matcher, s: Ends) Ends {
    const lead = s | kinzi(m, s) | m.one(s, &.{.cs});
    const base = m.opt(m.one(lead, &.{ .c, .ra, .v, .placeholder, .dotted_circle }), vs);
    return syllableTail(m, base);
}

/// broken_cluster = k? VS? syllable_tail
fn brokenCluster(m: Matcher, s: Ends) Ends {
    return syllableTail(m, m.opt(m.opt(s, kinzi), vs));
}

/// The syllable starting at `at` in `cats` (each a character's
/// category): the longest the grammar matches, the earlier rule on a tie
/// (a consonant syllable, a joiner or post-base mark on its own, a
/// broken cluster; a consonant syllable never starts with the second's),
/// else one character on its own. A syllable is at most
/// `shaper.max_syllable` characters.
pub fn syllableAt(cats: []const Category, at: usize) Syllable {
    const m: Matcher = .{ .cats = cats[0..@min(cats.len, at + shaper.max_syllable)], .at = at };
    const consonant = indic.longest(consonantSyllable(m, 1));
    const lone: usize = switch (cats[at]) {
        .zwj, .zwnj, .sm_pst => 1,
        else => 0,
    };
    const broken = indic.longest(brokenCluster(m, 1));
    if (consonant > 0 and consonant >= broken) return .{ .end = at + consonant, .kind = .consonant };
    if (lone > 0 and lone >= broken) return .{ .end = at + 1, .kind = .non_myanmar };
    if (broken > 0) return .{ .end = at + broken, .kind = .broken };
    return .{ .end = at + 1, .kind = .non_myanmar };
}

/// Whether HarfBuzz's normalization composes Myanmar back (`compose`):
/// yes, in text that holds a mark; else U+1026 stays split where the
/// font has its parts.
pub const composes = true;

/// The letter `a` and the mark `b` make: ဥ + ီ is ဦ.
pub fn compose(a: u21, b: u21) ?u21 {
    return if (a == 0x1025 and b == 0x102E) 0x1026 else null;
}

/// Myanmar's one canonical decomposition: ဦ is ဥ + ီ.
pub fn split(cp: u21) ?[2]u21 {
    return if (cp == 0x1026) .{ 0x1025, 0x102E } else null;
}

/// The canonical combining class of a Myanmar mark (UnicodeData.txt):
/// the dot below's, the virama's and asat's, the Shan emphatic tone's;
/// 0 for the rest.
pub fn combiningClass(cp: u21) u8 {
    return switch (cp) {
        0x1037 => 7,
        0x1039, 0x103A => 9,
        0x108D => 220,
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

test "#824: Myanmar categories as HarfBuzz derives them" {
    try testing.expectEqual(Category.c, indic.propsOf(0x1000)[0]); // က
    try testing.expectEqual(Category.ra, indic.propsOf(0x101B)[0]); // ရ
    try testing.expectEqual(Category.ra, indic.propsOf(0x1004)[0]); // င
    try testing.expectEqual(Category.asat, indic.propsOf(0x103A)[0]); // ်
    try testing.expectEqual(Category.h, indic.propsOf(0x1039)[0]); // ္
    try testing.expectEqual(Category.mr, indic.propsOf(0x103C)[0]); // ြ
    try testing.expectEqual(Category.my, indic.propsOf(0x103B)[0]); // ျ
    try testing.expectEqual(Category.mw, indic.propsOf(0x103D)[0]); // ွ
    try testing.expectEqual(Category.mh, indic.propsOf(0x103E)[0]); // ှ
    try testing.expectEqual(Category.v_pre, indic.propsOf(0x1031)[0]); // ေ
    try testing.expectEqual(Category.v_pst, indic.propsOf(0x102C)[0]); // ာ
    try testing.expectEqual(Category.a, indic.propsOf(0x1036)[0]); // ံ
    try testing.expectEqual(Category.n, indic.propsOf(0x1037)[0]); // ့ (DB)
    try testing.expectEqual(Category.sm, indic.propsOf(0x1038)[0]); // း
    try testing.expectEqual(Category.placeholder, indic.propsOf(0x1040)[0]); // ၀ (GB)
    try testing.expectEqual(Category.vs, indic.propsOf(0xFE00)[0]);
}

test "#824: syllables: kinzi, medials, vowels, tones; joiners alone; broken clusters" {
    var buf: [16]Syllable = undefined;
    // မြန်မာ: မြန် | မာ
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 2, .kind = .consonant }, .{ .end = 4, .kind = .consonant }, .{ .end = 6, .kind = .consonant } }, kindsOf(&.{ 0x1019, 0x103C, 0x1014, 0x103A, 0x1019, 0x102C }, &buf));
    // Kinzi: င်္ဂ, one syllable.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 4, .kind = .consonant }}, kindsOf(&.{ 0x1004, 0x103A, 0x1039, 0x1002 }, &buf));
    // ကျွန်: medials Ya and Wa, then a stacked... no: ကျွ | န်
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 3, .kind = .consonant }, .{ .end = 5, .kind = .consonant } }, kindsOf(&.{ 0x1000, 0x103B, 0x103D, 0x1014, 0x103A }, &buf));
    // A vowel sign alone: broken; a ZWJ alone: non-Myanmar.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 1, .kind = .broken }}, kindsOf(&.{0x102C}, &buf));
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 1, .kind = .non_myanmar }}, kindsOf(&.{0x200D}, &buf));
    // A consonant with its joiner at the end: one syllable.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 2, .kind = .consonant }}, kindsOf(&.{ 0x1000, 0x200C }, &buf));
    // Latin: non-Myanmar.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 1, .kind = .non_myanmar }}, kindsOf(&.{'a'}, &buf));
}

fn syllablesOf(cats: []const Category, out: []Syllable) []Syllable {
    var at: usize = 0;
    var k: usize = 0;
    while (at < cats.len) : (k += 1) {
        out[k] = syllableAt(cats, at);
        at = out[k].end;
    }
    return out[0..k];
}

test "#824: the grammar's rarer paths: asat between medials, medials after a post-base vowel, SMPst tones, a VS after a stacked consonant, a CS lead, a kinzi without a base" {
    var buf: [8]Syllable = undefined;
    for ([_]struct { []const Category, []const Syllable }{
        // MY As MR: one medial group.
        .{ &.{ .c, .my, .asat, .mr }, &.{.{ .end = 4, .kind = .consonant }} },
        // VPst MH ML.
        .{ &.{ .c, .v_pst, .mh, .ml }, &.{.{ .end = 4, .kind = .consonant }} },
        // A post-base tone inside a syllable, and alone (non-Myanmar).
        .{ &.{ .c, .sm_pst }, &.{.{ .end = 2, .kind = .consonant }} },
        .{ &.{.sm_pst}, &.{.{ .end = 1, .kind = .non_myanmar }} },
        // H C VS: a stacked consonant with its selector.
        .{ &.{ .c, .h, .c, .vs }, &.{.{ .end = 4, .kind = .consonant }} },
        // CS before the base.
        .{ &.{ .cs, .c }, &.{.{ .end = 2, .kind = .consonant }} },
        // A kinzi with no base: one broken cluster, not Ra As and a lone H.
        .{ &.{ .ra, .asat, .h }, &.{.{ .end = 3, .kind = .broken }} },
    }) |c| try testing.expectEqualSlices(Syllable, c[1], syllablesOf(c[0], &buf));
}

test "#824: a syllable is cut at max_syllable characters" {
    var cats: [200]Category = undefined;
    cats[0] = .c;
    @memset(cats[1..], .v_abv);
    var at: usize = 0;
    while (at < cats.len) {
        const s = syllableAt(&cats, at);
        try testing.expect(s.end > at and s.end - at <= shaper.max_syllable);
        at = s.end;
    }
}

test "#824: U+1026 decomposes; the marks' classes" {
    try testing.expectEqual([2]u21{ 0x1025, 0x102E }, split(0x1026).?);
    try testing.expectEqual(@as(?[2]u21, null), split(0x1025));
    try testing.expectEqual(@as(u8, 7), combiningClass(0x1037));
    try testing.expectEqual(@as(u8, 9), combiningClass(0x103A));
    try testing.expectEqual(@as(u8, 9), combiningClass(0x1039));
    try testing.expectEqual(@as(u8, 220), combiningClass(0x108D));
    try testing.expectEqual(@as(u8, 0), combiningClass(0x102C));
}

test "#824: Myanmar shaped as HarfBuzz shapes it: words and random strings, Noto Sans Myanmar" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/myanmar", .{});
    defer dir.close(io);
    const expected = try dir.readFileAlloc(io, "expected.txt", gpa, .limited(1 << 20));
    defer gpa.free(expected);
    const corpus = try dir.readFileAlloc(io, "corpus.txt", gpa, .limited(1 << 20));
    defer gpa.free(corpus);
    const data = try dir.readFileAlloc(io, "NotoSansMyanmar-Regular.ttf", gpa, .limited(1 << 20));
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

test "#824: Myanmar shaping of hostile text: random signs, viramas, joiners and long clusters, any font" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/myanmar", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansMyanmar-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const mymr = try Font.parse(data);
    // A font with no Myanmar glyphs.
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var prng = std.Random.DefaultPrng.init(824);
    const r = prng.random();
    const extra = [_]u21{ 0x200C, 0x200D, 0x25CC, 0x1039, 0x103A, 0x101B, 0x1031, 0x103C, 0xFE00, 0x1026, 0x0020 };
    var buf: [4 * 600]u8 = undefined;
    for (0..300) |round| {
        var len: usize = 0;
        const n = if (round % 10 == 0) 600 else r.intRangeAtMost(usize, 1, 40);
        for (0..n) |k| {
            const cp: u21 = if (round % 10 == 0) extra[(k / 50 + round / 10) % extra.len] else if (r.boolean()) r.intRangeAtMost(u21, 0x1000, 0x109F) else extra[r.uintLessThan(usize, extra.len)];
            len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
        }
        for ([_]*const Font{ &mymr, &sans }) |f| {
            const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
            const out = try run.shape(gpa, &faces, buf[0..len], 16, null);
            defer gpa.free(out.glyphs);
            for (out.glyphs) |g| try testing.expect(g.byte < len);
        }
    }
}

test "#824: Myanmar shaping frees what it took when memory runs out" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/myanmar", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansMyanmar-Regular.ttf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const f = try Font.parse(data);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn shape(gpa: std.mem.Allocator, font: *const Font) !void {
            const faces = [_]@import("measure.zig").Face{.{ .font = font, .id = 0 }};
            // A kinzi, a medial Ra and a pre-base vowel, a broken cluster
            // (a dotted circle), U+1026.
            const out = try run.shape(gpa, &faces, "မင်္ဂလာ ကြေ ု ဦး", 16, null);
            gpa.free(out.glyphs);
        }
    }.shape, .{&f});
}

test "#824: Myanmar preparation and shaping take linear time on hostile text" {
    // Broken clusters, a long run of signs, stacked consonants and
    // pre-base vowels, by the thousand: four times the text takes about
    // four times as long (quadratic work would take sixteen).
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/myanmar", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansMyanmar-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const f = try Font.parse(data);
    const faces = [_]@import("measure.zig").Face{.{ .font = &f, .id = 0 }};
    const units = [_][]const u8{ "ု", "\u{1036}", "က္က", "ကြေ" };
    for (units, 0..) |unit, pattern| {
        var linear = false;
        for (0..3) |_| {
            var times: [2]i96 = undefined;
            for ([_]usize{ 5_000, 20_000 }, &times) |n, *t| {
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(gpa);
                if (pattern == 1) try text.appendSlice(gpa, "က");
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
