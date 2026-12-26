// SPDX-License-Identifier: MIT

//! Generates src/ui/text/indic_tables.zig from the Unicode Character
//! Database's IndicSyllabicCategory.txt and IndicPositionalCategory.txt:
//! each code point of the Indic shaper's blocks (Devanagari to Malayalam,
//! Vedic Extensions, Devanagari Extended and Extended-A, joiners,
//! U+00A0, U+25CC; Khmer's and Myanmar's for their shapers, #823, #824)
//! with its shaping category and position, derived as
//! HarfBuzz's gen-indic-table.py derives them (its category and position
//! maps, its overrides, matras' positions per script).
//!
//!   zig run tools/gen_indic.zig -- <ucd dir> 17.0.0 > indic_tables.tmp && mv indic_tables.tmp src/ui/text/indic_tables.zig
//!
//! Data: https://www.unicode.org/Public/17.0.0/ucd/IndicSyllabicCategory.txt,
//! .../IndicPositionalCategory.txt; the derivation:
//! https://github.com/harfbuzz/harfbuzz/blob/main/src/gen-indic-table.py

const std = @import("std");

const Block = struct { lo: u21, hi: u21, name: []const u8 };

/// The blocks HarfBuzz's Indic table covers; Myanmar's and Khmer's for
/// their shapers (#823, #824).
const blocks = [_]Block{
    .{ .lo = 0x0000, .hi = 0x007F, .name = "Basic Latin" },
    .{ .lo = 0x0080, .hi = 0x00FF, .name = "Latin-1 Supplement" },
    .{ .lo = 0x0900, .hi = 0x097F, .name = "Devanagari" },
    .{ .lo = 0x0980, .hi = 0x09FF, .name = "Bengali" },
    .{ .lo = 0x0A00, .hi = 0x0A7F, .name = "Gurmukhi" },
    .{ .lo = 0x0A80, .hi = 0x0AFF, .name = "Gujarati" },
    .{ .lo = 0x0B00, .hi = 0x0B7F, .name = "Oriya" },
    .{ .lo = 0x0B80, .hi = 0x0BFF, .name = "Tamil" },
    .{ .lo = 0x0C00, .hi = 0x0C7F, .name = "Telugu" },
    .{ .lo = 0x0C80, .hi = 0x0CFF, .name = "Kannada" },
    .{ .lo = 0x0D00, .hi = 0x0D7F, .name = "Malayalam" },
    .{ .lo = 0x1000, .hi = 0x109F, .name = "Myanmar" },
    .{ .lo = 0x1780, .hi = 0x17FF, .name = "Khmer" },
    .{ .lo = 0x1CD0, .hi = 0x1CFF, .name = "Vedic Extensions" },
    .{ .lo = 0x2000, .hi = 0x206F, .name = "General Punctuation" },
    .{ .lo = 0x2070, .hi = 0x209F, .name = "Superscripts and Subscripts" },
    .{ .lo = 0xA8E0, .hi = 0xA8FF, .name = "Devanagari Extended" },
    .{ .lo = 0xA9E0, .hi = 0xA9FF, .name = "Myanmar Extended-B" },
    .{ .lo = 0xAA60, .hi = 0xAA7F, .name = "Myanmar Extended-A" },
    .{ .lo = 0x116D0, .hi = 0x116FF, .name = "Myanmar Extended-C" },
    .{ .lo = 0x11B00, .hi = 0x11B5F, .name = "Devanagari Extended-A" },
};

fn blockOf(u: u21) ?[]const u8 {
    for (blocks) |b| if (u >= b.lo and u <= b.hi) return b.name;
    return null;
}

const category_map = [_][2][]const u8{
    .{ "Other", "x" },                           .{ "Avagraha", "symbol" },
    .{ "Bindu", "sm" },                          .{ "Brahmi_Joining_Number", "placeholder" },
    .{ "Cantillation_Mark", "a" },               .{ "Consonant", "c" },
    .{ "Consonant_Dead", "c" },                  .{ "Consonant_Final", "cm" },
    .{ "Consonant_Head_Letter", "c" },           .{ "Consonant_Initial_Postfixed", "c" },
    .{ "Consonant_Killer", "m" },                .{ "Consonant_Medial", "cm" },
    .{ "Consonant_Placeholder", "placeholder" }, .{ "Consonant_Preceding_Repha", "repha" },
    .{ "Consonant_Prefixed", "x" },              .{ "Consonant_Subjoined", "cm" },
    .{ "Consonant_Succeeding_Repha", "cm" },     .{ "Consonant_With_Stacker", "cs" },
    .{ "Gemination_Mark", "sm" },                .{ "Invisible_Stacker", "h" },
    .{ "Joiner", "zwj" },                        .{ "Modifying_Letter", "x" },
    .{ "Non_Joiner", "zwnj" },                   .{ "Nukta", "n" },
    .{ "Number", "placeholder" },                .{ "Number_Joiner", "placeholder" },
    .{ "Pure_Killer", "m" },                     .{ "Register_Shifter", "rs" },
    .{ "Syllable_Modifier", "sm" },              .{ "Tone_Letter", "x" },
    .{ "Tone_Mark", "n" },                       .{ "Virama", "h" },
    .{ "Visarga", "sm" },                        .{ "Vowel", "v" },
    .{ "Vowel_Dependent", "m" },                 .{ "Vowel_Independent", "v" },
    .{ "Reordering_Killer", "m" },
};

const position_map = [_][2][]const u8{
    .{ "Not_Applicable", "end" },              .{ "Left", "pre_c" },
    .{ "Top", "above_c" },                     .{ "Bottom", "below_c" },
    .{ "Right", "post_c" },                    .{ "Bottom_And_Right", "post_c" },
    .{ "Left_And_Right", "post_c" },           .{ "Top_And_Bottom", "below_c" },
    .{ "Top_And_Bottom_And_Left", "below_c" }, .{ "Top_And_Bottom_And_Right", "post_c" },
    .{ "Top_And_Left", "above_c" },            .{ "Top_And_Left_And_Right", "post_c" },
    .{ "Top_And_Right", "post_c" },            .{ "Overstruck", "after_main" },
    .{ "Visual_Order_Left", "pre_m" },
    // Javanese, outside these blocks.
            .{ "Bottom_And_Left", "below_c" },
};

fn lookup(map: []const [2][]const u8, key: []const u8) []const u8 {
    for (map) |e| if (std.mem.eql(u8, e[0], key)) return e[1];
    std.debug.panic("unknown value {s}", .{key});
}

const category_overrides = [_]struct { u21, []const u8 }{
    .{ 0x2015, "placeholder" }, .{ 0x2022, "placeholder" },   .{ 0x25FB, "placeholder" }, .{ 0x25FC, "placeholder" },
    .{ 0x25FD, "placeholder" }, .{ 0x25FE, "placeholder" },   .{ 0x0930, "ra" },          .{ 0x09B0, "ra" },
    .{ 0x09F0, "ra" },          .{ 0x0A30, "ra" },            .{ 0x0AB0, "ra" },          .{ 0x0B30, "ra" },
    .{ 0x0BB0, "ra" },          .{ 0x0C30, "ra" },            .{ 0x0CB0, "ra" },          .{ 0x0D30, "ra" },
    .{ 0x0953, "sm" },          .{ 0x0954, "sm" },            .{ 0x0A40, "mpst" },        .{ 0x0A72, "c" },
    .{ 0x0A73, "c" },           .{ 0x1CE2, "a" },             .{ 0x1CE3, "a" },           .{ 0x1CE4, "a" },
    .{ 0x1CE5, "a" },           .{ 0x1CE6, "a" },             .{ 0x1CE7, "a" },           .{ 0x1CE8, "a" },
    .{ 0x1CED, "a" },           .{ 0xA8F2, "symbol" },        .{ 0xA8F3, "symbol" },      .{ 0xA8F4, "symbol" },
    .{ 0xA8F5, "symbol" },      .{ 0xA8F6, "symbol" },        .{ 0xA8F7, "symbol" },      .{ 0x1CE9, "symbol" },
    .{ 0x1CEA, "symbol" },      .{ 0x1CEB, "symbol" },        .{ 0x1CEC, "symbol" },      .{ 0x1CEE, "symbol" },
    .{ 0x1CEF, "symbol" },      .{ 0x1CF0, "symbol" },        .{ 0x1CF1, "symbol" },      .{ 0x0A51, "m" },
    .{ 0x0AFB, "n" },           .{ 0x0B55, "n" },             .{ 0x09FC, "placeholder" }, .{ 0x0C80, "placeholder" },
    .{ 0x0D04, "placeholder" }, .{ 0x25CC, "dotted_circle" },
    // Variation selectors: in Myanmar's grammar, not of its block.
    .{ 0xFE00, "vs" },          .{ 0xFE01, "vs" },
    .{ 0xFE02, "vs" },          .{ 0xFE03, "vs" },            .{ 0xFE04, "vs" },          .{ 0xFE05, "vs" },
    .{ 0xFE06, "vs" },          .{ 0xFE07, "vs" },            .{ 0xFE08, "vs" },          .{ 0xFE09, "vs" },
    .{ 0xFE0A, "vs" },          .{ 0xFE0B, "vs" },            .{ 0xFE0C, "vs" },          .{ 0xFE0D, "vs" },
    .{ 0xFE0E, "vs" },          .{ 0xFE0F, "vs" },
    // Khmer.
               .{ 0x179A, "ra" },          .{ 0x17CC, "robatic" },
    .{ 0x17C9, "robatic" },     .{ 0x17CA, "robatic" },       .{ 0x17C6, "xgroup" },      .{ 0x17CB, "xgroup" },
    .{ 0x17CD, "xgroup" },      .{ 0x17CE, "xgroup" },        .{ 0x17CF, "xgroup" },      .{ 0x17D0, "xgroup" },
    .{ 0x17D1, "xgroup" },      .{ 0x17C7, "ygroup" },        .{ 0x17C8, "ygroup" },      .{ 0x17DD, "ygroup" },
    .{ 0x17D3, "ygroup" },      .{ 0x17D9, "placeholder" },
    // Myanmar.
      .{ 0x104E, "c" },           .{ 0x1004, "ra" },
    .{ 0x101B, "ra" },          .{ 0x105A, "ra" },            .{ 0x1032, "a" },           .{ 0x1036, "a" },
    .{ 0x103A, "asat" },        .{ 0x103E, "mh" },            .{ 0x1060, "ml" },          .{ 0x103C, "mr" },
    .{ 0x103D, "mw" },          .{ 0x1082, "mw" },            .{ 0x103B, "my" },          .{ 0x105E, "my" },
    .{ 0x105F, "my" },          .{ 0x1063, "pt" },            .{ 0x1064, "pt" },          .{ 0x1069, "pt" },
    .{ 0x106A, "pt" },          .{ 0x106B, "pt" },            .{ 0x106C, "pt" },          .{ 0x106D, "pt" },
    .{ 0xAA7B, "pt" },          .{ 0x1038, "sm" },            .{ 0x1087, "sm" },          .{ 0x1088, "sm" },
    .{ 0x1089, "sm" },          .{ 0x108A, "sm" },            .{ 0x108B, "sm" },          .{ 0x108C, "sm" },
    .{ 0x108D, "sm" },          .{ 0x108F, "sm" },            .{ 0x109A, "sm" },          .{ 0x109B, "sm" },
    .{ 0x109C, "sm" },          .{ 0x104A, "placeholder" },
};

/// Khmer's and Myanmar's vowel signs: a category by their place
/// (gen-indic-table.py's position_to_category).
fn vowelByPosition(pos: []const u8) []const u8 {
    const eq = std.mem.eql;
    if (eq(u8, pos, "pre_c")) return "v_pre";
    if (eq(u8, pos, "above_c")) return "v_abv";
    if (eq(u8, pos, "below_c")) return "v_blw";
    if (eq(u8, pos, "post_c")) return "v_pst";
    std.debug.panic("a vowel sign at {s}", .{pos});
}

const position_overrides = [_]struct { u21, []const u8 }{ .{ 0x0A51, "below_c" }, .{ 0x0B01, "before_sub" } };

fn matraPosition(u: u21, pos: []const u8, block: []const u8) []const u8 {
    const eq = std.mem.eql;
    if (eq(u8, pos, "pre_c")) return "pre_m";
    if (eq(u8, pos, "post_c")) {
        if (eq(u8, block, "Devanagari")) return "after_sub";
        if (eq(u8, block, "Telugu")) return if (u <= 0x0C42) "before_sub" else "after_sub";
        if (eq(u8, block, "Kannada")) return if (u < 0x0CC3 or u > 0x0CD6) "before_sub" else "after_sub";
        for ([_][]const u8{ "Bengali", "Gurmukhi", "Gujarati", "Oriya", "Tamil", "Malayalam" }) |b| if (eq(u8, block, b)) return "after_post";
        return "after_sub";
    }
    if (eq(u8, pos, "above_c")) {
        if (eq(u8, block, "Gurmukhi")) return "after_post";
        if (eq(u8, block, "Oriya")) return "after_main";
        if (eq(u8, block, "Telugu") or eq(u8, block, "Kannada")) return "before_sub";
        return "after_sub";
    }
    if (eq(u8, pos, "below_c")) {
        for ([_][]const u8{ "Gurmukhi", "Gujarati", "Tamil", "Malayalam" }) |b| if (eq(u8, block, b)) return "after_post";
        if (eq(u8, block, "Telugu") or eq(u8, block, "Kannada")) return "before_sub";
        return "after_sub";
    }
    return pos;
}

fn isOneOf(s: []const u8, set: []const []const u8) bool {
    for (set) |e| if (std.mem.eql(u8, s, e)) return true;
    return false;
}

const Entry = struct { cat: []const u8 = "x", pos: []const u8 = "end", isc: bool = false };

fn readFile(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, table: *std.AutoHashMap(u21, Entry), syllabic: bool) !void {
    var path_buf: [4096]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name });
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 << 20));
    defer gpa.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        const range = std.mem.trim(u8, fields.next().?, " ");
        const value = std.mem.trim(u8, fields.next().?, " ");
        const dots = std.mem.indexOf(u8, range, "..");
        const lo = try std.fmt.parseInt(u21, range[0 .. dots orelse range.len], 16);
        const hi = if (dots) |d| try std.fmt.parseInt(u21, range[d + 2 ..], 16) else lo;
        var u = lo;
        while (u <= hi) : (u += 1) {
            const g = try table.getOrPut(u);
            if (!g.found_existing) g.value_ptr.* = .{};
            if (syllabic) {
                g.value_ptr.cat = lookup(&category_map, value);
                g.value_ptr.isc = true;
            } else g.value_ptr.pos = lookup(&position_map, value);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    const dir = std.mem.span(args[1]);
    const version = std.mem.span(args[2]);

    var raw: std.AutoHashMap(u21, Entry) = .init(gpa);
    defer raw.deinit();
    try readFile(gpa, io, dir, "IndicSyllabicCategory.txt", &raw, true);
    try readFile(gpa, io, dir, "IndicPositionalCategory.txt", &raw, false);

    // Kept: the blocks above and U+00A0, U+25CC (HarfBuzz's singles);
    // positions alone (no syllabic category) count only where the
    // syllabic file listed the code point too.
    var table: std.AutoHashMap(u21, Entry) = .init(gpa);
    defer table.deinit();
    var it = raw.iterator();
    while (it.next()) |e| {
        const u = e.key_ptr.*;
        if (!e.value_ptr.isc) continue;
        if (u != 0x00A0 and u != 0x25CC and blockOf(u) == null) continue;
        var v = e.value_ptr.*;
        if (std.mem.eql(u8, v.cat, "sm") and std.mem.eql(u8, v.pos, "end")) v.cat = "sm_pst";
        try table.put(u, v);
    }
    for (category_overrides) |o| {
        const g = try table.getOrPut(o[0]);
        if (!g.found_existing) g.value_ptr.* = .{ .pos = (raw.get(o[0]) orelse Entry{}).pos };
        g.value_ptr.cat = o[1];
    }
    var it2 = table.iterator();
    while (it2.next()) |e| {
        const v = e.value_ptr;
        if (!isOneOf(v.cat, &.{ "cm", "sm", "rs", "h", "m", "mpst" })) v.pos = "end";
        if (isOneOf(v.cat, &.{ "c", "cs", "ra", "cm", "v", "placeholder", "dotted_circle" })) {
            v.pos = "base_c";
        } else if (isOneOf(v.cat, &.{ "m", "mpst" })) {
            const block = blockOf(e.key_ptr.*) orelse "";
            if (std.mem.startsWith(u8, block, "Khmer") or std.mem.startsWith(u8, block, "Myanmar")) {
                v.cat = vowelByPosition(v.pos);
            } else v.pos = matraPosition(e.key_ptr.*, v.pos, block);
        } else if (isOneOf(v.cat, &.{ "sm", "sm_pst", "vd", "a", "symbol" })) v.pos = "smvd";
    }
    for (position_overrides) |o| (table.getPtr(o[0]) orelse continue).pos = o[1];

    // Runs of one category and position.
    var keys: std.ArrayList(u21) = .empty;
    defer keys.deinit(gpa);
    var kit = table.keyIterator();
    while (kit.next()) |k| try keys.append(gpa, k.*);
    std.mem.sort(u21, keys.items, {}, std.sort.asc(u21));

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    const w = &out.interface;
    try w.print(
        \\// SPDX-License-Identifier: MIT AND Unicode-3.0
        \\
        \\//! Indic shaping categories and positions, generated by tools/gen_indic.zig
        \\//! from the Unicode Character Database {s} (IndicSyllabicCategory.txt,
        \\//! IndicPositionalCategory.txt), derived as HarfBuzz's gen-indic-table.py
        \\//! does. Do not edit.
        \\
        \\const indic = @import("indic.zig");
        \\
        \\/// Runs of code points with one category and position, sorted; code
        \\/// points in none are `x`, `end`.
        \\pub const ranges = [_]indic.Range{{
        \\
    , .{version});
    var i: usize = 0;
    while (i < keys.items.len) {
        const lo = keys.items[i];
        const v = table.get(lo).?;
        var j = i + 1;
        while (j < keys.items.len and keys.items[j] == keys.items[j - 1] + 1) : (j += 1) {
            const n = table.get(keys.items[j]).?;
            if (!std.mem.eql(u8, n.cat, v.cat) or !std.mem.eql(u8, n.pos, v.pos)) break;
        }
        try w.print("    .{{ .lo = 0x{X:0>4}, .hi = 0x{X:0>4}, .category = .{s}, .position = .{s} }},\n", .{ lo, keys.items[j - 1], v.cat, v.pos });
        i = j;
    }
    try w.writeAll("};\n");
    try w.flush();
}
