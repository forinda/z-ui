// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! UTF-8 decoding that never fails. Files opened in the editor may hold
//! any bytes; invalid sequences decode to U+FFFD, one replacement per
//! "maximal subpart" (the longest prefix that could start a valid
//! sequence), as the Unicode Standard recommends and browsers do.
//!
//! Spec: Unicode Standard ch. 3.9 (Table 3-7, well-formed byte sequences;
//! "U+FFFD Substitution of Maximal Subparts").

const std = @import("std");

/// U+FFFD REPLACEMENT CHARACTER, decoded in place of invalid bytes.
pub const replacement: u21 = 0xFFFD;

/// A code point and how many bytes it took (1-4).
pub const Decoded = struct { cp: u21, len: u3 };

/// Decodes the code point at the start of `bytes` (which must not be
/// empty). Invalid or truncated sequences give `replacement` with the
/// length of the maximal subpart, so decoding always makes progress.
pub fn decode(bytes: []const u8) Decoded {
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    // Continuation count and the allowed range of the second byte
    // (Table 3-7 excludes overlongs, surrogates and > U+10FFFF there).
    const need: u3, const lo: u8, const hi: u8, const mask: u8 = switch (b0) {
        0xC2...0xDF => .{ 1, 0x80, 0xBF, 0x1F },
        0xE0 => .{ 2, 0xA0, 0xBF, 0x0F },
        0xE1...0xEC, 0xEE, 0xEF => .{ 2, 0x80, 0xBF, 0x0F },
        0xED => .{ 2, 0x80, 0x9F, 0x0F },
        0xF0 => .{ 3, 0x90, 0xBF, 0x07 },
        0xF1...0xF3 => .{ 3, 0x80, 0xBF, 0x07 },
        0xF4 => .{ 3, 0x80, 0x8F, 0x07 },
        else => return .{ .cp = replacement, .len = 1 },
    };
    var cp: u21 = b0 & mask;
    var k: u3 = 1;
    while (k <= need) : (k += 1) {
        if (k >= bytes.len) return .{ .cp = replacement, .len = k };
        const c = bytes[k];
        const min: u8 = if (k == 1) lo else 0x80;
        const max: u8 = if (k == 1) hi else 0xBF;
        if (c < min or c > max) return .{ .cp = replacement, .len = k };
        cp = cp << 6 | (c & 0x3F);
    }
    return .{ .cp = cp, .len = need + 1 };
}

/// Code points of `bytes`, with invalid sequences as `replacement`.
pub const Iterator = struct {
    bytes: []const u8,
    /// Byte offset of the next code point.
    i: usize = 0,

    /// The next code point (U+FFFD for each maximal malformed subpart), or null at the end.
    pub fn next(it: *Iterator) ?u21 {
        if (it.i >= it.bytes.len) return null;
        const d = decode(it.bytes[it.i..]);
        it.i += d.len;
        return d.cp;
    }
};

const testing = std.testing;

fn decodeAll(bytes: []const u8, out: []u21) []u21 {
    var it: Iterator = .{ .bytes = bytes };
    var n: usize = 0;
    while (it.next()) |cp| : (n += 1) out[n] = cp;
    return out[0..n];
}

test "valid sequences of every length" {
    var buf: [8]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{ 'a', 0xE9, 0x20AC, 0x1F600 }, decodeAll("a\u{E9}\u{20AC}\u{1F600}", &buf));
    try testing.expectEqual(Decoded{ .cp = 0x1F600, .len = 4 }, decode("\u{1F600}"));
}

test "invalid bytes become one U+FFFD per maximal subpart" {
    var buf: [16]u21 = undefined;
    const r = replacement;
    // Lone continuation, overlong 2-byte, surrogate, above U+10FFFF:
    // each byte is its own subpart.
    try testing.expectEqualSlices(u21, &.{ r, 'a' }, decodeAll("\x80a", &buf));
    try testing.expectEqualSlices(u21, &.{ r, r }, decodeAll("\xC0\xAF", &buf));
    try testing.expectEqualSlices(u21, &.{ r, r, r }, decodeAll("\xED\xA0\x80", &buf));
    try testing.expectEqualSlices(u21, &.{ r, r, r, r }, decodeAll("\xF4\x90\x80\x80", &buf));
    // Truncated sequences: the valid prefix is one subpart.
    try testing.expectEqualSlices(u21, &.{ r, 'a' }, decodeAll("\xE2\x82a", &buf));
    try testing.expectEqualSlices(u21, &.{r}, decodeAll("\xF0\x9F\x98", &buf));
    // Unicode's own example (Table 3-8).
    try testing.expectEqualSlices(u21, &.{ 0x61, r, r, r, 0x62, r, 0x63, r, r, 0x64 }, decodeAll("\x61\xF1\x80\x80\xE1\x80\xC2\x62\x80\x63\x80\xBF\x64", &buf));
}

test "every input decodes without reading out of bounds" {
    var prng: std.Random.DefaultPrng = .init(38);
    var bytes: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&bytes);
        var i: usize = 0;
        while (i < bytes.len) i += decode(bytes[i..]).len; // always >= 1
        try testing.expectEqual(bytes.len, i);
    }
}
