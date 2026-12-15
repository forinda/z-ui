// SPDX-License-Identifier: MIT

//! Fonts that ship inside zui, so an app shows text on any system without
//! searching for installed fonts.
//!
//! - `mono`: JetBrains Mono Regular 2.304, https://github.com/JetBrains/JetBrainsMono
//! - `mono_bold`, `mono_italic`: its Bold and Italic, from the same
//!   release (277,828 and 276,840 bytes): code's bold and italic tokens
//!   (`Theme.TokenStyle`). Bold italic is the italic made bold, and
//!   Inter's italic is made up too (`text.styled`): it would add about
//!   410 KB to every app that uses it.
//! - `sans`: Inter Regular 4.1, https://github.com/rsms/inter
//! - `sans_semibold`, `sans_bold`: its SemiBold and Bold, from the same
//!   release's `extras/ttf` (419,744 and 420,428 bytes): headings and
//!   titles (`Theme.TextRole`), bold text (`text.Styles`). An app that
//!   never names them doesn't carry them.
//!
//! Both families are under the SIL Open Font License 1.1 (not MIT); the
//! license texts (one per family, all its styles) sit beside the font
//! files in `bundled/`. All are TrueType
//! (`glyf`) builds, the outline format our font engine reads.
//!
//! The bytes are embedded at compile time and only end up in a binary
//! that references them.

const std = @import("std");
const Font = @import("Font.zig");

/// JetBrains Mono Regular (.ttf): code and other monospaced text.
pub const mono: []const u8 = @embedFile("bundled/JetBrainsMono-Regular.ttf");

/// JetBrains Mono Bold (.ttf): bold code (`text.Styles.bold`).
pub const mono_bold: []const u8 = @embedFile("bundled/JetBrainsMono-Bold.ttf");

/// JetBrains Mono Italic (.ttf): italic code (`text.Styles.italic`).
pub const mono_italic: []const u8 = @embedFile("bundled/JetBrainsMono-Italic.ttf");

/// Inter Regular (.ttf): UI text.
pub const sans: []const u8 = @embedFile("bundled/Inter-Regular.ttf");

/// Inter SemiBold (.ttf): headings (`text.Styles.semibold`).
pub const sans_semibold: []const u8 = @embedFile("bundled/Inter-SemiBold.ttf");

/// Inter Bold (.ttf): titles and bold text (`text.Styles.bold`).
pub const sans_bold: []const u8 = @embedFile("bundled/Inter-Bold.ttf");

const testing = std.testing;
const raster = @import("rasterize.zig");
const Rasterizer = @import("../render/Rasterizer.zig");

test "bundled fonts parse and map Latin letters" {
    inline for (.{ mono, mono_bold, mono_italic, sans, sans_semibold, sans_bold }) |data| {
        const f = try Font.parse(data);
        for ("AZaz09{}") |c| try testing.expect(f.glyphIndex(c) != 0);
    }
}

test "mono advances are all the same width" {
    const f = try Font.parse(mono);
    const w = f.hMetric(f.glyphIndex('i')).advance;
    for ("W m.0_") |c| try testing.expectEqual(w, f.hMetric(f.glyphIndex(c)).advance);
}

test "every printable ASCII glyph rasterizes" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    inline for (.{ mono, mono_bold, mono_italic, sans }) |data| {
        const f = try Font.parse(data);
        for (0x21..0x7f) |c| {
            var g = (try raster.glyph(testing.allocator, &r, &f, f.glyphIndex(@intCast(c)), 14, 0, true)) orelse return error.TestUnexpectedResult;
            g.deinit(testing.allocator);
        }
    }
}

test "bundled fonts name themselves and say which is monospaced" {
    const names = @import("names.zig");
    var buf: [64]u8 = undefined;
    const m = try Font.parse(mono);
    const s = try Font.parse(sans);
    try testing.expectEqualStrings("JetBrains Mono", names.family(m.tables.name.?, &buf).?);
    try testing.expectEqualStrings("Regular", names.style(m.tables.name.?, &buf).?);
    try testing.expectEqualStrings("Inter", names.family(s.tables.name.?, &buf).?);
    try testing.expect(m.fixed_pitch);
    try testing.expect(!s.fixed_pitch);
}

test "the mono family's bold and italic name their style and keep the regular's advance" {
    const names = @import("names.zig");
    var buf: [64]u8 = undefined;
    const regular = try Font.parse(mono);
    const w = regular.hMetric(regular.glyphIndex('m')).advance;
    inline for (.{ mono_bold, mono_italic }, .{ "Bold", "Italic" }) |data, style| {
        const f = try Font.parse(data);
        try testing.expectEqualStrings("JetBrains Mono", names.family(f.tables.name.?, &buf).?);
        try testing.expectEqualStrings(style, names.style(f.tables.name.?, &buf).?);
        try testing.expect(f.fixed_pitch);
        for ("AZaz09{}") |c| try testing.expect(f.glyphIndex(c) != 0);
        try testing.expectEqual(w, f.hMetric(f.glyphIndex('m')).advance);
    }
}
