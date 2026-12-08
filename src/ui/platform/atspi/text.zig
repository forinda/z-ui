// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Text as AT-SPI counts it: offsets are characters (code points), zui's
//! text is UTF-8 bytes. A screen reader asks for "characters 4 to 9" or
//! "the word at character 7"; these functions turn those into byte
//! ranges and back.
//!
//! A character is a valid UTF-8 sequence; any other byte (and a nul) is
//! one character on its own, the U+FFFD the bridge sends in its place
//! (`Bridge.validated`), so offsets agree with the text sent.
//!
//! Every function here is linear in the text at most: a megabyte
//! document costs a pass, never a pass per character.
//!
//! Spec: https://gitlab.gnome.org/GNOME/at-spi2-core/-/blob/main/xml/Text.xml
//! (`GetStringAtOffset` and its granularities).

const std = @import("std");
const semantics = @import("../../core/semantics.zig");
const category = @import("../../text/category.zig");

/// What `GetStringAtOffset` takes a piece of text by
/// (`AtspiTextGranularity`).
pub const Granularity = enum(u32) { char, word, sentence, line, paragraph };

/// Whether a node of `role` has AT-SPI's Text interface: text to read
/// by characters, words and lines.
pub fn hasText(role: semantics.Role) bool {
    return switch (role) {
        .label, .text_input, .password_input, .document, .status, .alert, .tooltip => true,
        else => false,
    };
}

/// Whether the text of a node of `role` is its value (a field's), not
/// its label.
pub fn isField(role: semantics.Role) bool {
    return role == .text_input or role == .password_input or role == .document;
}

/// Whether node `n`'s text is its value: a field's (`isField`), or an
/// editable combobox's (one with a caret).
pub fn isFieldNode(n: semantics.Node) bool {
    return isField(n.role) or (n.role == .combobox and n.caret != null);
}

/// Whether node `n` has AT-SPI's Text interface: its role's
/// (`hasText`), or an editable combobox.
pub fn hasTextNode(n: semantics.Node) bool {
    return hasText(n.role) or isFieldNode(n);
}

/// The text a node's Text interface reads: a field's value, else its
/// label.
pub fn of(n: semantics.Node) []const u8 {
    return if (isFieldNode(n)) n.value else n.label;
}

/// Bytes the character at byte `i` of `s` takes: a valid sequence's
/// length, else 1.
pub fn charLen(s: []const u8, i: usize) usize {
    if (s[i] < 0x80) return 1;
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return 1;
    if (i + len > s.len) return 1;
    _ = std.unicode.utf8Decode(s[i..][0..len]) catch return 1;
    return len;
}

/// The code point at byte `i`: U+FFFD for a byte that isn't one (and
/// for a nul, as the bridge sends it).
pub fn codePoint(s: []const u8, i: usize) u21 {
    if (s[i] == 0) return 0xFFFD;
    if (s[i] < 0x80) return s[i];
    const len = charLen(s, i);
    if (len == 1) return 0xFFFD;
    return std.unicode.utf8Decode(s[i..][0..len]) catch unreachable; // charLen decoded it
}

/// Characters in `s`.
pub fn count(s: []const u8) usize {
    return charsTo(s, s.len);
}

/// Characters that start before byte `end` of `s` (a byte within a
/// character counts it).
pub fn charsTo(s: []const u8, end: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    const stop = @min(end, s.len);
    while (i < stop) : (n += 1) i += charLen(s, i);
    return n;
}

/// The bytes of characters `from`..`to` of `s`, `to` cut to the text's
/// end; null if `from` is past it.
pub fn span(s: []const u8, from: usize, to: usize) ?[2]usize {
    var i: usize = 0;
    var n: usize = 0;
    var start: ?usize = null;
    while (true) : (n += 1) {
        if (n == from) start = i;
        if (n >= to and start != null) return .{ start.?, i };
        if (i >= s.len) return if (start) |a| .{ a, s.len } else null;
        i += charLen(s, i);
    }
}

/// The byte where character `k` of `s` starts; `s.len` for the end
/// (`count`); null past it.
pub fn byteOf(s: []const u8, k: usize) ?usize {
    const r = span(s, k, k) orelse return null;
    return r[0];
}

/// The piece of `s` holding byte `at` (a character's start, or `s.len`)
/// by `g`, as bytes, as `GetStringAtOffset` gives it: the character
/// there; the word (sentence) from its start at or before `at` to the
/// next one's start; the line from after the newline before `at` to
/// after the next one. A word starts at a letter, mark or digit after
/// anything else; a sentence after `.`, `!` or `?` and a space.
// ponytail: lines are paragraphs (newlines), not the lines text wraps
// to: the bridge has no layout. Words and sentences are found within
// their paragraph, as a simple scan, not UAX #29: a word at a paragraph's
// end reaches its newline rather than the next paragraph's first word.
pub fn at(s: []const u8, pos: usize, g: Granularity) [2]usize {
    const b = @min(pos, s.len);
    const line_start = if (std.mem.findScalarLast(u8, s[0..b], '\n')) |n| n + 1 else 0;
    const line_end = if (std.mem.findScalarPos(u8, s, b, '\n')) |n| n + 1 else s.len;
    switch (g) {
        .char => return .{ b, if (b < s.len) b + charLen(s, b) else b },
        .line, .paragraph => return .{ line_start, line_end },
        .word, .sentence => {},
    }
    var start = line_start;
    var i = line_start;
    var prev_word = false;
    var stop = false; // a sentence's end mark seen
    var gap = false; // and a space after it
    while (i < line_end) {
        const cp = codePoint(s, i);
        const word = isWord(cp);
        const space = cp < 0x80 and std.ascii.isWhitespace(@intCast(cp));
        const starts = if (g == .word) word and !prev_word else gap and !space;
        if (starts and i > line_start) {
            if (i > b) return .{ start, i };
            start = i;
        }
        prev_word = word;
        if (gap and !space) {
            gap = false;
            stop = false;
        }
        if (cp == '.' or cp == '!' or cp == '?') {
            stop = true;
        } else if (space) {
            if (stop) gap = true;
        } else stop = false;
        i += charLen(s, i);
    }
    return .{ start, line_end };
}

/// Where `old` and `new` differ: bytes `prefix` and `suffix` long are the
/// same at their start and end (not overlapping), both on character
/// boundaries of valid UTF-8. What was removed is
/// `old[prefix .. old.len - suffix]`, what was put `new[prefix ..
/// new.len - suffix]`.
pub fn change(old: []const u8, new: []const u8) struct { prefix: usize, suffix: usize } {
    const most = @min(old.len, new.len);
    var p: usize = 0;
    while (p < most and old[p] == new[p]) p += 1;
    // Not inside a character (the bytes before `p` are the same in
    // both, so are their boundaries): back to its first byte.
    while (p > 0 and ((p < old.len and isContinuation(old[p])) or (p < new.len and isContinuation(new[p])))) p -= 1;
    var q: usize = 0;
    while (q < most - p and old[old.len - 1 - q] == new[new.len - 1 - q]) q += 1;
    // The suffix starts on a character's first byte.
    while (q > 0 and isContinuation(new[new.len - q])) q -= 1;
    return .{ .prefix = p, .suffix = q };
}

fn isContinuation(c: u8) bool {
    return c & 0xc0 == 0x80;
}

fn isWord(cp: u21) bool {
    if (cp == '_') return true;
    return switch (category.of(cp)) {
        .lu, .ll, .lt, .lm, .lo, .mn, .mc, .me, .nd, .nl, .no => true,
        else => false,
    };
}

const testing = std.testing;

test "characters are code points; a stray byte is one" {
    const s = "Zoë 🎉\xffok";
    try testing.expectEqual(8, count(s));
    try testing.expectEqual(3, charsTo(s, 3)); // "Zo" and ë's first byte
    try testing.expectEqual(@as(?usize, 4), byteOf(s, 3)); // after ë: the space
    try testing.expectEqual(@as(?usize, 9), byteOf(s, 5)); // after 🎉: the stray byte
    try testing.expectEqual(@as(?usize, s.len), byteOf(s, 8));
    try testing.expectEqual(null, byteOf(s, 9));
    try testing.expectEqual([2]usize{ 5, 9 }, span(s, 4, 5).?);
    try testing.expectEqual([2]usize{ 0, s.len }, span(s, 0, 1 << 40).?);
    try testing.expectEqual(null, span(s, 9, 10));
    try testing.expectEqual(0x1F389, codePoint(s, 5));
    try testing.expectEqual(0xFFFD, codePoint(s, 9));
    try testing.expectEqual(0, count(""));
    try testing.expectEqual(@as(?usize, 0), byteOf("", 0));
}

fn expectAt(s: []const u8, k: usize, g: Granularity, want: []const u8) !void {
    const r = at(s, byteOf(s, k).?, g);
    try testing.expectEqualStrings(want, s[r[0]..r[1]]);
}

test "words, sentences and lines around an offset, as GetStringAtOffset gives them" {
    const s = "Hello wide world. Ça va?\nsecond line";
    try expectAt(s, 0, .word, "Hello ");
    try expectAt(s, 7, .word, "wide ");
    try expectAt(s, 5, .word, "Hello "); // in the space: the word before
    try expectAt(s, 12, .word, "world. ");
    try expectAt(s, 18, .word, "Ça ");
    try expectAt(s, 22, .word, "va?\n"); // the paragraph's last word
    try expectAt(s, 3, .sentence, "Hello wide world. ");
    try expectAt(s, 19, .sentence, "Ça va?\n");
    try expectAt(s, 3, .line, "Hello wide world. Ça va?\n");
    try expectAt(s, 24, .line, "Hello wide world. Ça va?\n"); // its newline
    try expectAt(s, 27, .line, "second line");
    try expectAt(s, 27, .paragraph, "second line");
    try expectAt(s, 18, .char, "Ç");
    try expectAt(s, count(s), .char, "");
    try expectAt(s, count(s), .line, "second line");
    try expectAt("3.5 apples", 1, .sentence, "3.5 apples");
}

test "a change is what lies between the common start and end, on character boundaries" {
    const cases = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "Zo", "Zoë", "", "ë" },
        .{ "Zoë", "Zoe", "ë", "e" }, // ë and e share no byte; nor does the cut
        .{ "aéb", "aèb", "é", "è" }, // é and è share their first byte
        .{ "abcabc", "abc", "abc", "" },
        .{ "", "x", "", "x" },
        .{ "same", "same", "", "" },
        .{ "a🎉b", "ab", "🎉", "" },
    };
    for (cases) |c| {
        const d = change(c[0], c[1]);
        try testing.expectEqualStrings(c[2], c[0][d.prefix .. c[0].len - d.suffix]);
        try testing.expectEqualStrings(c[3], c[1][d.prefix .. c[1].len - d.suffix]);
    }
}

test "#465: an alert's text is read as a status's is" {
    try testing.expect(hasText(.alert) and hasText(.status));
    try testing.expect(!hasText(.tab_panel));
}

test "a password field has text, its value: the bullets it shows" {
    try testing.expect(hasText(.password_input) and isField(.password_input));
}
