// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Text measurement for layout, and placing text into a draw list.
//!
//! A run of text is laid out by advancing a pen by each glyph's advance
//! width (hmtx), scaled from font units to pixels by size / units_per_em.
//! Vertical metrics come from hhea: ascender above the baseline,
//! descender below it, line gap between lines.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/hhea,
//! .../hmtx

const std = @import("std");
const Font = @import("../font/Font.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;
const utf8 = @import("utf8.zig");

/// Vertical metrics of one line, in pixels.
pub const LineMetrics = struct {
    /// Baseline to the top of the tallest glyphs.
    ascent: f32,
    /// Baseline to the bottom of the deepest glyphs (positive).
    descent: f32,
    /// Baseline to baseline: ascent + descent + line gap.
    height: f32,
};

/// Line metrics of one font at `size` px.
pub fn lineMetrics(font: *const Font, size: f32) LineMetrics {
    const s = scale(font, size);
    const ascent = @as(f32, @floatFromInt(font.ascender)) * s;
    const descent = -@as(f32, @floatFromInt(font.descender)) * s;
    return .{ .ascent = ascent, .descent = descent, .height = ascent + descent + @as(f32, @floatFromInt(font.line_gap)) * s };
}

/// Line metrics for `text` set with `faces`: the tallest ascent and
/// deepest descent of the primary face and every fallback face the text
/// draws a code point from, and the larger line gap. So glyphs from a
/// taller fallback (CJK, emoji, symbols) fit in the line box.
///
/// A view with one line height for every line (a code editor) uses the
/// primary's `lineMetrics` instead and lets such glyphs reach into the
/// next line: one height keeps line positions simple arithmetic.
pub fn lineMetricsFor(faces: []const Face, text: []const u8, size: f32) LineMetrics {
    var m = lineMetrics(faces[0].font, size);
    var gap = m.height - m.ascent - m.descent;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        const f, _ = pick(faces, cp);
        if (f.font == faces[0].font) continue;
        const o = lineMetrics(f.font, size);
        m.ascent = @max(m.ascent, o.ascent);
        m.descent = @max(m.descent, o.descent);
        gap = @max(gap, o.height - o.ascent - o.descent);
    }
    m.height = m.ascent + m.descent + gap;
    return m;
}

/// A font and the id it was registered under in the GlyphCache. Text
/// takes a list of faces: a fallback chain, primary first.
pub const Face = struct { font: *const Font, id: u16 };

/// Width in pixels of `text` (UTF-8, any bytes) set in one line, each
/// code point from the first face in `faces` that has it.
// ponytail: advances only, no kerning or shaping (kern/GPOS/GSUB come
// with the shaping story); fine for monospace code.
pub fn width(faces: []const Face, text: []const u8, size: f32) f32 {
    var pen: f32 = 0;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        const f, const g = pick(faces, cp);
        pen += advance(f.font, g, size);
    }
    return pen;
}

/// Appends one glyph command per code point of `text`, pen starting at x
/// on baseline y, each code point from the first face that has it.
/// Returns the pen position after the last glyph.
pub fn draw(list: *DrawList, gpa: std.mem.Allocator, faces: []const Face, text: []const u8, x: f32, y: f32, size: f32, color: Color) error{OutOfMemory}!f32 {
    var pen = x;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        const f, const g = pick(faces, cp);
        try list.add(gpa, .{ .glyph = .{ .font = f.id, .glyph = g, .size = size, .x = pen, .y = y, .color = color } });
        pen += advance(f.font, g, size);
    }
    return pen;
}

/// The first face that maps `cp`, and its glyph; the primary face's
/// .notdef when none does. `faces` must not be empty.
// ponytail: walks the list per code point; cache (cp → face) per run if
// long fallback lists show in profiles.
pub fn pick(faces: []const Face, cp: u21) struct { Face, u16 } {
    for (faces) |f| {
        const g = f.font.glyphIndex(cp);
        if (g != 0) return .{ f, g };
    }
    return .{ faces[0], 0 };
}

/// How far `glyph` moves the pen at `size`, in pixels.
pub fn advance(font: *const Font, glyph: u16, size: f32) f32 {
    return @as(f32, @floatFromInt(font.hMetric(glyph).advance)) * scale(font, size);
}

fn scale(font: *const Font, size: f32) f32 {
    return size / @as(f32, @floatFromInt(font.units_per_em));
}

const testing = std.testing;
const TestFont = @import("../font/test_font.zig").TestFont;

// Test font: units per em 1000, ascender 800, descender -200, line gap 90;
// 'A' 'B' 'C' are glyphs 1-3 advancing 600, anything else is .notdef
// advancing 500.

test "line metrics scale with size" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const m = lineMetrics(&f, 10);
    try testing.expectEqual(8, m.ascent);
    try testing.expectEqual(2, m.descent);
    try testing.expectApproxEqAbs(10.9, m.height, 1e-5);
}

test "width sums advances, unmapped and invalid text included" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(0, width(&.{.{ .font = &f, .id = 0 }}, "", 10));
    try testing.expectEqual(18, width(&.{.{ .font = &f, .id = 0 }}, "ABC", 10));
    try testing.expectEqual(11, width(&.{.{ .font = &f, .id = 0 }}, "Az", 10));
    try testing.expectEqual(11, width(&.{.{ .font = &f, .id = 0 }}, "A\xFF", 10)); // U+FFFD, unmapped
    try testing.expectEqual(36, width(&.{.{ .font = &f, .id = 0 }}, "ABC", 20));
}

test "draw places one glyph command per code point and returns the pen" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    const end = try draw(&list, testing.allocator, &.{.{ .font = &f, .id = 7 }}, "AzB", 2, 30, 10, Color.hex(0xffffff));
    try testing.expectEqual(2 + 6 + 5 + 6, end);
    const cmds = list.commands.items;
    try testing.expectEqual(3, cmds.len);
    for (cmds, [_]f32{ 2, 8, 13 }, [_]u16{ 1, 0, 2 }) |c, x, g| {
        try testing.expectEqual(x, c.glyph.x);
        try testing.expectEqual(g, c.glyph.glyph);
        try testing.expectEqual(30, c.glyph.y);
        try testing.expectEqual(7, c.glyph.font);
    }
}

test "a line is as tall as the fonts its text uses, primary included" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{ .ascender = 1200, .descender = -400, .line_gap = 0 };
    defer t2.deinit();
    const primary = try Font.parse(try t1.build(false)); // A..C
    const emoji = try Font.parse(try t2.build(true)); // U+1F600..1F601, taller
    const faces = [_]Face{ .{ .font = &primary, .id = 0 }, .{ .font = &emoji, .id = 1 } };
    const own = lineMetrics(&primary, 10);

    // Only the primary is used: its metrics.
    try testing.expectEqual(own, lineMetricsFor(&faces, "AB", 10));
    try testing.expectEqual(own, lineMetricsFor(&faces, "", 10));
    // A missing code point is drawn as the primary's .notdef: no change.
    try testing.expectEqual(own, lineMetricsFor(&faces, "z", 10));
    // The emoji comes from the taller fallback: the line grows to fit it,
    // and keeps the primary's line gap.
    const tall = lineMetrics(&emoji, 10);
    const m = lineMetricsFor(&faces, "A\u{1F600}", 10);
    try testing.expectEqual(tall.ascent, m.ascent);
    try testing.expectEqual(tall.descent, m.descent);
    try testing.expectEqual(m.ascent + m.descent + own.height - own.ascent - own.descent, m.height);
    try testing.expect(m.height > own.height);
}

test "each code point takes the first font in the list that has it" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{};
    defer t2.deinit();
    const primary = try Font.parse(try t1.build(false)); // A..C, α β
    const emoji = try Font.parse(try t2.build(true)); // U+1F600..1F601
    const faces = [_]Face{ .{ .font = &primary, .id = 4 }, .{ .font = &emoji, .id = 9 } };

    // 😀 is glyph 3 in the second font (advance 6 at 10 px), not .notdef
    // (advance 5) in the first.
    try testing.expectEqual(12, width(&faces, "A\u{1F600}", 10));
    try testing.expectEqual(11, width(faces[0..1], "A\u{1F600}", 10));

    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    _ = try draw(&list, testing.allocator, &faces, "A\u{1F600}z", 0, 10, 10, Color.hex(0xffffff));
    const cmds = list.commands.items;
    for (cmds, [_]u16{ 4, 9, 4 }, [_]u16{ 1, 3, 0 }) |c, font, glyph| {
        try testing.expectEqual(font, c.glyph.font);
        try testing.expectEqual(glyph, c.glyph.glyph);
    }
}

test "golden: bundled fonts drawn through the software renderer" {
    const bundled = @import("../font/bundled.zig");
    const Bitmap = @import("../render/Bitmap.zig");
    const Rasterizer = @import("../render/Rasterizer.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const software = @import("../render/software.zig");
    const golden = @import("../render/golden.zig");

    const w = 240;
    const h = 52;
    var px: [w * h]u32 = @splat(0xff1e1e2e);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const mono = try Font.parse(bundled.mono);
    const sans = try Font.parse(bundled.sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const mono_id = try cache.addFont(mono);
    const sans_id = try cache.addFont(sans);

    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    const fg = Color.hex(0xcdd6f4);
    _ = try draw(&list, testing.allocator, &.{.{ .font = &mono, .id = mono_id }}, "fn main() -> {0x1f} != []", 4, 18, 14, fg);
    _ = try draw(&list, testing.allocator, &.{.{ .font = &sans, .id = sans_id }}, "The quick brown fox, ÆØÅ ß €", 4, 42, 15, fg);

    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    try golden.expectMatches(b, "text_bundled_fonts");
}
