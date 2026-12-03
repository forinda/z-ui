// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Dead keys: a key that types nothing itself but puts its accent on the
//! next letter (dead_acute then e types é), as German, French, Spanish,
//! Portuguese and US-International layouts use. X11 keysyms 0xfe50..0xfe5c
//! (keysymdef.h: dead_grave .. dead_ogonek).
//!
//! Each dead key's letters are Unicode's canonical compositions of an
//! ASCII letter with the dead key's combining mark (UnicodeData.txt
//! decompositions, e.g. U+00E9 = U+0065 U+0301), which Unicode's
//! stability policy keeps fixed. Space after a dead key types the accent
//! alone (its spacing form).
// ponytail: ASCII letters only, and no Compose key (Multi_key) sequences:
// those come from the user's locale Compose file (libX11's
// /usr/share/X11/locale/*/Compose), or from an input method through
// text-input-v3, which composes for us.

const std = @import("std");

pub const DeadKey = struct {
    keysym: u32,
    /// The accent alone: what dead key + space types.
    spacing: u21,
    /// ASCII letter and the letter with the accent, by letter.
    letters: []const struct { u8, u21 },
};

/// Generated from Python's unicodedata (Unicode 15): for each mark, the
/// letters A-Z and a-z whose NFC with the mark is one code point.
pub const table = [_]DeadKey{
    .{ .keysym = 0xfe50, .spacing = 0x0060, .letters = &.{ .{ 'A', 0x00C0 }, .{ 'E', 0x00C8 }, .{ 'I', 0x00CC }, .{ 'N', 0x01F8 }, .{ 'O', 0x00D2 }, .{ 'U', 0x00D9 }, .{ 'W', 0x1E80 }, .{ 'Y', 0x1EF2 }, .{ 'a', 0x00E0 }, .{ 'e', 0x00E8 }, .{ 'i', 0x00EC }, .{ 'n', 0x01F9 }, .{ 'o', 0x00F2 }, .{ 'u', 0x00F9 }, .{ 'w', 0x1E81 }, .{ 'y', 0x1EF3 } } }, // grave
    .{ .keysym = 0xfe51, .spacing = 0x00B4, .letters = &.{ .{ 'A', 0x00C1 }, .{ 'C', 0x0106 }, .{ 'E', 0x00C9 }, .{ 'G', 0x01F4 }, .{ 'I', 0x00CD }, .{ 'K', 0x1E30 }, .{ 'L', 0x0139 }, .{ 'M', 0x1E3E }, .{ 'N', 0x0143 }, .{ 'O', 0x00D3 }, .{ 'P', 0x1E54 }, .{ 'R', 0x0154 }, .{ 'S', 0x015A }, .{ 'U', 0x00DA }, .{ 'W', 0x1E82 }, .{ 'Y', 0x00DD }, .{ 'Z', 0x0179 }, .{ 'a', 0x00E1 }, .{ 'c', 0x0107 }, .{ 'e', 0x00E9 }, .{ 'g', 0x01F5 }, .{ 'i', 0x00ED }, .{ 'k', 0x1E31 }, .{ 'l', 0x013A }, .{ 'm', 0x1E3F }, .{ 'n', 0x0144 }, .{ 'o', 0x00F3 }, .{ 'p', 0x1E55 }, .{ 'r', 0x0155 }, .{ 's', 0x015B }, .{ 'u', 0x00FA }, .{ 'w', 0x1E83 }, .{ 'y', 0x00FD }, .{ 'z', 0x017A } } }, // acute
    .{ .keysym = 0xfe52, .spacing = 0x005E, .letters = &.{ .{ 'A', 0x00C2 }, .{ 'C', 0x0108 }, .{ 'E', 0x00CA }, .{ 'G', 0x011C }, .{ 'H', 0x0124 }, .{ 'I', 0x00CE }, .{ 'J', 0x0134 }, .{ 'O', 0x00D4 }, .{ 'S', 0x015C }, .{ 'U', 0x00DB }, .{ 'W', 0x0174 }, .{ 'Y', 0x0176 }, .{ 'Z', 0x1E90 }, .{ 'a', 0x00E2 }, .{ 'c', 0x0109 }, .{ 'e', 0x00EA }, .{ 'g', 0x011D }, .{ 'h', 0x0125 }, .{ 'i', 0x00EE }, .{ 'j', 0x0135 }, .{ 'o', 0x00F4 }, .{ 's', 0x015D }, .{ 'u', 0x00FB }, .{ 'w', 0x0175 }, .{ 'y', 0x0177 }, .{ 'z', 0x1E91 } } }, // circumflex
    .{ .keysym = 0xfe53, .spacing = 0x007E, .letters = &.{ .{ 'A', 0x00C3 }, .{ 'E', 0x1EBC }, .{ 'I', 0x0128 }, .{ 'N', 0x00D1 }, .{ 'O', 0x00D5 }, .{ 'U', 0x0168 }, .{ 'V', 0x1E7C }, .{ 'Y', 0x1EF8 }, .{ 'a', 0x00E3 }, .{ 'e', 0x1EBD }, .{ 'i', 0x0129 }, .{ 'n', 0x00F1 }, .{ 'o', 0x00F5 }, .{ 'u', 0x0169 }, .{ 'v', 0x1E7D }, .{ 'y', 0x1EF9 } } }, // tilde
    .{ .keysym = 0xfe54, .spacing = 0x00AF, .letters = &.{ .{ 'A', 0x0100 }, .{ 'E', 0x0112 }, .{ 'G', 0x1E20 }, .{ 'I', 0x012A }, .{ 'O', 0x014C }, .{ 'U', 0x016A }, .{ 'Y', 0x0232 }, .{ 'a', 0x0101 }, .{ 'e', 0x0113 }, .{ 'g', 0x1E21 }, .{ 'i', 0x012B }, .{ 'o', 0x014D }, .{ 'u', 0x016B }, .{ 'y', 0x0233 } } }, // macron
    .{ .keysym = 0xfe55, .spacing = 0x02D8, .letters = &.{ .{ 'A', 0x0102 }, .{ 'E', 0x0114 }, .{ 'G', 0x011E }, .{ 'I', 0x012C }, .{ 'O', 0x014E }, .{ 'U', 0x016C }, .{ 'a', 0x0103 }, .{ 'e', 0x0115 }, .{ 'g', 0x011F }, .{ 'i', 0x012D }, .{ 'o', 0x014F }, .{ 'u', 0x016D } } }, // breve
    .{ .keysym = 0xfe56, .spacing = 0x02D9, .letters = &.{ .{ 'A', 0x0226 }, .{ 'B', 0x1E02 }, .{ 'C', 0x010A }, .{ 'D', 0x1E0A }, .{ 'E', 0x0116 }, .{ 'F', 0x1E1E }, .{ 'G', 0x0120 }, .{ 'H', 0x1E22 }, .{ 'I', 0x0130 }, .{ 'M', 0x1E40 }, .{ 'N', 0x1E44 }, .{ 'O', 0x022E }, .{ 'P', 0x1E56 }, .{ 'R', 0x1E58 }, .{ 'S', 0x1E60 }, .{ 'T', 0x1E6A }, .{ 'W', 0x1E86 }, .{ 'X', 0x1E8A }, .{ 'Y', 0x1E8E }, .{ 'Z', 0x017B }, .{ 'a', 0x0227 }, .{ 'b', 0x1E03 }, .{ 'c', 0x010B }, .{ 'd', 0x1E0B }, .{ 'e', 0x0117 }, .{ 'f', 0x1E1F }, .{ 'g', 0x0121 }, .{ 'h', 0x1E23 }, .{ 'm', 0x1E41 }, .{ 'n', 0x1E45 }, .{ 'o', 0x022F }, .{ 'p', 0x1E57 }, .{ 'r', 0x1E59 }, .{ 's', 0x1E61 }, .{ 't', 0x1E6B }, .{ 'w', 0x1E87 }, .{ 'x', 0x1E8B }, .{ 'y', 0x1E8F }, .{ 'z', 0x017C } } }, // abovedot
    .{ .keysym = 0xfe57, .spacing = 0x00A8, .letters = &.{ .{ 'A', 0x00C4 }, .{ 'E', 0x00CB }, .{ 'H', 0x1E26 }, .{ 'I', 0x00CF }, .{ 'O', 0x00D6 }, .{ 'U', 0x00DC }, .{ 'W', 0x1E84 }, .{ 'X', 0x1E8C }, .{ 'Y', 0x0178 }, .{ 'a', 0x00E4 }, .{ 'e', 0x00EB }, .{ 'h', 0x1E27 }, .{ 'i', 0x00EF }, .{ 'o', 0x00F6 }, .{ 't', 0x1E97 }, .{ 'u', 0x00FC }, .{ 'w', 0x1E85 }, .{ 'x', 0x1E8D }, .{ 'y', 0x00FF } } }, // diaeresis
    .{ .keysym = 0xfe58, .spacing = 0x02DA, .letters = &.{ .{ 'A', 0x00C5 }, .{ 'U', 0x016E }, .{ 'a', 0x00E5 }, .{ 'u', 0x016F }, .{ 'w', 0x1E98 }, .{ 'y', 0x1E99 } } }, // abovering
    .{ .keysym = 0xfe59, .spacing = 0x02DD, .letters = &.{ .{ 'O', 0x0150 }, .{ 'U', 0x0170 }, .{ 'o', 0x0151 }, .{ 'u', 0x0171 } } }, // doubleacute
    .{ .keysym = 0xfe5a, .spacing = 0x02C7, .letters = &.{ .{ 'A', 0x01CD }, .{ 'C', 0x010C }, .{ 'D', 0x010E }, .{ 'E', 0x011A }, .{ 'G', 0x01E6 }, .{ 'H', 0x021E }, .{ 'I', 0x01CF }, .{ 'K', 0x01E8 }, .{ 'L', 0x013D }, .{ 'N', 0x0147 }, .{ 'O', 0x01D1 }, .{ 'R', 0x0158 }, .{ 'S', 0x0160 }, .{ 'T', 0x0164 }, .{ 'U', 0x01D3 }, .{ 'Z', 0x017D }, .{ 'a', 0x01CE }, .{ 'c', 0x010D }, .{ 'd', 0x010F }, .{ 'e', 0x011B }, .{ 'g', 0x01E7 }, .{ 'h', 0x021F }, .{ 'i', 0x01D0 }, .{ 'j', 0x01F0 }, .{ 'k', 0x01E9 }, .{ 'l', 0x013E }, .{ 'n', 0x0148 }, .{ 'o', 0x01D2 }, .{ 'r', 0x0159 }, .{ 's', 0x0161 }, .{ 't', 0x0165 }, .{ 'u', 0x01D4 }, .{ 'z', 0x017E } } }, // caron
    .{ .keysym = 0xfe5b, .spacing = 0x00B8, .letters = &.{ .{ 'C', 0x00C7 }, .{ 'D', 0x1E10 }, .{ 'E', 0x0228 }, .{ 'G', 0x0122 }, .{ 'H', 0x1E28 }, .{ 'K', 0x0136 }, .{ 'L', 0x013B }, .{ 'N', 0x0145 }, .{ 'R', 0x0156 }, .{ 'S', 0x015E }, .{ 'T', 0x0162 }, .{ 'c', 0x00E7 }, .{ 'd', 0x1E11 }, .{ 'e', 0x0229 }, .{ 'g', 0x0123 }, .{ 'h', 0x1E29 }, .{ 'k', 0x0137 }, .{ 'l', 0x013C }, .{ 'n', 0x0146 }, .{ 'r', 0x0157 }, .{ 's', 0x015F }, .{ 't', 0x0163 } } }, // cedilla
    .{ .keysym = 0xfe5c, .spacing = 0x02DB, .letters = &.{ .{ 'A', 0x0104 }, .{ 'E', 0x0118 }, .{ 'I', 0x012E }, .{ 'O', 0x01EA }, .{ 'U', 0x0172 }, .{ 'a', 0x0105 }, .{ 'e', 0x0119 }, .{ 'i', 0x012F }, .{ 'o', 0x01EB }, .{ 'u', 0x0173 } } }, // ogonek
};

/// The dead key `keysym` is, or null when it isn't one.
pub fn find(keysym: u32) ?*const DeadKey {
    for (&table) |*d| if (d.keysym == keysym) return d;
    return null;
}

/// `cp` with `d`'s accent, or null when no such letter exists.
pub fn compose(d: *const DeadKey, cp: u21) ?u21 {
    if (cp > 0x7f) return null;
    for (d.letters) |l| if (l[0] == cp) return l[1];
    return null;
}

const testing = std.testing;

test "dead keys put their accent on letters that take it" {
    const acute = find(0xfe51).?;
    try testing.expectEqual(0xe9, compose(acute, 'e')); // é
    try testing.expectEqual(0xc9, compose(acute, 'E'));
    try testing.expectEqual(null, compose(acute, 'q'));
    try testing.expectEqual(null, compose(acute, 0x1e9));
    try testing.expectEqual(0xb4, acute.spacing);
    try testing.expectEqual(0x148, compose(find(0xfe5a).?, 'n')); // caron: ň
    try testing.expectEqual(0x15f, compose(find(0xfe5b).?, 's')); // cedilla: ş
    try testing.expectEqual(null, find('a'));
    try testing.expectEqual(13, table.len);
}
