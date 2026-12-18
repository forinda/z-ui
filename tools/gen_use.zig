// SPDX-License-Identifier: MIT

//! Generates src/ui/text/use_tables.zig, the Universal Shaping Engine's
//! data (#779), from the Unicode Character Database and Microsoft's USE
//! additions (HarfBuzz's ms-use/):
//!
//! - each code point's USE category, derived as HarfBuzz's
//!   gen-use-table.py derives it (Indic_Syllabic_Category,
//!   Indic_Positional_Category, Joining_Type, Default_Ignorable_Code_Point
//!   and the general category, with its overrides);
//! - canonical combining classes, as HarfBuzz modifies them for sorting;
//! - canonical decompositions of the USE and Indic scripts' code points,
//!   one step each, and the compositions Unicode allows of them;
//! - the vowel sequences the USE spec forbids (a dotted circle goes
//!   between), as HarfBuzz's gen-vowel-constraints.py reads them.
//!
//!   zig run tools/gen_use.zig -- <ucd dir> <ms-use dir> 17.0.0 > use_tables.tmp && mv use_tables.tmp src/ui/text/use_tables.zig
//!
//! The UCD dir holds IndicSyllabicCategory.txt, IndicPositionalCategory.txt,
//! ArabicShaping.txt, DerivedCoreProperties.txt, UnicodeData.txt,
//! Scripts.txt and CompositionExclusions.txt
//! (https://www.unicode.org/Public/17.0.0/ucd/); the ms-use dir
//! IndicSyllabicCategory-Additional.txt, IndicPositionalCategory-Additional.txt
//! and IndicShapingInvalidCluster.txt
//! (https://github.com/harfbuzz/harfbuzz/tree/main/src/ms-use). The
//! derivation: https://github.com/harfbuzz/harfbuzz/blob/main/src/gen-use-table.py

const std = @import("std");

const max_cp = 0x110000;

/// Scripts HarfBuzz leaves out of the USE table (shapers of their own).
const disabled = [_][]const u8{ "Arabic", "Lao", "Samaritan", "Syriac", "Thai" };

/// Scripts whose decompositions are kept: HarfBuzz's USE scripts
/// (hb-ot-shaper.hh), the nine Indic ones (their `xxx3` fonts go to USE)
/// and Khmer and Myanmar, as Scripts.txt names them, upper case.
const normalized = [_][]const u8{
    "TIBETAN",          "MONGOLIAN",       "SINHALA",             "BUHID",           "HANUNOO",                "TAGALOG",
    "TAGBANWA",         "LIMBU",           "TAI_LE",              "BUGINESE",        "KHAROSHTHI",             "SYLOTI_NAGRI",
    "TIFINAGH",         "BALINESE",        "NKO",                 "PHAGS_PA",        "CHAM",                   "KAYAH_LI",
    "LEPCHA",           "REJANG",          "SAURASHTRA",          "SUNDANESE",       "EGYPTIAN_HIEROGLYPHS",   "JAVANESE",
    "KAITHI",           "MEETEI_MAYEK",    "TAI_THAM",            "TAI_VIET",        "BATAK",                  "BRAHMI",
    "MANDAIC",          "CHAKMA",          "MIAO",                "SHARADA",         "TAKRI",                  "DUPLOYAN",
    "GRANTHA",          "KHOJKI",          "KHUDAWADI",           "MAHAJANI",        "MANICHAEAN",             "MODI",
    "PAHAWH_HMONG",     "PSALTER_PAHLAVI", "SIDDHAM",             "TIRHUTA",         "AHOM",                   "MULTANI",
    "ADLAM",            "BHAIKSUKI",       "MARCHEN",             "NEWA",            "MASARAM_GONDI",          "SOYOMBO",
    "ZANABAZAR_SQUARE", "DOGRA",           "GUNJALA_GONDI",       "HANIFI_ROHINGYA", "MAKASAR",                "MEDEFAIDRIN",
    "OLD_SOGDIAN",      "SOGDIAN",         "ELYMAIC",             "NANDINAGARI",     "NYIAKENG_PUACHUE_HMONG", "WANCHO",
    "CHORASMIAN",       "DIVES_AKURU",     "KHITAN_SMALL_SCRIPT", "YEZIDI",          "CYPRO_MINOAN",           "OLD_UYGHUR",
    "TANGSA",           "TOTO",            "VITHKUQI",            "KAWI",            "NAG_MUNDARI",            "GARAY",
    "GURUNG_KHEMA",     "KIRAT_RAI",       "OL_ONAL",             "SUNUWAR",         "TODHRI",                 "TULU_TIGALARI",
    "BERIA_ERFE",       "SIDETIC",         "TAI_YO",              "TOLONG_SIKI",     "DEVANAGARI",             "BENGALI",
    "GURMUKHI",         "GUJARATI",        "ORIYA",               "TAMIL",           "TELUGU",                 "KANNADA",
    "MALAYALAM",        "KHMER",           "MYANMAR",
};

/// HarfBuzz's categories, by the names its machine exports.
const Cat = enum {
    B,
    N,
    GB,
    CGJ,
    F,
    FM,
    M,
    CM,
    SUB,
    CS,
    H,
    HVM,
    HN,
    IS,
    G,
    HM,
    HR,
    J,
    SB,
    SE,
    ZWNJ,
    O,
    RK,
    R,
    Sk,
    SM,
    V,
    VM,
    WJ,
};

/// The categories that take a position.
fn positions(c: Cat) ?[]const struct { []const u8, []const []const u8 } {
    return switch (c) {
        .F => &.{ .{ "Abv", &.{"Top"} }, .{ "Blw", &.{"Bottom"} }, .{ "Pst", &.{"Right"} } },
        .M => &.{
            .{ "Abv", &.{"Top"} },
            .{ "Blw", &.{ "Bottom", "Bottom_And_Left", "Bottom_And_Right" } },
            .{ "Pst", &.{"Right"} },
            .{ "Pre", &.{ "Left", "Top_And_Bottom_And_Left" } },
        },
        .CM => &.{ .{ "Abv", &.{"Top"} }, .{ "Blw", &.{ "Bottom", "Overstruck" } } },
        .V => &.{
            .{ "Abv", &.{ "Top", "Top_And_Bottom", "Top_And_Bottom_And_Right", "Top_And_Right" } },
            .{ "Blw", &.{ "Bottom", "Overstruck", "Bottom_And_Right" } },
            .{ "Pst", &.{"Right"} },
            .{ "Pre", &.{ "Left", "Top_And_Left", "Top_And_Left_And_Right", "Left_And_Right" } },
        },
        .VM => &.{ .{ "Abv", &.{"Top"} }, .{ "Blw", &.{ "Bottom", "Overstruck" } }, .{ "Pst", &.{"Right"} }, .{ "Pre", &.{"Left"} } },
        .SM => &.{ .{ "Abv", &.{"Top"} }, .{ "Blw", &.{"Bottom"} } },
        .FM => &.{ .{ "Abv", &.{"Top"} }, .{ "Blw", &.{"Bottom"} }, .{ "Pst", &.{"Not_Applicable"} } },
        else => null,
    };
}

/// One code point's properties, as gen-use-table.py combines them.
const Props = struct {
    isc: []const u8 = "Other",
    ipc: []const u8 = "Not_Applicable",
    jt: []const u8 = "X",
    di: bool = false,
    gc: []const u8 = "Cn",
    script: []const u8 = "Unknown",
};

const Line = struct { lo: u21, hi: u21, fields: []const []const u8 };

/// The data lines of a UCD file: range and fields, comments cut.
fn lines(a: std.mem.Allocator, text: []const u8) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = if (std.mem.indexOfScalar(u8, raw, '#')) |j| raw[0..j] else raw;
        var fields: std.ArrayList([]const u8) = .empty;
        var f = std.mem.splitScalar(u8, line, ';');
        while (f.next()) |x| try fields.append(a, std.mem.trim(u8, x, " \t\r\xc2\xa0")); // NBSP too, as Python strips it
        if (fields.items.len < 2) continue;
        const range = fields.items[0];
        const lo, const hi = if (std.mem.indexOf(u8, range, "..")) |d|
            .{ try std.fmt.parseInt(u21, range[0..d], 16), try std.fmt.parseInt(u21, range[d + 2 ..], 16) }
        else blk: {
            const v = try std.fmt.parseInt(u21, range, 16);
            break :blk .{ v, v };
        };
        try out.append(a, .{ .lo = lo, .hi = hi, .fields = fields.items });
    }
    return out.items;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn in(x: []const u8, set: []const []const u8) bool {
    for (set) |s| if (eql(x, s)) return true;
    return false;
}

fn isMark(gc: []const u8) bool {
    return in(gc, &.{ "Mc", "Me", "Mn" });
}

/// gen-use-table.py's is_* functions: which categories a code point is.
fn matches(c: Cat, u: u21, p: Props) bool {
    const isc = p.isc;
    const gc = p.gc;
    return switch (c) {
        .B => in(isc, &.{ "Number", "Consonant", "Consonant_Head_Letter", "Tone_Letter", "Vowel_Independent" }) or
            (in(p.jt, &.{ "C", "D", "L", "R" }) and !eql(isc, "Joiner")) or
            (eql(gc, "Lo") and in(isc, &.{ "Avagraha", "Bindu", "Consonant_Final", "Consonant_Medial", "Consonant_Subjoined", "Vowel", "Vowel_Dependent" })),
        .N => eql(isc, "Brahmi_Joining_Number"),
        .GB => eql(isc, "Consonant_Placeholder") or in2(u, &.{ 0x2015, 0x2022, 0x25FB, 0x25FC, 0x25FD, 0x25FE }),
        .CGJ => eql(isc, "Joiner") or (p.di and isMark(gc)),
        .F => (eql(isc, "Consonant_Final") and !eql(gc, "Lo")) or eql(isc, "Consonant_Succeeding_Repha"),
        .FM => eql(isc, "Syllable_Modifier"),
        .M => (eql(isc, "Consonant_Medial") and !eql(gc, "Lo")) or eql(isc, "Consonant_Initial_Postfixed"),
        .CM => in(isc, &.{ "Nukta", "Gemination_Mark", "Consonant_Killer" }),
        .SUB => eql(isc, "Consonant_Subjoined") and !eql(gc, "Lo"),
        .CS => eql(isc, "Consonant_With_Stacker"),
        .H => eql(isc, "Virama") and !matches(.HVM, u, p),
        .HVM => u == 0x0DCA,
        .HN => eql(isc, "Number_Joiner"),
        .IS => eql(isc, "Invisible_Stacker") and !matches(.Sk, u, p),
        .G => eql(isc, "Hieroglyph"),
        .HM => eql(isc, "Hieroglyph_Modifier"),
        .HR => eql(isc, "Hieroglyph_Mirror"),
        .J => eql(isc, "Hieroglyph_Joiner"),
        .SB => in(isc, &.{ "Hieroglyph_Mark_Begin", "Hieroglyph_Segment_Begin" }),
        .SE => in(isc, &.{ "Hieroglyph_Mark_End", "Hieroglyph_Segment_End" }),
        .ZWNJ => eql(isc, "Non_Joiner"),
        .O => (eql(gc, "Po") or in(isc, &.{ "Consonant_Dead", "Joiner", "Modifying_Letter", "Other" })) and
            !matches(.B, u, p) and !matches(.GB, u, p) and !matches(.CGJ, u, p) and !matches(.SM, u, p) and !matches(.WJ, u, p),
        .RK => eql(isc, "Reordering_Killer"),
        .R => in(isc, &.{ "Consonant_Preceding_Repha", "Consonant_Prefixed" }),
        .Sk => u == 0x1A60,
        .SM => eql(isc, "Symbol_Modifier"),
        .V => eql(isc, "Pure_Killer") or (!eql(gc, "Lo") and in(isc, &.{ "Vowel", "Vowel_Dependent" })),
        .VM => in(isc, &.{ "Tone_Mark", "Cantillation_Mark", "Register_Shifter", "Visarga" }) or (!eql(gc, "Lo") and eql(isc, "Bindu")),
        .WJ => (p.di and !in2(u, &.{ 0x115F, 0x1160, 0x3164, 0xFFA0, 0x1BCA0, 0x1BCA1, 0x1BCA2, 0x1BCA3 }) and eql(isc, "Other") and !matches(.CGJ, u, p)) or eql(gc, "Cn"),
    };
}

fn in2(u: u21, set: []const u21) bool {
    return std.mem.indexOfScalar(u21, set, u) != null;
}

/// The category's name in use.zig's `Category`: `FAbv` as `f_abv`.
fn zigName(a: std.mem.Allocator, cat: Cat, pos: ?[]const u8) ![]const u8 {
    const base = try std.ascii.allocLowerString(a, @tagName(cat));
    const name = if (pos) |p| try std.fmt.allocPrint(a, "{s}_{s}", .{ base, try std.ascii.allocLowerString(a, p) }) else base;
    // Zig keywords and the like.
    if (eql(name, "is")) return "@\"is\"";
    return name;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) {
        std.debug.print("usage: gen_use <ucd dir> <ms-use dir> <version>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var ucd = try cwd.openDir(io, args[1], .{});
    defer ucd.close(io);
    var ms = try cwd.openDir(io, args[2], .{});
    defer ms.close(io);
    const limit: std.Io.Limit = .limited(16 << 20);

    const props = try a.alloc(Props, max_cp);
    @memset(props, .{});
    const present = try a.alloc(bool, max_cp);
    @memset(present, false);

    // Files 0 to 3 make a code point present; later ones only fill in.
    const isc = try lines(a, try ucd.readFileAlloc(io, "IndicSyllabicCategory.txt", a, limit));
    for (isc) |l| for (l.lo..l.hi + 1) |u| {
        props[u].isc = l.fields[1];
        present[u] = true;
    };
    const ipc = try lines(a, try ucd.readFileAlloc(io, "IndicPositionalCategory.txt", a, limit));
    for (ipc) |l| for (l.lo..l.hi + 1) |u| {
        props[u].ipc = l.fields[1];
        present[u] = true;
    };
    const ajt = try lines(a, try ucd.readFileAlloc(io, "ArabicShaping.txt", a, limit));
    for (ajt) |l| for (l.lo..l.hi + 1) |u| {
        props[u].jt = l.fields[2];
        present[u] = true;
    };
    const dcp = try lines(a, try ucd.readFileAlloc(io, "DerivedCoreProperties.txt", a, limit));
    for (dcp) |l| if (eql(l.fields[1], "Default_Ignorable_Code_Point")) for (l.lo..l.hi + 1) |u| {
        props[u].di = true;
        present[u] = true;
    };
    // UnicodeData: single code points only, as gen-use-table.py reads it
    // (a First/Last range's inside keeps Cn).
    const ud_text = try ucd.readFileAlloc(io, "UnicodeData.txt", a, limit);
    const ud = try lines(a, ud_text);
    const ccc = try a.alloc(u8, max_cp);
    @memset(ccc, 0);
    const decomp = try a.alloc(?[]const u21, max_cp);
    @memset(decomp, null);
    for (ud) |l| {
        props[l.lo].gc = l.fields[2];
        ccc[l.lo] = try std.fmt.parseInt(u8, l.fields[3], 10);
        const d = l.fields[5];
        if (d.len > 0 and d[0] != '<') {
            var parts: std.ArrayList(u21) = .empty;
            var p = std.mem.tokenizeScalar(u8, d, ' ');
            while (p.next()) |x| try parts.append(a, try std.fmt.parseInt(u21, x, 16));
            decomp[l.lo] = parts.items;
        }
    }
    const scripts = try lines(a, try ucd.readFileAlloc(io, "Scripts.txt", a, limit));
    for (scripts) |l| for (l.lo..l.hi + 1) |u| {
        props[u].script = l.fields[1];
    };
    // Microsoft's additions override.
    const isc_add = try lines(a, try ms.readFileAlloc(io, "IndicSyllabicCategory-Additional.txt", a, limit));
    for (isc_add) |l| for (l.lo..l.hi + 1) |u| {
        props[u].isc = if (eql(l.fields[1], "Consonant_Final_Modifier")) "Syllable_Modifier" else l.fields[1];
        present[u] = true;
    };
    const ipc_add = try lines(a, try ms.readFileAlloc(io, "IndicPositionalCategory-Additional.txt", a, limit));
    for (ipc_add) |l| for (l.lo..l.hi + 1) |u| {
        props[u].ipc = if (eql(l.fields[1], "NA")) "Not_Applicable" else l.fields[1];
        present[u] = true;
    };

    var w_buf: [64 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &w_buf);
    const w = &out.interface;
    try w.print(
        \\// SPDX-License-Identifier: MIT AND Unicode-3.0
        \\
        \\//! The Universal Shaping Engine's data (#779), generated by
        \\//! tools/gen_use.zig from the Unicode Character Database {s}
        \\//! (IndicSyllabicCategory.txt, IndicPositionalCategory.txt,
        \\//! ArabicShaping.txt, DerivedCoreProperties.txt, UnicodeData.txt,
        \\//! Scripts.txt, CompositionExclusions.txt) and Microsoft's USE
        \\//! additions (HarfBuzz's ms-use/), derived as HarfBuzz's
        \\//! gen-use-table.py and gen-vowel-constraints.py do. Do not edit.
        \\
        \\const use = @import("use.zig");
        \\
        \\/// Runs of code points with one USE category, sorted; code points in
        \\/// none are `o`.
        \\pub const categories = [_]use.Range{{
        \\
    , .{args[3]});

    var run_lo: u21 = 0;
    var run_name: ?[]const u8 = null;
    var u: u21 = 0;
    while (u <= max_cp) : (u += 1) {
        const name: ?[]const u8 = if (u == max_cp) null else try categoryName(a, u, props, present);
        const same = if (name) |n| (if (run_name) |r| eql(n, r) else false) else run_name == null;
        if (!same) {
            if (run_name) |r| try w.print("    .{{ .lo = 0x{X:0>4}, .hi = 0x{X:0>4}, .category = .{s} }},\n", .{ run_lo, u - 1, r });
            run_name = name;
            run_lo = u;
        }
        if (u == max_cp) break;
    }
    try w.writeAll("};\n\n");

    // Combining classes, as HarfBuzz sorts by them.
    try w.writeAll(
        \\/// Runs of code points with one canonical combining class, as
        \\/// HarfBuzz modifies them for sorting marks (Telugu's length marks,
        \\/// Tibetan's vowel signs, sakot, padma, tsa-phru), sorted; the rest 0.
        \\pub const classes = [_]use.Class{
        \\
    );
    run_lo = 0;
    var run_class: u8 = 0;
    u = 0;
    while (u <= max_cp) : (u += 1) {
        const c: u8 = if (u == max_cp) 0 else modified(u, ccc[u]);
        if (c != run_class) {
            if (run_class != 0) try w.print("    .{{ .lo = 0x{X:0>4}, .hi = 0x{X:0>4}, .class = {d} }},\n", .{ run_lo, u - 1, run_class });
            run_class = c;
            run_lo = u;
        }
        if (u == max_cp) break;
    }
    try w.writeAll("};\n\n");

    // Decompositions and compositions of the shaped scripts.
    const excluded = try a.alloc(bool, max_cp);
    @memset(excluded, false);
    // CompositionExclusions.txt's lines are code points alone.
    {
        const text = try ucd.readFileAlloc(io, "CompositionExclusions.txt", a, limit);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |j| raw[0..j] else raw, " \t\r");
            if (line.len == 0) continue;
            excluded[try std.fmt.parseInt(u21, line, 16)] = true;
        }
    }
    try w.writeAll(
        \\/// Canonical decompositions, one step (`b` 0 for a singleton), of the
        \\/// code points of the scripts USE shapes, the Indic ones, Khmer and
        \\/// Myanmar, sorted; `composes`: Unicode composes the two back (not
        \\/// excluded, not a singleton, no part a non-starter).
        \\pub const decompositions = [_]use.Decomposition{
        \\
    );
    for (0..max_cp) |x| {
        const d = decomp[x] orelse continue;
        var upper_buf: [64]u8 = undefined;
        const script = std.ascii.upperString(&upper_buf, props[x].script);
        if (!in(script, &normalized)) continue;
        const b: u21 = if (d.len > 1) d[1] else 0;
        const composes = d.len == 2 and !excluded[x] and ccc[x] == 0 and ccc[d[0]] == 0;
        try w.print("    .{{ .cp = 0x{X:0>4}, .a = 0x{X:0>4}, .b = 0x{X:0>4}, .composes = {} }},\n", .{ x, d[0], b, composes });
    }
    try w.writeAll("};\n\n");

    // Vowel constraints.
    try w.writeAll(
        \\/// Sequences the USE spec forbids, two or three code points: a dotted
        \\/// circle goes before the last (IndicShapingInvalidCluster.txt), sorted.
        \\pub const invalid = [_][3]u21{
        \\
    );
    {
        const text = try ms.readFileAlloc(io, "IndicShapingInvalidCluster.txt", a, limit);
        var seqs: std.ArrayList([3]u21) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |j| raw[0..j] else raw;
            const field = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, line, ';')) |j| line[0..j] else line, " \t\r");
            if (field.len == 0) continue;
            var seq: [3]u21 = @splat(0);
            var n: usize = 0;
            var p = std.mem.tokenizeScalar(u8, field, ' ');
            while (p.next()) |x| : (n += 1) {
                if (n == 3) return error.SequenceTooLong;
                seq[n] = try std.fmt.parseInt(u21, x, 16);
            }
            if (n < 2) return error.SequenceTooShort;
            try seqs.append(a, seq);
        }
        std.mem.sort([3]u21, seqs.items, {}, struct {
            fn lt(_: void, x: [3]u21, y: [3]u21) bool {
                return std.mem.order(u21, &x, &y) == .lt;
            }
        }.lt);
        for (seqs.items) |s| try w.print("    .{{ 0x{X:0>4}, 0x{X:0>4}, 0x{X:0>4} }},\n", .{ s[0], s[1], s[2] });
    }
    try w.writeAll("};\n");
    try w.flush();
}

/// HarfBuzz's modified combining class (hb-unicode.hh): Telugu's length
/// marks 84 and 91 as 4 and 5, Tibetan's 130 and 132 swapped, sakot and
/// padma last, tsa-phru before U+0F74. Hebrew's, Arabic's, Syriac's,
/// Thai's and Lao's are left: USE doesn't shape them.
fn modified(u: u21, c: u8) u8 {
    if (u == 0x1A60 or u == 0x0FC6) return 254;
    if (u == 0x0F39) return 127;
    return switch (c) {
        84 => 4,
        91 => 5,
        130 => 132,
        132 => 131,
        else => c,
    };
}

/// A code point's USE category name, null for `o`.
fn categoryName(a: std.mem.Allocator, u: u21, props: []Props, present: []bool) !?[]const u8 {
    if (!present[u]) return null;
    var p = props[u];
    for (disabled) |d| if (eql(p.script, d)) return null;
    // gen-use-table.py's overrides.
    if (u >= 0x1CE2 and u <= 0x1CE8) p.isc = "Cantillation_Mark";
    if ((u >= 0x0F18 and u <= 0x0F19) or (u >= 0x0F3E and u <= 0x0F3F)) p.isc = "Vowel_Dependent";
    if (u == 0x1CED) p.isc = "Tone_Mark";
    var found: ?Cat = null;
    for (std.enums.values(Cat)) |c| {
        if (matches(c, u, p)) {
            if (found != null) {
                std.debug.print("U+{X:0>4}: two categories\n", .{u});
                return error.Ambiguous;
            }
            found = c;
        }
    }
    const cat = found orelse {
        std.debug.print("U+{X:0>4}: no category\n", .{u});
        return error.NoCategory;
    };
    if (u == 0x11302 or u == 0x11303 or u == 0x114C1) p.ipc = "Top";
    const pos_map = positions(cat) orelse {
        if (!in(p.ipc, &.{ "Not_Applicable", "Visual_Order_Left" }) and u != 0x0F7F and u != 0x11A3A and !in(@tagName(cat), &.{ "H", "HM", "HR", "HVM", "IS", "B", "R", "RK", "SUB" })) {
            std.debug.print("U+{X:0>4}: position {s} for {s}\n", .{ u, p.ipc, @tagName(cat) });
            return error.Position;
        }
        return if (cat == .O) null else try zigName(a, cat, null);
    };
    var pos: ?[]const u8 = null;
    for (pos_map) |entry| if (in(p.ipc, entry[1])) {
        if (pos != null) return error.Position;
        pos = entry[0];
    };
    if (pos == null) {
        std.debug.print("U+{X:0>4}: no position for {s} {s}\n", .{ u, @tagName(cat), p.ipc });
        return error.Position;
    }
    return try zigName(a, cat, pos);
}
