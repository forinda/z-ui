// SPDX-License-Identifier: MIT

//! The user's locale and the direction their language is written in.
//!
//! On Linux the locale comes from the environment, as POSIX's setlocale
//! reads it for messages: `LC_ALL`, else `LC_MESSAGES`, else `LANG`, the
//! first one set and not empty. A value is `language[_territory][.codeset]
//! [@modifier]` ("ar_EG.UTF-8", "sr_RS@latin"); `C` and `POSIX` are no
//! language. `parse` keeps the language, territory and script (a BCP 47
//! script subtag after the language, "pa_Arab", or the modifiers glibc
//! uses for one, "@latin", "@cyrillic"...).
//!
//! The direction is CLDR's characterOrder for the language: right to
//! left for Arabic, Hebrew, Persian, Urdu and the others in `rtl_languages`,
//! or by the script when one is named (Arabic, Hebrew, Syriac, Thaana,
//! N'Ko, Adlam, Hanifi Rohingya: right to left; others left to right).
//!
//! ponytail: the desktop's own language setting (the Settings portal,
//! KDE's locale) and the other LC_ categories aren't read; add them with
//! #442's formats.
//!
//! Specs: https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap08.html,
//! https://www.rfc-editor.org/rfc/rfc5646,
//! https://cldr.unicode.org/ (layout/orientation/characterOrder).

const std = @import("std");

/// Which way a UI flows: rows, alignment, popups and directional icons.
pub const Direction = enum {
    /// Left to right: English, Russian, Hindi, Chinese...
    ltr,
    /// Right to left: Arabic, Hebrew, Persian, Urdu...
    rtl,
};

/// A locale: language, script and territory, lowercase language,
/// titlecase script, uppercase territory, as BCP 47 writes them.
pub const Locale = struct {
    language: Tag(8) = .{},
    script: Tag(4) = .{},
    territory: Tag(4) = .{},
    /// Review of #797: a variant (BCP 47's `valencia`, `tarask`, `1996`;
    /// a POSIX modifier such as `@valencia`), lowercased; empty for none.
    variant: Tag(8) = .{},

    /// The language's direction, by its script when one is named.
    pub fn direction(l: Locale) Direction {
        if (l.script.len > 0) return if (inList(&rtl_scripts, l.script.slice())) .rtl else .ltr;
        return if (inList(&rtl_languages, l.language.slice())) .rtl else .ltr;
    }

    /// Writes it as a BCP 47 tag: "ar-EG", "pa-Arab-PK", "en".
    pub fn format(l: Locale, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(l.language.slice());
        if (l.script.len > 0) try w.print("-{s}", .{l.script.slice()});
        if (l.territory.len > 0) try w.print("-{s}", .{l.territory.slice()});
        if (l.variant.len > 0) try w.print("-{s}", .{l.variant.slice()});
    }
};

/// A short ASCII subtag kept by value.
pub fn Tag(comptime n: usize) type {
    return struct {
        bytes: [n]u8 = undefined,
        len: u8 = 0,

        const T = @This();

        /// The subtag's text.
        pub fn slice(t: *const T) []const u8 {
            return t.bytes[0..t.len];
        }

        fn from(text: []const u8, case: enum { lower, title, upper }) ?T {
            if (text.len == 0 or text.len > n) return null;
            var t: T = .{ .len = @intCast(text.len) };
            for (text, 0..) |c, i| {
                if (!std.ascii.isAlphanumeric(c)) return null;
                t.bytes[i] = switch (case) {
                    .lower => std.ascii.toLower(c),
                    .upper => std.ascii.toUpper(c),
                    .title => if (i == 0) std.ascii.toUpper(c) else std.ascii.toLower(c),
                };
            }
            return t;
        }
    };
}

/// Languages CLDR writes right to left (characterOrder), by their ISO 639
/// codes ("iw" Hebrew's old one).
pub const rtl_languages = [_][]const u8{ "ar", "arc", "bal", "bgn", "ckb", "dv", "fa", "glk", "he", "iw", "ks", "lrc", "mzn", "nqo", "ps", "rhg", "sd", "sdh", "syr", "ug", "ur", "yi" };

/// Scripts written right to left, by their ISO 15924 codes.
pub const rtl_scripts = [_][]const u8{ "Adlm", "Arab", "Hebr", "Nkoo", "Rohg", "Syrc", "Thaa" };

/// A POSIX locale value ("ar_EG.UTF-8@euro") or a BCP 47 tag ("ar-EG",
/// "pa-Arab-PK"); null for `C`, `POSIX`, an empty value or one that isn't
/// a locale.
pub fn parse(value: []const u8) ?Locale {
    if (value.len == 0 or value.len > 64) return null;
    if (std.mem.eql(u8, value, "C") or std.mem.eql(u8, value, "POSIX") or std.mem.startsWith(u8, value, "C.")) return null;
    var rest = value;
    var modifier: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        modifier = rest[at + 1 ..];
        rest = rest[0..at];
    }
    if (std.mem.indexOfScalar(u8, rest, '.')) |dot| rest = rest[0..dot];
    var it = std.mem.tokenizeAny(u8, rest, "_-");
    var l: Locale = .{ .language = Tag(8).from(it.next() orelse return null, .lower) orelse return null };
    if (l.language.len < 2) return null;
    while (it.next()) |part| {
        if (l.variant.len > 0) return null; // nothing after a variant
        if (isVariant(part)) {
            l.variant = Tag(8).from(part, .lower) orelse return null;
        } else if (part.len == 4 and l.script.len == 0 and l.territory.len == 0 and std.ascii.isAlphabetic(part[0])) {
            l.script = Tag(4).from(part, .title) orelse return null;
        } else if ((part.len == 2 or part.len == 3) and l.territory.len == 0) {
            l.territory = Tag(4).from(part, .upper) orelse return null;
        } else return null;
    }
    // glibc's script modifiers.
    var scripted = false;
    if (l.script.len == 0) for (script_modifiers) |m| {
        if (std.ascii.eqlIgnoreCase(modifier, m[0])) {
            l.script = Tag(4).from(m[1], .title).?;
            scripted = true;
        }
    };
    // A modifier shaped as a variant (`@valencia`; not `@euro`) is one.
    if (!scripted and l.variant.len == 0 and isVariant(modifier)) l.variant = Tag(8).from(modifier, .lower) orelse .{};
    return l;
}

/// BCP 47's variant subtag: 5 to 8 letters and digits, or a digit and
/// three more.
fn isVariant(part: []const u8) bool {
    return (part.len >= 5 and part.len <= 8) or (part.len == 4 and std.ascii.isDigit(part[0]));
}

/// glibc's locale modifiers that name a script, and the script.
pub const script_modifiers = [_][2][]const u8{ .{ "latin", "Latn" }, .{ "cyrillic", "Cyrl" }, .{ "devanagari", "Deva" }, .{ "arabic", "Arab" } };

/// The locale messages are shown in: `LC_ALL`, else `LC_MESSAGES`, else
/// `LANG`, the first set and not empty (`C` and `POSIX` too: they mean
/// no language, and stop the search as setlocale does); null without one.
pub fn fromEnv(env: *const std.process.Environ.Map) ?Locale {
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |k| {
        const v = env.get(k) orelse continue;
        if (v.len == 0) continue;
        return parse(v);
    }
    return null;
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

const testing = std.testing;

test "a POSIX locale or a BCP 47 tag gives its language, script and territory" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "ar_EG.UTF-8", "ar-EG" },
        .{ "en_US.utf8", "en-US" },
        .{ "he", "he" },
        .{ "pa-arab-pk", "pa-Arab-PK" },
        .{ "sr_RS@latin", "sr-Latn-RS" },
        .{ "uz_UZ.UTF-8@cyrillic", "uz-Cyrl-UZ" },
        .{ "es-419", "es-419" },
        // Review of #797: a variant, BCP 47's or a POSIX modifier's.
        .{ "ca-ES-valencia", "ca-ES-valencia" },
        .{ "ca_ES.UTF-8@valencia", "ca-ES-valencia" },
        .{ "be-tarask", "be-tarask" },
        .{ "el-polyton", "el-polyton" },
        .{ "de-1996", "de-1996" },
        .{ "de_DE@euro", "de-DE" },
        .{ "en-US-toolongvariant", null },
        .{ "C", null },
        .{ "C.UTF-8", null },
        .{ "POSIX", null },
        .{ "", null },
        .{ "x", null },
        .{ "en_US_extra_bits", null },
        .{ "../../etc", null },
        .{ &@as([65]u8, @splat('a')), null },
    };
    for (cases) |c| {
        const l = parse(c[0]);
        if (c[1]) |want| {
            var buf: [32]u8 = undefined;
            try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buf, "{f}", .{l.?}));
        } else try testing.expectEqual(null, l);
    }
}

test "Arabic, Hebrew, Persian and Urdu flow right to left; a named script decides" {
    const cases = [_]struct { []const u8, Direction }{
        .{ "ar_EG.UTF-8", .rtl }, .{ "he_IL", .rtl },   .{ "fa_IR", .rtl },   .{ "ur_PK", .rtl },
        .{ "iw_IL", .rtl },       .{ "en_US", .ltr },   .{ "hi_IN", .ltr },   .{ "zh_CN", .ltr },
        .{ "pa-Arab-PK", .rtl },  .{ "pa_IN", .ltr },   .{ "ku-Arab", .rtl }, .{ "ku_TR", .ltr },
        .{ "uz@arabic", .rtl },   .{ "az-Latn", .ltr },
    };
    for (cases) |c| try testing.expectEqual(c[1], parse(c[0]).?.direction());
}

test "the environment: LC_ALL, then LC_MESSAGES, then LANG, empty ones skipped, C stops the search" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, fromEnv(&env));
    try env.put("LANG", "en_GB.UTF-8");
    try testing.expectEqualStrings("en", fromEnv(&env).?.language.slice());
    try env.put("LC_MESSAGES", "he_IL.UTF-8");
    try testing.expectEqualStrings("he", fromEnv(&env).?.language.slice());
    try env.put("LC_ALL", "");
    try testing.expectEqualStrings("he", fromEnv(&env).?.language.slice());
    try env.put("LC_ALL", "ar_EG.UTF-8");
    try testing.expectEqualStrings("ar", fromEnv(&env).?.language.slice());
    try env.put("LC_ALL", "C");
    try testing.expectEqual(null, fromEnv(&env));
}
