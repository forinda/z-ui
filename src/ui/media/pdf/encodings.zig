// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The simple fonts' base encodings (code → glyph name) and the glyph
//! names' Unicode code points, for drawing with a fallback font and for
//! the text a page holds.
//!
//! Spec: ISO 32000-1 (PDF 1.7), Annex D (character sets and encodings);
//! the Adobe Glyph List's naming rules (uniXXXX, uXXXX[XX]). Generated
//! from Annex D's tables; Unicode values from the Windows-1252 and Mac
//! OS Roman code pages.

const std = @import("std");
const testing = std.testing;
const cff_strings = @import("../../font/cff_strings.zig");

/// WinAnsiEncoding (Windows code page 1252).
pub const win_ansi = [256]?[]const u8{
    null,     null,         null,             null,            null,            null,       null,        null,             null,         null,          null,           null,             null,         null,           null,            null,
    null,     null,         null,             null,            null,            null,       null,        null,             null,         null,          null,           null,             null,         null,           null,            null,
    "space",  "exclam",     "quotedbl",       "numbersign",    "dollar",        "percent",  "ampersand", "quotesingle",    "parenleft",  "parenright",  "asterisk",     "plus",           "comma",      "hyphen",       "period",        "slash",
    "zero",   "one",        "two",            "three",         "four",          "five",     "six",       "seven",          "eight",      "nine",        "colon",        "semicolon",      "less",       "equal",        "greater",       "question",
    "at",     "A",          "B",              "C",             "D",             "E",        "F",         "G",              "H",          "I",           "J",            "K",              "L",          "M",            "N",             "O",
    "P",      "Q",          "R",              "S",             "T",             "U",        "V",         "W",              "X",          "Y",           "Z",            "bracketleft",    "backslash",  "bracketright", "asciicircum",   "underscore",
    "grave",  "a",          "b",              "c",             "d",             "e",        "f",         "g",              "h",          "i",           "j",            "k",              "l",          "m",            "n",             "o",
    "p",      "q",          "r",              "s",             "t",             "u",        "v",         "w",              "x",          "y",           "z",            "braceleft",      "bar",        "braceright",   "asciitilde",    null,
    "Euro",   null,         "quotesinglbase", "florin",        "quotedblbase",  "ellipsis", "dagger",    "daggerdbl",      "circumflex", "perthousand", "Scaron",       "guilsinglleft",  "OE",         null,           "Zcaron",        null,
    null,     "quoteleft",  "quoteright",     "quotedblleft",  "quotedblright", "bullet",   "endash",    "emdash",         "tilde",      "trademark",   "scaron",       "guilsinglright", "oe",         null,           "zcaron",        "Ydieresis",
    "space",  "exclamdown", "cent",           "sterling",      "currency",      "yen",      "brokenbar", "section",        "dieresis",   "copyright",   "ordfeminine",  "guillemotleft",  "logicalnot", "hyphen",       "registered",    "macron",
    "degree", "plusminus",  "twosuperior",    "threesuperior", "acute",         "mu",       "paragraph", "periodcentered", "cedilla",    "onesuperior", "ordmasculine", "guillemotright", "onequarter", "onehalf",      "threequarters", "questiondown",
    "Agrave", "Aacute",     "Acircumflex",    "Atilde",        "Adieresis",     "Aring",    "AE",        "Ccedilla",       "Egrave",     "Eacute",      "Ecircumflex",  "Edieresis",      "Igrave",     "Iacute",       "Icircumflex",   "Idieresis",
    "Eth",    "Ntilde",     "Ograve",         "Oacute",        "Ocircumflex",   "Otilde",   "Odieresis", "multiply",       "Oslash",     "Ugrave",      "Uacute",       "Ucircumflex",    "Udieresis",  "Yacute",       "Thorn",         "germandbls",
    "agrave", "aacute",     "acircumflex",    "atilde",        "adieresis",     "aring",    "ae",        "ccedilla",       "egrave",     "eacute",      "ecircumflex",  "edieresis",      "igrave",     "iacute",       "icircumflex",   "idieresis",
    "eth",    "ntilde",     "ograve",         "oacute",        "ocircumflex",   "otilde",   "odieresis", "divide",         "oslash",     "ugrave",      "uacute",       "ucircumflex",    "udieresis",  "yacute",       "thorn",         "ydieresis",
};

/// MacRomanEncoding.
pub const mac_roman = [256]?[]const u8{
    null,           null,             null,             null,            null,          null,          null,          null,            null,             null,          null,        null,          null,            null,             null,          null,
    null,           null,             null,             null,            null,          null,          null,          null,            null,             null,          null,        null,          null,            null,             null,          null,
    "space",        "exclam",         "quotedbl",       "numbersign",    "dollar",      "percent",     "ampersand",   "quotesingle",   "parenleft",      "parenright",  "asterisk",  "plus",        "comma",         "hyphen",         "period",      "slash",
    "zero",         "one",            "two",            "three",         "four",        "five",        "six",         "seven",         "eight",          "nine",        "colon",     "semicolon",   "less",          "equal",          "greater",     "question",
    "at",           "A",              "B",              "C",             "D",           "E",           "F",           "G",             "H",              "I",           "J",         "K",           "L",             "M",              "N",           "O",
    "P",            "Q",              "R",              "S",             "T",           "U",           "V",           "W",             "X",              "Y",           "Z",         "bracketleft", "backslash",     "bracketright",   "asciicircum", "underscore",
    "grave",        "a",              "b",              "c",             "d",           "e",           "f",           "g",             "h",              "i",           "j",         "k",           "l",             "m",              "n",           "o",
    "p",            "q",              "r",              "s",             "t",           "u",           "v",           "w",             "x",              "y",           "z",         "braceleft",   "bar",           "braceright",     "asciitilde",  null,
    "Adieresis",    "Aring",          "Ccedilla",       "Eacute",        "Ntilde",      "Odieresis",   "Udieresis",   "aacute",        "agrave",         "acircumflex", "adieresis", "atilde",      "aring",         "ccedilla",       "eacute",      "egrave",
    "ecircumflex",  "edieresis",      "iacute",         "igrave",        "icircumflex", "idieresis",   "ntilde",      "oacute",        "ograve",         "ocircumflex", "odieresis", "otilde",      "uacute",        "ugrave",         "ucircumflex", "udieresis",
    "dagger",       "degree",         "cent",           "sterling",      "section",     "bullet",      "paragraph",   "germandbls",    "registered",     "copyright",   "trademark", "acute",       "dieresis",      "notequal",       "AE",          "Oslash",
    "infinity",     "plusminus",      "lessequal",      "greaterequal",  "yen",         "mu",          "partialdiff", "summation",     "product",        "pi",          "integral",  "ordfeminine", "ordmasculine",  "Omega",          "ae",          "oslash",
    "questiondown", "exclamdown",     "logicalnot",     "radical",       "florin",      "approxequal", "Delta",       "guillemotleft", "guillemotright", "ellipsis",    "space",     "Agrave",      "Atilde",        "Otilde",         "OE",          "oe",
    "endash",       "emdash",         "quotedblleft",   "quotedblright", "quoteleft",   "quoteright",  "divide",      "lozenge",       "ydieresis",      "Ydieresis",   "fraction",  "currency",    "guilsinglleft", "guilsinglright", "fi",          "fl",
    "daggerdbl",    "periodcentered", "quotesinglbase", "quotedblbase",  "perthousand", "Acircumflex", "Ecircumflex", "Aacute",        "Edieresis",      "Egrave",      "Iacute",    "Icircumflex", "Idieresis",     "Igrave",         "Oacute",      "Ocircumflex",
    "apple",        "Ograve",         "Uacute",         "Ucircumflex",   "Ugrave",      "dotlessi",    "circumflex",  "tilde",         "macron",         "breve",       "dotaccent", "ring",        "cedilla",       "hungarumlaut",   "ogonek",      "caron",
};

const Named = struct { []const u8, u21 };

/// Glyph names and their code points, sorted by name.
const unicodes = [_]Named{
    .{ "A", 0x41 },
    .{ "AE", 0xc6 },
    .{ "Aacute", 0xc1 },
    .{ "Acircumflex", 0xc2 },
    .{ "Adieresis", 0xc4 },
    .{ "Agrave", 0xc0 },
    .{ "Aring", 0xc5 },
    .{ "Atilde", 0xc3 },
    .{ "B", 0x42 },
    .{ "C", 0x43 },
    .{ "Ccedilla", 0xc7 },
    .{ "D", 0x44 },
    .{ "Delta", 0x2206 },
    .{ "E", 0x45 },
    .{ "Eacute", 0xc9 },
    .{ "Ecircumflex", 0xca },
    .{ "Edieresis", 0xcb },
    .{ "Egrave", 0xc8 },
    .{ "Eth", 0xd0 },
    .{ "Euro", 0x20ac },
    .{ "F", 0x46 },
    .{ "G", 0x47 },
    .{ "H", 0x48 },
    .{ "I", 0x49 },
    .{ "Iacute", 0xcd },
    .{ "Icircumflex", 0xce },
    .{ "Idieresis", 0xcf },
    .{ "Igrave", 0xcc },
    .{ "J", 0x4a },
    .{ "K", 0x4b },
    .{ "L", 0x4c },
    .{ "Lslash", 0x141 },
    .{ "M", 0x4d },
    .{ "N", 0x4e },
    .{ "Ntilde", 0xd1 },
    .{ "O", 0x4f },
    .{ "OE", 0x152 },
    .{ "Oacute", 0xd3 },
    .{ "Ocircumflex", 0xd4 },
    .{ "Odieresis", 0xd6 },
    .{ "Ograve", 0xd2 },
    .{ "Omega", 0x3a9 },
    .{ "Oslash", 0xd8 },
    .{ "Otilde", 0xd5 },
    .{ "P", 0x50 },
    .{ "Q", 0x51 },
    .{ "R", 0x52 },
    .{ "S", 0x53 },
    .{ "Scaron", 0x160 },
    .{ "T", 0x54 },
    .{ "Thorn", 0xde },
    .{ "U", 0x55 },
    .{ "Uacute", 0xda },
    .{ "Ucircumflex", 0xdb },
    .{ "Udieresis", 0xdc },
    .{ "Ugrave", 0xd9 },
    .{ "V", 0x56 },
    .{ "W", 0x57 },
    .{ "X", 0x58 },
    .{ "Y", 0x59 },
    .{ "Yacute", 0xdd },
    .{ "Ydieresis", 0x178 },
    .{ "Z", 0x5a },
    .{ "Zcaron", 0x17d },
    .{ "a", 0x61 },
    .{ "aacute", 0xe1 },
    .{ "acircumflex", 0xe2 },
    .{ "acute", 0xb4 },
    .{ "adieresis", 0xe4 },
    .{ "ae", 0xe6 },
    .{ "agrave", 0xe0 },
    .{ "ampersand", 0x26 },
    .{ "apple", 0xf8ff },
    .{ "approxequal", 0x2248 },
    .{ "aring", 0xe5 },
    .{ "asciicircum", 0x5e },
    .{ "asciitilde", 0x7e },
    .{ "asterisk", 0x2a },
    .{ "at", 0x40 },
    .{ "atilde", 0xe3 },
    .{ "b", 0x62 },
    .{ "backslash", 0x5c },
    .{ "bar", 0x7c },
    .{ "braceleft", 0x7b },
    .{ "braceright", 0x7d },
    .{ "bracketleft", 0x5b },
    .{ "bracketright", 0x5d },
    .{ "breve", 0x2d8 },
    .{ "brokenbar", 0xa6 },
    .{ "bullet", 0x2022 },
    .{ "c", 0x63 },
    .{ "caron", 0x2c7 },
    .{ "ccedilla", 0xe7 },
    .{ "cedilla", 0xb8 },
    .{ "cent", 0xa2 },
    .{ "circumflex", 0x2c6 },
    .{ "colon", 0x3a },
    .{ "comma", 0x2c },
    .{ "copyright", 0xa9 },
    .{ "currency", 0xa4 },
    .{ "d", 0x64 },
    .{ "dagger", 0x2020 },
    .{ "daggerdbl", 0x2021 },
    .{ "degree", 0xb0 },
    .{ "dieresis", 0xa8 },
    .{ "divide", 0xf7 },
    .{ "dollar", 0x24 },
    .{ "dotaccent", 0x2d9 },
    .{ "dotlessi", 0x131 },
    .{ "e", 0x65 },
    .{ "eacute", 0xe9 },
    .{ "ecircumflex", 0xea },
    .{ "edieresis", 0xeb },
    .{ "egrave", 0xe8 },
    .{ "eight", 0x38 },
    .{ "ellipsis", 0x2026 },
    .{ "emdash", 0x2014 },
    .{ "endash", 0x2013 },
    .{ "equal", 0x3d },
    .{ "eth", 0xf0 },
    .{ "exclam", 0x21 },
    .{ "exclamdown", 0xa1 },
    .{ "f", 0x66 },
    .{ "ff", 0xfb00 },
    .{ "ffi", 0xfb03 },
    .{ "ffl", 0xfb04 },
    .{ "fi", 0xfb01 },
    .{ "five", 0x35 },
    .{ "fl", 0xfb02 },
    .{ "florin", 0x192 },
    .{ "four", 0x34 },
    .{ "fraction", 0x2044 },
    .{ "g", 0x67 },
    .{ "germandbls", 0xdf },
    .{ "grave", 0x60 },
    .{ "greater", 0x3e },
    .{ "greaterequal", 0x2265 },
    .{ "guillemotleft", 0xab },
    .{ "guillemotright", 0xbb },
    .{ "guilsinglleft", 0x2039 },
    .{ "guilsinglright", 0x203a },
    .{ "h", 0x68 },
    .{ "hungarumlaut", 0x2dd },
    .{ "hyphen", 0x2d },
    .{ "i", 0x69 },
    .{ "iacute", 0xed },
    .{ "icircumflex", 0xee },
    .{ "idieresis", 0xef },
    .{ "igrave", 0xec },
    .{ "infinity", 0x221e },
    .{ "integral", 0x222b },
    .{ "j", 0x6a },
    .{ "k", 0x6b },
    .{ "l", 0x6c },
    .{ "less", 0x3c },
    .{ "lessequal", 0x2264 },
    .{ "logicalnot", 0xac },
    .{ "lozenge", 0x25ca },
    .{ "lslash", 0x142 },
    .{ "m", 0x6d },
    .{ "macron", 0xaf },
    .{ "minus", 0x2212 },
    .{ "mu", 0xb5 },
    .{ "multiply", 0xd7 },
    .{ "n", 0x6e },
    .{ "nbspace", 0xa0 },
    .{ "nine", 0x39 },
    .{ "notequal", 0x2260 },
    .{ "ntilde", 0xf1 },
    .{ "numbersign", 0x23 },
    .{ "o", 0x6f },
    .{ "oacute", 0xf3 },
    .{ "ocircumflex", 0xf4 },
    .{ "odieresis", 0xf6 },
    .{ "oe", 0x153 },
    .{ "ogonek", 0x2db },
    .{ "ograve", 0xf2 },
    .{ "one", 0x31 },
    .{ "onehalf", 0xbd },
    .{ "onequarter", 0xbc },
    .{ "onesuperior", 0xb9 },
    .{ "ordfeminine", 0xaa },
    .{ "ordmasculine", 0xba },
    .{ "oslash", 0xf8 },
    .{ "otilde", 0xf5 },
    .{ "p", 0x70 },
    .{ "paragraph", 0xb6 },
    .{ "parenleft", 0x28 },
    .{ "parenright", 0x29 },
    .{ "partialdiff", 0x2202 },
    .{ "percent", 0x25 },
    .{ "period", 0x2e },
    .{ "periodcentered", 0xb7 },
    .{ "perthousand", 0x2030 },
    .{ "pi", 0x3c0 },
    .{ "plus", 0x2b },
    .{ "plusminus", 0xb1 },
    .{ "product", 0x220f },
    .{ "q", 0x71 },
    .{ "question", 0x3f },
    .{ "questiondown", 0xbf },
    .{ "quotedbl", 0x22 },
    .{ "quotedblbase", 0x201e },
    .{ "quotedblleft", 0x201c },
    .{ "quotedblright", 0x201d },
    .{ "quoteleft", 0x2018 },
    .{ "quoteright", 0x2019 },
    .{ "quotesinglbase", 0x201a },
    .{ "quotesingle", 0x27 },
    .{ "r", 0x72 },
    .{ "radical", 0x221a },
    .{ "registered", 0xae },
    .{ "ring", 0x2da },
    .{ "s", 0x73 },
    .{ "scaron", 0x161 },
    .{ "section", 0xa7 },
    .{ "semicolon", 0x3b },
    .{ "seven", 0x37 },
    .{ "sfthyphen", 0xad },
    .{ "six", 0x36 },
    .{ "slash", 0x2f },
    .{ "space", 0x20 },
    .{ "sterling", 0xa3 },
    .{ "summation", 0x2211 },
    .{ "t", 0x74 },
    .{ "thorn", 0xfe },
    .{ "three", 0x33 },
    .{ "threequarters", 0xbe },
    .{ "threesuperior", 0xb3 },
    .{ "tilde", 0x2dc },
    .{ "trademark", 0x2122 },
    .{ "two", 0x32 },
    .{ "twosuperior", 0xb2 },
    .{ "u", 0x75 },
    .{ "uacute", 0xfa },
    .{ "ucircumflex", 0xfb },
    .{ "udieresis", 0xfc },
    .{ "ugrave", 0xf9 },
    .{ "underscore", 0x5f },
    .{ "v", 0x76 },
    .{ "w", 0x77 },
    .{ "x", 0x78 },
    .{ "y", 0x79 },
    .{ "yacute", 0xfd },
    .{ "ydieresis", 0xff },
    .{ "yen", 0xa5 },
    .{ "z", 0x7a },
    .{ "zcaron", 0x17e },
    .{ "zero", 0x30 },
};

/// A simple font's base encoding.
pub const Base = enum { standard, win_ansi, mac_roman };

/// The glyph name `code` has in `base` (null: none).
pub fn name(base: Base, code: u8) ?[]const u8 {
    return switch (base) {
        .standard => if (cff_strings.standard_encoding[code] == 0) null else cff_strings.strings[cff_strings.standard_encoding[code]],
        .win_ansi => win_ansi[code],
        .mac_roman => mac_roman[code],
    };
}

/// The code point a glyph name stands for: a name the encodings use,
/// `uniXXXX` or `uXXXX` to `uXXXXXX`; a suffix (`A.sc`) is dropped.
/// ponytail: the full Adobe Glyph List has 4,500 names; these 249 are
/// the ones Latin text uses. Ligature names (`f_f`) give their first part.
pub fn unicode(glyph: []const u8) ?u21 {
    var n = glyph;
    if (std.mem.indexOfScalar(u8, n, '.')) |dot| if (dot > 0) {
        n = n[0..dot];
    };
    if (std.mem.indexOfScalar(u8, n, '_')) |u| if (u > 0) {
        n = n[0..u];
    };
    if (n.len >= 7 and std.mem.startsWith(u8, n, "uni")) if (scalar(n[3..7])) |v| return v;
    if (n.len >= 5 and n.len <= 7 and n[0] == 'u') if (scalar(n[1..])) |v| return v;
    const i = std.sort.binarySearch(Named, unicodes[0..], n, struct {
        fn order(key: []const u8, e: Named) std.math.Order {
            return std.mem.order(u8, key, e[0]);
        }
    }.order) orelse return null;
    return unicodes[i][1];
}

fn scalar(hex: []const u8) ?u21 {
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    const v = std.fmt.parseInt(u21, hex, 16) catch return null;
    if ((v >= 0xd800 and v <= 0xdfff) or v > 0x10ffff) return null;
    return v;
}

test "base encodings" {
    try std.testing.expectEqualStrings("Euro", name(.win_ansi, 0x80).?);
    try std.testing.expectEqualStrings("quotesingle", name(.win_ansi, 0x27).?);
    try std.testing.expectEqualStrings("quoteright", name(.standard, 0x27).?);
    try std.testing.expectEqualStrings("Adieresis", name(.mac_roman, 0x80).?);
    try std.testing.expectEqualStrings("caron", name(.mac_roman, 0xff).?);
    try std.testing.expectEqual(null, name(.win_ansi, 0x81));
    try std.testing.expectEqual(null, name(.standard, 0x80));
}

test "glyph names to code points" {
    const cases = [_]struct { []const u8, ?u21 }{
        .{ "A", 'A' },           .{ "Euro", 0x20ac },       .{ "eacute", 0xe9 },
        .{ "fi", 0xfb01 },       .{ "quoteright", 0x2019 }, .{ "uni00E9", 0xe9 },
        .{ "uni00410042", 'A' }, .{ "u1F600", 0x1f600 },    .{ "A.sc", 'A' },
        .{ "f_f", 'f' },         .{ "zzz", null },          .{ "uniD800", null },
        .{ "uniZZZZ", null },    .{ "", null },             .{ ".notdef", null },
        .{ "u", 'u' },           .{ "uacute", 0xfa },       .{ "udieresis", 0xfc },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], unicode(c[0]));
    // Sorted, so the search finds every entry.
    for (unicodes) |e| try std.testing.expectEqual(e[1], unicode(e[0]));
}

test "uXXXXXX past Unicode is no code point" {
    try testing.expectEqual(null, unicode("u110000"));
    try testing.expectEqual(0x10ffff, unicode("u10FFFF"));
}
