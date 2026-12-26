// SPDX-License-Identifier: MIT

//! `zui.text.indic` (#404): what the Indic shaper (font/indic.zig) needs
//! from the text: each character's shaping category and position
//! (`propsOf`, from Indic_Syllabic_Category and Indic_Positional_Category
//! as HarfBuzz derives them, `indic_tables.zig`), its syllables
//! (`syllables`: HarfBuzz's Indic syllable grammar, longest match first),
//! the two- and three-part vowel signs split into their parts
//! (`decompose`: Bengali's ো is ে + া, its left part drawn before the
//! consonant), and which scripts it shapes (`configOf`).
//!
//! Spec: https://www.unicode.org/reports/tr44/#Indic_Syllabic_Category,
//! https://learn.microsoft.com/typography/script-development/devanagari;
//! grammar: HarfBuzz's hb-ot-shaper-indic-machine.rl.

const std = @import("std");
const tables = @import("indic_tables.zig");
const shaper = @import("../font/indic.zig");
const Script = @import("script.zig").Script;

pub const Category = shaper.Category;
pub const Position = shaper.Position;
pub const Kind = shaper.Kind;
pub const Config = shaper.Config;

/// A run of code points of one category and position (the tables').
pub const Range = struct { lo: u21, hi: u21, category: Category, position: Position };

/// A code point's shaping category and position; `x`, `end` for one
/// outside the Indic blocks.
pub fn propsOf(cp: u21) struct { Category, Position } {
    var lo: usize = 0;
    var hi: usize = tables.ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = tables.ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else return .{ r.category, r.position };
    }
    return .{ .x, .end };
}

/// The shaper's settings for `s`, or null when the Indic shaper doesn't
/// shape it.
pub fn configOf(s: Script) ?Config {
    return Config.of(switch (s) {
        .deva => .devanagari,
        .beng => .bengali,
        .guru => .gurmukhi,
        .gujr => .gujarati,
        .orya => .oriya,
        .taml => .tamil,
        .telu => .telugu,
        .knda => .kannada,
        .mlym => .malayalam,
        else => return null,
    });
}

/// A vowel sign drawn in parts: the code points it is written as, its
/// left part first (Unicode's canonical decompositions in these
/// blocks, the first part a mark, so never composed back).
pub fn decompose(cp: u21) ?[]const u21 {
    return switch (cp) {
        0x09CB => &.{ 0x09C7, 0x09BE },
        0x09CC => &.{ 0x09C7, 0x09D7 },
        0x0B48 => &.{ 0x0B47, 0x0B56 },
        0x0B4B => &.{ 0x0B47, 0x0B3E },
        0x0B4C => &.{ 0x0B47, 0x0B57 },
        0x0BCA => &.{ 0x0BC6, 0x0BBE },
        0x0BCB => &.{ 0x0BC7, 0x0BBE },
        0x0BCC => &.{ 0x0BC6, 0x0BD7 },
        0x0C48 => &.{ 0x0C46, 0x0C56 },
        0x0CC0 => &.{ 0x0CBF, 0x0CD5 },
        0x0CC7 => &.{ 0x0CC6, 0x0CD5 },
        0x0CC8 => &.{ 0x0CC6, 0x0CD6 },
        0x0CCA => &.{ 0x0CC6, 0x0CC2 },
        0x0CCB => &.{ 0x0CC6, 0x0CC2, 0x0CD5 },
        0x0D4A => &.{ 0x0D46, 0x0D3E },
        0x0D4B => &.{ 0x0D47, 0x0D3E },
        0x0D4C => &.{ 0x0D46, 0x0D57 },
        // Nukta letters Unicode excludes from composition: always
        // written as consonant and nukta.
        0x0958...0x095F => &nukta_deva[cp - 0x0958],
        0x09DC => &.{ 0x09A1, 0x09BC },
        0x09DD => &.{ 0x09A2, 0x09BC },
        0x0A33 => &.{ 0x0A32, 0x0A3C },
        0x0A36 => &.{ 0x0A38, 0x0A3C },
        0x0A59 => &.{ 0x0A16, 0x0A3C },
        0x0A5A => &.{ 0x0A17, 0x0A3C },
        0x0A5B => &.{ 0x0A1C, 0x0A3C },
        0x0A5E => &.{ 0x0A2B, 0x0A3C },
        0x0B5C => &.{ 0x0B21, 0x0B3C },
        0x0B5D => &.{ 0x0B22, 0x0B3C },
        else => null,
    };
}

/// Letters written as a letter and a mark that HarfBuzz composes back
/// (Unicode's compositions whose first part isn't a mark, and Bengali's
/// য় despite its exclusion): used when the font has the letter, else
/// left in parts (`decomposed`).
pub fn compose(a: u21, b: u21) ?u21 {
    for (compositions) |c| if (c[1] == a and c[2] == b) return c[0];
    return null;
}

/// `compose`'s letter in its parts, else null.
pub fn decomposed(cp: u21) ?[2]u21 {
    for (compositions) |c| if (c[0] == cp) return .{ c[1], c[2] };
    return null;
}

const compositions = [_][3]u21{
    .{ 0x0929, 0x0928, 0x093C },
    .{ 0x0931, 0x0930, 0x093C },
    .{ 0x0934, 0x0933, 0x093C },
    .{ 0x09DF, 0x09AF, 0x09BC },
    .{ 0x0B94, 0x0B92, 0x0BD7 },
};

const nukta_deva = [8][2]u21{
    .{ 0x0915, 0x093C }, .{ 0x0916, 0x093C }, .{ 0x0917, 0x093C }, .{ 0x091C, 0x093C },
    .{ 0x0921, 0x093C }, .{ 0x0922, 0x093C }, .{ 0x092B, 0x093C }, .{ 0x092F, 0x093C },
};

/// A vowel sign that, after `first`, would draw as another vowel
/// (Devanagari अ + ा reads as आ): HarfBuzz puts a dotted circle between
/// them (its vowel constraints, from Microsoft's USE spec), as `second`
/// then belongs to no consonant.
pub fn vowelConstraint(s: Script, first: u21, second: u21) bool {
    const pairs: []const struct { u21, []const u21 } = switch (s) {
        .deva => &.{
            .{ 0x0905, &.{ 0x093A, 0x093B, 0x093E, 0x0945, 0x0946, 0x0949, 0x094A, 0x094B, 0x094C, 0x094F, 0x0956, 0x0957 } },
            .{ 0x0906, &.{ 0x093A, 0x0945, 0x0946, 0x0947, 0x0948 } },
            .{ 0x0909, &.{0x0941} },
            .{ 0x090F, &.{ 0x0945, 0x0946, 0x0947 } },
        },
        .beng => &.{ .{ 0x0985, &.{0x09BE} }, .{ 0x098B, &.{0x09C3} }, .{ 0x098C, &.{0x09E2} } },
        .guru => &.{
            .{ 0x0A05, &.{ 0x0A3E, 0x0A48, 0x0A4C } },
            .{ 0x0A72, &.{ 0x0A3F, 0x0A40, 0x0A47 } },
            .{ 0x0A73, &.{ 0x0A41, 0x0A42, 0x0A4B } },
        },
        .gujr => &.{
            .{ 0x0A85, &.{ 0x0ABE, 0x0AC5, 0x0AC7, 0x0AC8, 0x0AC9, 0x0ACB, 0x0ACC } },
            .{ 0x0AC5, &.{0x0ABE} },
        },
        .orya => &.{ .{ 0x0B05, &.{0x0B3E} }, .{ 0x0B0F, &.{0x0B57} }, .{ 0x0B13, &.{0x0B57} } },
        .taml => &.{.{ 0x0B85, &.{0x0BC2} }},
        .telu => &.{
            .{ 0x0C12, &.{ 0x0C4C, 0x0C55 } },
            .{ 0x0C3F, &.{0x0C55} },
            .{ 0x0C46, &.{0x0C55} },
            .{ 0x0C4A, &.{0x0C55} },
        },
        .knda => &.{ .{ 0x0C89, &.{0x0CBE} }, .{ 0x0C8B, &.{0x0CBE} }, .{ 0x0C92, &.{0x0CCC} } },
        .mlym => &.{
            .{ 0x0D07, &.{0x0D57} },
            .{ 0x0D09, &.{0x0D57} },
            .{ 0x0D0E, &.{0x0D46} },
            .{ 0x0D12, &.{ 0x0D3E, 0x0D57 } },
        },
        else => &.{},
    };
    for (pairs) |pair| if (pair[0] == first) return std.mem.indexOfScalar(u21, pair[1], second) != null;
    return false;
}

/// The canonical combining class of a mark in the scripts the shaper
/// shapes (UnicodeData.txt; nukta 7 before virama 9): marks next to each
/// other are put in this order first, as Unicode's canonical ordering
/// and HarfBuzz do. 0 for the rest.
/// ponytail: Unicode 16's values for these blocks, by hand; a table
/// from the UCD if more scripts come.
pub fn combiningClass(cp: u21) u8 {
    return switch (cp) {
        0x093C, 0x09BC, 0x0A3C, 0x0ABC, 0x0B3C, 0x0C3C, 0x0CBC => 7,
        0x094D, 0x09CD, 0x0A4D, 0x0ACD, 0x0B4D, 0x0BCD, 0x0C4D, 0x0CCD, 0x0D3B, 0x0D3C, 0x0D4D => 9,
        // HarfBuzz's modified classes for Telugu's length marks (84, 91).
        0x0C55 => 4,
        0x0C56 => 5,
        0x0952, 0x1CD5...0x1CD8, 0x1CDC...0x1CDF, 0x1CED => 220,
        0x0951, 0x0953, 0x0954, 0x09FE, 0x1CD0...0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1CF4, 0x1CF8, 0x1CF9, 0xA8E0...0xA8F1 => 230,
        0x1CD4, 0x1CE2...0x1CE8 => 1,
        else => 0,
    };
}

/// A set of lengths a pattern can have matched from a start: bit k, k
/// characters (text/khmer.zig's and text/myanmar.zig's grammars too).
pub const Ends = u64;

/// Matches the syllable grammar over `cats` from `at`: each step takes
/// the set of lengths matched so far (`Ends`; bit 0, nothing yet) and
/// gives the set after it. Lengths stop at 63.
pub const Matcher = struct {
    /// The text's categories.
    cats: []const Category,
    /// Where the syllable starts in `cats`.
    at: usize,

    /// One character of `want` after each length in `set`.
    pub fn one(m: Matcher, set: Ends, comptime want: []const Category) Ends {
        var out: Ends = 0;
        var s = set;
        while (s != 0) {
            const k = @ctz(s);
            s &= s - 1;
            if (k + 1 >= 64 or m.at + k >= m.cats.len) continue;
            inline for (want) |w| if (m.cats[m.at + k] == w) {
                out |= @as(Ends, 1) << @intCast(k + 1);
            };
        }
        return out;
    }
    /// `f` or nothing after each length in `set`.
    pub fn opt(m: Matcher, set: Ends, comptime f: fn (Matcher, Ends) Ends) Ends {
        return set | f(m, set);
    }
    /// `f` any number of times after each length in `set`: until no new
    /// length comes, so at most 64 steps.
    pub fn star(m: Matcher, set: Ends, comptime f: fn (Matcher, Ends) Ends) Ends {
        var all = set;
        var new = set;
        while (new != 0) {
            const got = f(m, new);
            new = got & ~all;
            all |= got;
        }
        return all;
    }

    // The grammar, as hb-ot-shaper-indic-machine.rl writes it.
    fn c(m: Matcher, s: Ends) Ends {
        return m.one(s, &.{ .c, .ra });
    }
    fn zwnjRs(m: Matcher, s: Ends) Ends {
        return m.one(m.opt(s, struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                return mm.one(ss, &.{.zwnj});
            }
        }.f), &.{.rs});
    }
    fn nn(m: Matcher, s: Ends) Ends {
        const one_n = m.one(s, &.{.n});
        return one_n | m.one(one_n, &.{.n});
    }
    /// n = ((ZWNJ? RS)? (N N?)?)
    fn n(m: Matcher, s: Ends) Ends {
        return m.opt(m.opt(s, zwnjRs), nn);
    }
    fn z(m: Matcher, s: Ends) Ends {
        return m.one(s, &.{ .zwj, .zwnj });
    }
    /// reph = Ra H | Repha
    fn reph(m: Matcher, s: Ends) Ends {
        return m.one(m.one(s, &.{.ra}), &.{.h}) | m.one(s, &.{.repha});
    }
    fn sm(m: Matcher, s: Ends) Ends {
        return m.one(s, &.{ .sm, .sm_pst });
    }
    /// cn = c ZWJ? n?
    fn cn(m: Matcher, s: Ends) Ends {
        return m.n(m.opt(m.c(s), zwj));
    }
    fn zwj(m: Matcher, s: Ends) Ends {
        return m.one(s, &.{.zwj});
    }
    /// matra_group = z* (M | sm? MPst) N? H?
    fn matraGroup(m: Matcher, s: Ends) Ends {
        const zs = m.star(s, z);
        const mid = m.one(zs, &.{.m}) | m.one(m.opt(zs, sm), &.{.mpst});
        return m.opt(m.opt(mid, struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                return mm.one(ss, &.{.n});
            }
        }.f), struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                return mm.one(ss, &.{.h});
            }
        }.f);
    }
    /// syllable_tail = (z? sm sm? ZWNJ?)? (A | VD)*
    fn syllableTail(m: Matcher, s: Ends) Ends {
        const head = struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                const one_sm = mm.sm(mm.opt(ss, z));
                return mm.opt(mm.opt(one_sm, sm), struct {
                    fn g(m3: Matcher, s3: Ends) Ends {
                        return m3.one(s3, &.{.zwnj});
                    }
                }.g);
            }
        }.f;
        return m.star(m.opt(s, head), struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                return mm.one(ss, &.{ .a, .vd });
            }
        }.f);
    }
    /// halant_group = z? H (ZWJ N?)?
    fn halantGroup(m: Matcher, s: Ends) Ends {
        const h = m.one(m.opt(s, z), &.{.h});
        return m.opt(h, struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                const j = mm.zwj(ss);
                return j | mm.one(j, &.{.n});
            }
        }.f);
    }
    /// final_halant_group = halant_group | H ZWNJ
    fn finalHalantGroup(m: Matcher, s: Ends) Ends {
        return m.halantGroup(s) | m.one(m.one(s, &.{.h}), &.{.zwnj});
    }
    /// halant_or_matra_group = final_halant_group | matra_group*
    fn halantOrMatra(m: Matcher, s: Ends) Ends {
        return m.finalHalantGroup(s) | m.star(s, matraGroup);
    }
    fn halantCn(m: Matcher, s: Ends) Ends {
        return m.cn(m.halantGroup(s));
    }
    /// complex_syllable_tail = (halant_group cn)* CM? halant_or_matra_group syllable_tail
    fn complexTail(m: Matcher, s: Ends) Ends {
        const medial = m.opt(m.star(s, halantCn), struct {
            fn f(mm: Matcher, ss: Ends) Ends {
                return mm.one(ss, &.{.cm});
            }
        }.f);
        return m.syllableTail(m.halantOrMatra(medial));
    }
    fn rephaCs(m: Matcher, s: Ends) Ends {
        return m.one(s, &.{ .repha, .cs });
    }
    fn consonantSyllable(m: Matcher) Ends {
        return m.complexTail(m.cn(m.opt(1, rephaCs)));
    }
    fn vowelSyllable(m: Matcher) Ends {
        const v = m.opt(m.one(m.opt(1, reph), &.{.v}), n);
        return m.zwj(v) | m.complexTail(v);
    }
    fn standaloneCluster(m: Matcher) Ends {
        const head = m.one(m.opt(1, rephaCs), &.{.placeholder}) | m.one(m.opt(1, reph), &.{.dotted_circle});
        return m.complexTail(m.opt(head, n));
    }
    fn symbolCluster(m: Matcher) Ends {
        const sym = m.one(1, &.{.symbol});
        return m.syllableTail(sym | m.one(sym, &.{.n}));
    }
    fn brokenCluster(m: Matcher) Ends {
        return m.complexTail(m.opt(m.opt(1, reph), n));
    }
};

/// The longest length in `e`; 0 for none.
pub fn longest(e: Ends) usize {
    return if (e == 0) 0 else 63 - @clz(e);
}

/// One syllable: where it ends and what it is.
pub const Syllable = struct { end: usize, kind: Kind };

/// The syllable starting at `at` in `cats` (each a character's
/// category): the longest the grammar matches, the earlier kind on a
/// tie (consonant, vowel, standalone, symbol, broken), else one
/// character on its own. A syllable is at most `shaper.max_syllable`
/// characters.
pub fn syllableAt(cats: []const Category, at: usize) Syllable {
    const m: Matcher = .{ .cats = cats[0..@min(cats.len, at + shaper.max_syllable)], .at = at };
    var best: Syllable = .{ .end = at + 1, .kind = .non_indic };
    var len: usize = 1;
    const kinds = [_]struct { Kind, Ends }{
        .{ .consonant, m.consonantSyllable() },
        .{ .vowel, m.vowelSyllable() },
        .{ .standalone, m.standaloneCluster() },
        .{ .symbol, m.symbolCluster() },
    };
    for (kinds) |k| {
        const l = longest(k[1]);
        if (l > 0 and (l > len or (l == len and best.kind == .non_indic))) {
            len = l;
            best = .{ .end = at + l, .kind = k[0] };
        }
    }
    if (cats[at] == .sm_pst and len == 1 and best.kind == .non_indic) return best;
    const broken = longest(m.brokenCluster());
    if (broken > len or (broken == len and broken > 0 and best.kind == .non_indic)) {
        len = broken;
        best = .{ .end = at + broken, .kind = .broken };
    }
    return best;
}

const testing = std.testing;

test "categories and positions as HarfBuzz derives them" {
    try testing.expectEqual(.{ Category.c, Position.base_c }, propsOf(0x0915)); // क
    try testing.expectEqual(.{ Category.ra, Position.base_c }, propsOf(0x0930)); // र
    try testing.expectEqual(.{ Category.h, Position.below_c }, propsOf(0x094D)); // ्
    try testing.expectEqual(.{ Category.m, Position.pre_m }, propsOf(0x093F)); // ि
    try testing.expectEqual(.{ Category.m, Position.after_sub }, propsOf(0x0940)); // ी
    try testing.expectEqual(.{ Category.n, Position.end }, propsOf(0x093C)); // ़
    try testing.expectEqual(.{ Category.sm, Position.smvd }, propsOf(0x0902)); // ं
    try testing.expectEqual(.{ Category.v, Position.base_c }, propsOf(0x0905)); // अ
    try testing.expectEqual(.{ Category.zwj, Position.end }, propsOf(0x200D));
    try testing.expectEqual(.{ Category.dotted_circle, Position.base_c }, propsOf(0x25CC));
    try testing.expectEqual(.{ Category.m, Position.after_post }, propsOf(0x09BE)); // Bengali া
    try testing.expectEqual(.{ Category.repha, Position.end }, propsOf(0x0D4E)); // Malayalam dot reph
    try testing.expectEqual(.{ Category.x, Position.end }, propsOf('a'));
}

fn kindsOf(text: []const u21, out: []Syllable) []Syllable {
    var cats: [64]Category = undefined;
    for (text, 0..) |cp, i| cats[i] = propsOf(cp)[0];
    var at: usize = 0;
    var k: usize = 0;
    while (at < text.len) : (k += 1) {
        out[k] = syllableAt(cats[0..text.len], at);
        at = out[k].end;
    }
    return out[0..k];
}

test "syllables: consonant clusters, vowels, broken clusters, others" {
    var buf: [16]Syllable = undefined;
    // क्षत्रि: क ् ष | त ् र ि
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 3, .kind = .consonant }, .{ .end = 7, .kind = .consonant } }, kindsOf(&.{ 0x0915, 0x094D, 0x0937, 0x0924, 0x094D, 0x0930, 0x093F }, &buf));
    // र्क: a reph and its base, one syllable.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 3, .kind = .consonant }}, kindsOf(&.{ 0x0930, 0x094D, 0x0915 }, &buf));
    // आं: a vowel with its modifier.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 2, .kind = .vowel }}, kindsOf(&.{ 0x0906, 0x0902 }, &buf));
    // A matra alone is a broken cluster; a space is no Indic at all.
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 1, .kind = .non_indic }, .{ .end = 2, .kind = .broken } }, kindsOf(&.{ ' ', 0x093F }, &buf));
    // ◌ि: a dotted circle with its matra.
    try testing.expectEqualSlices(Syllable, &.{.{ .end = 2, .kind = .standalone }}, kindsOf(&.{ 0x25CC, 0x093F }, &buf));
    // Joiners alone go one by one.
    try testing.expectEqualSlices(Syllable, &.{ .{ .end = 1, .kind = .non_indic }, .{ .end = 2, .kind = .non_indic } }, kindsOf(&.{ 0x200D, 0x200D }, &buf));
}

test "syllables never pass the limit, whatever the text" {
    var cats: [200]Category = undefined;
    for (&cats, 0..) |*c, i| c.* = if (i % 2 == 0) .c else .h;
    var at: usize = 0;
    while (at < cats.len) {
        const s = syllableAt(&cats, at);
        try testing.expect(s.end > at and s.end - at <= shaper.max_syllable);
        at = s.end;
    }
}

// HarfBuzz's output for test/indic/corpus.txt (expected.txt: glyph,
// cluster, advance, x and y offset per glyph), compared with zui's run
// of the same text in the same Noto font. The fonts and data are read
// from the repo at test time, kept out of zui's package. Each record's
// script and text must be the corpus line's, and the files as long as
// each other and not empty: a cut or emptied file fails.
test "Indic text shaped as HarfBuzz shapes it: nine scripts, Noto fonts" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/indic", .{});
    defer dir.close(io);
    const expected = try dir.readFileAlloc(io, "expected.txt", gpa, .limited(1 << 20));
    defer gpa.free(expected);
    const corpus = try dir.readFileAlloc(io, "corpus.txt", gpa, .limited(1 << 20));
    defer gpa.free(corpus);
    var inputs = std.mem.splitScalar(u8, corpus, '\n');
    var records: usize = 0;
    const names = [_]struct { []const u8, []const u8 }{
        .{ "deva", "Devanagari" }, .{ "beng", "Bengali" }, .{ "guru", "Gurmukhi" },
        .{ "gujr", "Gujarati" },   .{ "orya", "Oriya" },   .{ "taml", "Tamil" },
        .{ "telu", "Telugu" },     .{ "knda", "Kannada" }, .{ "mlym", "Malayalam" },
    };
    var datas: [names.len]?[]u8 = @splat(null);
    defer for (datas) |d| if (d) |b| gpa.free(b);
    var fonts: [names.len]Font = undefined;
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const tag = fields.next().?;
        const text = fields.next().?;
        const want = fields.next().?;
        // The corpus line this record is for: same script, same text.
        const input = while (inputs.next()) |l| {
            if (l.len > 0) break l;
        } else return error.CorpusEndedEarly;
        var input_fields = std.mem.splitScalar(u8, input, '\t');
        try testing.expectEqualStrings(input_fields.next().?, tag);
        try testing.expectEqualStrings(input_fields.next() orelse "", text);
        records += 1;
        const k = for (names, 0..) |n, i| {
            if (std.mem.eql(u8, n[0], tag)) break i;
        } else unreachable;
        if (datas[k] == null) {
            var name_buf: [64]u8 = undefined;
            datas[k] = try dir.readFileAlloc(io, try std.fmt.bufPrint(&name_buf, "NotoSans{s}-Regular.ttf", .{names[k][1]}), gpa, .limited(1 << 20));
            fonts[k] = try Font.parse(datas[k].?);
        }
        const f = &fonts[k];
        const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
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

test "Indic shaping of hostile text: random marks, joiners and long clusters, any font" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/indic", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansDevanagari-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const deva = try Font.parse(data);
    // A font with no Indic glyphs at all: every glyph 0, no GSUB for them.
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var prng = std.Random.DefaultPrng.init(404);
    const r = prng.random();
    const extra = [_]u21{ 0x200C, 0x200D, 0x25CC, 0x094D, 0x0930, 0x0905, 0x093C, 0x0020 };
    var buf: [4 * 600]u8 = undefined;
    for (0..300) |round| {
        var len: usize = 0;
        const n = if (round % 10 == 0) 600 else r.intRangeAtMost(usize, 1, 40);
        for (0..n) |k| {
            // Long runs of one character now and then: viramas, joiners.
            const cp: u21 = if (round % 10 == 0) extra[(k / 50 + round / 10) % extra.len] else if (r.boolean()) r.intRangeAtMost(u21, 0x0900, 0x0D7F) else extra[r.uintLessThan(usize, extra.len)];
            len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
        }
        for ([_]*const Font{ &deva, &sans }) |f| {
            const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
            const out = try run.shape(gpa, &faces, buf[0..len], 16, null);
            defer gpa.free(out.glyphs);
            for (out.glyphs) |g| try testing.expect(g.byte < len);
        }
    }
}

test "Indic shaping frees what it took when memory runs out" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/indic", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansDevanagari-Regular.ttf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const f = try Font.parse(data);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn shape(gpa: std.mem.Allocator, font: *const Font) !void {
            const faces = [_]@import("measure.zig").Face{.{ .font = font, .id = 0 }};
            const out = try run.shape(gpa, &faces, "र्क्षि कार्यक्रम अ\u{200C}ा", 16, null);
            gpa.free(out.glyphs);
        }
    }.shape, .{&f});
}

test "Indic preparation and shaping take linear time on hostile text" {
    // Split vowel signs, one long run of marks and broken clusters, by
    // the thousand: four times the text takes about four times as long
    // (quadratic work would take sixteen; a long run of marks sorted
    // whole took ten; merges that change clusters rewrite each glyph a
    // bounded number of times), each step one pass.
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/indic", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansBengali-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const f = try Font.parse(data);
    for (0..4) |pattern| {
        // A busy machine (CI) can slow one measurement: measured again
        // up to three times; quadratic work fails every time.
        var linear = false;
        for (0..3) |_| {
            const small = try hostileShapeNs(gpa, io, &f, pattern, 5_000);
            const large = try hostileShapeNs(gpa, io, &f, pattern, 20_000);
            if (large < 6 * small) {
                linear = true;
                break;
            }
        }
        try testing.expect(linear);
    }
}

/// How long shaping `n` of a hostile pattern takes, in nanoseconds (the
/// fastest of three).
fn hostileShapeNs(gpa: std.mem.Allocator, io: std.Io, f: *const @import("../font/Font.zig"), pattern: usize, n: usize) !i96 {
    const run = @import("run.zig");
    const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    switch (pattern) {
        0 => for (0..n) |_| try text.appendSlice(gpa, "ক\u{9CB}"), // কো: split in two
        1 => {
            // One run of marks: virama, nukta, virama...
            try text.appendSlice(gpa, "ক");
            for (0..n) |k| try text.appendSlice(gpa, if (k % 2 == 0) "\u{9CD}" else "\u{9BC}");
        },
        2 => for (0..n) |_| try text.appendSlice(gpa, "\u{9BF}"), // broken clusters
        // Merges that change clusters: in ক্কি the left vowel sign moves
        // before the first ক, joining both letters' clusters, and the
        // nuktas after it (marks, in the second's cluster) join them too.
        else => for (0..n / 64) |_| {
            try text.appendSlice(gpa, "ক\u{9CD}ক\u{9BF}");
            for (0..60) |_| try text.appendSlice(gpa, "\u{9BC}");
        },
    }
    var best: i96 = std.math.maxInt(i96);
    for (0..3) |_| {
        const start = std.Io.Clock.awake.now(io);
        const out = try run.shape(gpa, &faces, text.items, 16, null);
        gpa.free(out.glyphs);
        best = @min(best, start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    }
    return best;
}

test "Indic: a broken cluster of the longest syllable still reorders around its dotted circle" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/indic", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansDevanagari-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const f = try Font.parse(data);
    const faces = [_]@import("measure.zig").Face{.{ .font = &f, .id = 0 }};
    // Vowel signs with no base: a circle goes in; U+093F (a pre-base
    // matra) sorts before it, with 61 U+093E before it or 62.
    var first: [2]u16 = undefined;
    for ([_]usize{ 61, 62 }, 0..) |n, k| {
        var buf: [3 * 64]u8 = undefined;
        var len: usize = 0;
        for (0..n) |_| len += std.unicode.utf8Encode(0x093E, buf[len..]) catch unreachable;
        len += std.unicode.utf8Encode(0x093F, buf[len..]) catch unreachable;
        const r = try run.shape(gpa, &faces, buf[0..len], 16, null);
        defer gpa.free(r.glyphs);
        first[k] = r.glyphs[0].glyph;
    }
    try testing.expect(first[0] != f.glyphIndex(0x25CC));
    try testing.expectEqual(first[0], first[1]);
}
