// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cursive joining: Arabic, Syriac, N'Ko, Mongolian and the other
//! scripts whose letters join their neighbours take a form by what is
//! on each side of them. A letter joined on both sides is medial, joined
//! only to the one before (in logical order) final, only to the one
//! after initial, to neither isolated. The font draws each form through
//! its features of the same name (`isol`, `fina`, `medi`, `init`:
//! font/gsub.zig applies each only to the glyphs of its form).
//!
//! What a character does comes from its Joining_Type (ArabicShaping.txt,
//! generated into joining_tables.zig by tools/gen_joining.zig): dual
//! joining letters (beh) join both ways, right joining ones (alef) only
//! to the character before, left joining ones only to the one after,
//! non-joining ones (space, ZWNJ) break the chain, join causing ones
//! (tatweel, ZWJ) join both ways as a dual joining letter does, and
//! transparent ones (the marks: fatha over a letter) are passed over, so
//! a vowel sign doesn't break a word's joins.
//!
//! Forms are found in logical order, before bidi reorders anything, by
//! a state machine of the previous character's join (`forms`): each
//! character sets its own form and may change the one before it (an
//! isolated letter becomes initial once the next joins it). Syriac adds
//! Alaph's final forms after a non-joining letter (`fin2`) and after
//! Dalath or Rish (`fin3`), and its medial form (`med2`), as the Unicode
//! standard's Syriac section describes; HarfBuzz's Arabic shaper works the
//! same way, and is the reference these tests follow.
//!
//! Spec: https://www.unicode.org/versions/latest/core-spec/chapter-9/#G7480
//! (§9.2 Arabic, Cursive Joining; §9.3 Syriac, Syriac Shaping),
//! https://www.unicode.org/Public/17.0.0/ucd/ArabicShaping.txt,
//! https://learn.microsoft.com/typography/script-development/arabic
// ponytail: no Mongolian free variation selectors carrying a form through
// (U+180B..U+180F, U+FE00..: they're transparent here), and no
// stretching (`stch`, Syriac's abbreviation mark). Add them with
// Mongolian text to test against.

const std = @import("std");
const tables = @import("joining_tables.zig");
const category = @import("category.zig");
const utf8 = @import("utf8.zig");
const Script = @import("script.zig").Script;

/// A character's Joining_Type (see joining_tables.zig).
pub const Type = tables.Type;

/// A joining form, named by its feature (`none` for characters that
/// don't join).
pub const Form = @import("../font/gsub.zig").Form;

/// `cp`'s Joining_Type: from ArabicShaping.txt, else Transparent for
/// marks (Mn, Me) and format characters (Cf), else Non_Joining.
pub fn typeOf(cp: u21) Type {
    if (cp < 0xAD) return .u; // ASCII and Latin-1 letters: none listed
    const rs = &tables.ranges;
    var lo: usize = 0;
    var hi: usize = rs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < rs[mid].lo) hi = mid else if (cp > rs[mid].hi) lo = mid + 1 else return rs[mid].type;
    }
    return switch (category.of(cp)) {
        .mn, .me, .cf => .t,
        else => .u,
    };
}

/// Whether text of script `s` is joined: the scripts ArabicShaping.txt
/// gives joining letters to.
pub fn joins(s: Script) bool {
    return switch (s) {
        .arab, .syrc, .mand, .mani, .mong, .nkoo, .phag, .phlp, .adlm, .rohg, .sogd, .ougr, .chrs => true,
        else => false,
    };
}

/// The joining form of each character of `text` (UTF-8, any bytes), at
/// its first byte in `out` (`out.len == text.len`; the bytes after a
/// character's first are set to `none`).
pub fn forms(text: []const u8, out: []Form) void {
    std.debug.assert(out.len == text.len);
    @memset(out, .none);
    var state: u3 = 0;
    var prev: ?usize = null; // the last character that wasn't transparent
    var i: usize = 0;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        defer i += d.len;
        const column: u3 = switch (typeOf(d.cp)) {
            .t => continue,
            .u => 0,
            .l => 1,
            .r => 2,
            .d => 3,
            .alaph => 4,
            .dalath_rish => 5,
        };
        const e = machine[state][column];
        if (prev) |p| if (e.prev != .none) {
            out[p] = e.prev;
        };
        out[i] = e.cur;
        prev = i;
        state = e.next;
    }
}

/// A step of the joining state machine: the form the previous
/// character takes (`none`: it keeps its own), the current one's, the
/// next state.
const Step = struct { prev: Form, cur: Form, next: u3 };

fn step(prev: Form, cur: Form, next: u3) Step {
    return .{ .prev = prev, .cur = cur, .next = next };
}

/// States (rows): 0 the previous character doesn't join (or there is
/// none); 1 it joins only backwards (right joining, or an isolated
/// Alaph); 2 it would join forwards and is isolated so far; 3 it would
/// join forwards and is final so far; 4 it is a final Alaph; 5 it is an
/// Alaph in fin2 or fin3; 6 it is Dalath or Rish. Columns: the current
/// character's type: non-joining, left, right, dual, Alaph, Dalath/Rish.
/// The same machine as HarfBuzz's Arabic shaper's.
const machine = [7][6]Step{
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.none, .isol, 1), step(.none, .isol, 2), step(.none, .isol, 1), step(.none, .isol, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.none, .isol, 1), step(.none, .isol, 2), step(.none, .fin2, 5), step(.none, .isol, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.init, .fina, 1), step(.init, .fina, 3), step(.init, .fina, 4), step(.init, .fina, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.medi, .fina, 1), step(.medi, .fina, 3), step(.medi, .fina, 4), step(.medi, .fina, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.med2, .isol, 1), step(.med2, .isol, 2), step(.med2, .fin2, 5), step(.med2, .isol, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.isol, .isol, 1), step(.isol, .isol, 2), step(.isol, .fin2, 5), step(.isol, .isol, 6) },
    .{ step(.none, .none, 0), step(.none, .isol, 2), step(.none, .isol, 1), step(.none, .isol, 2), step(.none, .fin3, 5), step(.none, .isol, 6) },
};

const testing = std.testing;

test "joining types: from the table, else by general category" {
    for ([_]struct { u21, Type }{
        .{ 0x628, .d }, // beh
        .{ 0x627, .r }, // alef
        .{ 0x64E, .t }, // fatha: a mark, not listed
        .{ 0x301, .t }, // combining acute, any script's
        .{ 0xAD, .t }, // soft hyphen: Cf
        .{ 0x200C, .u }, // ZWNJ: Cf, but listed as non-joining
        .{ 0x200D, .d }, // ZWJ: join causing
        .{ 0x640, .d }, // tatweel: join causing
        .{ 0x710, .alaph },
        .{ 0x72A, .dalath_rish },
        .{ 0xA872, .l }, // Phags-pa superfixed ra
        .{ 'a', .u },
        .{ ' ', .u },
        .{ 0x10FFFF, .u },
    }) |c| try testing.expectEqual(c[1], typeOf(c[0]));
}

test "scripts that join" {
    try testing.expect(joins(.arab));
    try testing.expect(joins(.syrc));
    try testing.expect(joins(.nkoo));
    try testing.expect(joins(.mong));
    try testing.expect(!joins(.latn));
    try testing.expect(!joins(.hebr));
    try testing.expect(!joins(.zyyy));
}

/// HarfBuzz's Arabic shaper's forms for each case (its joining state
/// machine), written out as data: the text and a form per character.
const cases = [_]struct { []const u8, []const Form }{
    .{ "\u{628}", &.{.isol} },
    .{ "\u{628}\u{628}", &.{ .init, .fina } },
    .{ "\u{628}\u{628}\u{628}", &.{ .init, .medi, .fina } },
    // Alef joins only to the letter before it.
    .{ "\u{628}\u{627}", &.{ .init, .fina } },
    .{ "\u{627}\u{628}", &.{ .isol, .isol } },
    .{ "\u{628}\u{627}\u{628}", &.{ .init, .fina, .isol } },
    // Lam alef: two forms here, one glyph after `rlig`.
    .{ "\u{644}\u{627}", &.{ .init, .fina } },
    // A vowel sign is passed over; it takes no form.
    .{ "\u{628}\u{64E}\u{628}", &.{ .init, .none, .fina } },
    .{ "\u{628}\u{64E}\u{651}\u{628}\u{64E}", &.{ .init, .none, .none, .fina, .none } },
    // ZWNJ breaks the join, ZWJ makes one, tatweel too.
    .{ "\u{628}\u{200C}\u{628}", &.{ .isol, .none, .isol } },
    .{ "\u{628}\u{200D}", &.{ .init, .fina } },
    .{ "\u{200D}\u{628}", &.{ .init, .fina } },
    .{ "\u{628}\u{640}\u{628}", &.{ .init, .medi, .fina } },
    // Spaces and Latin don't join.
    .{ "\u{628} \u{628}", &.{ .isol, .none, .isol } },
    .{ "\u{628}a\u{628}", &.{ .isol, .none, .isol } },
    // Persian: "I want" with a ZWNJ after its prefix.
    .{ "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}", &.{ .init, .fina, .none, .init, .fina, .isol, .init, .fina } },
    // Left joining: joins only to the character after it.
    .{ "\u{A872}\u{A840}", &.{ .init, .fina } },
    .{ "\u{A840}\u{A872}", &.{ .isol, .isol } },
    // Syriac Alaph: final after a joining letter, fin2 after a
    // non-joining one, fin3 after Dalath or Rish, med2 between.
    .{ "\u{710}", &.{.isol} },
    .{ "\u{712}\u{710}", &.{ .init, .fina } },
    .{ "\u{710}\u{710}", &.{ .isol, .fin2 } },
    .{ "\u{715}\u{710}", &.{ .isol, .fin3 } },
    .{ "\u{72A}\u{710}", &.{ .isol, .fin3 } },
    .{ "\u{712}\u{710}\u{712}", &.{ .init, .med2, .isol } },
    .{ "\u{710}\u{710}\u{712}", &.{ .isol, .isol, .isol } },
    .{ "", &.{} },
};

test "forms: HarfBuzz's Arabic shaper's results" {
    for (cases) |c| {
        var out: [64]Form = undefined;
        const got = out[0..c[0].len];
        forms(c[0], got);
        // One form per character, at its first byte.
        var each: [16]Form = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < c[0].len) {
            const d = utf8.decode(c[0][i..]);
            for (got[i + 1 .. i + d.len]) |f| try testing.expectEqual(Form.none, f);
            each[n] = got[i];
            n += 1;
            i += d.len;
        }
        testing.expectEqualSlices(Form, c[1], each[0..n]) catch |e| {
            std.debug.print("case: {any}\n", .{c[0]});
            return e;
        };
    }
}

test "forms: malformed UTF-8 is a non-joining character per bad byte" {
    var out: [5]Form = undefined;
    forms("\u{628}\xff\u{628}", &out);
    try testing.expectEqualSlices(Form, &.{ .isol, .none, .none, .isol, .none }, &out);
}
