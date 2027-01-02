// SPDX-License-Identifier: MIT

//! Text measurement (widths and line metrics, for widgets and layout's
//! text leaves), and placing text into a draw list at a pen position the
//! caller gives.
//!
//! A run of text is laid out by advancing a pen by each glyph's advance
//! width (hmtx), scaled from font units to pixels by size / units_per_em,
//! plus the kerning between it and the next glyph (font/kern.zig).
//! Vertical metrics come from hhea: ascender above the baseline,
//! descender below it, line gap between lines.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/hhea,
//! .../hmtx

const std = @import("std");
const Font = @import("../font/Font.zig");
const kerning = @import("../font/kern.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;
const utf8 = @import("utf8.zig");
const grapheme = @import("grapheme.zig");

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

/// Where an underline goes under a baseline, in pixels.
pub const Underline = struct {
    /// Baseline to the underline's top, down (positive below).
    top: f32,
    thickness: f32,
};

/// The underline `font` asks for at `size` (post.underlinePosition and
/// underlineThickness); without one, size/10 below the baseline and
/// size/14 thick, near what Latin fonts give.
pub fn underline(font: *const Font, size: f32) Underline {
    const u = font.underline orelse return .{ .top = size / 10, .thickness = size / 14 };
    const s = scale(font, size);
    return .{ .top = -@as(f32, @floatFromInt(u.position)) * s, .thickness = @as(f32, @floatFromInt(u.thickness)) * s };
}

/// The underline for text set with `faces`: the primary font's
/// (`underline`), or with no faces one made up from the size as for a
/// font without one.
pub fn underlineFor(faces: []const Face, size: f32) Underline {
    if (faces.len == 0) return .{ .top = size / 10, .thickness = size / 14 };
    return underline(faces[0].font, size);
}

/// Line metrics for `text` set with `faces`: the tallest ascent and
/// deepest descent of the primary face and every fallback face the text
/// draws a code point from (as shaping picks it: a color emoji's face
/// before a text face that has it plain), and the larger line gap. So glyphs from a
/// taller fallback (CJK, emoji, symbols) fit in the line box.
///
/// A view with one line height for every line (a code editor) uses the
/// primary's `lineMetrics` instead and lets such glyphs reach into the
/// next line: one height keeps line positions simple arithmetic. With no
/// faces, `noFaceMetrics`.
pub fn lineMetricsFor(faces: []const Face, text: []const u8, size: f32) LineMetrics {
    if (faces.len == 0) return noFaceMetrics(size);
    var m = lineMetrics(faces[0].font, size);
    var gap = m.height - m.ascent - m.descent;
    var at: usize = 0;
    while (at < text.len) {
        const d = utf8.decode(text[at..]);
        at += d.len;
        // The face shaping takes it from (`run.shape`): an emoji or text
        // as it and a variation selector after it ask.
        const rest = text[at..];
        const next: ?u21 = if (std.mem.startsWith(u8, rest, "\u{FE0E}")) 0xFE0E else if (std.mem.startsWith(u8, rest, "\u{FE0F}")) 0xFE0F else null;
        // Emoji_Presentation code points are all in 231A..2B55 and from
        // 1F004 on: most text needs no table lookup.
        const plain = next == null and (d.cp < 0x231A or (d.cp > 0x2B55 and d.cp < 0x1F004));
        const f, _, _ = if (plain) pickStyled(faces, d.cp, .{}) else pickPresented(faces, d.cp, .{}, presentation(d.cp, next));
        if (f.font == faces[0].font) continue;
        const o = lineMetrics(f.font, size);
        m.ascent = @max(m.ascent, o.ascent);
        m.descent = @max(m.descent, o.descent);
        gap = @max(gap, o.height - o.ascent - o.descent);
    }
    m.height = m.ascent + m.descent + gap;
    return m;
}

/// The most a line height multiplier is taken as (`withLineHeight`):
/// past it, lines a hundred sizes apart say nothing more.
pub const max_line_height: f32 = 100;

/// `mult` as `withLineHeight` takes it: null for NaN, infinite or not
/// above 0, held to `max_line_height`.
pub fn lineHeight(mult: ?f32) ?f32 {
    const k = mult orelse return null;
    if (!std.math.isFinite(k) or !(k > 0)) return null;
    return @min(k, max_line_height);
}

/// `m` with its line `height` set to `mult` times `size` (pixels),
/// rounded up to a whole pixel (CSS's unitless `line-height`): the
/// ascent and descent kept, so a line's glyphs sit centred in it with
/// half the extra space above and half below (CSS's half-leading).
/// Never under the glyphs' height (their ascent and descent, whole
/// pixels): lines don't overlap, so a line's ink, selection and
/// underline stay in its box (WCAG 1.4.12's spacing, not less). Null,
/// NaN, infinite or not above 0: `m` as it is.
pub fn withLineHeight(m: LineMetrics, size: f32, mult: ?f32) LineMetrics {
    const k = lineHeight(mult) orelse return m;
    var out = m;
    out.height = @max(1, @ceil(k * size), @ceil(m.ascent + m.descent));
    return out;
}

/// Line metrics with no face to ask (a `Ui` without `faces`): a line
/// 1.25 times the size, as `common.controlHeight` takes it, a fifth of it
/// below the baseline.
pub fn noFaceMetrics(size: f32) LineMetrics {
    return .{ .ascent = size, .descent = size / 4, .height = size * 1.25 };
}

/// A font and the id it was registered under in the GlyphCache. Text
/// takes a list of faces: a fallback chain, primary first.
pub const Face = struct {
    font: *const Font,
    id: u16,
    /// Ligatures and contextual alternates (code ligatures among them),
    /// applied by shaped runs (`run.shape`).
    ligatures: bool = true,
    /// The same family's bold, italic and bold italic faces, for styled
    /// runs (`run.shapeStyled`); a style it lacks is made up from the
    /// nearest face it has (`styled`).
    styles: ?*const Styles = null,
};

/// Bold and italic.
pub const Style = DrawList.FontStyle;

/// How heavy a widget's text is (`widgets.label`'s `weight`): drawn in
/// the family's face of that weight (`Styles`), else, for semibold, its
/// bold; bold without a bold face is made up (`Glyph.synthetic`).
pub const Weight = enum { regular, medium, semibold, bold };

/// A face's bold, italic and bold italic siblings (`Face.styles`), each
/// registered in the GlyphCache like any face. Their own `styles` are
/// not looked at.
pub const Styles = struct {
    /// A weight between regular and bold (600): headings
    /// (`Weight.semibold`); without it, bold stands in.
    semibold: ?Face = null,
    /// #1151: a weight just past regular (500, `Weight.medium`); without
    /// it, regular stands in (never a made-up bold).
    medium: ?Face = null,
    bold: ?Face = null,
    italic: ?Face = null,
    bold_italic: ?Face = null,
};

/// The face to draw `style` with in `face`'s family, and what of the
/// style is left for the glyph cache to make up (`synthetic`): the
/// style's own face if there is one; for bold italic without one, the
/// italic face made bold, else the bold face slanted; else `face` made
/// bold and slanted. A real italic is drawn before a made-up one: a
/// true italic's letters change shape, a slant only leans them.
pub fn styled(face: Face, style: Style) struct { Face, Style } {
    const s = face.styles orelse return .{ face, style };
    if (style.bold and style.italic) {
        if (s.bold_italic) |f| return .{ f, .{} };
        if (s.italic) |f| return .{ f, .{ .bold = true } };
        if (s.bold) |f| return .{ f, .{ .italic = true } };
    } else if (style.bold) {
        if (s.bold) |f| return .{ f, .{} };
    } else if (style.italic) {
        if (s.italic) |f| return .{ f, .{} };
    }
    return .{ face, style };
}

/// `pick` for text in `style`: the first face whose family maps `cp`,
/// in the face for the style (`styled`); a style face without the code
/// point gives way to its regular face, the style made up. Returns the
/// face, the glyph and the style left to make up. `faces` must not be
/// empty.
pub fn pickStyled(faces: []const Face, cp: u21, style: Style) struct { Face, u16, Style } {
    for (faces) |face| {
        const f, const made = styled(face, style);
        const g = f.font.glyphIndex(cp);
        if (g != 0) return .{ f, g, made };
        if (f.id == face.id) continue;
        const own = face.font.glyphIndex(cp);
        if (own != 0) return .{ face, own, style };
    }
    return .{ faces[0], 0, style };
}

/// How a code point asks to be shown (UTS #51): as a color emoji, as
/// text, or either (whatever face has it first).
pub const Presentation = enum { any, text, emoji };

/// How `cp` asks to be shown, with `next` the code point after it:
/// U+FE0E (VS15) asks for text, U+FE0F (VS16) for emoji; else emoji if
/// it is Emoji_Presentation ("😀"), any otherwise ("❤", "A").
/// Spec: https://www.unicode.org/reports/tr51/#Presentation_Style
pub fn presentation(cp: u21, next: ?u21) Presentation {
    if (next) |n| switch (n) {
        0xFE0E => return .text,
        0xFE0F => return .emoji,
        else => {},
    };
    return if (grapheme.emojiPresentation(cp)) .emoji else .any;
}

/// `pickStyled`, a face picked for `want`: an emoji from the first face
/// with a color glyph for it (`Font.isColorGlyph`; not made bold or
/// slanted), else from the first color font that has it at all (a
/// keycap's digit, which its ligatures color); text from the first face
/// with a glyph for it in no color; either way, `pickStyled` when no
/// face has it so.
pub fn pickPresented(faces: []const Face, cp: u21, style: Style, want: Presentation) struct { Face, u16, Style } {
    switch (want) {
        .any => {},
        .emoji => {
            for (faces) |face| {
                const g = face.font.glyphIndex(cp);
                if (g != 0 and face.font.isColorGlyph(g)) return .{ face, g, .{} };
            }
            // A color font's plain glyph: the start of a sequence its
            // ligatures draw in color (a keycap's digit).
            for (faces) |face| {
                const g = face.font.glyphIndex(cp);
                if (g != 0 and face.font.hasColor()) return .{ face, g, .{} };
            }
        },
        .text => for (faces) |face| {
            const f, const made = styled(face, style);
            const g = f.font.glyphIndex(cp);
            if (g != 0 and !f.font.isColorGlyph(g)) return .{ f, g, made };
            const own = face.font.glyphIndex(cp);
            if (own != 0 and !face.font.isColorGlyph(own)) return .{ face, own, style };
        },
    }
    return pickStyled(faces, cp, style);
}

/// Width in pixels of `text` (UTF-8, any bytes) set in one line, each
/// code point from the first face in `faces` that has it, pairs kerned.
/// With no faces, 0.
// ponytail: one glyph per code point: no ligatures or other substitutions
// (run.shape applies them), no complex scripts, no emoji presentation
// (VS16 doesn't pick a color face here; run.shape's `pickPresented` does).
pub fn width(faces: []const Face, text: []const u8, size: f32) f32 {
    if (faces.len == 0) return 0;
    var pen: f32 = 0;
    var prev: ?struct { Face, u16 } = null;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        const f, const g = pick(faces, cp);
        if (prev) |p| pen += kern(p[0], p[1], f, g, size);
        pen += advance(f.font, g, size);
        prev = .{ f, g };
    }
    return pen;
}

/// Appends one glyph command per code point of `text`, pen starting at x
/// on baseline y, each code point from the first face that has it.
/// Returns the pen position after the last glyph. With no faces, nothing:
/// x.
pub fn draw(list: *DrawList, gpa: std.mem.Allocator, faces: []const Face, text: []const u8, x: f32, y: f32, size: f32, color: Color) error{OutOfMemory}!f32 {
    if (faces.len == 0) return x;
    var pen = x;
    var prev: ?struct { Face, u16 } = null;
    var it: utf8.Iterator = .{ .bytes = text };
    while (it.next()) |cp| {
        const f, const g = pick(faces, cp);
        if (prev) |p| pen += kern(p[0], p[1], f, g, size);
        try list.add(gpa, .{ .glyph = .{ .font = f.id, .id = g, .size = size, .x = pen, .y = y, .color = color } });
        pen += advance(f.font, g, size);
        prev = .{ f, g };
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

/// The kerning between glyph `left` of face `a` and glyph `right` of face
/// `b` set next to it, in pixels at `size`. Glyphs from different faces
/// (a fallback beside the primary) aren't kerned, nor are fixed-pitch
/// fonts': code stays on its column grid.
// ponytail: Latin's kern features for any pair (no script itemization:
// widths of single-script labels); run.zig kerns each script with its own
// and not across a change of script. Shape a run where mixed scripts
// matter.
pub fn kern(a: Face, left: u16, b: Face, right: u16, size: f32) f32 {
    if (a.id != b.id or a.font.fixed_pitch) return 0;
    return @as(f32, @floatFromInt(kerning.pair(a.font, left, right))) * scale(a.font, size);
}

fn scale(font: *const Font, size: f32) f32 {
    return size / @as(f32, @floatFromInt(font.units_per_em));
}

const testing = std.testing;
const TestFont = @import("../font/test_font.zig").TestFont;

// TestFont.build(false), the text font most tests use: units per em
// 1000, ascender 800, descender -200, line gap 90; 'A' 'B' 'C' are glyphs
// 1-3 and α β glyphs 7 and 5, advancing 600; anything else is .notdef
// advancing 500. TestFont.build(true), the emoji font the fallback tests
// add beside it, is the same font with only U+1F600..1F601 mapped
// (glyphs 3-4, advancing 600); the line height test makes it taller
// through TestFont's metric fields.

test "#648: with no faces, text measures 0 wide, draws nothing and has line metrics from its size" {
    try testing.expectEqual(0, width(&.{}, "File", 14));
    const m = lineMetricsFor(&.{}, "File", 16);
    try testing.expectEqual(16 * 1.25, m.height);
    try testing.expectEqual(m.height, m.ascent + m.descent);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try testing.expectEqual(3, try draw(&list, testing.allocator, &.{}, "File", 3, 20, 14, .{ .r = 0, .g = 0, .b = 0 }));
    try testing.expectEqual(0, list.commands.items.len);
}

test "#959: a line height multiplier sets a line's height to whole pixels, never under the glyphs' box, glyphs kept; NaN, infinite or 0 and under leave it" {
    const m: LineMetrics = .{ .ascent = 13.5, .descent = 3.4, .height = 20.4 };
    const at15 = withLineHeight(m, 14, 1.5);
    try testing.expectEqual(21, at15.height);
    try testing.expectEqual(m.ascent, at15.ascent);
    try testing.expectEqual(m.descent, at15.descent);
    try testing.expectEqual(28, withLineHeight(m, 14, 2).height);
    try testing.expectEqual(17, withLineHeight(m, 14, 1).height); // never under the glyphs' 16.9
    try testing.expectEqual(17, withLineHeight(m, 14.2, 1).height);
    try testing.expectEqual(18, withLineHeight(m, 14.2, 1.2).height); // rounded up
    try testing.expectEqual(17, withLineHeight(m, 14, 0.5).height);
    try testing.expectEqual(1400, withLineHeight(m, 14, 1e9).height); // held to max_line_height
    for ([_]?f32{ null, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 0, -1 }) |bad| {
        try testing.expectEqual(m, withLineHeight(m, 14, bad));
    }
    try testing.expectEqual(17, withLineHeight(m, 14, 1e-9).height); // never under the glyphs
    try testing.expectEqual(1, withLineHeight(.{ .ascent = 0, .descent = 0, .height = 0 }, 14, 1e-9).height); // nor a pixel
}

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
        try testing.expectEqual(g, c.glyph.id);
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

test "an underline from the font's post table, scaled; made up from the size without one" {
    var t: TestFont = .{ .underline_position = -100, .underline_thickness = 50 };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(Underline{ .top = 2, .thickness = 1 }, underline(&f, 20));
    var none: TestFont = .{};
    defer none.deinit();
    const g = try Font.parse(try none.build(false));
    try testing.expectEqual(Underline{ .top = 2.8, .thickness = 2 }, underline(&g, 28));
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
        try testing.expectEqual(glyph, c.glyph.id);
    }
}

test "emoji presentation: from VS15 and VS16, else Emoji_Presentation" {
    try testing.expectEqual(.emoji, presentation(0x1F600, null));
    try testing.expectEqual(.text, presentation(0x1F600, 0xFE0E));
    try testing.expectEqual(.any, presentation(0x2764, null));
    try testing.expectEqual(.emoji, presentation(0x2764, 0xFE0F));
    try testing.expectEqual(.emoji, presentation('1', 0xFE0F)); // a keycap's start
    try testing.expectEqual(.any, presentation('A', 'B'));
}

test "an emoji takes a face with it in color; text a face with it in none" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{};
    defer t2.deinit();
    const text_font = try Font.parse(try t1.build(true)); // U+1F600..1F601, no color
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    const color_font = try Font.parse(data); // U+1F600 in color, U+1F601 not
    const faces = [_]Face{ .{ .font = &text_font, .id = 0 }, .{ .font = &color_font, .id = 1 } };
    const bold: Style = .{ .bold = true };
    for ([_]struct { u21, Presentation, u16, Style }{
        .{ 0x1F600, .emoji, 1, .{} }, // color, never made bold
        .{ 0x1F600, .any, 0, bold },
        // No face has it in color: the color font's plain glyph, which
        // its ligatures may color as part of a sequence.
        .{ 0x1F601, .emoji, 1, .{} },
    }) |case| {
        const f, const g, const made = pickPresented(&faces, case[0], bold, case[1]);
        try testing.expectEqual(case[2], f.id);
        try testing.expectEqual(3 + @as(u16, @intCast(case[0] - 0x1F600)), g);
        try testing.expectEqual(case[3], made);
    }
    // No color font at all: the text face, as asked.
    try testing.expectEqual(bold, pickPresented(faces[0..1], 0x1F600, bold, .emoji)[2]);
    // Text wanted, the color face first: the face without color.
    const backwards = [_]Face{ faces[1], faces[0] };
    try testing.expectEqual(0, pickPresented(&backwards, 0x1F600, .{}, .text)[0].id);
    try testing.expectEqual(1, pickPresented(&backwards, 0x1F600, .{}, .any)[0].id);
}

test "a line is as tall as the face shaping draws an emoji from, a taller color one" {
    var t1: TestFont = .{};
    defer t1.deinit();
    const text_font = try Font.parse(try t1.build(true)); // U+1F600, no color
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    var color_font = try Font.parse(data); // U+1F600 in color
    color_font.ascender = 1500;
    const faces = [_]Face{ .{ .font = &text_font, .id = 0 }, .{ .font = &color_font, .id = 1 } };
    const run = try @import("run.zig").shape(testing.allocator, &faces, "\u{1F600}", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(1, run.glyphs[0].font);
    try testing.expectEqual(lineMetrics(&color_font, 10).ascent, lineMetricsFor(&faces, "\u{1F600}", 10).ascent);
    // Asked for as text: the text face's line.
    try testing.expectEqual(lineMetrics(&text_font, 10), lineMetricsFor(&faces, "\u{1F600}\u{FE0E}", 10));
    // Empty: the primary's.
    try testing.expectEqual(lineMetrics(&text_font, 10), lineMetricsFor(&faces, "", 10));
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

test "a style draws with its own face, else the nearest made up" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const bold: Face = .{ .font = &f, .id = 1 };
    const italic: Face = .{ .font = &f, .id = 2 };
    const both: Face = .{ .font = &f, .id = 3 };
    const all: Styles = .{ .bold = bold, .italic = italic, .bold_italic = both };
    const no_bi: Styles = .{ .bold = bold, .italic = italic };
    const only_bold: Styles = .{ .bold = bold };
    const none: Face = .{ .font = &f, .id = 0 };
    const B: Style = .{ .bold = true };
    const I: Style = .{ .italic = true };
    const BI: Style = .{ .bold = true, .italic = true };
    for ([_]struct { styles: ?*const Styles, style: Style, id: u16, made: Style }{
        .{ .styles = &all, .style = .{}, .id = 0, .made = .{} },
        .{ .styles = &all, .style = B, .id = 1, .made = .{} },
        .{ .styles = &all, .style = I, .id = 2, .made = .{} },
        .{ .styles = &all, .style = BI, .id = 3, .made = .{} },
        .{ .styles = &no_bi, .style = BI, .id = 2, .made = B }, // the italic made bold
        .{ .styles = &only_bold, .style = BI, .id = 1, .made = I }, // the bold slanted
        .{ .styles = &only_bold, .style = I, .id = 0, .made = I },
        .{ .styles = null, .style = BI, .id = 0, .made = BI },
    }) |c| {
        var face = none;
        face.styles = c.styles;
        const got, const made = styled(face, c.style);
        try testing.expectEqual(c.id, got.id);
        try testing.expectEqual(c.made, made);
    }
}

test "a styled code point comes from the first family that maps it; a style face without it gives way to its regular" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{};
    defer t2.deinit();
    const text_font = try Font.parse(try t1.build(false)); // A..C
    const emoji = try Font.parse(try t2.build(true)); // U+1F600.., no A..C
    const emoji_bold: Styles = .{ .bold = .{ .font = &emoji, .id = 3 } };
    const text_bold: Styles = .{ .bold = .{ .font = &emoji, .id = 2 } }; // a "bold" missing A..C
    const faces = [_]Face{ .{ .font = &text_font, .id = 0, .styles = &text_bold }, .{ .font = &emoji, .id = 1, .styles = &emoji_bold } };
    const B: Style = .{ .bold = true };
    const a, const ga, const ma = pickStyled(&faces, 'A', B);
    try testing.expectEqual(0, a.id);
    try testing.expectEqual(1, ga);
    try testing.expectEqual(B, ma); // made up from the regular
    const e, _, const me = pickStyled(&faces, 0x1F600, B);
    try testing.expectEqual(2, e.id); // the text font's "bold" maps it first
    try testing.expectEqual(Style{}, me);
    const n, const gn, const mn = pickStyled(&faces, 'z', B);
    try testing.expectEqual(0, n.id); // .notdef of the primary, made up
    try testing.expectEqual(0, gn);
    try testing.expectEqual(B, mn);
    const p, _, const mp = pickStyled(&faces, 'A', .{});
    try testing.expectEqual(0, p.id);
    try testing.expectEqual(Style{}, mp);
}

test "kerning pulls pairs in, within one face, never in fixed-pitch fonts" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const s: Face = .{ .font = &sans, .id = 0 };
    const A = sans.glyphIndex('A');
    const V = sans.glyphIndex('V');
    const sum = advance(&sans, A, 20) + advance(&sans, V, 20);
    try testing.expect(kern(s, A, s, V, 20) < 0);
    try testing.expectEqual(sum + kern(s, A, s, V, 20), width(&.{s}, "AV", 20));
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try testing.expectEqual(width(&.{s}, "AV", 20), try draw(&list, testing.allocator, &.{s}, "AV", 0, 0, 20, Color.hex(0)));
    try testing.expectEqual(advance(&sans, A, 20) + kern(s, A, s, V, 20), list.commands.items[1].glyph.x);
    // Another face's glyphs (a fallback) aren't kerned with this one's.
    const other: Face = .{ .font = &sans, .id = 1 };
    try testing.expectEqual(0, kern(s, A, other, V, 20));
    // Fixed pitch: columns stay on a grid.
    var kerned = sans;
    kerned.fixed_pitch = true;
    const k: Face = .{ .font = &kerned, .id = 0 };
    try testing.expectEqual(0, kern(k, A, k, V, 20));
}

/// Test-only: draws `sample` in Inter at `size` px, `fg` on `bg`, into
/// `b` (cleared to `bg` first) with `cache`'s contrast and gamma.
fn drawSample(b: *@import("../render/Bitmap.zig"), cache: *@import("../font/GlyphCache.zig"), sans: *const Font, id: u16, size: f32, fg: Color, bg: Color) !void {
    const Rasterizer = @import("../render/Rasterizer.zig");
    const software = @import("../render/software.zig");
    b.clear(bg);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    _ = try draw(&list, testing.allocator, &.{.{ .font = sans, .id = id }}, sample, 2, @round(size * 1.2), size, fg);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try software.render(testing.allocator, list.commands.items, b, &r, cache);
}

const sample = "The quick brown fox jumps over the lazy dog";

/// Test-only: how much ink `b` shows: per pixel, its luma's distance from
/// the background's over the text's, summed. Luma is Rec. 709 weights on
/// sRGB-encoded values, close to how light a pixel looks.
fn apparentInk(b: @import("../render/Bitmap.zig"), fg: Color, bg: Color) f64 {
    const luma = struct {
        fn f(r: u32, g: u32, bl: u32) f64 {
            return 0.2126 * @as(f64, @floatFromInt(r)) + 0.7152 * @as(f64, @floatFromInt(g)) + 0.0722 * @as(f64, @floatFromInt(bl));
        }
    }.f;
    const lb = luma(bg.r, bg.g, bg.b);
    const span = luma(fg.r, fg.g, fg.b) - lb;
    var ink: f64 = 0;
    for (0..@intCast(b.height)) |y| for (0..@intCast(b.width)) |x| {
        const p = b.get(@intCast(x), @intCast(y));
        ink += (luma(p >> 16 & 0xff, p >> 8 & 0xff, p & 0xff) - lb) / span;
    };
    return ink;
}

test "dark text on light and light text on dark carry the same ink" {
    // The light and dark themes' text on their surfaces. Blending glyph
    // coverage in plain linear light makes the first about 30% lighter
    // than the second; the contrast and gamma tables bring them together.
    const Bitmap = @import("../render/Bitmap.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(sans);
    const light: [2]Color = .{ .hex(0x4c4f69), .hex(0xe6e9ef) };
    const dark: [2]Color = .{ .hex(0xcdd6f4), .hex(0x181825) };
    const w = 320;
    const h = 24;
    var px: [w * h]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    for ([_]f32{ 11, 12, 13, 14 }) |size| {
        try drawSample(&b, &cache, &sans, id, size, light[0], light[1]);
        const on_light = apparentInk(b, light[0], light[1]);
        try drawSample(&b, &cache, &sans, id, size, dark[0], dark[1]);
        const on_dark = apparentInk(b, dark[0], dark[1]);
        // Measured with the defaults: 0.97–0.98 at every size (0.60–0.65
        // without them). What's left comes from each table guessing the
        // background as the text's opposite and from luminance buckets;
        // 5% is less than a pixel's worth of stem on this line.
        try testing.expectApproxEqRel(on_dark, on_light, 0.05);
    }
}

test "golden: Inter at 11–14 px, dark on light and light on dark, with and without text contrast" {
    const Bitmap = @import("../render/Bitmap.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const TextContrast = @import("../render/TextContrast.zig");
    const golden = @import("../render/golden.zig");
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(sans);
    const w = 300;
    const h = 20;
    var px: [2 * w * 4 * h]u32 = undefined;
    const whole: Bitmap = .{ .pixels = &px, .width = 2 * w, .height = 4 * h, .stride = 2 * w };
    inline for (.{ TextContrast.off, TextContrast.default }, .{ "text_contrast_off", "text_contrast_on" }) |tc, name| {
        cache.contrast = tc;
        cache.hint_max_px = 0; // contrast alone; hinting has its own goldens
        for ([_]f32{ 11, 12, 13, 14 }, 0..) |size, row| {
            var left = whole.view(0, @intCast(row * h), w, @intCast((row + 1) * h));
            try drawSample(&left, &cache, &sans, id, size, .hex(0x4c4f69), .hex(0xe6e9ef));
            var right = whole.view(w, @intCast(row * h), 2 * w, @intCast((row + 1) * h));
            try drawSample(&right, &cache, &sans, id, size, .hex(0xcdd6f4), .hex(0x181825));
        }
        try golden.expectMatches(whole, name);
    }
}

test "golden: Inter at 11–14 px, dark on light and light on dark, with and without autohinting" {
    const Bitmap = @import("../render/Bitmap.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const golden = @import("../render/golden.zig");
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(sans);
    const w = 300;
    const h = 20;
    var px: [2 * w * 4 * h]u32 = undefined;
    const whole: Bitmap = .{ .pixels = &px, .width = 2 * w, .height = 4 * h, .stride = 2 * w };
    inline for (.{ 0, 20 }, .{ "text_hint_off", "text_hint_on" }) |max, name| {
        cache.hint_max_px = max;
        for ([_]f32{ 11, 12, 13, 14 }, 0..) |size, row| {
            var left = whole.view(0, @intCast(row * h), w, @intCast((row + 1) * h));
            try drawSample(&left, &cache, &sans, id, size, .hex(0x4c4f69), .hex(0xe6e9ef));
            var right = whole.view(w, @intCast(row * h), 2 * w, @intCast((row + 1) * h));
            try drawSample(&right, &cache, &sans, id, size, .hex(0xcdd6f4), .hex(0x181825));
        }
        try golden.expectMatches(whole, name);
    }
}
