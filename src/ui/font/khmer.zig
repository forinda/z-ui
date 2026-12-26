// SPDX-License-Identifier: MIT

//! The Khmer shaper (#823), HarfBuzz's: the stages over a stretch
//! run.zig made ready (the two-part vowel signs split, marks in canonical
//! order, each glyph's category and syllable, text/khmer.zig): dotted
//! circles at the start of broken clusters; in each syllable the coeng
//! Ro (with `pref` on it, `cfar` on what follows) and a pre-base vowel
//! moved before the base, `blwf`, `abvf`, `pstf` on all but the first
//! glyph; then `locl`, `ccmp`, `pref`, `blwf`, `abvf`, `pstf`, `cfar`
//! together within each syllable (Uniscribe doesn't pause between
//! them); then `pres`, `abvs`, `blws`, `psts` with the common features
//! (`clig` on, `liga` off: Khmer's spec makes `clig` required).
//!
//! Spec: https://learn.microsoft.com/typography/script-development/khmer;
//! HarfBuzz's hb-ot-shaper-khmer.cc.

const std = @import("std");
const Font = @import("Font.zig");
const gsub = @import("gsub.zig");

const Item = gsub.Item;

/// A syllable's kind, as HarfBuzz numbers them.
pub const Kind = enum(u4) { consonant = 0, broken = 1, non_khmer = 2 };

/// Characters a syllable may hold; longer ones are cut.
pub const max_syllable = 63;

/// `Item.mask` bits: the masked features'.
const pref_bit: u16 = 1 << 0;
const blwf_bit: u16 = 1 << 1;
const abvf_bit: u16 = 1 << 2;
const pstf_bit: u16 = 1 << 3;
const cfar_bit: u16 = 1 << 4;

const basic_stage = [_]gsub.Stage{.{
    .tags = &.{ "locl".*, "ccmp".* },
    .masked = &.{
        .{ .tag = "pref".*, .bit = pref_bit }, .{ .tag = "blwf".*, .bit = blwf_bit },
        .{ .tag = "abvf".*, .bit = abvf_bit }, .{ .tag = "pstf".*, .bit = pstf_bit },
        .{ .tag = "cfar".*, .bit = cfar_bit },
    },
    .per_syllable = true,
}};
const last_stage = [_]gsub.Stage{.{
    .tags = &.{ "pres".*, "abvs".*, "blws".*, "psts".*, "rlig".*, "clig".*, "rclt".* },
    .ligatures = &.{"calt".*},
}};

/// Shapes `items` (one stretch, run.zig's `khmerItems`) in `font`.
pub fn shape(gpa: std.mem.Allocator, font: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, ligatures: bool) error{OutOfMemory}!void {
    if (items.items.len == 0) return;
    try dottedCircles(gpa, font, items);
    for (items.items) |*it| it.mask = 0;
    var start: usize = 0;
    while (start < items.items.len) {
        const end = syllableEnd(items.items, start);
        reorder(items.items, start, end); // a non-Khmer cluster is one glyph: nothing moves
        start = end;
    }
    try gsub.applyStagesWith(gpa, font, items, script, &basic_stage, .{ .ligatures = ligatures });
    try gsub.applyStagesWith(gpa, font, items, script, &last_stage, .{ .ligatures = ligatures, .required = false });
}

fn syllableEnd(items: []const Item, start: usize) usize {
    var end = start + 1;
    while (end < items.len and items[end].syllable == items[start].syllable) end += 1;
    return end;
}

fn kindOf(it: Item) Kind {
    return std.enums.fromInt(Kind, @as(u4, @truncate(it.syllable))) orelse .non_khmer;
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
            try out.append(gpa, dot);
        }
        try out.appendSlice(gpa, s[start..end]);
    }
    items.deinit(gpa);
    items.* = out;
}

/// HarfBuzz's reorder_consonant_syllable: `blwf`, `abvf`, `pstf` on all
/// but the first glyph; the first coeng Ro among the first two coengs
/// moved before the base with `pref`, `cfar` on what follows it; each
/// pre-base vowel moved to the start; clusters of what moved merged.
fn reorder(items: []Item, start: usize, end: usize) void {
    for (items[start + 1 .. end]) |*it| it.mask |= blwf_bit | abvf_bit | pstf_bit;
    var coengs: usize = 0;
    var i = start + 1;
    while (i < end) : (i += 1) {
        if (items[i].cat == .h and coengs <= 2 and i + 1 < end) {
            coengs += 1;
            if (items[i + 1].cat == .ra) {
                items[i].mask |= pref_bit;
                items[i + 1].mask |= pref_bit;
                gsub.mergeClusters(items, start, i + 2);
                const t0 = items[i];
                const t1 = items[i + 1];
                std.mem.copyBackwards(Item, items[start + 2 .. i + 2], items[start..i]);
                items[start] = t0;
                items[start + 1] = t1;
                for (items[i + 2 .. end]) |*it| it.mask |= cfar_bit;
                coengs = 2;
            }
        } else if (items[i].cat == .v_pre) {
            gsub.mergeClusters(items, start, i + 1);
            const t = items[i];
            std.mem.copyBackwards(Item, items[start + 1 .. i + 1], items[start..i]);
            items[start] = t;
        }
    }
}

const testing = std.testing;

fn testItems(comptime n: usize, cats: [n]@import("indic.zig").Category) [n]Item {
    var out: [n]Item = undefined;
    for (&out, cats, 0..) |*it, cat, k| it.* = .{ .glyph = @intCast(k + 1), .byte = @intCast(k), .origin = @intCast(k), .cat = cat, .syllable = 1 << 4 };
    return out;
}

test "#823: reorder: the coeng Ro before the base with pref, cfar after it; a pre-base vowel to the start; masks past the first" {
    // ក ្ ត ្ រ ី: the coeng Ro to the start, cfar on the vowel after it.
    var a = testItems(6, .{ .c, .h, .c, .h, .ra, .v_abv });
    reorder(&a, 0, a.len);
    try testing.expectEqualSlices(u16, &.{ 4, 5, 1, 2, 3, 6 }, &.{ a[0].glyph, a[1].glyph, a[2].glyph, a[3].glyph, a[4].glyph, a[5].glyph });
    try testing.expect(a[0].mask & pref_bit != 0 and a[1].mask & pref_bit != 0);
    try testing.expect(a[5].mask & cfar_bit != 0 and a[2].mask & cfar_bit == 0);
    // Every cluster merged into the first.
    for (a[0..5]) |it| try testing.expectEqual(@as(u32, 0), it.byte);
    // The base (now third) without blwf; the rest with it.
    try testing.expect(a[2].mask & blwf_bit == 0);
    try testing.expect(a[3].mask & blwf_bit != 0 and a[3].mask & abvf_bit != 0 and a[3].mask & pstf_bit != 0);
    // ក េ: the vowel first, the two one cluster.
    var b = testItems(2, .{ .c, .v_pre });
    reorder(&b, 0, b.len);
    try testing.expectEqualSlices(u16, &.{ 2, 1 }, &.{ b[0].glyph, b[1].glyph });
    try testing.expectEqual(b[0].byte, b[1].byte);
    // A coeng Ro after three coengs isn't moved; nor one at the end.
    var c = testItems(9, .{ .c, .h, .c, .h, .c, .h, .c, .h, .ra });
    reorder(&c, 0, c.len);
    try testing.expectEqual(@as(u16, 1), c[0].glyph);
    var d = testItems(2, .{ .c, .h });
    reorder(&d, 0, d.len);
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, &.{ d[0].glyph, d[1].glyph });
    // The third coeng's Ro moves; after it one more coeng counts (as
    // HarfBuzz's: the count set to 2), so a coeng Ro right after moves
    // too, before the first.
    var e = testItems(9, .{ .c, .h, .c, .h, .c, .h, .ra, .h, .ra });
    reorder(&e, 0, e.len);
    try testing.expectEqualSlices(u16, &.{ 8, 9, 6, 7, 1 }, &.{ e[0].glyph, e[1].glyph, e[2].glyph, e[3].glyph, e[4].glyph });
    var f = testItems(11, .{ .c, .h, .ra, .h, .c, .h, .c, .h, .c, .h, .ra });
    reorder(&f, 0, f.len);
    try testing.expectEqualSlices(u16, &.{ 2, 3, 1 }, &.{ f[0].glyph, f[1].glyph, f[2].glyph });
    try testing.expectEqual(@as(u16, 11), f[10].glyph); // the third coeng after: not moved
}
