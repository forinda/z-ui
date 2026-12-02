// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! An OpenType / TrueType font file: table directory, global metrics,
//! character-to-glyph mapping (cmap) and horizontal advances (hmtx).
//!
//! Fonts are untrusted input. Every read is bounds-checked; malformed data
//! is error.InvalidFont at parse time or glyph 0 (.notdef) at lookup time,
//! never an out-of-bounds read. All numbers in the file are big-endian.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/otff
//! (table directory), .../head, .../hhea, .../maxp, .../cmap, .../hmtx

const std = @import("std");

const Font = @This();

/// The whole font file. Borrowed: must outlive the Font.
data: []const u8,
/// Design units per em; glyph coordinates are in these units.
units_per_em: u16,
num_glyphs: u16,
/// Typographic line metrics (hhea), in design units. Descender is negative.
ascender: i16,
descender: i16,
line_gap: i16,
/// loca offsets are u32 (true) or u16 / 2 (false).
long_loca: bool,

num_h_metrics: u16,
hmtx: []const u8,
cmap: Cmap,
/// Tables later stages read; null when absent.
tables: Tables,

pub const Tables = struct {
    glyf: ?[]const u8 = null,
    loca: ?[]const u8 = null,
    cff: ?[]const u8 = null,
    kern: ?[]const u8 = null,
    gpos: ?[]const u8 = null,
    gsub: ?[]const u8 = null,
};

/// The chosen Unicode cmap subtable, already validated to fit its table.
const Cmap = union(enum) {
    none,
    format4: []const u8,
    format12: []const u8,
};

pub const HMetric = struct { advance: u16, lsb: i16 };

pub const Error = error{ InvalidFont, Unsupported };

/// Parses the font in `data` (an .otf or .ttf file). Borrows `data`.
pub fn parse(data: []const u8) Error!Font {
    const version = be(u32, data, 0) orelse return error.InvalidFont;
    switch (version) {
        0x00010000, tagValue("true"), tagValue("OTTO") => {},
        // ponytail: collections (.ttc) unsupported; pick face 0 from the
        // ttcf header's offset table when system fonts need it.
        tagValue("ttcf") => return error.Unsupported,
        else => return error.InvalidFont,
    }
    const num_tables = be(u16, data, 4) orelse return error.InvalidFont;
    if (12 + @as(usize, num_tables) * 16 > data.len) return error.InvalidFont;

    // Every record must point inside the file, whether we use it or not.
    for (0..num_tables) |i| {
        const off = be(u32, data, 12 + i * 16 + 8).?;
        const len = be(u32, data, 12 + i * 16 + 12).?;
        if (@as(u64, off) + len > data.len) return error.InvalidFont;
    }
    const dir = data[12..][0 .. @as(usize, num_tables) * 16];

    const head = findTable(data, dir, "head") orelse return error.InvalidFont;
    const hhea = findTable(data, dir, "hhea") orelse return error.InvalidFont;
    const maxp = findTable(data, dir, "maxp") orelse return error.InvalidFont;
    const hmtx = findTable(data, dir, "hmtx") orelse return error.InvalidFont;

    const units_per_em = be(u16, head, 18) orelse return error.InvalidFont;
    if (units_per_em < 16 or units_per_em > 16384) return error.InvalidFont;
    const loca_format = be(i16, head, 50) orelse return error.InvalidFont;
    const num_glyphs = be(u16, maxp, 4) orelse return error.InvalidFont;
    const num_h_metrics = be(u16, hhea, 34) orelse return error.InvalidFont;
    if (num_glyphs > 0 and (num_h_metrics == 0 or num_h_metrics > num_glyphs)) return error.InvalidFont;
    const hmtx_len = 4 * @as(usize, num_h_metrics) + 2 * @as(usize, num_glyphs - num_h_metrics);
    if (hmtx.len < hmtx_len) return error.InvalidFont;

    return .{
        .data = data,
        .units_per_em = units_per_em,
        .num_glyphs = num_glyphs,
        .ascender = be(i16, hhea, 4) orelse return error.InvalidFont,
        .descender = be(i16, hhea, 6) orelse return error.InvalidFont,
        .line_gap = be(i16, hhea, 8) orelse return error.InvalidFont,
        .long_loca = loca_format == 1,
        .num_h_metrics = num_h_metrics,
        .hmtx = hmtx,
        .cmap = if (findTable(data, dir, "cmap")) |c| pickCmap(c) else .none,
        .tables = .{
            .glyf = findTable(data, dir, "glyf"),
            .loca = findTable(data, dir, "loca"),
            .cff = findTable(data, dir, "CFF "),
            .kern = findTable(data, dir, "kern"),
            .gpos = findTable(data, dir, "GPOS"),
            .gsub = findTable(data, dir, "GSUB"),
        },
    };
}

/// Glyph for a Unicode code point; 0 (.notdef) when the font has none.
pub fn glyphIndex(f: *const Font, cp: u21) u16 {
    const g: u32 = switch (f.cmap) {
        .none => 0,
        .format4 => |t| format4Lookup(t, cp),
        .format12 => |t| format12Lookup(t, cp),
    };
    return if (g < f.num_glyphs) @intCast(g) else 0;
}

/// Advance width and left side bearing of a glyph, in design units.
/// Glyphs past the last long metric share its advance (monospace fonts
/// store a single one).
pub fn hMetric(f: *const Font, glyph: u16) HMetric {
    if (glyph >= f.num_glyphs) return .{ .advance = 0, .lsb = 0 };
    const nh = f.num_h_metrics;
    if (glyph < nh) return .{ .advance = be(u16, f.hmtx, 4 * @as(usize, glyph)).?, .lsb = be(i16, f.hmtx, 4 * @as(usize, glyph) + 2).? };
    return .{
        .advance = be(u16, f.hmtx, 4 * @as(usize, nh - 1)).?,
        .lsb = be(i16, f.hmtx, 4 * @as(usize, nh) + 2 * @as(usize, glyph - nh)).?,
    };
}

/// Picks the best Unicode subtable: format 12 (all planes) over format 4
/// (BMP only). Subtables that don't fit their table are skipped.
fn pickCmap(cmap: []const u8) Cmap {
    const n = be(u16, cmap, 2) orelse return .none;
    var best: Cmap = .none;
    for (0..n) |i| {
        const rec = 4 + i * 8;
        const platform = be(u16, cmap, rec) orelse return best;
        const encoding = be(u16, cmap, rec + 2) orelse return best;
        const off = be(u32, cmap, rec + 4) orelse return best;
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (!unicode or off >= cmap.len) continue;
        const sub = cmap[off..];
        switch (be(u16, sub, 0) orelse continue) {
            4 => {
                const len = be(u16, sub, 2) orelse continue;
                const seg_x2 = be(u16, sub, 6) orelse continue;
                if (len > sub.len or seg_x2 % 2 != 0 or 16 + 4 * @as(usize, seg_x2) > len) continue;
                if (best == .none) best = .{ .format4 = sub[0..len] };
            },
            12 => {
                const len = be(u32, sub, 4) orelse continue;
                const groups = be(u32, sub, 12) orelse continue;
                if (len > sub.len or 16 + @as(u64, groups) * 12 > len) continue;
                best = .{ .format12 = sub[0..len] };
            },
            else => {},
        }
    }
    return best;
}

/// Format 4: segments of consecutive code points, binary searched by end.
fn format4Lookup(t: []const u8, cp: u21) u32 {
    if (cp > 0xffff) return 0;
    const seg_count = be(u16, t, 6).? / 2;
    const ends = 14;
    const starts = ends + 2 * @as(usize, seg_count) + 2; // skip reservedPad
    const deltas = starts + 2 * @as(usize, seg_count);
    const range_offsets = deltas + 2 * @as(usize, seg_count);

    // First segment whose end >= cp.
    var lo: usize = 0;
    var hi: usize = seg_count;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (be(u16, t, ends + 2 * mid).? < cp) lo = mid + 1 else hi = mid;
    }
    if (lo == seg_count) return 0;
    const start = be(u16, t, starts + 2 * lo).?;
    if (cp < start) return 0;
    const delta = be(u16, t, deltas + 2 * lo).?;
    const ro_pos = range_offsets + 2 * lo;
    const ro = be(u16, t, ro_pos).?;
    if (ro == 0) return (cp +% delta) & 0xffff;
    // idRangeOffset is relative to its own position in the table.
    const g = be(u16, t, ro_pos + ro + 2 * (cp - start)) orelse return 0;
    return if (g == 0) 0 else (g +% delta) & 0xffff;
}

/// Format 12: sorted groups of (start, end, first glyph).
fn format12Lookup(t: []const u8, cp: u21) u32 {
    const n = be(u32, t, 12).?;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const g = 16 + 12 * mid;
        const first = be(u32, t, g).?;
        const last = be(u32, t, g + 4).?;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else {
            return be(u32, t, g + 8).? + (cp - first);
        }
    }
    return 0;
}

fn findTable(data: []const u8, dir: []const u8, comptime name: *const [4]u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 16 <= dir.len) : (i += 16) {
        if (!std.mem.eql(u8, dir[i..][0..4], name)) continue;
        const off = be(u32, dir, i + 8).?;
        const len = be(u32, dir, i + 12).?;
        return data[off..][0..len]; // bounds checked in parse
    }
    return null;
}

fn tagValue(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

/// Big-endian read at `off`, or null if it would run past the end.
fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;

/// Test helper: builds a font file in memory, big-endian, table by table.
const TestFont = struct {
    buf: std.ArrayList(u8) = .empty,

    fn u16be(t: *TestFont, v: u16) !void {
        try t.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    fn u32be(t: *TestFont, v: u32) !void {
        try t.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    fn i16be(t: *TestFont, v: i16) !void {
        try t.u16be(@bitCast(v));
    }
    fn zeros(t: *TestFont, n: usize) !void {
        try t.buf.appendNTimes(testing.allocator, 0, n);
    }

    /// cmap format 4 subtable: 'A'..'C' -> 1..3 by delta, U+03B1..U+03B2
    /// -> 7, 5 through glyphIdArray, plus the required 0xFFFF end segment.
    fn cmap4(t: *TestFont) !void {
        const start = t.buf.items.len;
        const seg_count = 3;
        try t.u16be(4); // format
        try t.u16be(0); // length, patched below
        try t.u16be(0); // language
        try t.u16be(seg_count * 2);
        try t.u16be(4); // searchRange (unused by us)
        try t.u16be(1); // entrySelector
        try t.u16be(2); // rangeShift
        for ([_]u16{ 'C', 0x3b2, 0xffff }) |v| try t.u16be(v); // endCode
        try t.u16be(0); // reservedPad
        for ([_]u16{ 'A', 0x3b1, 0xffff }) |v| try t.u16be(v); // startCode
        for ([_]i16{ 1 - 'A', 0, 1 }) |v| try t.i16be(v); // idDelta
        // idRangeOffset: segment 1 points into glyphIdArray, which starts
        // right after this array: 2 entries away, = 4 bytes.
        for ([_]u16{ 0, 4, 0 }) |v| try t.u16be(v);
        for ([_]u16{ 7, 5 }) |v| try t.u16be(v); // glyphIdArray
        const len: u16 = @intCast(t.buf.items.len - start);
        std.mem.writeInt(u16, t.buf.items[start + 2 ..][0..2], len, .big);
    }

    /// cmap format 12 subtable: U+1F600..U+1F601 -> 3..4.
    fn cmap12(t: *TestFont) !void {
        try t.u16be(12);
        try t.u16be(0);
        try t.u32be(16 + 12); // length
        try t.u32be(0); // language
        try t.u32be(1); // numGroups
        for ([_]u32{ 0x1f600, 0x1f601, 3 }) |v| try t.u32be(v);
    }

    /// A whole font: 8 glyphs, 2 hmtx long metrics, units per em 1000.
    fn build(t: *TestFont, format12: bool) ![]u8 {
        const tags = [_]*const [4]u8{ "cmap", "head", "hhea", "hmtx", "maxp" };
        try t.u32be(0x00010000); // TrueType outlines
        try t.u16be(tags.len);
        try t.zeros(6); // searchRange, entrySelector, rangeShift
        const dir = t.buf.items.len;
        try t.zeros(16 * tags.len); // records, filled in as tables are written
        for (tags, 0..) |tag, i| {
            const off = t.buf.items.len;
            if (std.mem.eql(u8, tag, "cmap")) {
                try t.u16be(0);
                try t.u16be(1); // one encoding record
                try t.u16be(3); // platform: Windows
                try t.u16be(if (format12) 10 else 1); // full Unicode or BMP
                try t.u32be(12); // subtable right after the record
                if (format12) try t.cmap12() else try t.cmap4();
            } else if (std.mem.eql(u8, tag, "head")) {
                try t.zeros(12);
                try t.u32be(0x5f0f3cf5); // magicNumber
                try t.u16be(0); // flags
                try t.u16be(1000); // unitsPerEm
                try t.zeros(50 - 20);
                try t.i16be(1); // indexToLocFormat: long
                try t.i16be(0); // glyphDataFormat
            } else if (std.mem.eql(u8, tag, "hhea")) {
                try t.u32be(0x00010000);
                try t.i16be(800); // ascender
                try t.i16be(-200); // descender
                try t.i16be(90); // lineGap
                try t.zeros(34 - 10);
                try t.u16be(2); // numberOfHMetrics
            } else if (std.mem.eql(u8, tag, "hmtx")) {
                try t.u16be(500); // glyph 0 advance
                try t.i16be(10);
                try t.u16be(600); // glyph 1 advance (and all after)
                try t.i16be(20);
                for (0..6) |g| try t.i16be(@intCast(30 + g)); // lsb for glyphs 2..7
            } else if (std.mem.eql(u8, tag, "maxp")) {
                try t.u32be(0x00005000); // version 0.5
                try t.u16be(8); // numGlyphs
            }
            const len = t.buf.items.len - off;
            const rec = t.buf.items[dir + 16 * i ..][0..16];
            @memcpy(rec[0..4], tag);
            std.mem.writeInt(u32, rec[8..12], @intCast(off), .big);
            std.mem.writeInt(u32, rec[12..16], @intCast(len), .big);
            while (t.buf.items.len % 4 != 0) try t.buf.append(testing.allocator, 0);
        }
        return t.buf.items;
    }

    fn deinit(t: *TestFont) void {
        t.buf.deinit(testing.allocator);
    }
};

test "parses global metrics" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(1000, f.units_per_em);
    try testing.expectEqual(8, f.num_glyphs);
    try testing.expectEqual(800, f.ascender);
    try testing.expectEqual(-200, f.descender);
    try testing.expectEqual(90, f.line_gap);
    try testing.expect(f.long_loca);
}

test "cmap format 4 maps by delta and through glyphIdArray" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(1, f.glyphIndex('A'));
    try testing.expectEqual(3, f.glyphIndex('C'));
    try testing.expectEqual(7, f.glyphIndex(0x3b1));
    try testing.expectEqual(5, f.glyphIndex(0x3b2));
    try testing.expectEqual(0, f.glyphIndex('D')); // unmapped: .notdef
    try testing.expectEqual(0, f.glyphIndex(0x1f600)); // beyond the BMP
}

test "cmap format 12 maps beyond the BMP" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(true));
    try testing.expectEqual(3, f.glyphIndex(0x1f600));
    try testing.expectEqual(4, f.glyphIndex(0x1f601));
    try testing.expectEqual(0, f.glyphIndex(0x1f602));
}

test "hmtx advances repeat the last long metric" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(Font.HMetric{ .advance = 500, .lsb = 10 }, f.hMetric(0));
    try testing.expectEqual(Font.HMetric{ .advance = 600, .lsb = 20 }, f.hMetric(1));
    try testing.expectEqual(Font.HMetric{ .advance = 600, .lsb = 35 }, f.hMetric(7));
    try testing.expectEqual(Font.HMetric{ .advance = 0, .lsb = 0 }, f.hMetric(8)); // out of range
}

test "rejects what is not a font" {
    try testing.expectError(error.InvalidFont, Font.parse("hello, world"));
    var ttc = "ttcf".* ++ @as([8]u8, @splat(0));
    try testing.expectError(error.Unsupported, Font.parse(&ttc));
}

test "every truncation is rejected or safe, never a crash" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    for (0..data.len) |n| {
        const f = Font.parse(data[0..n]) catch continue;
        // If it parsed, lookups must stay in bounds.
        _ = f.glyphIndex('A');
        _ = f.glyphIndex(0x3b1);
        _ = f.hMetric(7);
    }
}

test "corrupt offsets are rejected" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    // Point the first table record (cmap) past the end of the file.
    std.mem.writeInt(u32, data[12 + 8 ..][0..4], @intCast(data.len + 100), .big);
    try testing.expectError(error.InvalidFont, Font.parse(data));
}
