// SPDX-License-Identifier: MIT

//! Text, as `zui.text`: measuring and drawing a string in a list of
//! faces (`Face`, `width`, `lineMetrics`, from measure.zig) at the top,
//! and the layers under them:
//!
//! - `run`: shaped runs, glyphs placed once and drawn;
//! - `hit`: carets and selections on a run;
//! - `wrap`: a run cut into lines;
//! - `utf8`, `grapheme`, `bidi`, `linebreak`, `category`, `script`,
//!   `joining`: Unicode, from decoding to the annexes (UAX #29, #9, #14,
//!   #44, #24) and cursive joining (§9.2);
//! - `fuzzy`: fuzzy matching, for palettes and finders.
//!
//! Spec: https://www.unicode.org/reports/ (the annexes each file follows).

const measure = @import("measure.zig");

/// A font to draw with and its id in the glyph cache; a list of them is
/// a fallback list (`pick`).
pub const Face = measure.Face;
/// Bold and italic, for styled runs (`run.shapeStyled`).
pub const Style = measure.Style;
/// A face's bold, italic and bold italic faces (`Face.styles`).
pub const Styles = measure.Styles;
/// The face that draws a style in a face's family, and what of it is
/// made up (synthetic bold and italic).
pub const styled = measure.styled;
/// `pick` in a style: the face for it in the first family with the code
/// point, the glyph, and the style left to make up.
pub const pickStyled = measure.pickStyled;
/// How a code point asks to be shown: as a color emoji or as text (UTS #51).
pub const Presentation = measure.Presentation;
/// A code point's presentation from itself and the variation selector after it.
pub const presentation = measure.presentation;
/// The face, glyph and made-up style for a code point shown as `Presentation` asks.
pub const pickPresented = measure.pickPresented;
/// Ascent, descent and line height of a font at a size.
pub const LineMetrics = measure.LineMetrics;
/// Where an underline goes under the baseline, and how thick, in pixels.
pub const Underline = measure.Underline;
/// The underline a font asks for at a size (its `post` table's), else
/// one made up from the size.
pub const underline = measure.underline;
/// The underline for text set with a list of faces: the primary font's,
/// made up with none.
pub const underlineFor = measure.underlineFor;
/// `font`'s line metrics at `size` pixels.
pub const lineMetrics = measure.lineMetrics;
/// The line metrics of `text` drawn with `faces`: the tallest of the
/// faces it uses.
pub const lineMetricsFor = measure.lineMetricsFor;
/// How wide `text` is in `faces` at `size` pixels, kerned.
pub const width = measure.width;
/// Puts `text` into a draw list as glyphs, unshaped (`run` shapes).
pub const draw = measure.draw;
/// The first face with a glyph for `cp`, and the glyph; the first face
/// and glyph 0 (.notdef) when none has one.
pub const pick = measure.pick;
/// A glyph's advance at `size` pixels.
pub const advance = measure.advance;
/// The kerning between two glyphs at `size` pixels: 0 across faces and
/// in fixed-pitch fonts.
pub const kern = measure.kern;

/// Shaped runs: glyphs with positions and source bytes, drawn with
/// `run.draw`, cached across frames by `Frame.textRun`.
pub const run = @import("run.zig");
/// Hit testing on a run: caret x for a byte, byte for a click,
/// selection spans; at grapheme cluster boundaries.
pub const hit = @import("hit.zig");
/// Wrapping a shaped run into lines no wider than a width.
pub const wrap = @import("wrap.zig");
/// Never-failing UTF-8 decoding, the way text is drawn.
pub const utf8 = @import("utf8.zig");
/// Grapheme clusters (UAX #29): what a caret steps over.
pub const grapheme = @import("grapheme.zig");
/// Bidirectional text (UAX #9): embedding levels and visual order.
pub const bidi = @import("bidi.zig");
/// Line break opportunities (UAX #14): where wrapped text may end a line.
pub const linebreak = @import("linebreak.zig");
/// General categories of code points: `category.of(cp)`.
pub const category = @import("category.zig");
/// Scripts (UAX #24) of code points, and text cut into runs of one script.
pub const script = @import("script.zig");
/// Cursive joining (Arabic, Syriac, ...): each letter's form by its
/// neighbours, for the shaper.
pub const joining = @import("joining.zig");
/// #796: vertical orientation of characters (UAX #50).
pub const orientation = @import("orientation.zig");
/// Indic scripts' shaping categories and syllables (Devanagari to
/// Malayalam), for the Indic shaper (#404).
pub const indic = @import("indic.zig");
/// Khmer's syllables and two-part vowels, for the Khmer shaper (#823).
pub const khmer = @import("khmer.zig");
/// Myanmar's syllables and categories, for the Myanmar shaper (#824).
pub const myanmar = @import("myanmar.zig");
/// Fuzzy matching: subsequence scores and match positions.
pub const fuzzy = @import("fuzzy.zig");
/// Letter case (Unicode 17, every script): `upper`, `lower`, `isSmall`,
/// `isCapital`. Simple mappings, one code point to one: no special
/// casing (ß stays ß in upper case, not SS) and no locale rules (the
/// Turkish dotless i).
pub const case = @import("case.zig");

test "#635: an app reaches the case mappings as zui.text.case" {
    const std = @import("std");
    const text = @This();
    try std.testing.expectEqual('Ä', text.case.upper('ä'));
    try std.testing.expectEqual('σ', text.case.lower('Σ'));
    try std.testing.expectEqual('ß', text.case.upper('ß')); // simple: no SS
    try std.testing.expect(text.case.isCapital('Ж') and text.case.isSmall('ж'));
}

test "#625: an app reads the underline for its faces: the primary font's, made up with none" {
    const std = @import("std");
    const text = @This();
    const Font = @import("../font/Font.zig");
    const font = try Font.parse(@import("../font/bundled.zig").mono);
    const faces = [_]text.Face{.{ .font = &font, .id = 0 }};
    const u: text.Underline = text.underlineFor(&faces, 20);
    try std.testing.expectEqual(measure.underline(&font, 20), u);
    try std.testing.expect(u.top > 0 and u.thickness > 0);
    try std.testing.expectEqual(text.Underline{ .top = 2, .thickness = 20.0 / 14.0 }, text.underlineFor(&.{}, 20));
}
