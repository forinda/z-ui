// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Fonts that ship inside zui, so an app shows text on any system without
//! searching for installed fonts.
//!
//! - `mono`: JetBrains Mono Regular 2.304, https://github.com/JetBrains/JetBrainsMono
//! - `sans`: Inter Regular 4.1, https://github.com/rsms/inter
//!
//! Both are under the SIL Open Font License 1.1 (not MPL); the license
//! texts sit beside the font files in `bundled/`. Both are TrueType
//! (`glyf`) builds, the outline format our font engine reads.
//!
//! The bytes are embedded at compile time and only end up in a binary
//! that references them.

const std = @import("std");
const Font = @import("Font.zig");

/// JetBrains Mono Regular (.ttf): code and other monospaced text.
pub const mono: []const u8 = @embedFile("bundled/JetBrainsMono-Regular.ttf");

/// Inter Regular (.ttf): UI text.
pub const sans: []const u8 = @embedFile("bundled/Inter-Regular.ttf");

const testing = std.testing;
const raster = @import("rasterize.zig");
const Rasterizer = @import("../render/Rasterizer.zig");

test "bundled fonts parse and map Latin letters" {
    inline for (.{ mono, sans }) |data| {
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
    inline for (.{ mono, sans }) |data| {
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
