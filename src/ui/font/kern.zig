// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Kerning: how much closer (or farther) two glyphs side by side sit than
//! their advances say, in font units. "AV" and "To" tuck in.
//!
//! Two places a font keeps it:
//! - GPOS, the `kern` feature's lookups: pair adjustment (lookup type 2),
//!   format 1 (glyph pairs) and format 2 (glyph classes), directly or
//!   wrapped in an extension lookup (type 9). Every lookup that has the
//!   pair adds its first glyph's x advance change.
//! - the older `kern` table (version 0, format 0 subtables: sorted
//!   pairs), read only when GPOS has no `kern` feature, as HarfBuzz does.
//!
//! The `kern` features are the ones the language system for the text's
//! script names (otl.langSys; `Kerning` finds them once per run).
//!
//! Fonts are untrusted: every read is bounds-checked, and data that
//! doesn't fit reads as "no kerning".
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/gpos
//! (PairPos, ExtensionPos), .../chapter2 (coverage, class definitions,
//! feature and lookup lists), .../kern
// ponytail: each script's default language system only; only the first
// glyph's XAdvance is used
// (placements, the second glyph's value record and device tables are not);
// lookup flags don't skip marks between the pair; Apple's kern version 1
// is not read; past 256 lookup indices named by kern features, the rest
// are dropped (a real font names a handful). Enough for Latin, Greek and
// Cyrillic text fonts.

const std = @import("std");
const Font = @import("Font.zig");
const otl = @import("otl.zig");
const coverageIndex = otl.coverageIndex;
const classOf = otl.classOf;
const sub = otl.sub;
const be = otl.be;

/// The x advance change between `left` and `right` side by side in `f`,
/// in font units: negative pulls `right` closer. Latin text's kerning;
/// `Kerning` for another script's, or many pairs.
pub fn pair(f: *const Font, left: u16, right: u16) i32 {
    return Kerning.init(f, &.{"latn".*}).pair(left, right);
}

/// Lookups a font's `kern` features name, counting each feature's list
/// (repeats included), at most this many: a real font has a handful.
const max_lookups = 256;

/// A font's kerning for one script, its lookups found once: shaping
/// kerns every pair of a run with one.
pub const Kerning = struct {
    font: *const Font,
    /// Where the pairs come from: GPOS (its `kern` features' lookups for
    /// the script), else the `kern` table.
    source: enum { none, gpos, kern_table } = .none,
    lookups: [max_lookups]u16 = undefined,
    count: usize = 0,

    /// `f`'s kerning for text in the script of OpenType tags `tags`
    /// (`text.script.otTags`; `gsub.Options.script` says how they're
    /// looked for).
    pub fn init(f: *const Font, tags: []const [4]u8) Kerning {
        var k: Kerning = .{ .font = f };
        if (f.tables.gpos) |t| if (gposLookups(t, tags, &k.lookups)) |n| {
            k.source = .gpos;
            k.count = n;
            return k;
        };
        if (f.tables.kern != null) k.source = .kern_table;
        return k;
    }

    /// The x advance change between `left` and `right`, in font units.
    pub fn pair(k: *const Kerning, left: u16, right: u16) i32 {
        return switch (k.source) {
            .none => 0,
            .gpos => gposPair(k.font.tables.gpos.?, k.lookups[0..k.count], left, right),
            .kern_table => kernTable(k.font.tables.kern.?, left, right),
        };
    }
};

/// The lookups of the `kern` features `table`'s language system for
/// `tags` (`otl.langSys`) names, each once, in lookup order, into `out`;
/// how many. Null when there are none for the script (no `kern` feature
/// in its language system, as HarfBuzz decides): kerning is left to the
/// `kern` table.
fn gposLookups(table: []const u8, tags: []const [4]u8, out: *[max_lookups]u16) ?usize {
    const n = otl.featureLookups(table, tags, &.{"kern".*}, false, out).len;
    return if (n == 0) null else n;
}

/// The pair's kerning through `lookups`: every lookup that has it adds.
fn gposPair(table: []const u8, lookups: []const u16, left: u16, right: u16) i32 {
    const list = sub(table, 0, be(u16, table, 8) orelse return 0) orelse return 0;
    const n = be(u16, list, 0) orelse return 0;
    var total: i32 = 0;
    for (lookups) |index| {
        if (index >= n) continue;
        const lookup = sub(list, 0, be(u16, list, 2 + 2 * @as(usize, index)) orelse continue) orelse continue;
        total += lookupPair(lookup, left, right);
    }
    return total;
}

/// GPOS kerning for text in the script of `tags`, null when the table
/// has no `kern` feature.
fn gpos(table: []const u8, tags: []const [4]u8, left: u16, right: u16) ?i32 {
    var lookups: [max_lookups]u16 = undefined;
    const n = gposLookups(table, tags, &lookups) orelse return null;
    return gposPair(table, lookups[0..n], left, right);
}

/// The first of a lookup's subtables that has the pair (as a shaper
/// applies it); 0 when none does or the lookup isn't pair adjustment.
fn lookupPair(lookup: []const u8, left: u16, right: u16) i32 {
    const kind = be(u16, lookup, 0) orelse return 0;
    const count = be(u16, lookup, 4) orelse return 0;
    for (0..count) |i| {
        var table = sub(lookup, 0, be(u16, lookup, 6 + 2 * i) orelse return 0) orelse continue;
        if (kind == 9) { // ExtensionPos: the real subtable, 32-bit offset away
            if (be(u16, table, 0) != 1 or be(u16, table, 2) != 2) continue;
            table = sub(table, 0, be(u32, table, 4) orelse continue) orelse continue;
        } else if (kind != 2) return 0;
        if (pairPos(table, left, right)) |k| return k;
    }
    return 0;
}

/// A PairPos subtable's x advance change for the pair; null when the
/// subtable doesn't have it.
fn pairPos(table: []const u8, left: u16, right: u16) ?i32 {
    const v = pairValues(table, left, right) orelse return null;
    return xAdvance(v.data, v.first, v.format1);
}

/// Where a pair's two value records are in a PairPos subtable.
pub const PairValues = struct {
    /// The bytes both records are in.
    data: []const u8,
    /// Offsets of the first and second glyph's records in `data`.
    first: usize,
    second: usize,
    /// Their value formats (which fields each has).
    format1: u16,
    format2: u16,
};

/// The value records a PairPos subtable (formats 1 and 2) has for
/// `left` then `right`; null when it doesn't have the pair or can't be
/// read. The records may still run past the end: read them checked.
pub fn pairValues(table: []const u8, left: u16, right: u16) ?PairValues {
    const format = be(u16, table, 0) orelse return null;
    const coverage = sub(table, 0, be(u16, table, 2) orelse return null) orelse return null;
    const index = coverageIndex(coverage, left) orelse return null;
    const vf1 = be(u16, table, 4) orelse return null;
    const vf2 = be(u16, table, 6) orelse return null;
    const size1 = valueSize(vf1);
    const size2 = valueSize(vf2);
    switch (format) {
        1 => {
            const sets = be(u16, table, 8) orelse return null;
            if (index >= sets) return null;
            const set = sub(table, 0, be(u16, table, 10 + 2 * @as(usize, index)) orelse return null) orelse return null;
            const n = be(u16, set, 0) orelse return null;
            const record = 2 + size1 + size2;
            // Records are sorted by second glyph.
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const at = 2 + mid * record;
                const second = be(u16, set, at) orelse return null;
                if (second == right) return .{ .data = set, .first = at + 2, .second = at + 2 + size1, .format1 = vf1, .format2 = vf2 };
                if (second < right) lo = mid + 1 else hi = mid;
            }
            return null;
        },
        2 => {
            const class1 = classOf(sub(table, 0, be(u16, table, 8) orelse return null) orelse return null, left);
            const class2 = classOf(sub(table, 0, be(u16, table, 10) orelse return null) orelse return null, right);
            const count1 = be(u16, table, 12) orelse return null;
            const count2 = be(u16, table, 14) orelse return null;
            if (class1 >= count1 or class2 >= count2) return null;
            const at = 16 + (@as(usize, class1) * count2 + class2) * (size1 + size2);
            return .{ .data = table, .first = at, .second = at + size1, .format1 = vf1, .format2 = vf2 };
        },
        else => return null,
    }
}

/// A value record's size in bytes: two per field its format has.
pub fn valueSize(format: u16) usize {
    return 2 * @as(usize, @popCount(format & 0xff));
}

/// The XAdvance field of the value record at `at`; 0 when it has none.
fn xAdvance(bytes: []const u8, at: usize, format: u16) ?i32 {
    if (format & 0x4 == 0) return if (at + valueSize(format) <= bytes.len) 0 else null;
    return if (be(i16, bytes, at + 2 * @as(usize, @popCount(format & 0x3)))) |v| v else null;
}

/// `kern` table kerning (version 0, format 0, horizontal subtables).
fn kernTable(table: []const u8, left: u16, right: u16) i32 {
    if (be(u16, table, 0) != 0) return 0; // Apple's version 1 is a u32 1.0
    const count = be(u16, table, 2) orelse return 0;
    var at: usize = 4;
    var total: i32 = 0;
    for (0..count) |_| {
        const len = be(u16, table, at + 2) orelse return total;
        const coverage = be(u16, table, at + 4) orelse return total;
        // A subtable's length is a u16: big format 0 subtables overflow it,
        // so take the pairs it says it has, as far as the table goes.
        const n = be(u16, table, at + 6) orelse return total;
        const horizontal = coverage & 0x1 != 0 and coverage & 0x6 == 0 and coverage >> 8 == 0;
        if (horizontal) {
            const key = @as(u32, left) << 16 | right;
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const p = at + 14 + 6 * mid;
                const k = be(u32, table, p) orelse break;
                if (k == key) {
                    const v = be(i16, table, p + 4) orelse break;
                    // Bit 3: this subtable's value replaces the sum so far.
                    total = if (coverage & 0x8 != 0) v else total + v;
                    break;
                }
                if (k < key) lo = mid + 1 else hi = mid;
            }
        }
        if (len < 6) return total;
        at += if (horizontal and coverage >> 8 == 0) @max(len, 14 + 6 * @as(usize, n)) else len;
    }
    return total;
}

const testing = std.testing;

/// Test helper: big-endian bytes, with offsets patched in later.
const Bytes = struct {
    buf: std.ArrayList(u8) = .empty,

    fn u16s(b: *Bytes, vs: []const u16) !void {
        for (vs) |v| try b.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    fn i16s(b: *Bytes, vs: []const i16) !void {
        for (vs) |v| try b.u16s(&.{@bitCast(v)});
    }
    fn u32s(b: *Bytes, vs: []const u32) !void {
        for (vs) |v| try b.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    fn at(b: *const Bytes) u16 {
        return @intCast(b.buf.items.len);
    }
    /// Writes `v` at `pos` (a u16 placeholder).
    fn patch(b: *Bytes, pos: usize, v: usize) void {
        std.mem.writeInt(u16, b.buf.items[pos..][0..2], @intCast(v), .big);
    }
    fn deinit(b: *Bytes) void {
        b.buf.deinit(testing.allocator);
    }
};

/// A GPOS table: features `mark` (lookup 2), `kern` (lookups 0, 1) and
/// another `kern` (lookup 2); script DFLT has the first two, grek the
/// last. Lookup 0: PairPos format 1, coverage [1, 3]: 1+2 → -50, 3+2 →
/// -30 (value format XPlacement|XAdvance, so XAdvance is the second
/// field). Lookup 1: an extension wrapping PairPos format 2: class 1 =
/// glyph 1, second class 1 = glyphs 2..4 → -10. Lookup 2: 1+2 → -999.
fn testGpos(b: *Bytes) !void {
    try b.u16s(&.{ 1, 0, 0, 0, 0 }); // version 1.0, script/feature/lookup lists patched
    // ScriptList: DFLT, grek, each a default LangSys right after.
    const sl = b.at();
    b.patch(4, sl);
    try b.u16s(&.{2});
    try b.buf.appendSlice(testing.allocator, "DFLT");
    try b.u16s(&.{0});
    try b.buf.appendSlice(testing.allocator, "grek");
    try b.u16s(&.{0});
    b.patch(sl + 2 + 4, b.at() - sl);
    try b.u16s(&.{ 4, 0, 0, 0xffff, 2, 0, 1 }); // Script: LangSys at 4, none other; LangSys: features 0, 1
    b.patch(sl + 2 + 6 + 4, b.at() - sl);
    try b.u16s(&.{ 4, 0, 0, 0xffff, 1, 2 }); // features: 2
    // FeatureList: mark, kern, kern.
    const fl = b.at();
    b.patch(6, fl);
    try b.u16s(&.{3});
    for ([_]*const [4]u8{ "mark", "kern", "kern" }) |tag| {
        try b.buf.appendSlice(testing.allocator, tag);
        try b.u16s(&.{0});
    }
    b.patch(fl + 2 + 4, b.at() - fl);
    try b.u16s(&.{ 0, 1, 2 }); // mark: lookup 2
    b.patch(fl + 2 + 6 + 4, b.at() - fl);
    try b.u16s(&.{ 0, 2, 1, 0 }); // kern: lookups 1, 0 (applied in list order either way)
    b.patch(fl + 2 + 12 + 4, b.at() - fl);
    try b.u16s(&.{ 0, 1, 2 }); // grek's kern: lookup 2
    // LookupList.
    const ll = b.at();
    b.patch(8, ll);
    try b.u16s(&.{ 3, 0, 0, 0 });
    const lookups = [_]u16{ 2, 9, 2 };
    for (lookups, 0..) |kind, i| {
        b.patch(ll + 2 + 2 * i, b.at() - ll);
        try b.u16s(&.{ kind, 0, 1, 8 }); // one subtable, right after
        if (kind == 9) {
            try b.u16s(&.{ 1, 2 });
            try b.u32s(&.{8});
            try pairFormat2(b);
        } else try pairFormat1(b, if (i == 0) &.{ -50, -30 } else &.{ -999, -999 });
    }
}

fn pairFormat1(b: *Bytes, values: []const i16) !void {
    const start = b.at();
    try b.u16s(&.{ 1, 0, 0x5, 0, 2, 0, 0 }); // format, coverage, vf1 XPlacement|XAdvance, vf2 none, 2 sets
    for (values, 0..) |v, i| {
        b.patch(start + 10 + 2 * i, b.at() - start);
        // Two pairs, sorted by second glyph; the kerned one second.
        try b.u16s(&.{ 2, 1 });
        try b.i16s(&.{ 7, 0 }); // glyph 1: placement 7, no advance change
        try b.u16s(&.{2});
        try b.i16s(&.{ 99, v }); // glyph 2: placement ignored, advance v
    }
    b.patch(start + 2, b.at() - start);
    try b.u16s(&.{ 1, 2, 1, 3 }); // coverage format 1: glyphs 1, 3
}

fn pairFormat2(b: *Bytes) !void {
    const start = b.at();
    try b.u16s(&.{ 2, 0, 0x4, 0, 0, 0, 2, 2 }); // format, coverage, vf1 XAdvance, vf2, classDefs, 2×2 classes
    try b.i16s(&.{ 0, 0, 0, -10 }); // class1 0: [0, 0]; class1 1: [0, -10]
    b.patch(start + 2, b.at() - start);
    try b.u16s(&.{ 2, 1, 1, 3, 0 }); // coverage format 2: glyphs 1..3
    b.patch(start + 8, b.at() - start);
    try b.u16s(&.{ 1, 1, 1, 1 }); // classDef1 format 1: glyph 1 → 1
    b.patch(start + 10, b.at() - start);
    try b.u16s(&.{ 2, 1, 2, 4, 1 }); // classDef2 format 2: glyphs 2..4 → 1
}

test "GPOS: the kern feature's pair lookups add up, formats 1 and 2, through extensions" {
    var b: Bytes = .{};
    defer b.deinit();
    try testGpos(&b);
    const t = b.buf.items;
    try testing.expectEqual(-60, gpos(t, &.{}, 1, 2)); // -50 (format 1) + -10 (format 2)
    try testing.expectEqual(-30, gpos(t, &.{}, 3, 2)); // format 1 only: 3 is class 0
    try testing.expectEqual(-10, gpos(t, &.{}, 1, 4)); // format 2 only
    try testing.expectEqual(0, gpos(t, &.{}, 2, 1)); // not covered
    try testing.expectEqual(0, gpos(t, &.{}, 1, 1)); // a pair whose advance isn't changed
}

test "GPOS: each script kerns with its own language system's kern features" {
    var b: Bytes = .{};
    defer b.deinit();
    try testGpos(&b);
    const t = b.buf.items;
    try testing.expectEqual(-999, gpos(t, &.{"grek".*}, 1, 2));
    // A script the font doesn't list: DFLT's.
    try testing.expectEqual(-60, gpos(t, &.{"cyrl".*}, 1, 2));
    try testing.expectEqual(-60, gpos(t, &.{ "dev3".*, "dev2".* }, 1, 2));
    // Found once, used for many pairs.
    var font: Font = undefined;
    font.tables = .{ .gpos = t };
    const k: Kerning = .init(&font, &.{"grek".*});
    try testing.expectEqual(-999, k.pair(1, 2));
    try testing.expectEqual(0, k.pair(1, 4));
}

test "GPOS: a kern lookup far down the lookup list counts" {
    // Fonts with many lookups (Noto's complex scripts) kern with lookup
    // 84, 120...: lookups 0..99 here are empty, the kern feature names 100.
    var b: Bytes = .{};
    defer b.deinit();
    try b.u16s(&.{ 1, 0, 10, 30, 0 }); // lookup list patched
    try b.u16s(&.{1}); // ScriptList: DFLT, its default LangSys naming feature 0
    try b.buf.appendSlice(testing.allocator, "DFLT");
    try b.u16s(&.{ 8, 4, 0, 0, 0xffff, 1, 0 });
    try b.u16s(&.{1}); // FeatureList: kern
    try b.buf.appendSlice(testing.allocator, "kern");
    try b.u16s(&.{ 8, 0, 1, 100 }); // feature right after the record: lookup 100
    const ll = b.at();
    b.patch(8, ll);
    try b.u16s(&.{101});
    const first = b.at();
    for (0..101) |_| try b.u16s(&.{0});
    const empty = b.at() - ll;
    try b.u16s(&.{ 1, 0, 0 }); // single adjustment, no subtables
    for (0..100) |i| b.patch(first + 2 * i, empty);
    b.patch(first + 200, b.at() - ll);
    try b.u16s(&.{ 2, 0, 1, 8 });
    try pairFormat1(&b, &.{ -50, -30 });
    try testing.expectEqual(-50, gpos(b.buf.items, &.{}, 1, 2));
}

test "GPOS without a kern feature leaves it to the kern table" {
    var b: Bytes = .{};
    defer b.deinit();
    try b.u16s(&.{ 1, 0, 10, 12, 14, 0, 0, 0 }); // empty script, feature and lookup lists
    try testing.expectEqual(null, gpos(b.buf.items, &.{}, 1, 2));
}

test "a script whose language system has no kern lookups kerns with the kern table" {
    var b: Bytes = .{};
    defer b.deinit();
    try testGpos(&b);
    // DFLT's language system: only `mark` (feature 0); grek keeps its kern.
    const sl = std.mem.readInt(u16, b.buf.items[4..6], .big);
    b.patch(sl + 2 + 12 + 4 + 4, 1);
    var k: Bytes = .{};
    defer k.deinit();
    try k.u16s(&.{ 0, 1, 0, 14 + 6, 0x0001, 1, 0, 0, 0, 1, 2 }); // version 0, one subtable: 1+2
    try k.i16s(&.{-40});
    var font: Font = undefined;
    font.tables = .{ .gpos = b.buf.items, .kern = k.buf.items };
    try testing.expectEqual(-40, Kerning.init(&font, &.{"latn".*}).pair(1, 2));
    // A script with kern lookups keeps to them.
    try testing.expectEqual(-999, Kerning.init(&font, &.{"grek".*}).pair(1, 2));
}

test "kern table: format 0 pairs in horizontal subtables" {
    var b: Bytes = .{};
    defer b.deinit();
    try b.u16s(&.{ 0, 3 }); // version 0, three subtables
    try b.u16s(&.{ 0, 14 + 6 * 2, 0x0001, 2, 0, 0, 0, 1, 2 }); // horizontal, format 0
    try b.i16s(&.{-40});
    try b.u16s(&.{ 5, 6 });
    try b.i16s(&.{20});
    try b.u16s(&.{ 0, 14 + 6, 0x0004 | 0x0001, 1, 0, 0, 0, 1, 2 }); // cross-stream: skipped
    try b.i16s(&.{-7});
    try b.u16s(&.{ 0, 14 + 6, 0x0002 | 0x0001, 1, 0, 0, 0, 1, 2 }); // minimum values: skipped
    try b.i16s(&.{-9});
    try testing.expectEqual(-40, kernTable(b.buf.items, 1, 2));
    try testing.expectEqual(20, kernTable(b.buf.items, 5, 6));
    try testing.expectEqual(0, kernTable(b.buf.items, 2, 1));
}

test "kerning in a real font: Inter tucks A and V, T and o, in" {
    const font = try Font.parse(@import("bundled.zig").sans);
    const A = font.glyphIndex('A');
    const V = font.glyphIndex('V');
    const T = font.glyphIndex('T');
    const o = font.glyphIndex('o');
    try testing.expect(pair(&font, A, V) < 0);
    try testing.expect(pair(&font, T, o) < 0);
    try testing.expectEqual(0, pair(&font, font.glyphIndex('l'), font.glyphIndex('l')));
}

test "malformed kerning data is no kerning, never a crash" {
    var b: Bytes = .{};
    defer b.deinit();
    try testGpos(&b);
    // Every truncation and every single-byte corruption.
    for (0..b.buf.items.len) |n| _ = gpos(b.buf.items[0..n], &.{"grek".*}, 1, 2);
    const copy = try testing.allocator.dupe(u8, b.buf.items);
    defer testing.allocator.free(copy);
    for (0..copy.len) |i| {
        const old = copy[i];
        for ([_]u8{ 0, 1, 0x7f, 0xff }) |v| {
            copy[i] = v;
            _ = gpos(copy, &.{}, 1, 2);
            _ = gpos(copy, &.{}, 3, 4);
            _ = kernTable(copy, 1, 2);
        }
        copy[i] = old;
    }
}
