// SPDX-License-Identifier: MIT

//! The Universal Shaping Engine (#779), as HarfBuzz's USE shaper runs
//! it: the stages over a stretch run.zig made ready (normalized, each
//! glyph's `Item.use` category and syllable, text/use.zig): `locl`,
//! `ccmp`, `nukt`, `akhn`; `rphf` on a syllable's first glyphs, a
//! substituted one becoming a repha; `pref`, a substituted one becoming a
//! pre-base vowel; `rkrf` to `cjct`; then dotted circles in broken
//! syllables and the reordering (a repha to before the first post-base
//! glyph, pre-base vowels to the syllable's start or after its last
//! halant, clusters merged); then `isol`, `init`, `medi`, `fina` by each
//! syllable's place in a run of joining ones (when the font has them),
//! then `abvs`, `blws`, `haln`, `pres`, `psts` with the common features.
//!
//! Spec: https://learn.microsoft.com/typography/script-development/use;
//! HarfBuzz's hb-ot-shaper-use.cc.
// ponytail: the USE scripts that join (Mongolian, N'Ko, Adlam...) keep
// their joining forms (text/joining.zig) and the default shaper, not
// USE with HarfBuzz's Arabic plan; Khmer (#823) and Myanmar (#824) have
// shapers of their own in HarfBuzz, not written here: both shaped as
// the default.

const std = @import("std");
const Font = @import("Font.zig");
const gsub = @import("gsub.zig");
const otl = @import("otl.zig");

const Item = gsub.Item;

/// A character's USE category, numbered as HarfBuzz's machine numbers
/// them (hb-ot-shaper-use-machine.rl).
pub const Category = enum(u8) {
    o = 0,
    b = 1,
    n = 4,
    gb = 5,
    cgj = 6,
    sub = 11,
    h = 12,
    hn = 13,
    zwnj = 14,
    wj = 16,
    r = 18,
    v_pre = 22,
    vm_pre = 23,
    f_abv = 24,
    f_blw = 25,
    f_pst = 26,
    m_abv = 27,
    m_blw = 28,
    m_pst = 29,
    m_pre = 30,
    cm_abv = 31,
    cm_blw = 32,
    v_abv = 33,
    v_blw = 34,
    v_pst = 35,
    vm_abv = 37,
    vm_blw = 38,
    vm_pst = 39,
    sm_abv = 41,
    sm_blw = 42,
    cs = 43,
    is = 44,
    fm_abv = 45,
    fm_blw = 46,
    fm_pst = 47,
    sk = 48,
    g = 49,
    j = 50,
    sb = 51,
    se = 52,
    hvm = 53,
    hm = 54,
    hr = 55,
    rk = 56,
};

/// A syllable's kind, as HarfBuzz numbers them.
pub const Kind = enum(u4) {
    virama_terminated = 0,
    sakot_terminated = 1,
    standard = 2,
    number_joiner_terminated = 3,
    numeral = 4,
    symbol = 5,
    hieroglyph = 6,
    broken = 7,
    non_cluster = 8,
};

/// Characters a syllable may hold; longer ones are cut.
pub const max_syllable = 63;

/// `Item.mask` bits: the repha feature's, the topographical features'.
const rphf_bit: u16 = 1 << 0;
const isol_bit: u16 = 1 << 1;
const init_bit: u16 = 1 << 2;
const medi_bit: u16 = 1 << 3;
const fina_bit: u16 = 1 << 4;
const forms = isol_bit | init_bit | medi_bit | fina_bit;

const default_stage = [_]gsub.Stage{.{ .tags = &.{ "locl".*, "ccmp".*, "nukt".*, "akhn".* }, .per_syllable = true }};
const rphf_stage = [_]gsub.Stage{.{ .tags = &.{}, .masked = &.{.{ .tag = "rphf".*, .bit = rphf_bit }}, .per_syllable = true }};
const pref_stage = [_]gsub.Stage{.{ .tags = &.{"pref".*}, .per_syllable = true }};
const basic_stage = [_]gsub.Stage{.{ .tags = &.{ "rkrf".*, "abvf".*, "blwf".*, "half".*, "pstf".*, "vatu".*, "cjct".* }, .per_syllable = true }};
const topographical_stage = [_]gsub.Stage{.{ .tags = &.{}, .masked = &.{
    .{ .tag = "isol".*, .bit = isol_bit },
    .{ .tag = "init".*, .bit = init_bit },
    .{ .tag = "medi".*, .bit = medi_bit },
    .{ .tag = "fina".*, .bit = fina_bit },
} }};
const last_stage = [_]gsub.Stage{.{
    .tags = &.{ "abvs".*, "blws".*, "haln".*, "pres".*, "psts".*, "rlig".*, "rclt".* },
    .ligatures = &.{ "calt".*, "clig".*, "liga".* },
}};

/// Whether the USE shaper shapes text of a script whose OpenType tags
/// are `script` in `font`, as HarfBuzz picks: unless the font has none
/// of them and has `DFLT` (or `latn`, without `dflt`), which the default
/// shaper takes. A font without GSUB is USE's.
pub fn takes(font: *const Font, script: []const [4]u8) bool {
    const table = font.tables.gsub orelse return true;
    if (otl.chosenScript(table, script) != null) return true;
    const other = otl.chosenScript(table, &.{ "DFLT".*, "dflt".*, "latn".* }) orelse return true;
    return std.mem.eql(u8, &other, "dflt");
}

/// Whether text of an Indic script goes to the USE shaper in `font`: its
/// script tag for it ends in 3 (`dev3`), as HarfBuzz routes it.
pub fn newIndic(font: *const Font, script: []const [4]u8) bool {
    const table = font.tables.gsub orelse return false;
    const tag = otl.chosenScript(table, script) orelse return false;
    return tag[3] == '3';
}

/// Shapes `items` (one stretch, run.zig's `useItems`) in `font`.
pub fn shape(gpa: std.mem.Allocator, font: *const Font, items: *std.ArrayList(Item), script: []const [4]u8, ligatures: bool) error{OutOfMemory}!void {
    if (items.items.len == 0) return;
    masks(items.items);
    const opts: gsub.StageOptions = .{ .ligatures = ligatures };
    const later: gsub.StageOptions = .{ .ligatures = ligatures, .required = false };
    try gsub.applyStagesWith(gpa, font, items, script, &default_stage, opts);
    clearSubstituted(items.items);
    try gsub.applyStagesWith(gpa, font, items, script, &rphf_stage, later);
    recordRepha(items.items);
    try gsub.applyStagesWith(gpa, font, items, script, &pref_stage, later);
    recordPref(items.items);
    try gsub.applyStagesWith(gpa, font, items, script, &basic_stage, later);
    try dottedCircles(gpa, font, items);
    var start: usize = 0;
    while (start < items.items.len) {
        const end = syllableEnd(items.items, start);
        reorder(items.items, start, end);
        start = end;
    }
    try gsub.applyStagesWith(gpa, font, items, script, &topographical_stage, later);
    try gsub.applyStagesWith(gpa, font, items, script, &last_stage, later);
}

fn syllableEnd(items: []const Item, start: usize) usize {
    var end = start + 1;
    while (end < items.len and items[end].syllable == items[start].syllable) end += 1;
    return end;
}

fn kindOf(it: Item) Kind {
    return std.enums.fromInt(Kind, @as(u4, @truncate(it.syllable))) orelse .non_cluster;
}

/// The repha feature's bit on each syllable's first glyph when it is a
/// repha, else its first three; each syllable's topographical form by
/// its place among the joining syllables around it (HarfBuzz's
/// setup_rphf_mask, setup_topographical_masks).
fn masks(items: []Item) void {
    var last_start: usize = 0;
    var last: u16 = 0; // the last syllable's form bit, 0 for none
    var start: usize = 0;
    while (start < items.len) {
        const end = syllableEnd(items, start);
        defer start = end;
        const limit: usize = if (items[start].use == .r) 1 else @min(3, end - start);
        for (items[start..][0..limit]) |*it| it.mask |= rphf_bit;
        switch (kindOf(items[start])) {
            .hieroglyph, .non_cluster => last = 0,
            else => {
                const join = last == fina_bit or last == isol_bit;
                if (join) {
                    const before: u16 = if (last == fina_bit) medi_bit else init_bit;
                    for (items[last_start..start]) |*it| it.mask = (it.mask & ~forms) | before;
                }
                last = if (join) fina_bit else isol_bit;
                for (items[start..end]) |*it| it.mask = (it.mask & ~forms) | last;
            },
        }
        last_start = start;
    }
}

fn clearSubstituted(items: []Item) void {
    for (items) |*it| it.flags.substituted = false;
}

/// A glyph `rphf` substituted among a syllable's first (those with its
/// bit) is a repha; then the flags are cleared for `pref`'s turn.
fn recordRepha(items: []Item) void {
    defer clearSubstituted(items);
    var start: usize = 0;
    while (start < items.len) {
        const end = syllableEnd(items, start);
        defer start = end;
        for (items[start..end]) |*it| {
            if (it.mask & rphf_bit == 0) break;
            if (it.flags.substituted) {
                it.use = .r;
                break;
            }
        }
    }
}

/// The first glyph `pref` substituted in a syllable behaves as a
/// pre-base vowel.
fn recordPref(items: []Item) void {
    var start: usize = 0;
    while (start < items.len) {
        const end = syllableEnd(items, start);
        defer start = end;
        for (items[start..end]) |*it| if (it.flags.substituted) {
            it.use = .v_pre;
            break;
        };
    }
}

/// A dotted circle at the start of each broken syllable, after a repha
/// (HarfBuzz's hb_syllabic_insert_dotted_circles), when the font has
/// one: a base.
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
    // broken syllable the rest of the run.
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, items.items.len + 1);
    i = 0;
    while (i < items.items.len) {
        const start = i;
        const end = syllableEnd(items.items, start);
        i = end;
        const s = items.items;
        if (kindOf(s[start]) != .broken) {
            try out.appendSlice(gpa, s[start..end]);
            continue;
        }
        var at = start;
        while (at < end and s[at].use == .r) at += 1;
        var dot = s[start];
        dot.glyph = circle;
        dot.use = .b;
        dot.cat = .dotted_circle;
        dot.flags = .{};
        try out.appendSlice(gpa, s[start..at]);
        try out.append(gpa, dot);
        try out.appendSlice(gpa, s[at..end]);
    }
    items.deinit(gpa);
    items.* = out;
}

fn isHalant(it: Item) bool {
    return (it.use == .h or it.use == .hvm or it.use == .is) and !it.flags.ligated;
}

fn isPostBase(it: Item) bool {
    return switch (it.use) {
        .f_abv, .f_blw, .f_pst, .fm_abv, .fm_blw, .fm_pst, .m_abv, .m_blw, .m_pst, .m_pre, .v_abv, .v_blw, .v_pst, .v_pre, .vm_abv, .vm_blw, .vm_pst, .vm_pre => true,
        else => isHalant(it),
    };
}

/// HarfBuzz's reorder_syllable_use: a repha at the start moves to just
/// before the first post-base glyph (or the end); each pre-base vowel
/// (or vowel modifier) moves to the start, or to just after the last
/// halant before it; clusters of what moved merged.
fn reorder(items: []Item, start: usize, end: usize) void {
    switch (kindOf(items[start])) {
        .virama_terminated, .sakot_terminated, .standard, .symbol, .broken => {},
        else => return,
    }
    if (items[start].use == .r and end - start > 1) {
        var i = start + 1;
        while (i < end) : (i += 1) {
            const post = isPostBase(items[i]);
            if (post or i == end - 1) {
                if (post) i -= 1;
                gsub.mergeClusters(items, start, i + 1);
                const t = items[start];
                std.mem.copyForwards(Item, items[start..i], items[start + 1 .. i + 1]);
                items[i] = t;
                break;
            }
        }
    }
    var j = start;
    for (start..end) |i| {
        if (isHalant(items[i])) {
            j = i + 1;
        } else if ((items[i].use == .v_pre or items[i].use == .vm_pre) and !items[i].flags.part and j < i) {
            gsub.mergeClusters(items, j, i + 1);
            const t = items[i];
            std.mem.copyBackwards(Item, items[j + 1 .. i + 1], items[j..i]);
            items[j] = t;
        }
    }
}

const testing = std.testing;

/// Items of `uses`, a syllable each run of equal `syllables` (serial and
/// kind as run.zig sets them), byte `k` each.
fn testItems(comptime n: usize, uses: [n]Category, syllables: [n]u16) [n]Item {
    var out: [n]Item = undefined;
    for (&out, uses, syllables, 0..) |*it, u, syl, k| it.* = .{ .glyph = @intCast(k + 1), .byte = @intCast(k), .origin = @intCast(k), .use = u, .syllable = syl };
    return out;
}

fn syllable(serial: u16, kind: Kind) u16 {
    return serial << 4 | @backingInt(kind);
}

test "rphf's bit: a syllable's first three glyphs, or its repha alone" {
    const std_ = syllable(1, .standard);
    const r_ = syllable(2, .standard);
    var items = testItems(7, .{ .b, .h, .b, .v_blw, .r, .b, .v_abv }, .{ std_, std_, std_, std_, r_, r_, r_ });
    masks(&items);
    for (items, [_]bool{ true, true, true, false, true, false, false }) |it, want| try testing.expectEqual(want, it.mask & rphf_bit != 0);
}

test "topographical forms: joining syllables init, medi, fina; a non-cluster or hieroglyph breaks them" {
    const a = syllable(1, .standard);
    const b = syllable(2, .standard);
    const c = syllable(3, .standard);
    const n = syllable(4, .non_cluster);
    const d = syllable(5, .standard);
    const h = syllable(6, .hieroglyph);
    const e = syllable(7, .standard);
    const f = syllable(8, .standard);
    var items = testItems(9, .{ .b, .v_pst, .b, .b, .o, .b, .g, .b, .b }, .{ a, a, b, c, n, d, h, e, f });
    masks(&items);
    const want = [_]u16{ init_bit, init_bit, medi_bit, fina_bit, 0, isol_bit, 0, init_bit, fina_bit };
    for (items, want) |it, form| try testing.expectEqual(form, it.mask & forms);
}

test "a repha is the glyph rphf substituted among those with its bit, and the flags are cleared" {
    const s = syllable(1, .standard);
    var items = testItems(4, .{ .b, .h, .b, .b }, .{ s, s, s, s });
    masks(&items);
    items[1].flags.substituted = true;
    recordRepha(&items);
    try testing.expectEqual(Category.r, items[1].use);
    for (items) |it| try testing.expect(!it.flags.substituted);
    // Substituted past the glyphs with the bit: no repha.
    var later = testItems(4, .{ .b, .h, .b, .b }, .{ s, s, s, s });
    masks(&later);
    later[3].flags.substituted = true;
    recordRepha(&later);
    for (later) |it| try testing.expect(it.use != .r);
}

test "reorder: a repha before the first post-base glyph, a pre-base vowel after the last halant, clusters merged" {
    const s = syllable(1, .standard);
    // Repha, base, halant, base, final consonant: the repha before the halant.
    var r = testItems(5, .{ .r, .b, .h, .b, .f_pst }, .{ s, s, s, s, s });
    reorder(&r, 0, r.len);
    try testing.expectEqualSlices(Category, &.{ .b, .r, .h, .b, .f_pst }, &.{ r[0].use, r[1].use, r[2].use, r[3].use, r[4].use });
    try testing.expectEqual(@as(u32, 0), r[1].byte);
    try testing.expectEqual(@as(u32, 0), r[0].byte);
    // A final consonant is post-base: the repha stops before it.
    var f = testItems(3, .{ .r, .b, .f_pst }, .{ s, s, s });
    reorder(&f, 0, f.len);
    try testing.expectEqualSlices(Category, &.{ .b, .r, .f_pst }, &.{ f[0].use, f[1].use, f[2].use });
    // Base, halant, base, pre-base vowel: the vowel after the halant, its
    // cluster merged with the base it moved over.
    var v = testItems(4, .{ .b, .h, .b, .v_pre }, .{ s, s, s, s });
    reorder(&v, 0, v.len);
    try testing.expectEqualSlices(Category, &.{ .b, .h, .v_pre, .b }, &.{ v[0].use, v[1].use, v[2].use, v[3].use });
    try testing.expectEqual(v[2].byte, v[3].byte);
    // A ligated halant isn't one: the vowel goes to the start.
    var l = testItems(3, .{ .b, .h, .v_pre }, .{ s, s, s });
    l[1].flags.ligated = true;
    reorder(&l, 0, l.len);
    try testing.expectEqual(Category.v_pre, l[0].use);
    // So is an IS (invisible stacker) a halant.
    var i = testItems(3, .{ .b, .is, .v_pre }, .{ s, s, s });
    reorder(&i, 0, i.len);
    try testing.expectEqual(Category.v_pre, i[2].use);
    // A multiple substitution's later glyph stays.
    var p = testItems(2, .{ .b, .v_pre }, .{ s, s });
    p[1].flags.part = true;
    reorder(&p, 0, p.len);
    try testing.expectEqual(Category.v_pre, p[1].use);
}
