// SPDX-License-Identifier: MIT

//! Font names from the OpenType `name` table: family ("JetBrains Mono")
//! and style ("Regular", "Bold Italic"), for listing and choosing fonts.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/name
//!
//! The table holds records (platform, encoding, language, name id) that
//! point into a string pool. The same name usually appears several
//! times: Windows records in UTF-16BE, older Mac records in Mac Roman.
//! We prefer Windows US English, then any Windows or Unicode-platform
//! record, then Mac Roman. Strings come out as UTF-8 in a caller buffer.
//!
//! Untrusted input: a record that points outside the table is skipped.

const std = @import("std");

/// Name ids we read (the spec defines more).
pub const Id = enum(u16) {
    family = 1,
    subfamily = 2,
    /// "Typographic family": groups more than four styles under one name
    /// (fonts set it when id 1 is "Inter Medium" and this is "Inter").
    typographic_family = 16,
    typographic_subfamily = 17,
    _,
};

/// Name `id` as UTF-8 in `buf`, or null if the table has none. Truncated
/// (at a character boundary) if `buf` is too small.
pub fn get(table: []const u8, id: Id, buf: []u8) ?[]const u8 {
    const count = be16At(table, 2) orelse return null;
    const storage = be16At(table, 4) orelse return null;
    var best: ?[]const u8 = null;
    var best_rank: u8 = 0;
    var best_utf16 = false;
    for (0..count) |i| {
        const rec = 6 + i * 12;
        const platform = be16At(table, rec) orelse return null;
        const encoding = be16At(table, rec + 2) orelse return null;
        const language = be16At(table, rec + 4) orelse return null;
        const name_id = be16At(table, rec + 6) orelse return null;
        const len = be16At(table, rec + 8) orelse return null;
        const off = be16At(table, rec + 10) orelse return null;
        if (name_id != @backingInt(id)) continue;
        const start = @as(usize, storage) + off;
        if (start > table.len or table.len - start < len) continue;
        // Higher is better; 0 means an encoding we can't read.
        const rank: u8 = switch (platform) {
            3 => if (encoding != 1 and encoding != 10) 0 else if (language == 0x409) 4 else 3,
            0 => 2,
            1 => if (encoding == 0) 1 else 0,
            else => 0,
        };
        if (rank > best_rank) {
            best_rank = rank;
            best = table[start..][0..len];
            best_utf16 = platform != 1;
        }
    }
    const bytes = best orelse return null;
    return if (best_utf16) fromUtf16be(bytes, buf) else fromMacRoman(bytes, buf);
}

fn fromUtf16be(bytes: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 2 <= bytes.len) {
        const hi = std.mem.readInt(u16, bytes[i..][0..2], .big);
        i += 2;
        var cp: u21 = hi;
        if (hi >= 0xd800 and hi < 0xdc00) {
            const lo = if (i + 2 <= bytes.len) std.mem.readInt(u16, bytes[i..][0..2], .big) else 0;
            if (lo >= 0xdc00 and lo < 0xe000) {
                cp = 0x10000 + (@as(u21, hi - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            } else cp = 0xfffd;
        } else if (hi >= 0xdc00 and hi < 0xe000) cp = 0xfffd;
        n = put(buf, n, cp) orelse break;
    }
    return buf[0..n];
}

/// Mac Roman (#377): ASCII, then `mac_roman_high` (Apple's mapping,
/// ROMAN.TXT: 0xDB the euro, 0xF0 the Apple logo in the private use area).
fn fromMacRoman(bytes: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (bytes) |c| n = put(buf, n, if (c < 0x80) c else mac_roman_high[c - 0x80]) orelse break;
    return buf[0..n];
}

/// Mac Roman's 0x80 to 0xFF as code points.
const mac_roman_high = [128]u21{
    0x00c4, 0x00c5, 0x00c7, 0x00c9, 0x00d1, 0x00d6, 0x00dc, 0x00e1,
    0x00e0, 0x00e2, 0x00e4, 0x00e3, 0x00e5, 0x00e7, 0x00e9, 0x00e8,
    0x00ea, 0x00eb, 0x00ed, 0x00ec, 0x00ee, 0x00ef, 0x00f1, 0x00f3,
    0x00f2, 0x00f4, 0x00f6, 0x00f5, 0x00fa, 0x00f9, 0x00fb, 0x00fc,
    0x2020, 0x00b0, 0x00a2, 0x00a3, 0x00a7, 0x2022, 0x00b6, 0x00df,
    0x00ae, 0x00a9, 0x2122, 0x00b4, 0x00a8, 0x2260, 0x00c6, 0x00d8,
    0x221e, 0x00b1, 0x2264, 0x2265, 0x00a5, 0x00b5, 0x2202, 0x2211,
    0x220f, 0x03c0, 0x222b, 0x00aa, 0x00ba, 0x03a9, 0x00e6, 0x00f8,
    0x00bf, 0x00a1, 0x00ac, 0x221a, 0x0192, 0x2248, 0x2206, 0x00ab,
    0x00bb, 0x2026, 0x00a0, 0x00c0, 0x00c3, 0x00d5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201c, 0x201d, 0x2018, 0x2019, 0x00f7, 0x25ca,
    0x00ff, 0x0178, 0x2044, 0x20ac, 0x2039, 0x203a, 0xfb01, 0xfb02,
    0x2021, 0x00b7, 0x201a, 0x201e, 0x2030, 0x00c2, 0x00ca, 0x00c1,
    0x00cb, 0x00c8, 0x00cd, 0x00ce, 0x00cf, 0x00cc, 0x00d3, 0x00d4,
    0xf8ff, 0x00d2, 0x00da, 0x00db, 0x00d9, 0x0131, 0x02c6, 0x02dc,
    0x00af, 0x02d8, 0x02d9, 0x02da, 0x00b8, 0x02dd, 0x02db, 0x02c7,
};

/// Appends `cp` as UTF-8 at buf[n..]; null if it doesn't fit.
fn put(buf: []u8, n: usize, cp: u21) ?usize {
    var tmp: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &tmp) catch std.unicode.utf8Encode(0xfffd, &tmp) catch unreachable;
    if (buf.len - n < len) return null;
    @memcpy(buf[n..][0..len], tmp[0..len]);
    return n + len;
}

fn be16At(bytes: []const u8, off: usize) ?u16 {
    if (off > bytes.len or bytes.len - off < 2) return null;
    return std.mem.readInt(u16, bytes[off..][0..2], .big);
}

/// The family to list the font under: typographic family, else family.
pub fn family(table: []const u8, buf: []u8) ?[]const u8 {
    return get(table, .typographic_family, buf) orelse get(table, .family, buf);
}

/// The style within the family: typographic subfamily, else subfamily.
pub fn style(table: []const u8, buf: []u8) ?[]const u8 {
    return get(table, .typographic_subfamily, buf) orelse get(table, .subfamily, buf);
}

const testing = std.testing;

/// Builds a name table from records whose strings are given ready-encoded.
const Rec = struct { platform: u16, encoding: u16, language: u16, id: u16, bytes: []const u8 };

fn buildTable(comptime recs: []const Rec) []const u8 {
    comptime {
        const header = 6 + 12 * recs.len;
        var out: []const u8 = &(be16(0) ++ be16(recs.len) ++ be16(header));
        var pool: []const u8 = "";
        for (recs) |r| {
            out = out ++ be16(r.platform) ++ be16(r.encoding) ++ be16(r.language) ++ be16(r.id) ++ be16(r.bytes.len) ++ be16(pool.len);
            pool = pool ++ r.bytes;
        }
        return out ++ pool;
    }
}

fn be16(v: u16) [2]u8 {
    return .{ @intCast(v >> 8), @intCast(v & 0xff) };
}

/// ASCII as UTF-16BE.
fn utf16(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (s) |c| out = out ++ &[_]u8{ 0, c };
        return out;
    }
}

const sample = buildTable(&.{
    .{ .platform = 1, .encoding = 0, .language = 0, .id = 1, .bytes = "Mac Name" },
    .{ .platform = 3, .encoding = 1, .language = 0x407, .id = 1, .bytes = utf16("Deutsch") },
    .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 1, .bytes = utf16("Test Sans") },
    .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 2, .bytes = utf16("Regular") },
});

test "prefers Windows US English over other languages and Mac Roman" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Test Sans", get(sample, .family, &buf).?);
    try testing.expectEqualStrings("Regular", get(sample, .subfamily, &buf).?);
    try testing.expectEqual(null, get(sample, .typographic_family, &buf));
}

test "family and style prefer the typographic names" {
    const t = comptime buildTable(&.{
        .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 1, .bytes = utf16("Inter Medium") },
        .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 2, .bytes = utf16("Regular") },
        .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 16, .bytes = utf16("Inter") },
        .{ .platform = 3, .encoding = 1, .language = 0x409, .id = 17, .bytes = utf16("Medium") },
    });
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Inter", family(t, &buf).?);
    try testing.expectEqualStrings("Medium", style(t, &buf).?);
    try testing.expectEqualStrings("Test Sans", family(sample, &buf).?);
}

test "Mac Roman names are read when nothing else is there" {
    // #377: the whole of Mac Roman, Apple's mapping (0xDB the euro).
    const t = comptime buildTable(&.{.{ .platform = 1, .encoding = 0, .language = 0, .id = 1, .bytes = "Caf\x8e \x80\xa7\xdb\xf0\xff" }});
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Café Äß€\u{F8FF}ˇ", get(t, .family, &buf).?);
}

test "UTF-16 surrogate pairs and lone surrogates" {
    const t = comptime buildTable(&.{.{ .platform = 3, .encoding = 1, .language = 0x409, .id = 1, .bytes = "\x00A\xd8\x3d\xde\x00\xd8\x00\x00B" }});
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("A\u{1F600}\u{FFFD}B", get(t, .family, &buf).?);
}

test "a small buffer truncates at a character boundary" {
    const t = comptime buildTable(&.{.{ .platform = 3, .encoding = 1, .language = 0x409, .id = 1, .bytes = "\x00a\x00\xe9" }}); // "aé"
    var buf: [2]u8 = undefined;
    try testing.expectEqualStrings("a", get(t, .family, &buf).?);
}

test "records pointing outside the table are skipped" {
    var t = sample[0..].*;
    // Point the en-US family record (third, at 6 + 24) past the end.
    t[6 + 24 + 10] = 0x7f;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Deutsch", get(&t, .family, &buf).?);
}

test "every truncated table is safe" {
    var buf: [64]u8 = undefined;
    for (0..sample.len) |n| {
        _ = family(sample[0..n], &buf);
        _ = style(sample[0..n], &buf);
    }
}
