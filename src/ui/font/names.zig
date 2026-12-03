// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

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
        if (name_id != @intFromEnum(id)) continue;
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

/// ponytail: only the ASCII half of Mac Roman; the other 128 characters
/// become U+FFFD. Add the table if old Mac-only fonts show up mangled.
fn fromMacRoman(bytes: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (bytes) |c| n = put(buf, n, if (c < 0x80) c else 0xfffd) orelse break;
    return buf[0..n];
}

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
    const t = comptime buildTable(&.{.{ .platform = 1, .encoding = 0, .language = 0, .id = 1, .bytes = "Old \x80" }});
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Old \u{FFFD}", get(t, .family, &buf).?);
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
