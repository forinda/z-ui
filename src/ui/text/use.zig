// SPDX-License-Identifier: MIT

//! `zui.text.use` (#779): what the Universal Shaping Engine
//! (font/use.zig) needs from the text, as HarfBuzz's USE shaper takes
//! it: each character's USE category (`categoryOf`, derived from the
//! Unicode Character Database as HarfBuzz derives it, `use_tables.zig`),
//! its syllables (`syllableAt`: HarfBuzz's USE cluster grammar, longest
//! match first), the normalization HarfBuzz does first (`decomposition`,
//! `composition`, `classOf`: combining classes as HarfBuzz sorts by them)
//! and the vowel sequences the USE spec forbids (`invalidAt`), and which
//! scripts it shapes (`shapes`).
//!
//! Spec: https://learn.microsoft.com/typography/script-development/use;
//! grammar: HarfBuzz's hb-ot-shaper-use-machine.rl.

const std = @import("std");
const tables = @import("use_tables.zig");
const shaper = @import("../font/use.zig");
const Script = @import("script.zig").Script;

pub const Category = shaper.Category;
pub const Kind = shaper.Kind;

/// A run of code points of one category (the tables').
pub const Range = struct { lo: u21, hi: u21, category: Category };
/// A run of code points of one combining class.
pub const Class = struct { lo: u21, hi: u21, class: u8 };
/// A canonical decomposition, one step: `cp` is `a` then `b` (0: none).
pub const Decomposition = struct { cp: u21, a: u21, b: u21, composes: bool };

/// A code point's USE category; `o` for one in none.
pub fn categoryOf(cp: u21) Category {
    const i = find(Range, &tables.categories, cp) orelse return .o;
    return tables.categories[i].category;
}

/// A code point's canonical combining class as HarfBuzz sorts marks by
/// it (Telugu's length marks, Tibetan's vowel signs, sakot and padma
/// moved); 0 for most.
pub fn classOf(cp: u21) u8 {
    const i = find(Class, &tables.classes, cp) orelse return 0;
    return tables.classes[i].class;
}

fn find(comptime T: type, rs: []const T, cp: u21) ?usize {
    var lo: usize = 0;
    var hi: usize = rs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < rs[mid].lo) {
            hi = mid;
        } else if (cp > rs[mid].hi) {
            lo = mid + 1;
        } else return mid;
    }
    return null;
}

/// `cp`'s canonical decomposition, one step, in the scripts USE shapes:
/// `a` then `b` (0 for a singleton); null for none.
pub fn decomposition(cp: u21) ?[2]u21 {
    var lo: usize = 0;
    var hi: usize = tables.decompositions.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const d = tables.decompositions[mid];
        if (cp < d.cp) {
            hi = mid;
        } else if (cp > d.cp) {
            lo = mid + 1;
        } else return .{ d.a, d.b };
    }
    return null;
}

/// The letter Unicode composes `a` and `b` into, in the scripts USE
/// shapes; null when they don't compose.
pub fn composition(a: u21, b: u21) ?u21 {
    for (tables.decompositions) |d| if (d.composes and d.a == a and d.b == b) return d.cp;
    return null;
}

/// Whether the code points of `cps` from `at` (passing over those `skip`
/// says) begin a sequence the USE spec forbids: the index of its last,
/// which a dotted circle goes before; null for none.
pub fn invalidAt(cps: []const u21, at: usize, skip: *const fn (u21) bool) ?usize {
    const first = cps[at];
    var lo: usize = 0;
    var hi: usize = tables.invalid.len;
    // The first entry starting with `first`.
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tables.invalid[mid][0] < first) lo = mid + 1 else hi = mid;
    }
    var k = lo;
    while (k < tables.invalid.len and tables.invalid[k][0] == first) : (k += 1) {
        const entry = tables.invalid[k];
        var i = at;
        const n: usize = if (entry[2] == 0) 2 else 3;
        const matched = for (entry[1..n]) |want| {
            i += 1;
            while (i < cps.len and skip(cps[i])) i += 1;
            if (i >= cps.len or cps[i] != want) break false;
        } else true;
        if (matched) return i;
    }
    return null;
}

/// Whether the Universal Shaping Engine shapes `s` (HarfBuzz's
/// hb-ot-shaper.hh). The USE scripts that join (Mongolian, N'Ko,
/// Phags-pa, Mandaic, Manichaean, Psalter Pahlavi, Adlam, Hanifi
/// Rohingya, Sogdian, Old Uyghur, Chorasmian) are left out: run.zig
/// shapes them with their joining forms.
pub fn shapes(s: Script) bool {
    return switch (s) {
        .tibt, .sinh, .buhd, .hano, .tglg, .tagb, .limb, .tale, .bugi, .khar, .sylo, .tfng, .bali, .cham, .kali, .lepc, .rjng, .saur, .sund, .egyp, .java, .kthi, .mtei, .lana, .tavt, .batk, .brah, .cakm, .plrd, .shrd, .takr, .dupl, .gran, .khoj, .sind, .mahj, .modi, .hmng, .sidd, .tirh, .ahom, .mult, .bhks, .marc, .newa, .gonm, .soyo, .zanb, .dogr, .gong, .maka, .medf, .sogo, .elym, .nand, .hmnp, .wcho, .diak, .kits, .yezi, .cpmn, .tnsa, .toto, .vith, .kawi, .nagm, .gara, .gukh, .krai, .onao, .sunu, .todr, .tutg, .berf, .sidt, .tayo, .tols => true,
        else => false,
    };
}

/// A set of lengths a pattern can have matched from a start: bit k, k
/// characters.
const Ends = u64;

/// Characters a syllable may hold; longer ones are cut.
pub const max_syllable = shaper.max_syllable;

const Matcher = struct {
    cats: []const Category,
    at: usize,

    fn one(m: Matcher, set: Ends, comptime want: []const Category) Ends {
        var out: Ends = 0;
        var s = set;
        while (s != 0) {
            const k = @ctz(s);
            s &= s - 1;
            if (k + 1 >= 64 or m.at + k >= m.cats.len) continue;
            const c = m.cats[m.at + k];
            inline for (want) |w| if (c == w) {
                out |= @as(Ends, 1) << @intCast(k + 1);
            };
        }
        return out;
    }
};

/// A pattern: the ends it reaches from a set of starts.
const Rule = *const fn (Matcher, Ends) Ends;

fn cat(comptime want: []const Category) Rule {
    return &struct {
        fn f(m: Matcher, s: Ends) Ends {
            return m.one(s, want);
        }
    }.f;
}

fn seq(comptime rs: []const Rule) Rule {
    return &struct {
        fn f(m: Matcher, s: Ends) Ends {
            var x = s;
            inline for (rs) |r| x = r(m, x);
            return x;
        }
    }.f;
}

fn alt(comptime rs: []const Rule) Rule {
    return &struct {
        fn f(m: Matcher, s: Ends) Ends {
            var x: Ends = 0;
            inline for (rs) |r| x |= r(m, s);
            return x;
        }
    }.f;
}

fn opt(comptime r: Rule) Rule {
    return &struct {
        fn f(m: Matcher, s: Ends) Ends {
            return s | r(m, s);
        }
    }.f;
}

fn star(comptime r: Rule) Rule {
    return &struct {
        fn f(m: Matcher, s: Ends) Ends {
            var all = s;
            var new = s;
            while (new != 0) {
                const got = r(m, new);
                new = got & ~all;
                all |= got;
            }
            return all;
        }
    }.f;
}

fn plus(comptime r: Rule) Rule {
    return seq(&.{ r, star(r) });
}

// The grammar, as hb-ot-shaper-use-machine.rl writes it.
const grammar = struct {
    const h = cat(&.{ .h, .hvm, .is, .sk });
    const consonant_modifiers = seq(&.{
        star(cat(&.{.cm_abv})),
        star(cat(&.{.cm_blw})),
        star(seq(&.{ alt(&.{ seq(&.{ h, cat(&.{.b}) }), cat(&.{.sub}) }), star(cat(&.{.cm_abv})), star(cat(&.{.cm_blw})) })),
    });
    const medial_consonants = seq(&.{ opt(cat(&.{.m_pre})), opt(cat(&.{.m_abv})), opt(cat(&.{.m_blw})), opt(cat(&.{.m_pst})) });
    const dependent_vowels = alt(&.{
        seq(&.{ star(cat(&.{.v_pre})), star(cat(&.{.v_abv})), star(cat(&.{.v_blw})), star(cat(&.{.v_pst})) }),
        cat(&.{.h}),
    });
    const vowel_modifiers = seq(&.{ opt(cat(&.{.hvm})), star(cat(&.{.vm_pre})), star(cat(&.{.vm_abv})), star(cat(&.{.vm_blw})), star(cat(&.{.vm_pst})) });
    const final_consonants = seq(&.{ star(cat(&.{.f_abv})), star(cat(&.{.f_blw})), star(cat(&.{.f_pst})) });
    const final_modifiers = alt(&.{
        seq(&.{ star(cat(&.{.fm_abv})), star(cat(&.{.fm_blw})) }),
        opt(cat(&.{.fm_pst})),
    });
    const start = seq(&.{ opt(cat(&.{ .r, .cs })), cat(&.{ .b, .gb }) });
    const middle = seq(&.{
        consonant_modifiers,
        medial_consonants,
        dependent_vowels,
        vowel_modifiers,
        star(seq(&.{ cat(&.{.sk}), cat(&.{.b}) })),
    });
    const tail_complex = seq(&.{ middle, final_consonants, final_modifiers });
    const hn_n = seq(&.{ cat(&.{.hn}), cat(&.{.n}) });
    const number_joiner_tail = seq(&.{ star(hn_n), cat(&.{.hn}) });
    const numeral_tail = plus(hn_n);
    const symbol_tail = alt(&.{
        seq(&.{ plus(cat(&.{.sm_abv})), star(cat(&.{.sm_blw})) }),
        plus(cat(&.{.sm_blw})),
    });
    const virama_tail = seq(&.{ consonant_modifiers, cat(&.{ .is, .rk }) });
    const sakot_tail = seq(&.{ middle, cat(&.{.sk}) });
    const tail = alt(&.{ tail_complex, sakot_tail, symbol_tail, virama_tail });
    const zwnj = opt(cat(&.{.zwnj}));

    const virama_terminated = seq(&.{ start, virama_tail, zwnj });
    const sakot_terminated = seq(&.{ start, sakot_tail, zwnj });
    const standard = seq(&.{ start, tail_complex, zwnj });
    const number_joiner_terminated = seq(&.{ cat(&.{.n}), number_joiner_tail, zwnj });
    const numeral = seq(&.{ cat(&.{.n}), opt(numeral_tail), zwnj });
    const symbol = seq(&.{ cat(&.{ .o, .gb, .sb }), opt(tail), zwnj });
    const glyph = seq(&.{ cat(&.{.g}), opt(cat(&.{.hr})), opt(cat(&.{.hm})), star(cat(&.{.se})) });
    const hieroglyph = seq(&.{
        star(cat(&.{.sb})),
        glyph,
        star(seq(&.{ cat(&.{.j}), star(cat(&.{.sb})), opt(glyph) })),
        zwnj,
    });
    const fm_pst = cat(&.{.fm_pst});
    const broken = seq(&.{ opt(cat(&.{.r})), alt(&.{ tail, number_joiner_tail, numeral_tail }), zwnj });
};

pub const Syllable = struct { end: usize, kind: Kind };

/// The syllable starting at `at` in `cats` (the categories of the
/// characters the grammar sees: no CGJ, no ZWNJ before a mark): the
/// longest the grammar's rules match, the earlier rule on a tie, else one
/// character alone. At most `max_syllable` characters.
pub fn syllableAt(cats: []const Category, at: usize) Syllable {
    const m: Matcher = .{ .cats = cats[0..@min(cats.len, at + max_syllable)], .at = at };
    const rules = [_]struct { Kind, Rule }{
        .{ .virama_terminated, grammar.virama_terminated },
        .{ .sakot_terminated, grammar.sakot_terminated },
        .{ .standard, grammar.standard },
        .{ .number_joiner_terminated, grammar.number_joiner_terminated },
        .{ .numeral, grammar.numeral },
        .{ .symbol, grammar.symbol },
        .{ .hieroglyph, grammar.hieroglyph },
        .{ .non_cluster, grammar.fm_pst },
        .{ .broken, grammar.broken },
    };
    var best: Syllable = .{ .end = at + 1, .kind = .non_cluster };
    var len: usize = 0;
    inline for (rules) |r| {
        const ends = r[1](m, 1) & ~@as(Ends, 1);
        if (ends != 0) {
            const l: usize = 63 - @clz(ends);
            if (l > len) {
                len = l;
                best = .{ .end = at + l, .kind = r[0] };
            }
        }
    }
    return best;
}

const testing = std.testing;

fn kindsOf(text: []const u21, out: []Syllable) []Syllable {
    var cats: [64]Category = undefined;
    for (text, 0..) |cp, i| cats[i] = categoryOf(cp);
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (n += 1) {
        out[n] = syllableAt(cats[0..text.len], at);
        at = out[n].end;
    }
    return out[0..n];
}

test "USE categories: Sinhala, Tibetan, Balinese, joiners, the default" {
    try testing.expectEqual(Category.b, categoryOf(0x0D9A)); // ka
    try testing.expectEqual(Category.hvm, categoryOf(0x0DCA));
    try testing.expectEqual(Category.v_pre, categoryOf(0x0DD9)); // kombuva
    try testing.expectEqual(Category.v_pst, categoryOf(0x0DCF)); // aela-pilla
    try testing.expectEqual(Category.sub, categoryOf(0x0F90)); // subjoined ka
    try testing.expectEqual(Category.v_blw, categoryOf(0x0F72)); // made below by ms-use
    try testing.expectEqual(Category.f_abv, categoryOf(0x1B03)); // Balinese surang: a final
    try testing.expectEqual(Category.r, categoryOf(0x11F02)); // Kawi repha
    try testing.expectEqual(Category.cgj, categoryOf(0x200D));
    try testing.expectEqual(Category.zwnj, categoryOf(0x200C));
    try testing.expectEqual(Category.b, categoryOf(0x25CC)); // the dotted circle: a base, as HarfBuzz's table
    try testing.expectEqual(Category.o, categoryOf('a'));
    try testing.expectEqual(Category.wj, categoryOf(0x2060)); // word joiner: default ignorable
    try testing.expectEqual(Category.sk, categoryOf(0x1A60));
}

test "USE syllables: standard, broken, virama- and sakot-terminated, numerals, hieroglyphs, non-clusters" {
    var buf: [16]Syllable = undefined;
    // කෂෙ with al-lakuna between: ka, HVM, ssa, e: one standard cluster
    // (HVM and a base are a consonant modifier).
    var s = kindsOf(&.{ 0x0D9A, 0x0DCA, 0x0DC2, 0x0DD9 }, &buf);
    try testing.expectEqual(@as(usize, 1), s.len);
    try testing.expectEqual(Kind.standard, s[0].kind);
    // ෙ first, with no base: broken.
    s = kindsOf(&.{ 0x0DD9, 0x0D9A }, &buf);
    try testing.expectEqual(Kind.broken, s[0].kind);
    try testing.expectEqual(Kind.standard, s[1].kind);
    // Balinese ka + adeg-adeg (H): standard; Sundanese ka + pamaaeh (IS)
    // and Batak ka + pangolat (RK): virama-terminated.
    s = kindsOf(&.{ 0x1B13, 0x1B44 }, &buf);
    try testing.expectEqual(Kind.standard, s[0].kind);
    s = kindsOf(&.{ 0x1B8A, 0x1BAB }, &buf);
    try testing.expectEqual(Kind.virama_terminated, s[0].kind);
    s = kindsOf(&.{ 0x1BC2, 0x1BF2 }, &buf);
    try testing.expectEqual(Kind.virama_terminated, s[0].kind);
    // Tai Tham: ka + sakot.
    s = kindsOf(&.{ 0x1A20, 0x1A60 }, &buf);
    try testing.expectEqual(Kind.sakot_terminated, s[0].kind);
    // Brahmi numbers: N HN N.
    s = kindsOf(&.{ 0x11052, 0x1107F, 0x11053 }, &buf);
    try testing.expectEqual(@as(usize, 1), s.len);
    try testing.expectEqual(Kind.numeral, s[0].kind);
    s = kindsOf(&.{ 0x11052, 0x1107F }, &buf);
    try testing.expectEqual(Kind.number_joiner_terminated, s[0].kind);
    // Egyptian hieroglyphs: G J G.
    s = kindsOf(&.{ 0x13000, 0x13430, 0x13001 }, &buf);
    try testing.expectEqual(@as(usize, 1), s.len);
    try testing.expectEqual(Kind.hieroglyph, s[0].kind);
    // Latin: one non-cluster each... 'a' is O: a symbol cluster.
    s = kindsOf(&.{ 'a', 'b' }, &buf);
    try testing.expectEqual(Kind.symbol, s[0].kind);
    try testing.expectEqual(@as(usize, 2), s.len);
}

test "USE syllables are cut at max_syllable, and long hostile runs are linear" {
    var cats: [1000]Category = undefined;
    cats[0] = .b;
    @memset(cats[1..], .v_abv);
    const s = syllableAt(&cats, 0);
    try testing.expectEqual(@as(usize, max_syllable), s.end);
    // Every category at every place: a syllable of at least one.
    var prng: std.Random.DefaultPrng = .init(779);
    const r = prng.random();
    const all = std.enums.values(Category);
    for (&cats) |*c| c.* = all[r.uintLessThan(usize, all.len)];
    var at: usize = 0;
    while (at < cats.len) {
        const next = syllableAt(&cats, at);
        try testing.expect(next.end > at and next.end <= at + max_syllable);
        at = next.end;
    }
}

test "USE normalization data: Sinhala's split vowels, compositions, classes, forbidden sequences" {
    try testing.expectEqual([2]u21{ 0x0DD9, 0x0DCA }, decomposition(0x0DDA).?);
    try testing.expectEqual([2]u21{ 0x0DDC, 0x0DCA }, decomposition(0x0DDD).?);
    try testing.expectEqual(null, decomposition('a'));
    try testing.expectEqual(@as(?u21, 0x1B06), composition(0x1B05, 0x1B35)); // Balinese akara + tedung
    // Unicode composes Sinhala's two-part vowels; the shaper refuses
    // (a mark starts them), as HarfBuzz's compose_use.
    try testing.expectEqual(@as(?u21, 0x0DDA), composition(0x0DD9, 0x0DCA));
    try testing.expectEqual(null, composition(0x0D9A, 0x0DCA));
    try testing.expectEqual(@as(u8, 132), classOf(0x0F72)); // Tibetan i: 130 sorted as 132
    try testing.expectEqual(@as(u8, 131), classOf(0x0F74)); // u: 132 as 131
    try testing.expectEqual(@as(u8, 254), classOf(0x1A60));
    try testing.expectEqual(@as(u8, 0), classOf('a'));
    const none = struct {
        fn f(_: u21) bool {
            return false;
        }
    }.f;
    // Sinhala: අ + ා reads as ආ.
    try testing.expectEqual(@as(?usize, 1), invalidAt(&.{ 0x0D85, 0x0DCF }, 0, &none));
    try testing.expectEqual(null, invalidAt(&.{ 0x0D85, 0x0D9A }, 0, &none));
    // Devanagari's three: र ् इ, the circle before इ.
    try testing.expectEqual(@as(?usize, 2), invalidAt(&.{ 0x0930, 0x094D, 0x0907 }, 0, &none));
}

// HarfBuzz's output for test/use/corpus.txt (expected.txt: glyph,
// cluster, advance, x and y offset per glyph), compared with zui's run
// of the same text in the same Noto font, as text/indic.zig's test
// does. Read from the repo at test time, kept out of zui's package.
test "USE text shaped as HarfBuzz shapes it: 22 scripts, Noto fonts" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/use", .{});
    defer dir.close(io);
    const expected = try dir.readFileAlloc(io, "expected.txt", gpa, .limited(1 << 20));
    defer gpa.free(expected);
    const corpus = try dir.readFileAlloc(io, "corpus.txt", gpa, .limited(1 << 20));
    defer gpa.free(corpus);
    var inputs = std.mem.splitScalar(u8, corpus, '\n');
    var records: usize = 0;
    const names = [_]struct { []const u8, []const u8 }{
        .{ "sinh", "NotoSansSinhala" },     .{ "tibt", "NotoSerifTibetan" },  .{ "bali", "NotoSansBalinese" },
        .{ "java", "NotoSansJavanese" },    .{ "batk", "NotoSansBatak" },     .{ "cakm", "NotoSansChakma" },
        .{ "lana", "NotoSansTaiTham" },     .{ "sund", "NotoSansSundanese" }, .{ "tirh", "NotoSansTirhuta" },
        .{ "shrd", "NotoSansSharada" },     .{ "brah", "NotoSansBrahmi" },    .{ "bugi", "NotoSansBuginese" },
        .{ "cham", "NotoSansCham" },        .{ "lepc", "NotoSansLepcha" },    .{ "khoj", "NotoSansKhojki" },
        .{ "modi", "NotoSansModi" },        .{ "takr", "NotoSansTakri" },     .{ "limb", "NotoSansLimbu" },
        .{ "mtei", "NotoSansMeeteiMayek" }, .{ "tavt", "NotoSansTaiViet" },   .{ "tale", "NotoSansTaiLe" },
        .{ "saur", "NotoSansSaurashtra" },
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
            datas[k] = try dir.readFileAlloc(io, try std.fmt.bufPrint(&name_buf, "{s}-Regular.ttf", .{names[k][1]}), gpa, .limited(1 << 20));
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

test "USE shaping of hostile text: random marks, joiners, repha and long clusters, any font" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/use", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansBalinese-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const bali = try Font.parse(data);
    // A font with no Balinese glyphs: every glyph 0, no GSUB for them.
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var prng = std.Random.DefaultPrng.init(779);
    const r = prng.random();
    // Joiners, CGJ, the dotted circle, a repha, a halant, a pre-base
    // vowel, a composing pair, Brahmi's number joiner, hieroglyph joiners.
    const extra = [_]u21{ 0x200C, 0x200D, 0x034F, 0x25CC, 0x1B03, 0x1B44, 0x1B3E, 0x1B05, 0x1B35, 0x1107F, 0x13430, 0x0020 };
    var buf: [4 * 600]u8 = undefined;
    for (0..300) |round| {
        var len: usize = 0;
        const n = if (round % 10 == 0) 600 else r.intRangeAtMost(usize, 1, 40);
        for (0..n) |k| {
            const cp: u21 = if (round % 10 == 0) extra[(k / 50 + round / 10) % extra.len] else if (r.boolean()) r.intRangeAtMost(u21, 0x1B00, 0x1B7F) else extra[r.uintLessThan(usize, extra.len)];
            len += std.unicode.utf8Encode(cp, buf[len..]) catch unreachable;
        }
        for ([_]*const Font{ &bali, &sans }) |f| {
            const faces = [_]@import("measure.zig").Face{.{ .font = f, .id = 0 }};
            const out = try run.shape(gpa, &faces, buf[0..len], 16, null);
            defer gpa.free(out.glyphs);
            for (out.glyphs) |g| try testing.expect(g.byte < len);
        }
    }
}

test "USE shaping frees what it took when memory runs out" {
    const run = @import("run.zig");
    const Font = @import("../font/Font.zig");
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/use", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansSinhala-Regular.ttf", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const f = try Font.parse(data);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn shape(gpa: std.mem.Allocator, font: *const Font) !void {
            const faces = [_]@import("measure.zig").Face{.{ .font = font, .id = 0 }};
            // Split vowels, a forbidden pair (a dotted circle), a broken
            // cluster, CGJ and ZWNJ.
            const out = try run.shape(gpa, &faces, "ශ්\u{200D}රී කෝ අා ෙ\u{034F}ක\u{200C}ා", 16, null);
            gpa.free(out.glyphs);
        }
    }.shape, .{&f});
}

test "USE preparation and shaping take linear time on hostile text" {
    // Split vowels, a long run of marks, broken clusters and forbidden
    // pairs, by the thousand: four times the text takes about four times
    // as long (quadratic work would take sixteen).
    const Font = @import("../font/Font.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/use", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansSinhala-Regular.ttf", gpa, .limited(1 << 20));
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
        0 => for (0..n) |_| try text.appendSlice(gpa, "ක\u{DDD}"), // කෝ: decomposed in three
        1 => {
            // One run of marks: al-lakuna, ayanna, al-lakuna...
            try text.appendSlice(gpa, "ක");
            for (0..n) |k| try text.appendSlice(gpa, if (k % 2 == 0) "\u{DCA}" else "\u{DCF}");
        },
        2 => for (0..n) |_| try text.appendSlice(gpa, "\u{DD9}"), // broken clusters
        else => for (0..n) |_| try text.appendSlice(gpa, "අ\u{DCF}"), // a dotted circle each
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

test "syllables by category: each rule's alternatives, ties to the earlier rule, the length cap" {
    const Case = struct { cats: []const Category, end: usize, kind: Kind };
    const cases = [_]Case{
        // A sakot joins a consonant cluster too: modifiers after it.
        .{ .cats = &.{ .b, .sk, .b, .m_abv }, .end = 4, .kind = .standard },
        // Sakot and a base, again and again after the vowels.
        .{ .cats = &.{ .b, .v_abv, .sk, .b, .sk, .b }, .end = 6, .kind = .standard },
        // A consonant with a stacker starts a cluster.
        .{ .cats = &.{ .cs, .b }, .end = 2, .kind = .standard },
        // A symbol modifier on a symbol base.
        .{ .cats = &.{ .sb, .sm_abv }, .end = 2, .kind = .symbol },
        .{ .cats = &.{ .o, .sm_abv, .sm_blw }, .end = 3, .kind = .symbol },
        // A hieroglyph with its rotation.
        .{ .cats = &.{ .g, .hr }, .end = 2, .kind = .hieroglyph },
        // Standard and symbol both take a GB and its vowel: standard first.
        .{ .cats = &.{ .gb, .v_abv }, .end = 2, .kind = .standard },
        // Number joiners between numbers, ending in one.
        .{ .cats = &.{ .n, .hn, .n, .hn, .n, .hn }, .end = 6, .kind = .number_joiner_terminated },
    };
    for (cases) |c| {
        const got = syllableAt(c.cats, 0);
        testing.expectEqual(c.end, got.end) catch |e| {
            std.debug.print("{any}\n", .{c.cats});
            return e;
        };
        try testing.expectEqual(c.kind, got.kind);
    }
    // A base and 69 vowel signs: cut at `max_syllable`.
    var long: [70]Category = @splat(.v_abv);
    long[0] = .b;
    try testing.expectEqual(@as(usize, max_syllable), syllableAt(&long, 0).end);
    // Only the decompositions Unicode composes back compose (Tibetan
    // U+0F73 is excluded).
    try testing.expectEqual(@as(?[2]u21, .{ 0x0F71, 0x0F72 }), decomposition(0x0F73));
    try testing.expectEqual(@as(?u21, null), composition(0x0F71, 0x0F72));
}
