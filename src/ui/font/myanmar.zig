// SPDX-License-Identifier: MIT

//! The Myanmar shaper (#824), HarfBuzz's: the stages over a stretch
//! run.zig made ready (U+1026 split where the font lacks it, marks in
//! canonical order, each glyph's category and syllable,
//! text/myanmar.zig): `locl` and `ccmp` within each syllable; dotted
//! circles at the start of broken clusters; in each syllable the kinzi
//! (Ra, asat, virama before the base) moved after it, the medial Ra and
//! the pre-base vowels before the base, below-base vowels and marks in
//! their order (a stable sort by position, clusters of what moved
//! merged); a run of pre-base vowels flipped, each keeping its
//! variation selector after it;
//! then `rphf`, `pref`, `blwf`, `pstf` one at a time within each
//! syllable, and `pres`, `abvs`, `blws`, `psts` with the common
//! features. Fonts made for the old `mymr` tag, `DFLT` or `latn` go to
//! the default shaper (`takes`).
//!
//! Spec: https://learn.microsoft.com/typography/script-development/myanmar;
//! HarfBuzz's hb-ot-shaper-myanmar.cc.

const std = @import("std");
const Font = @import("Font.zig");
const gsub = @import("gsub.zig");
const otl = @import("otl.zig");
const indic = @import("indic.zig");

const Item = gsub.Item;
const Position = indic.Position;
const Category = indic.Category;

/// A syllable's kind, as HarfBuzz numbers them.
pub const Kind = enum(u4) { consonant = 0, broken = 1, non_myanmar = 2 };

/// Characters a syllable may hold; longer ones are cut.
pub const max_syllable = 63;

/// The glyphs of a syllable reordered: `ccmp` (before the reorder) may
/// add more; those past it stay where they are, as the Indic shaper's.
const max_window = max_syllable + 1 + 8;

const first_stage = [_]gsub.Stage{.{ .tags = &.{ "locl".*, "ccmp".* }, .per_syllable = true }};
const basic_stages = [_]gsub.Stage{
    .{ .tags = &.{"rphf".*}, .per_syllable = true },
    .{ .tags = &.{"pref".*}, .per_syllable = true },
    .{ .tags = &.{"blwf".*}, .per_syllable = true },
    .{ .tags = &.{"pstf".*}, .per_syllable = true },
};
const last_stage = [_]gsub.Stage{.{
    .tags = &.{ "pres".*, "abvs".*, "blws".*, "psts".*, "rlig".*, "rclt".* },
    .ligatures = &.{ "calt".*, "clig".*, "liga".* },
}};

/// Whether the Myanmar shaper shapes Myanmar text in `font` (its script
/// tags `script`), as HarfBuzz picks: not when the script it chooses is
/// `mymr` (a font from before the shaping spec), `DFLT` or `latn`. A
/// font without GSUB is Myanmar's.
pub fn takes(font: *const Font, script: []const [4]u8) bool {
    const table = font.tables.gsub orelse return true;
    if (otl.chosenScript(table, script)) |tag| return !std.mem.eql(u8, &tag, "mymr");
    const other = otl.chosenScript(table, &.{ "DFLT".*, "dflt".*, "latn".* }) orelse return true;
    return std.mem.eql(u8, &other, "dflt");
}

/// Shapes `items` (one stretch, run.zig's `myanmarItems`) in `font`.
pub fn shape(gpa: std.mem.Allocator, font: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, ligatures: bool) error{OutOfMemory}!void {
    if (items.items.len == 0) return;
    for (items.items) |*it| it.mask = 0;
    try gsub.applyStagesWith(gpa, font, items, script, &first_stage, .{ .ligatures = ligatures });
    try dottedCircles(gpa, font, items);
    var start: usize = 0;
    while (start < items.items.len) {
        const end = syllableEnd(items.items, start);
        if (end - start > 1) reorder(items.items, start, end);
        start = end;
    }
    try gsub.applyStagesWith(gpa, font, items, script, &basic_stages, .{ .ligatures = ligatures, .required = false });
    try gsub.applyStagesWith(gpa, font, items, script, &last_stage, .{ .ligatures = ligatures, .required = false });
}

fn syllableEnd(items: []const Item, start: usize) usize {
    var end = start + 1;
    while (end < items.len and items[end].syllable == items[start].syllable) end += 1;
    return end;
}

fn kindOf(it: Item) Kind {
    return std.enums.fromInt(Kind, @as(u4, @truncate(it.syllable))) orelse .non_myanmar;
}

/// A dotted circle at the start of each broken cluster, when the font
/// has one (HarfBuzz's hb_syllabic_insert_dotted_circles): the cluster's
/// base, in its cluster and syllable.
fn dottedCircles(gpa: std.mem.Allocator, font: *const Font, items: *std.ArrayList(Item)) error{OutOfMemory}!void {
    const circle = font.glyphIndex(0x25CC);
    if (circle == 0) return;
    var any = false;
    var i: usize = 0;
    while (i < items.items.len) : (i = syllableEnd(items.items, i)) {
        if (kindOf(items.items[i]) == .broken) any = true;
    }
    if (!any) return;
    // One pass into a new list: inserting in place would cost each
    // broken cluster the rest of the run.
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, items.items.len + 1);
    i = 0;
    while (i < items.items.len) {
        const start = i;
        const end = syllableEnd(items.items, start);
        i = end;
        const s = items.items;
        if (kindOf(s[start]) == .broken) {
            var dot = s[start];
            dot.glyph = circle;
            dot.cat = .dotted_circle;
            dot.flags = .{};
            dot.lig = 0;
            try out.append(gpa, dot);
        }
        try out.appendSlice(gpa, s[start..end]);
    }
    items.deinit(gpa);
    items.* = out;
}

/// What can be a syllable's base (HarfBuzz's is_consonant_myanmar): a
/// consonant, an independent vowel, a placeholder; never a ligature.
fn isConsonant(it: Item) bool {
    if (it.flags.ligated) return false;
    return switch (it.cat) {
        .c, .cs, .ra, .v, .placeholder, .dotted_circle => true,
        else => false,
    };
}

/// HarfBuzz's initial_reordering_consonant_syllable: positions, then a
/// stable sort by them (clusters merged over each move), then a run of
/// pre-base vowels flipped, each keeping what follows it.
fn reorder(items: []Item, start: usize, end_in: usize) void {
    const end = @min(end_in, start + max_window);
    var base = end;
    var has_reph = false;
    var limit = start;
    if (start + 3 <= end and items[start].cat == .ra and items[start + 1].cat == .asat and items[start + 2].cat == .h) {
        limit += 3;
        base = start;
        has_reph = true;
    }
    if (!has_reph) base = limit;
    for (limit..end) |i| if (isConsonant(items[i])) {
        base = i;
        break;
    };

    var i = start;
    while (i < start + @as(usize, if (has_reph) 3 else 0)) : (i += 1) items[i].pos = .after_main;
    while (i < base) : (i += 1) items[i].pos = .pre_c;
    if (i < end) {
        items[i].pos = .base_c;
        i += 1;
    }
    var pos: Position = .after_main;
    while (i < end) : (i += 1) {
        const cat = items[i].cat;
        if (cat == .mr) {
            items[i].pos = .pre_c;
        } else if (cat == .v_pre) {
            items[i].pos = .pre_m;
        } else if (cat == .vs) {
            items[i].pos = items[i - 1].pos;
        } else if (pos == .after_main and cat == .v_blw) {
            pos = .below_c;
            items[i].pos = pos;
        } else if (pos == .below_c and cat == .a) {
            items[i].pos = .before_sub;
        } else if (pos == .below_c and cat == .v_blw) {
            items[i].pos = pos;
        } else if (pos == .below_c) {
            pos = .after_sub;
            items[i].pos = pos;
        } else {
            items[i].pos = pos;
        }
    }

    // HarfBuzz's buffer sort: insertion, each glyph moved merging the
    // clusters it passed.
    for (start + 1..end) |a| {
        var j = a;
        while (j > start and @backingInt(items[j - 1].pos) > @backingInt(items[a].pos)) j -= 1;
        if (j == a) continue;
        gsub.mergeClusters(items, j, a + 1);
        const t = items[a];
        std.mem.copyBackwards(Item, items[j + 1 .. a + 1], items[j..a]);
        items[j] = t;
    }

    // A run of pre-base vowels flipped, each keeping the variation
    // selectors after it (HarfBuzz's issue 3863).
    var first_left = end;
    var last_left = end;
    for (start..end) |k| if (items[k].pos == .pre_m) {
        if (first_left == end) first_left = k;
        last_left = k;
    };
    if (first_left < last_left) {
        std.mem.reverse(Item, items[first_left .. last_left + 1]);
        var k = first_left;
        for (first_left..last_left + 1) |j| if (items[j].cat == .v_pre) {
            std.mem.reverse(Item, items[k .. j + 1]);
            k = j + 1;
        };
    }
}

const testing = std.testing;

fn testItems(comptime n: usize, cats: [n]Category) [n]Item {
    var out: [n]Item = undefined;
    for (&out, cats, 0..) |*it, cat, k| it.* = .{ .glyph = @intCast(k + 1), .byte = @intCast(k), .origin = @intCast(k), .cat = cat, .syllable = 1 << 4 };
    return out;
}

fn glyphsOf(items: []const Item) [16]u16 {
    var out: [16]u16 = @splat(0);
    for (items, 0..) |it, k| out[k] = it.glyph;
    return out;
}

test "#824: reorder: the medial Ra and a pre-base vowel before the base, clusters merged" {
    // က ြ ေ ာ: ေ, ြ, က, ာ.
    var a = testItems(4, .{ .c, .mr, .v_pre, .v_pst });
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 3, 2, 1, 4 }, glyphsOf(&a)[0..4]);
    for (a[0..3]) |it| try testing.expectEqual(@as(u32, 0), it.byte);
    try testing.expectEqual(@as(u32, 3), a[3].byte);
}

test "#824: reorder: a kinzi goes after the base; without the asat it is no kinzi" {
    // င ် ္ ဂ ါ: the base ဂ first, then the kinzi.
    var a = testItems(5, .{ .ra, .asat, .h, .c, .v_pst });
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 4, 1, 2, 3, 5 }, glyphsOf(&a)[0..5]);
    try testing.expectEqual(Position.base_c, a[0].pos);
    // Ra, virama, consonant: Ra is the base, nothing moves.
    var b = testItems(3, .{ .ra, .h, .c });
    reorder(&b, 0, b.len);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, glyphsOf(&b)[0..3]);
}

test "#824: reorder: below-base vowels, then an above mark after them before what follows" {
    // C, VBlw, A, VBlw, VPst: A stays before-sub (before the vowels), the
    // post-base vowel after-sub.
    var a = testItems(5, .{ .c, .v_blw, .a, .v_blw, .v_pst });
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 1, 3, 2, 4, 5 }, glyphsOf(&a)[0..5]);
    try testing.expectEqual(Position.after_sub, a[4].pos);
}

test "#824: reorder: a run of pre-base vowels flipped, each keeping its variation selector after it" {
    // C VPre VS VPre: the last vowel first, then the first with its VS
    // (HarfBuzz's issue 3863).
    var a = testItems(4, .{ .c, .v_pre, .vs, .v_pre });
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 4, 2, 3, 1 }, glyphsOf(&a)[0..4]);
}

test "#824: reorder: no consonant: the first glyph is the base; a second below-base vowel stays below, an A after them before them" {
    // A ligature (no base) then a pre-base vowel: the first glyph is the
    // base, the vowel before it.
    var a = testItems(2, .{ .c, .v_pre });
    a[0].flags.ligated = true;
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 2, 1 }, glyphsOf(&a)[0..2]);
    // C VBlw VBlw A: both vowels below, the A before them.
    var b = testItems(4, .{ .c, .v_blw, .v_blw, .a });
    reorder(&b, 0, b.len);
    try testing.expectEqualSlices(u16, &.{ 1, 4, 2, 3 }, glyphsOf(&b)[0..4]);
}

test "#824: reorder: a syllable ccmp grew past max_window: only its first max_window glyphs reordered" {
    var a: [max_window + 40]Item = undefined;
    for (&a, 0..) |*it, k| it.* = .{ .glyph = @intCast(k + 1), .byte = @intCast(k), .origin = @intCast(k), .cat = .v_abv, .syllable = 1 << 4 };
    a[0].cat = .c;
    a[a.len - 1].cat = .v_pre; // past the window: stays last
    a[max_window - 1].cat = .v_pre; // the window's last: moves first
    reorder(&a, 0, a.len);
    try testing.expectEqual(@as(u16, max_window), a[0].glyph);
    try testing.expectEqual(@as(u16, a.len), a[a.len - 1].glyph);
}

test "#824: reorder: a ligated glyph is no base" {
    var a = testItems(3, .{ .c, .c, .v_pre });
    a[0].flags.ligated = true;
    reorder(&a, 0, a.len);
    // The base is the second; the first (a ligature) is pre-base, after
    // the pre-base vowel.
    try testing.expectEqualSlices(u16, &.{ 3, 1, 2 }, glyphsOf(&a)[0..3]);
    try testing.expectEqual(Position.pre_c, a[1].pos);
}
