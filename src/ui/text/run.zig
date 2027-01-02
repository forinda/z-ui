// SPDX-License-Identifier: MIT

//! Shaped runs: a string laid out once, at a size, in a list of faces:
//! each glyph's face, id, position and the byte of the text it came from.
//! Drawing a run, measuring it, and hit testing (x ↔ byte, carets,
//! selections) all read the same glyphs instead of looking every code
//! point up again.
//!
//! `Cache` keeps runs across frames: an editor draws mostly the same lines
//! frame after frame. A run not asked for during a frame is dropped when
//! the next frame begins, like widget state (core/store.zig).
//!
//! Shaping: the text cut into runs of one script (script.zig, UAX #24),
//! each code point's glyph from the first face that has it, then each
//! stretch of one script and face through the substitutions of that
//! script's features (GSUB: ligatures, contextual alternates; see
//! font/gsub.zig), then placed by the font's positioning (GPOS, see
//! font/gpos.zig: advances from hmtx, marks on their bases and on each
//! other, cursive joins; marks take no advance), then kerned with the
//! next glyph of the same face and script (the script's `kern`
//! features): a glyph's `advance` includes its kerning, so the next
//! glyph starts where its box ends. A glyph is drawn at its pen `x`
//! moved by `dx`, `dy` (a mark over its base); carets and widths use
//! the pen alone, so a mark, inside its base's grapheme cluster, takes
//! no caret place. A ligature keeps the byte of its first character;
//! hit.zig splits its width between the characters it covers.
//!
//! Bold and italic (`shapeStyled`): a byte's style picks the face in
//! each family's `Face.styles`; where a family has no face for it the
//! glyph is marked `synthetic`, and the glyph cache makes it up (wider
//! ink for bold, a 12° slant for italic, as FreeType does). Made-up bold
//! keeps the regular's advance, so code stays on its grid.
//!
//! Bidirectional text (bidi.zig, UAX #9): each code point gets an
//! embedding level, the paragraph's direction from its first strong
//! character. Stretches split where the level changes; brackets at odd
//! levels mirror; then glyphs, each with the marks after it, are placed
//! in visual order. `glyphs` stays in byte order, so x no longer rises
//! with it once `rtl` is set.
//!
//! Joining scripts (Arabic, Syriac, ...: joining.zig): each character's
//! joining form is found over its whole script run, in logical order,
//! before any face or level splits it; each glyph carries its form into
//! GSUB, which applies `isol`, `fina`, `medi`, `init` and the rest to
//! the glyphs of that form, in HarfBuzz's Arabic shaper's stages. Right
//! to left a base and its marks show in reverse (`placeVisually`), so a
//! mark, or any glyph with no advance after its base, is drawn from the
//! base's pen, as HarfBuzz lays them out.
// Indic scripts (#404) go through font/indic.zig in gsub.apply's place,
// the Universal Shaping Engine's (#779) through font/use.zig, their text
// made ready as HarfBuzz's is (`indicItems`, `useItems`), and GPOS kerns
// them. ponytail: marks and ZWJ join the cluster before them only in
// Indic and USE scripts' runs (HarfBuzz forms such clusters
// everywhere). No Unicode normalization outside them: e + U+0301
// is é only where the font's GSUB composes it (HarfBuzz composes when
// the font has the precomposed glyph).

const std = @import("std");
const wrap = @import("wrap.zig");
const DrawList = @import("../render/DrawList.zig");
const Color = @import("../render/color.zig").Color;
const measure = @import("measure.zig");
const utf8 = @import("utf8.zig");
const gsub = @import("../font/gsub.zig");
const bidi = @import("bidi.zig");
const script = @import("script.zig");
const kern = @import("../font/kern.zig");
const gpos = @import("../font/gpos.zig");
const joining = @import("joining.zig");
const indic = @import("indic.zig");
const indic_shaper = @import("../font/indic.zig");
const use = @import("use.zig");
const use_shaper = @import("../font/use.zig");
const khmer = @import("khmer.zig");
const khmer_shaper = @import("../font/khmer.zig");
const myanmar = @import("myanmar.zig");
const myanmar_shaper = @import("../font/myanmar.zig");
const category = @import("category.zig");
const grapheme = @import("grapheme.zig");
const orientation = @import("orientation.zig");
const Face = measure.Face;
const compact = @import("../hash_map.zig").compact;

/// One glyph of a run.
pub const Glyph = struct {
    /// GlyphCache font id (`Face.id`) and glyph in that font.
    font: u16,
    glyph: u16,
    /// Pen position from the run's start, and how far the pen moves.
    x: f32,
    advance: f32,
    /// Byte offset in the text of the code point it shows.
    byte: u32,
    /// Its bidi embedding level: odd is right to left (bidi.zig).
    level: u8 = 0,
    /// Where it is drawn from its pen position, in pixels, y down: a
    /// mark moved onto its base, a glyph raised to join its neighbour
    /// (font/gpos.zig).
    dx: f32 = 0,
    dy: f32 = 0,
    /// Bold or italic its face lacks, for the glyph cache to make up
    /// (`measure.styled`).
    synthetic: measure.Style = .{},
    /// #796: in a vertical run, drawn turned a quarter clockwise (Latin,
    /// digits: UAX #50's rotated); `x`, `dx` and `dy` are then a
    /// horizontal run's, the line its baseline.
    sideways: bool = false,
    /// A default ignorable drawn as the face's space with no advance (a
    /// word joiner, a bidi mark): not a mark on the glyph before it.
    hidden: bool = false,
};

/// A laid-out string.
pub const Run = struct {
    glyphs: []const Glyph,
    /// Pen position after the last glyph.
    width: f32,
    size: f32,
    /// Length of the text in bytes.
    len: u32,
    /// Some glyphs are right to left: x no longer rises with the byte.
    rtl: bool = false,
    /// #796: a top-to-bottom line (`shapeVertical`): each glyph's `x` and
    /// `advance` are down the line, `width` its length.
    vertical: bool = false,
};

/// #796: `text` laid out top to bottom at `size` (CSS Writing Modes'
/// `vertical-rl` with `text-orientation: mixed`, by UAX #50): upright
/// characters (CJK, kana, hangul; Tu, and Tr where the font has a
/// vertical form) each in the first face that has it, through `vert`
/// (`gsub.applyVertical`), advanced by vmtx (`Font.vAdvance`) and drawn
/// from their vertical origin (`dx` half the glyph's width to the left
/// of the line's middle, `dy` its `Font.vOriginY` below the pen), as
/// HarfBuzz places them; every other stretch shaped as a horizontal run
/// (`shape`, left to right) and turned sideways, its baseline down the
/// middle of the line (`Glyph.sideways`: `dy` moves its em box's middle
/// there). Drawn by `drawVertical`.
// ponytail: no GPOS in upright stretches (marks, `vkrn`, `vpal`), a
// combining mark takes its own advance, no emoji presentation, a
// sideways stretch is always left to right, and no `tate-chu-yoko`
// (two digits upright together): CSS's further steps.
pub fn shapeVertical(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32) error{OutOfMemory}!Run {
    return shapeVerticalStyled(gpa, faces, all, size, .{});
}

/// `shapeVertical` all in `style` (review of #796): upright glyphs from
/// each family's face of it, else made up (`Glyph.synthetic`), sideways
/// stretches through `shapeStyled`.
pub fn shapeVerticalStyled(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, style: measure.Style) error{OutOfMemory}!Run {
    const text = all[0..@min(all.len, std.math.maxInt(u32))];
    if (faces.len == 0) return .{ .glyphs = &.{}, .width = 0, .size = size, .len = @intCast(text.len), .vertical = true };
    var glyphs: std.ArrayList(Glyph) = .empty;
    errdefer glyphs.deinit(gpa);
    var items: std.ArrayList(gsub.Item) = .empty;
    defer items.deinit(gpa);
    var pen: f32 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const first = try uprightAt(gpa, faces, text, at, style);
        // Its script: an upright stretch is one script's (review of
        // #796), Common and Inherited joining any.
        var run_script = ownScript(utf8.decode(text[at..]).cp);
        var end = at + utf8.decode(text[at..]).len;
        while (end < text.len) {
            const next = try uprightAt(gpa, faces, text, end, style);
            if ((next == null) != (first == null)) break;
            if (first != null) {
                if (next.?.face.id != first.?.face.id) break;
                if (ownScript(utf8.decode(text[end..]).cp)) |sc| {
                    if (run_script) |rs| if (rs != sc) break;
                    run_script = sc;
                }
            }
            end += utf8.decode(text[end..]).len;
        }
        if (first) |up| {
            const face = up.face;
            items.clearRetainingCapacity();
            const tags = if (run_script) |sc| script.otTags(sc) else &.{};
            var i = at;
            while (i < end) {
                const d = utf8.decode(text[i..]);
                try items.append(gpa, .{ .glyph = face.font.glyphIndex(d.cp), .byte = @intCast(i), .origin = @intCast(i) });
                i += d.len;
            }
            try gsub.applyVertical(gpa, face.font, &items, tags);
            const em = size / @as(f32, @floatFromInt(face.font.units_per_em));
            try glyphs.ensureUnusedCapacity(gpa, items.items.len);
            for (items.items) |it| {
                const advance = @as(f32, @floatFromInt(face.font.vAdvance(it.glyph))) * em;
                glyphs.appendAssumeCapacity(.{
                    .font = face.id,
                    .glyph = it.glyph,
                    .x = pen,
                    .advance = advance,
                    .byte = it.byte,
                    .dx = -@as(f32, @floatFromInt(face.font.hMetric(it.glyph).advance)) * em / 2,
                    .dy = @as(f32, @floatFromInt(try face.font.vOriginY(gpa, it.glyph))) * em,
                    .synthetic = up.synthetic,
                });
                pen += advance;
            }
        } else {
            const whole = [_]Colored{.{ .start = 0, .end = @intCast(end - at), .color = .hex(0), .style = style }};
            const h = try shapeStyled(gpa, faces, text[at..end], size, .ltr, if (style.bold or style.italic) &whole else &.{});
            defer gpa.free(h.glyphs);
            try glyphs.ensureUnusedCapacity(gpa, h.glyphs.len);
            for (h.glyphs) |g| {
                var v = g;
                v.x += pen;
                v.byte += @intCast(at);
                v.sideways = true;
                // The em box's middle on the line's middle.
                const face = faceOf(faces, g.font);
                const em = size / @as(f32, @floatFromInt(face.units_per_em));
                v.dy += @as(f32, @floatFromInt(@as(i32, face.ascender) + face.descender)) * em / 2;
                glyphs.appendAssumeCapacity(v);
            }
            pen += h.width;
        }
        at = end;
    }
    return .{ .glyphs = try glyphs.toOwnedSlice(gpa), .width = pen, .size = size, .len = @intCast(text.len), .vertical = true };
}

/// The face an upright code point at `at` is drawn in, in `style`, and
/// what of the style it makes up; null when it turns sideways (UAX #50:
/// rotated, or Tr without a vertical form).
fn uprightAt(gpa: std.mem.Allocator, faces: []const Face, text: []const u8, at: usize, style: measure.Style) error{OutOfMemory}!?Upright {
    const cp = utf8.decode(text[at..]).cp;
    const o = orientation.of(cp);
    if (o == .rotated) return null;
    const face, const glyph, const made = measure.pickStyled(faces, cp, style);
    const up: Upright = .{ .face = face, .synthetic = made };
    if (o.uprightAlone()) return up;
    return if (try gsub.hasVerticalForm(gpa, face.font, script.otTags(script.of(cp)), glyph)) up else null;
}

const Upright = struct { face: Face, synthetic: measure.Style };

/// A code point's script, null for Common, Inherited and Unknown.
fn ownScript(cp: u21) ?script.Script {
    return switch (script.of(cp)) {
        .zyyy, .zinh, .zzzz => null,
        else => |sc| sc,
    };
}

/// The font of the face with GlyphCache id `id` (the first, if none).
fn faceOf(faces: []const Face, id: u16) *const Font {
    for (faces) |f| {
        if (f.id == id) return f.font;
        if (f.styles) |st| for ([_]?Face{ st.semibold, st.bold, st.italic, st.bold_italic }) |s| if (s) |x| if (x.id == id) return x.font;
    }
    return faces[0].font;
}

/// Lays `text` out at `size`, each code point in the first face that has
/// it. `base` is the paragraph direction, or null to take it from the
/// text (its first strong character); a code editor passes `.ltr`. The
/// glyphs are allocated with `gpa` (free `run.glyphs`). Only the first 4
/// GiB of `text` is laid out.
// ponytail: byte offsets are u32 to keep glyphs small; text past 4 GiB is
// cut rather than panicking. A line that long needs a different layout
// (split into runs) anyway.
pub fn shape(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, base: ?bidi.Direction) error{OutOfMemory}!Run {
    return shapeStyled(gpa, faces, all, size, base, &.{});
}

/// `shape`, the bytes of each of `spans` (sorted, not overlapping) in
/// its `style`: each code point from the face for that style in the
/// first family that maps it (`measure.pickStyled`), bold or italic made
/// up where a family has no such face (`Glyph.synthetic`). A style
/// change ends a face's stretch, so no ligature spans two styles.
/// Only the spans' styles are read: the same spans colour the run when
/// it is drawn (`drawColored`).
// ponytail: made-up bold doesn't widen the advance as FreeType's
// FT_GlyphSlot_Embolden does: proportional text in it is a little tight.
// Add size/24 to such glyphs' advances if that shows outside code.
pub fn shapeStyled(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, base: ?bidi.Direction, spans: []const Colored) error{OutOfMemory}!Run {
    return shapeWith(gpa, faces, all, size, base, spans, .{});
}

/// #1151: what else shapes a run: letter spacing and OpenType features.
pub const Shaping = struct {
    /// Added after each glyph that moves the pen, in ems (CSS's
    /// `letter-spacing` in `em`; negative tightens). Caret places and
    /// widths follow it.
    tracking: f32 = 0,
    /// Features beside the default ones (`tnum` for figures of one
    /// width, `ss01`, `smcp`...), the default shaper's only, at most
    /// `max_features`.
    features: []const [4]u8 = &.{},

    /// At most this many `features` are passed to the shaper.
    pub const max_features = 8;

    /// Whether it changes nothing: no tracking, no features.
    pub fn none(s: Shaping) bool {
        return s.tracking == 0 and s.features.len == 0;
    }
};

/// `shapeStyled` with `shaping` (#1151).
pub fn shapeWith(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, base: ?bidi.Direction, spans: []const Colored, shaping: Shaping) error{OutOfMemory}!Run {
    var r = try shapeInner(gpa, faces, all, size, base, spans, shaping.features[0..@min(shaping.features.len, Shaping.max_features)]);
    const t = if (std.math.isFinite(shaping.tracking)) std.math.clamp(shaping.tracking, -1, 1) * size else 0;
    errdefer gpa.free(r.glyphs);
    try track(gpa, &r, t, size);
    return r;
}

/// Tracking `t` px added after each glyph that moves the pen, its
/// marks moved with it.
fn track(gpa: std.mem.Allocator, r: *Run, t: f32, size: f32) error{OutOfMemory}!void {
    if (t != 0 and r.glyphs.len > 0) {
        // In visual order (glyphs stay in byte order: right to left runs
        // are placed backwards): each glyph moved by the spacing of the
        // glyphs left of it. A mark (no advance) moves with its base:
        // counted by the glyphs ending left of its pen, its base not.
        const glyphs: []Glyph = @constCast(r.glyphs);
        var starts: std.ArrayList(f32) = .empty;
        defer starts.deinit(gpa);
        var ends: std.ArrayList(f32) = .empty;
        defer ends.deinit(gpa);
        for (glyphs) |g| if (g.advance > 0) {
            try starts.append(gpa, g.x);
            try ends.append(gpa, g.x + g.advance);
        };
        std.sort.pdq(f32, starts.items, {}, std.sort.asc(f32));
        std.sort.pdq(f32, ends.items, {}, std.sort.asc(f32));
        const below = struct {
            fn n(xs: []const f32, v: f32) usize {
                return std.sort.partitionPoint(f32, xs, v, struct {
                    fn lt(w: f32, x: f32) bool {
                        return x < w;
                    }
                }.lt);
            }
        }.n;
        const eps = 1e-3 * size;
        for (glyphs) |*g| {
            // A hidden control (a word joiner) sits at the tracked pen, as
            // a glyph there would; a mark with no advance stays with its
            // base, offset or not.
            const attached = g.advance == 0 and !g.hidden;
            const left: usize = if (!attached) below(starts.items, g.x) else below(ends.items, g.x - eps);
            g.x += t * @as(f32, @floatFromInt(left));
            if (g.advance > 0) g.advance += t;
        }
        r.width += t * @as(f32, @floatFromInt(starts.items.len));
    }
}

test "#1151 review: tracking keeps a mark with no advance and no offset on its base; a hidden control at the pen" {
    var gs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .x = 0, .advance = 10, .byte = 0 },
        .{ .font = 0, .glyph = 2, .x = 10, .advance = 0, .byte = 1 }, // a mark, no offset
        .{ .font = 0, .glyph = 3, .x = 10, .advance = 0, .byte = 3, .hidden = true }, // a word joiner
        .{ .font = 0, .glyph = 1, .x = 10, .advance = 10, .byte = 6 },
    };
    var r: Run = .{ .glyphs = &gs, .width = 20, .size = 20, .len = 9 };
    try track(testing.allocator, &r, 2, 20);
    try testing.expectEqual(0, gs[0].x);
    try testing.expectEqual(10, gs[1].x); // with its base
    try testing.expectEqual(12, gs[2].x); // at the tracked pen
    try testing.expectEqual(12, gs[3].x);
    try testing.expectEqual(24, r.width);
}

fn shapeInner(gpa: std.mem.Allocator, faces: []const Face, all: []const u8, size: f32, base: ?bidi.Direction, spans: []const Colored, features: []const [4]u8) error{OutOfMemory}!Run {
    const text = all[0..@min(all.len, std.math.maxInt(u32))];
    // No face to draw from (a `Ui` without `faces`): nothing drawn.
    if (faces.len == 0) return .{ .glyphs = &.{}, .width = 0, .size = size, .len = @intCast(text.len) };
    var glyphs: std.ArrayList(Glyph) = .empty;
    errdefer glyphs.deinit(gpa);
    var stretch: std.ArrayList(gsub.Item) = .empty;
    defer stretch.deinit(gpa);
    var places: std.ArrayList(gpos.Position) = .empty;
    defer places.deinit(gpa);
    // The last glyphs of a stretch a style change ended (`max_lead`),
    // their font and level: a stretch that starts inside their cluster
    // in the same font (a mark in another style) is positioned after
    // them, so it finds its base.
    var lead: std.ArrayList(gsub.Item) = .empty;
    defer lead.deinit(gpa);
    var lead_font: ?*const Font = null;
    var lead_level: u8 = 0;
    // A joining script's run: each character's joining form, by byte
    // from the run's start (`joins`).
    var forms: std.ArrayList(gsub.Form) = .empty;
    defer forms.deinit(gpa);
    var joins = false;

    // Bidi levels per byte, when the text has anything right to left.
    const levels = try bidiLevels(gpa, text, base);
    defer if (levels) |l| gpa.free(l);
    const levelAt = struct {
        fn f(ls: ?[]const u8, at: usize) u8 {
            return if (ls) |l| l[at] else 0;
        }
    }.f;

    var pen: f32 = 0;
    var prev: Face = undefined; // the last glyph's face
    var scripts: script.Iterator = .init(text);
    var script_run: script.Run = .{ .start = 0, .end = 0, .script = .zyyy };
    var clusters: grapheme.Iterator = .{ .bytes = text };
    var last_hidden = false; // the last glyph a hidden placeholder
    var at: usize = 0;
    while (at < text.len) {
        // A stretch of code points of one script whose glyphs come from
        // one face, at one level.
        if (at >= script_run.end) {
            script_run = scripts.next().?;
            // Forms in logical order, over the whole run: a font
            // fallback or a change of level inside it doesn't change
            // which letters join.
            joins = joining.joins(script_run.script);
            if (joins) {
                try forms.resize(gpa, script_run.end - script_run.start);
                joining.forms(text[script_run.start..script_run.end], forms.items);
            }
        }
        const formAt = struct {
            fn f(on: bool, fs: []const gsub.Form, byte: usize) gsub.Form {
                return if (on) fs[byte] else .none;
            }
        }.f;
        const level = levelAt(levels, at);
        const d = utf8.decode(text[at..]);
        const style = styleAt(spans, @intCast(at));
        const f, const g, const made = pickAt(faces, text, at, d, level, style);
        var hides = ignorable(d.cp);
        // Asked before the stretch's own cluster checks walk on.
        if (lead.items.len > 0 and (lead_font != f.font or lead_level != level or !insideCluster(&clusters, at))) lead.clearRetainingCapacity();
        var style_break = false;
        stretch.clearRetainingCapacity();
        try stretch.append(gpa, .{ .glyph = g, .byte = @intCast(at), .form = formAt(joins, forms.items, at - script_run.start) });
        at += d.len;
        while (at < script_run.end and levelAt(levels, at) == level) {
            const e = utf8.decode(text[at..]);
            if (ignorable(e.cp)) {
                // Drawn as nothing: it stays in the stretch, whatever
                // face maps it, so it doesn't split a word's lookups.
                // A variation selector the face doesn't map is left
                // out, as HarfBuzz skips it: a font's emoji ligatures
                // ("1" + U+20E3) don't list the VS16 between.
                // ponytail: cmap format 14 (a glyph per base and
                // selector) isn't read; the base's own glyph is drawn.
                const own = f.font.glyphIndex(e.cp);
                at += e.len;
                if (own == 0 and variationSelector(e.cp)) continue;
                hides = true;
                try stretch.append(gpa, .{ .glyph = own, .byte = @intCast(at - e.len), .form = formAt(joins, forms.items, at - e.len - script_run.start) });
                continue;
            }
            const style2 = styleAt(spans, @intCast(at));
            const f2, const g2, const made2 = pickAt(faces, text, at, e, level, style2);
            if (f2.id != f.id or made2 != made) {
                // A style change ends the stretch, inside a cluster too.
                if (!std.meta.eql(style2, style)) {
                    style_break = true;
                    break;
                }
                // Inside a grapheme cluster (a skin tone, a keycap, the
                // emoji after a ZWJ, a mark) it stays in the cluster's
                // face if that face has it, so the font's ligatures see
                // the whole sequence, as HarfBuzz's users pick fonts
                // per cluster.
                const own = f.font.glyphIndex(cpAt(e.cp, level));
                if (own == 0 or !insideCluster(&clusters, at)) break;
                try stretch.append(gpa, .{ .glyph = own, .byte = @intCast(at), .form = formAt(joins, forms.items, at - script_run.start) });
                at += e.len;
                continue;
            }
            try stretch.append(gpa, .{ .glyph = g2, .byte = @intCast(at), .form = formAt(joins, forms.items, at - script_run.start) });
            at += e.len;
        }
        const tags = script.otTags(script_run.script);
        for (stretch.items) |*it| it.origin = it.byte;
        // The USE scripts, and Indic text in a font made for USE (its
        // script tag `dev3`...), as HarfBuzz routes them.
        const use_run = if (indic.configOf(script_run.script) != null) use_shaper.newIndic(f.font, tags) else use.shapes(script_run.script) and use_shaper.takes(f.font, tags);
        const indic_run = !use_run and indic.configOf(script_run.script) != null;
        // Khmer: a shaper of its own, whatever the font (#823).
        const khmer_run = script_run.script == .khmr;
        // Myanmar: its own shaper unless the font was made for `mymr`,
        // `DFLT` or `latn` (#824).
        const myanmar_run = script_run.script == .mymr and myanmar_shaper.takes(f.font, tags);
        if (khmer_run) {
            try syllabicItems(gpa, f.font, text, &stretch, khmer);
            try khmer_shaper.shape(gpa, f.font, &stretch, tags, f.ligatures);
        } else if (myanmar_run) {
            try syllabicItems(gpa, f.font, text, &stretch, myanmar);
            try myanmar_shaper.shape(gpa, f.font, &stretch, tags, f.ligatures);
        } else if (use_run) {
            try useItems(gpa, f.font, text, &stretch);
            try use_shaper.shape(gpa, f.font, &stretch, tags, f.ligatures);
        } else if (indic_run) {
            try indicItems(gpa, f.font, text, &stretch, script_run.script);
            try indic_shaper.shape(gpa, f.font, &stretch, indic.configOf(script_run.script).?, tags, f.ligatures);
        } else {
            // A USE script's text in a font made for no script (`DFLT`):
            // the default shaper, marks still in the cluster before them.
            if (use.shapes(script_run.script)) markClusters(text, stretch.items);
            try gsub.apply(gpa, f.font, &stretch, .{ .ligatures = f.ligatures, .script = tags, .joining = joins, .features = features });
        }
        if (hides) for (stretch.items) |*it| {
            const cp = utf8.decode(text[it.origin..]).cp;
            // A substituted glyph isn't hidden (HarfBuzz's
            // _hb_glyph_info_is_default_ignorable): a font's own glyph
            // for a joiner it ligated or replaced.
            it.flags.ignorable = it.cat != .dotted_circle and ignorable(cp) and !it.flags.substituted;
            it.flags.zwj = it.flags.ignorable and cp == 0x200D;
        };
        // GPOS over the lead and the stretch; the lead's own positions
        // were taken with its stretch and are dropped.
        const skip = lead.items.len;
        if (skip > 0) try lead.appendSlice(gpa, stretch.items);
        const positioned = if (skip > 0) lead.items else stretch.items;
        try places.resize(gpa, positioned.len);
        gpos.apply(f.font, positioned, places.items, .{ .script = tags, .rtl = level & 1 == 1, .zero_marks = !indic_run and !khmer_run, .kern = indic_run or use_run or khmer_run or myanmar_run });
        if (style_break) {
            const tail = positioned[positioned.len - @min(positioned.len, max_lead) ..];
            if (skip > 0) {
                std.mem.copyForwards(gsub.Item, lead.items, tail);
                lead.shrinkRetainingCapacity(tail.len);
            } else try lead.appendSlice(gpa, tail);
            lead_font = f.font;
            lead_level = level;
        } else lead.clearRetainingCapacity();
        // Indic, USE, Khmer and Myanmar text is kerned by GPOS with the
        // rest (pairs across marks as each lookup's flags say), not pair
        // by pair here.
        const kerning: ?kern.Kerning = if (f.font.fixed_pitch or indic_run or use_run or khmer_run or myanmar_run) null else .init(f.font, tags);
        const units = size / @as(f32, @floatFromInt(f.font.units_per_em));
        const space = if (hides) f.font.glyphIndex(' ') else 0;
        for (stretch.items, places.items[skip..]) |item, place_in| {
            var place = place_in;
            var glyph = item.glyph;
            const hidden = hides and item.flags.ignorable;
            if (hidden) {
                // A default ignorable (ZWNJ, ZWJ, a bidi mark) is the
                // font's space with no advance, or left out when it has
                // none, as HarfBuzz hides them.
                if (space == 0) continue;
                glyph = space;
                place = .{};
            }
            var adv = @as(f32, @floatFromInt(place.advance)) * units;
            if (glyphs.items.len > 0) {
                const last = &glyphs.items[glyphs.items.len - 1];
                // Kerning within one face, script and direction only:
                // across a change of direction the two aren't neighbours
                // on screen. Pairs are kerned as they show, and the left
                // one's advance takes it: right to left, the new glyph
                // shows left of the last. A hidden placeholder isn't
                // kerned with either neighbour.
                if (kerning) |*k| if (!hidden and !last_hidden and last.level == level and prev.id == f.id and last.byte >= script_run.start) {
                    const left, const right = if (level & 1 == 0) .{ last.glyph, glyph } else .{ glyph, last.glyph };
                    const px = @as(f32, @floatFromInt(k.pair(left, right))) * units;
                    if (level & 1 == 0) {
                        last.advance += px;
                        pen += px;
                    } else adv += px;
                };
            }
            prev = f;
            last_hidden = hidden;
            try glyphs.append(gpa, .{
                .font = f.id,
                .glyph = glyph,
                .x = pen,
                .advance = adv,
                .byte = item.byte,
                .level = level,
                .dx = @as(f32, @floatFromInt(place.x_offset)) * units,
                .dy = -@as(f32, @floatFromInt(place.y_offset)) * units,
                .synthetic = made,
                .hidden = hidden,
            });
            pen += adv;
        }
    }
    const rtl = levels != null and try placeVisually(gpa, glyphs.items);
    return .{ .glyphs = try glyphs.toOwnedSlice(gpa), .width = pen, .size = size, .len = @intCast(text.len), .rtl = rtl };
}

/// The face for the code point `d` at byte `at` of `text`
/// (`measure.pickPresented`): asked for as an emoji or as text by what
/// it is and the variation selector after it, if any.
fn pickAt(faces: []const Face, text: []const u8, at: usize, d: utf8.Decoded, level: u8, style: measure.Style) struct { Face, u16, measure.Style } {
    const cp = cpAt(d.cp, level);
    const rest = text[at + d.len ..];
    const next: ?u21 = if (std.mem.startsWith(u8, rest, "\u{FE0E}")) 0xFE0E else if (std.mem.startsWith(u8, rest, "\u{FE0F}")) 0xFE0F else null;
    // Emoji_Presentation code points are all in 231A..2B55 and from
    // 1F004 on: most text needs no table lookup.
    if (next == null and (cp < 0x231A or (cp > 0x2B55 and cp < 0x1F004))) return measure.pickStyled(faces, cp, style);
    return measure.pickPresented(faces, cp, style, measure.presentation(cp, next));
}

/// Whether byte `at` of the text `it` walks is inside a grapheme cluster
/// (not at its start). `it` goes on from where the last call left it,
/// clusters counted from the text's start: `at` never goes back, so a
/// line is walked once, whatever faces it changes between.
fn insideCluster(it: *grapheme.Iterator, at: usize) bool {
    while (it.i < at) {
        if (@import("builtin").is_test) test_cluster_steps += 1;
        _ = it.next();
    }
    return it.i != at;
}

/// Glyphs kept from one stretch as the next's positioning context: a
/// base and its marks (UAX #15's stream-safe text has at most 30 marks
/// in a row).
const max_lead = 32;

/// An Indic stretch made ready for the Indic shaper, as HarfBuzz
/// prepares text: marks (and ZWJ) in the cluster before them, dotted
/// circles where a vowel sign would read as another vowel
/// (`indic.vowelConstraint`), vowel signs in parts split (when the font
/// has every part), marks side by side in canonical order; then each
/// glyph's category, position, syllable and word flag.
fn indicItems(gpa: std.mem.Allocator, font: *const Font, text: []const u8, items: *std.ArrayList(gsub.Item), s: script.Script) error{OutOfMemory}!void {
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    try cps.ensureTotalCapacity(gpa, items.items.len);
    for (items.items, 0..) |*it, k| {
        const cp = utf8.decode(text[it.origin..]).cp;
        cps.appendAssumeCapacity(cp);
        if (k > 0 and (cp == 0x200D or switch (category.of(cp)) {
            .mn, .mc, .me => true,
            else => false,
        })) it.byte = items.items[k - 1].byte;
    }
    // Each step one pass, so hostile text costs linear time: where
    // dotted circles go, then the list built again with them and the
    // split vowel signs, then marks ordered, then letters composed.
    const passed = constraintPasses;
    const circle = try gpa.alloc(bool, items.items.len);
    defer gpa.free(circle);
    @memset(circle, false);
    {
        var i: usize = 0;
        while (i < items.items.len) : (i += 1) {
            if (passed(cps.items[i])) continue;
            var j = i + 1;
            while (j < items.items.len and passed(cps.items[j])) j += 1;
            if (j >= items.items.len) break;
            var second = j;
            var matched = indic.vowelConstraint(s, cps.items[i], cps.items[j]);
            if (!matched and s == .deva and cps.items[i] == 0x0930 and cps.items[j] == 0x094D) {
                // र् + इ: the circle before the इ.
                second = j + 1;
                while (second < items.items.len and passed(cps.items[second])) second += 1;
                matched = second < items.items.len and cps.items[second] == 0x0907;
            }
            if (!matched) continue;
            circle[second] = true;
            i = second;
        }
    }
    var out: std.ArrayList(gsub.Item) = .empty;
    errdefer out.deinit(gpa);
    var out_cps: std.ArrayList(u21) = .empty;
    defer out_cps.deinit(gpa);
    for (items.items, cps.items, circle) |it, cp, dot| {
        if (dot) {
            var d = it;
            d.glyph = font.glyphIndex(0x25CC);
            try out.append(gpa, d);
            try out_cps.append(gpa, 0x25CC);
        }
        // Vowel signs in parts, when the font has every part.
        const parts = indic.decompose(cp) orelse &[_]u21{cp};
        const whole = parts.len == 1 or for (parts) |part| {
            if (font.glyphIndex(part) == 0) break true;
        } else false;
        if (whole) {
            try out.append(gpa, it);
            try out_cps.append(gpa, cp);
            continue;
        }
        for (parts) |part| {
            var next = it;
            next.glyph = font.glyphIndex(part);
            try out.append(gpa, next);
            try out_cps.append(gpa, part);
        }
    }
    items.deinit(gpa);
    items.* = out;
    out = .empty;
    std.mem.swap(std.ArrayList(u21), &cps, &out_cps);
    // Canonical order: each run of marks with a combining class sorted
    // by it, stably; a run longer than `max_marks` left as it is, as
    // HarfBuzz leaves one.
    {
        const max_marks = 32;
        var i: usize = 0;
        while (i < items.items.len) {
            if (indic.combiningClass(cps.items[i]) == 0) {
                i += 1;
                continue;
            }
            var end = i;
            while (end < items.items.len and indic.combiningClass(cps.items[end]) != 0) end += 1;
            if (end - i <= max_marks) for (i + 1..end) |a| {
                var k = a;
                const ccc = indic.combiningClass(cps.items[k]);
                while (k > i and indic.combiningClass(cps.items[k - 1]) > ccc) : (k -= 1) {
                    std.mem.swap(gsub.Item, &items.items[k], &items.items[k - 1]);
                    std.mem.swap(u21, &cps.items[k], &cps.items[k - 1]);
                }
            };
            i = end;
        }
    }
    // Letters the font has composed: a letter and its mark as one; one
    // it lacks in its parts, when it has those. Written back in place.
    {
        var w: usize = 0;
        var r: usize = 0;
        var split: std.ArrayList(gsub.Item) = .empty;
        defer split.deinit(gpa);
        while (r < items.items.len) {
            if (r + 1 < items.items.len) if (indic.compose(cps.items[r], cps.items[r + 1])) |c| {
                const g = font.glyphIndex(c);
                if (g != 0) {
                    items.items[w] = items.items[r];
                    items.items[w].glyph = g;
                    cps.items[w] = c;
                    w += 1;
                    r += 2;
                    continue;
                }
            };
            items.items[w] = items.items[r];
            cps.items[w] = cps.items[r];
            w += 1;
            r += 1;
        }
        items.shrinkRetainingCapacity(w);
        cps.shrinkRetainingCapacity(w);
        // A composed letter the font lacks, in its parts: rare, so a
        // second list only when there is one.
        const lacking = for (items.items, cps.items) |it, cp| {
            if (it.glyph == 0 and indic.decomposed(cp) != null) break true;
        } else false;
        if (lacking) {
            var cps2: std.ArrayList(u21) = .empty;
            errdefer cps2.deinit(gpa);
            for (items.items, cps.items) |it, cp| {
                if (indic.decomposed(cp)) |parts| if (it.glyph == 0 and font.glyphIndex(parts[0]) != 0 and font.glyphIndex(parts[1]) != 0) {
                    for (parts) |part| {
                        var next = it;
                        next.glyph = font.glyphIndex(part);
                        try split.append(gpa, next);
                        try cps2.append(gpa, part);
                    }
                    continue;
                };
                try split.append(gpa, it);
                try cps2.append(gpa, cp);
            }
            std.mem.swap(std.ArrayList(gsub.Item), items, &split);
            cps.deinit(gpa);
            cps = cps2;
        }
    }
    var cats: std.ArrayList(indic.Category) = .empty;
    defer cats.deinit(gpa);
    try cats.resize(gpa, items.items.len);
    for (items.items, cps.items, cats.items) |*it, cp, *c| {
        it.cat, it.pos = indic.propsOf(cp);
        it.mask = 0;
        it.flags.word_char = switch (category.of(cp)) {
            .lu, .ll, .lt, .lm, .lo, .mn, .mc, .me, .cf, .cs, .co, .cn => true,
            else => false,
        };
        c.* = it.cat;
    }
    var at: usize = 0;
    var serial: u16 = 1;
    while (at < cats.items.len) {
        const syl = indic.syllableAt(cats.items, at);
        for (items.items[at..syl.end]) |*it| it.syllable = serial << 3 | @backingInt(syl.kind);
        serial = if (serial == 8191) 1 else serial + 1;
        at = syl.end;
    }
}

/// Whether `cp` is a mark (Mn, Mc, Me).
fn isMarkCp(cp: u21) bool {
    return switch (category.of(cp)) {
        .mn, .mc, .me => true,
        else => false,
    };
}

/// A Khmer or Myanmar stretch made ready for its shaper (`S`:
/// text/khmer.zig or text/myanmar.zig), as HarfBuzz prepares it: marks
/// (and ZWJ) in the cluster before them, letters split where `S.split`
/// says and the font has both parts, each run of marks in canonical
/// order, and, where `S.composes` and the text holds a mark, a letter
/// and its mark composed back where the font has the whole (`S.compose`);
/// then each glyph's category and syllable.
fn syllabicItems(gpa: std.mem.Allocator, font: *const Font, text: []const u8, items: *std.ArrayList(gsub.Item), comptime S: type) error{OutOfMemory}!void {
    var out: std.ArrayList(gsub.Item) = .empty;
    errdefer out.deinit(gpa);
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    try out.ensureTotalCapacity(gpa, items.items.len);
    try cps.ensureTotalCapacity(gpa, items.items.len);
    // HarfBuzz composes only text holding a mark after its first
    // character (its all_simple: the scan for marks starts one in); the
    // stretch is the buffer an app would give it, one script's.
    const composing = S.composes and for (items.items[@min(1, items.items.len)..]) |it| {
        if (isMarkCp(utf8.decode(text[it.origin..]).cp)) break true;
    } else false;
    for (items.items) |it| {
        var next = it;
        const cp = utf8.decode(text[it.origin..]).cp;
        if (out.items.len > 0 and (cp == 0x200D or isMarkCp(cp))) next.byte = out.items[out.items.len - 1].byte;
        if (S.split(cp)) |parts| if (!(composing and font.glyphIndex(cp) != 0) and font.glyphIndex(parts[0]) != 0 and font.glyphIndex(parts[1]) != 0) {
            for (parts) |part| {
                var p = next;
                p.glyph = font.glyphIndex(part);
                try out.append(gpa, p);
                try cps.append(gpa, part);
            }
            continue;
        };
        try out.append(gpa, next);
        try cps.append(gpa, cp);
    }
    items.deinit(gpa);
    items.* = out;
    out = .empty;
    // Canonical order: each run of marks with a class sorted by it,
    // stably; a run longer than 32 left as it is, as HarfBuzz leaves one.
    var i: usize = 0;
    while (i < items.items.len) {
        if (S.combiningClass(cps.items[i]) == 0) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < items.items.len and S.combiningClass(cps.items[end]) != 0) end += 1;
        if (end - i <= 32) for (i + 1..end) |a| {
            var k = a;
            const ccc = S.combiningClass(cps.items[k]);
            while (k > i and S.combiningClass(cps.items[k - 1]) > ccc) : (k -= 1) {
                std.mem.swap(gsub.Item, &items.items[k], &items.items[k - 1]);
                std.mem.swap(u21, &cps.items[k], &cps.items[k - 1]);
            }
        };
        i = end;
    }
    // Composed back: a letter and the mark right after it, where the
    // font has the whole (HarfBuzz's recompose round).
    if (composing) {
        var w: usize = 0;
        for (items.items, cps.items, 0..) |it, cp, r| {
            if (w > 0 and r > 0) if (S.compose(cps.items[w - 1], cp)) |whole| if (font.glyphIndex(whole) != 0) {
                items.items[w - 1].glyph = font.glyphIndex(whole);
                cps.items[w - 1] = whole;
                continue;
            };
            items.items[w] = it;
            cps.items[w] = cp;
            w += 1;
        }
        items.shrinkRetainingCapacity(w);
        cps.shrinkRetainingCapacity(w);
    }
    var cats: std.ArrayList(indic.Category) = .empty;
    defer cats.deinit(gpa);
    try cats.resize(gpa, items.items.len);
    for (items.items, cps.items, cats.items) |*it, cp, *c| {
        it.cat, it.pos = indic.propsOf(cp);
        it.mask = 0;
        c.* = it.cat;
    }
    var at: usize = 0;
    var serial: u16 = 1;
    while (at < cats.items.len) {
        const syl = S.syllableAt(cats.items, at);
        for (items.items[at..syl.end]) |*it| it.syllable = serial << 4 | @backingInt(syl.kind);
        serial = if (serial == 4095) 1 else serial + 1;
        at = syl.end;
    }
}

/// What vowel constraints pass over: ignorables, not ZWJ or ZWNJ: those
/// keep the two apart, as HarfBuzz's.
fn constraintPasses(cp: u21) bool {
    return ignorable(cp) and cp != 0x200C and cp != 0x200D;
}

/// A stretch made ready for the Universal Shaping Engine, as HarfBuzz
/// prepares it: marks (and ZWJ) in the cluster before them, dotted
/// circles in the vowel sequences the USE spec forbids, letters
/// decomposed where the font has the parts, each run of marks in
/// canonical order, marks composed back onto the letter before them
/// where the font has the whole and the letter isn't a mark; then each
/// glyph's USE category and syllable (CGJ, and ZWNJ before a mark,
/// passed over by the grammar, in the syllable around them).
fn useItems(gpa: std.mem.Allocator, font: *const Font, text: []const u8, items: *std.ArrayList(gsub.Item)) error{OutOfMemory}!void {
    const isMark = struct {
        fn f(cp: u21) bool {
            return switch (category.of(cp)) {
                .mn, .mc, .me => true,
                else => false,
            };
        }
    }.f;
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    try cps.ensureTotalCapacity(gpa, items.items.len);
    for (items.items) |it| cps.appendAssumeCapacity(utf8.decode(text[it.origin..]).cp);
    markClusters(text, items.items);
    // Where dotted circles go, then the list built again with them and
    // each letter decomposed: one pass each.
    const circle = try gpa.alloc(bool, items.items.len);
    defer gpa.free(circle);
    @memset(circle, false);
    {
        var i: usize = 0;
        while (i < items.items.len) : (i += 1) {
            const last = use.invalidAt(cps.items, i, &constraintPasses) orelse continue;
            circle[last] = true;
            i = last;
        }
    }
    var out: std.ArrayList(gsub.Item) = .empty;
    errdefer out.deinit(gpa);
    var out_cps: std.ArrayList(u21) = .empty;
    defer out_cps.deinit(gpa);
    try out.ensureTotalCapacity(gpa, items.items.len);
    try out_cps.ensureTotalCapacity(gpa, items.items.len);
    for (items.items, cps.items, circle) |it, cp, dot| {
        if (dot) {
            var d = it;
            d.glyph = font.glyphIndex(0x25CC);
            try out.append(gpa, d);
            try out_cps.append(gpa, 0x25CC);
        }
        var parts: [8]u21 = undefined;
        const n = useDecompose(font, cp, &parts, 0);
        if (n == 0) {
            try out.append(gpa, it);
            try out_cps.append(gpa, cp);
            continue;
        }
        for (parts[0..n]) |part| {
            var next = it;
            next.glyph = font.glyphIndex(part);
            try out.append(gpa, next);
            try out_cps.append(gpa, part);
        }
    }
    items.deinit(gpa);
    items.* = out;
    out = .empty;
    std.mem.swap(std.ArrayList(u21), &cps, &out_cps);
    // Canonical order, by HarfBuzz's classes: each run of marks with a
    // class sorted by it, stably; a run longer than `max_marks` left.
    {
        const max_marks = 32;
        var i: usize = 0;
        while (i < items.items.len) {
            if (use.classOf(cps.items[i]) == 0) {
                i += 1;
                continue;
            }
            var end = i;
            while (end < items.items.len and use.classOf(cps.items[end]) != 0) end += 1;
            if (end - i <= max_marks) for (i + 1..end) |a| {
                var k = a;
                const ccc = use.classOf(cps.items[k]);
                while (k > i and use.classOf(cps.items[k - 1]) > ccc) : (k -= 1) {
                    std.mem.swap(gsub.Item, &items.items[k], &items.items[k - 1]);
                    std.mem.swap(u21, &cps.items[k], &cps.items[k - 1]);
                }
            };
            i = end;
        }
    }
    // A mark composed onto the letter before it (the starter) when
    // nothing between blocks it, the letter isn't a mark itself (split
    // vowel signs stay split) and the font has the whole. In place.
    if (items.items.len > 0) {
        var w: usize = 1;
        var starter: usize = 0;
        for (1..items.items.len) |r| {
            const cp = cps.items[r];
            if (isMark(cp) and (starter == w - 1 or use.classOf(cps.items[w - 1]) < use.classOf(cp)) and !isMark(cps.items[starter])) {
                if (use.composition(cps.items[starter], cp)) |c| {
                    const g = font.glyphIndex(c);
                    if (g != 0) {
                        const least = @min(items.items[starter].byte, items.items[r].byte);
                        for (items.items[starter..w]) |*it| it.byte = least;
                        items.items[starter].glyph = g;
                        cps.items[starter] = c;
                        continue;
                    }
                }
            }
            items.items[w] = items.items[r];
            cps.items[w] = cp;
            w += 1;
            if (use.classOf(cp) == 0) starter = w - 1;
        }
        items.shrinkRetainingCapacity(w);
        cps.shrinkRetainingCapacity(w);
    }
    // Categories, then syllables over what the grammar sees.
    var cats: std.ArrayList(use.Category) = .empty;
    defer cats.deinit(gpa);
    var kept: std.ArrayList(usize) = .empty;
    defer kept.deinit(gpa);
    try cats.ensureTotalCapacity(gpa, items.items.len);
    try kept.ensureTotalCapacity(gpa, items.items.len);
    for (items.items, cps.items) |*it, cp| {
        it.use = use.categoryOf(cp);
        it.mask = 0;
    }
    {
        // A ZWNJ is passed over when the next glyph the grammar sees is a
        // mark: found walking back, so one pass.
        var next_is_mark = false;
        var i = items.items.len;
        const pass = try gpa.alloc(bool, items.items.len);
        defer gpa.free(pass);
        while (i > 0) {
            i -= 1;
            const c = items.items[i].use;
            pass[i] = c == .cgj or (c == .zwnj and next_is_mark);
            if (c != .cgj) next_is_mark = isMark(cps.items[i]);
        }
        for (items.items, pass, 0..) |it, skip, k| if (!skip) {
            cats.appendAssumeCapacity(it.use);
            kept.appendAssumeCapacity(k);
        };
    }
    // Glyphs before the first the grammar sees are in no syllable (0),
    // as HarfBuzz leaves them.
    var from: usize = if (kept.items.len > 0) kept.items[0] else items.items.len;
    for (items.items[0..from]) |*it| it.syllable = 0;
    var serial: u16 = 1;
    var at: usize = 0;
    while (at < cats.items.len) {
        const syl = use.syllableAt(cats.items, at);
        const to = if (syl.end < kept.items.len) kept.items[syl.end] else items.items.len;
        for (items.items[from..to]) |*it| it.syllable = serial << 4 | @backingInt(syl.kind);
        serial = if (serial == 4095) 1 else serial + 1;
        from = to;
        at = syl.end;
    }
}

/// Marks and ZWJ in the cluster of the glyph before them, as HarfBuzz
/// forms clusters.
fn markClusters(text: []const u8, items: []gsub.Item) void {
    if (items.len < 2) return;
    for (items[1..], 1..) |*it, k| {
        const cp = utf8.decode(text[it.origin..]).cp;
        if (cp == 0x200D or switch (category.of(cp)) {
            .mn, .mc, .me => true,
            else => false,
        }) it.byte = items[k - 1].byte;
    }
}

/// `cp` decomposed as far as the font has the parts, into `out` from
/// `n`: HarfBuzz's decompose, the first part further when it can be, a
/// part the font lacks keeping it whole. The new length, or 0 when it
/// stays whole.
fn useDecompose(font: *const Font, cp: u21, out: *[8]u21, n: usize) usize {
    const d = use.decomposition(cp) orelse return 0;
    if (n + 2 > out.len) return 0;
    if (d[1] != 0 and font.glyphIndex(d[1]) == 0) return 0;
    var len = useDecompose(font, d[0], out, n);
    if (len == 0) {
        if (font.glyphIndex(d[0]) == 0) return 0;
        out[n] = d[0];
        len = n + 1;
    }
    if (d[1] != 0) {
        out[len] = d[1];
        len += 1;
    }
    return len;
}

/// Test-only: clusters stepped over by `insideCluster`.
var test_cluster_steps: u64 = 0;

/// Whether `cp` is a default ignorable code point (DerivedCoreProperties.txt,
/// Unicode 17), less the Hangul fillers and the shorthand format
/// controls, which fonts draw as HarfBuzz leaves them: ZWNJ, ZWJ, bidi
/// controls, variation selectors, tags, the soft hyphen; never shown.
fn ignorable(cp: u21) bool {
    if (cp < 0xAD) return false;
    return switch (cp) {
        0xAD, 0x34F, 0x61C, 0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFE00...0xFE0F, 0xFEFF, 0xFFF0...0xFFF8, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

/// U+FE00..FE0F and U+E0100..E01EF: they pick a glyph for the code
/// point before them (text or emoji presentation, CJK variants).
fn variationSelector(cp: u21) bool {
    return (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0xE0100 and cp <= 0xE01EF);
}

/// The code point to draw: its mirror at a right-to-left level ("(" for
/// ")", rule L4).
fn cpAt(cp: u21, level: u8) u21 {
    return if (level & 1 == 1) bidi.mirrored(cp) else cp;
}

/// The bidi level of each byte of `text` (its code point's), or null when
/// nothing in it is right to left. Characters bidi leaves out (embedding
/// controls) take the level before them.
fn bidiLevels(gpa: std.mem.Allocator, text: []const u8, base: ?bidi.Direction) error{OutOfMemory}!?[]u8 {
    var any = false;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        const d = utf8.decode(text[i..]);
        i += d.len;
        switch (bidi.classOf(d.cp)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => any = true,
            else => {},
        }
    }
    if (!any and base != .rtl) return null;
    const cps = try gpa.alloc(u21, n);
    defer gpa.free(cps);
    i = 0;
    for (cps) |*cp| {
        const d = utf8.decode(text[i..]);
        cp.* = d.cp;
        i += d.len;
    }
    const cp_levels = try gpa.alloc(u8, n);
    defer gpa.free(cp_levels);
    const para = try bidi.resolve(gpa, cps, base, cp_levels);
    const out = try gpa.alloc(u8, text.len);
    var last = para;
    i = 0;
    for (cp_levels) |l| {
        const d = utf8.decode(text[i..]);
        if (l != bidi.removed) last = l;
        @memset(out[i..][0..d.len], last);
        i += d.len;
    }
    return out;
}

/// Places glyphs in visual order (UAX #9 rule L2): each glyph with the
/// marks after it (zero advance) is one unit, reordered by its level;
/// x follows that order. A right-to-left unit's glyphs show in reverse
/// too, as HarfBuzz lays them out: its marks, and anything else with no
/// advance (a lam-alef's alef in some fonts), are drawn from its base's
/// pen, its left edge on screen. Returns whether any unit is right to
/// left.
fn placeVisually(gpa: std.mem.Allocator, glyphs: []Glyph) error{OutOfMemory}!bool {
    var units: std.ArrayList(u32) = .empty; // the first glyph of each unit
    defer units.deinit(gpa);
    var unit_levels: std.ArrayList(u8) = .empty;
    defer unit_levels.deinit(gpa);
    var rtl = false;
    for (glyphs, 0..) |g, k| {
        if (k > 0 and g.advance == 0 and glyphs[k - 1].level == g.level) continue;
        try units.append(gpa, @intCast(k));
        try unit_levels.append(gpa, g.level);
        if (g.level & 1 == 1) rtl = true;
    }
    if (!rtl) return false;
    const order = try gpa.alloc(u32, units.items.len);
    defer gpa.free(order);
    var pen: f32 = 0;
    for (bidi.reorder(unit_levels.items, order)) |u| {
        const end = if (u + 1 < units.items.len) units.items[u + 1] else glyphs.len;
        const unit = glyphs[units.items[u]..end];
        for (0..unit.len) |k| {
            const g = &unit[if (unit_levels.items[u] & 1 == 1) unit.len - 1 - k else k];
            g.x = pen;
            pen += g.advance;
        }
    }
    return true;
}

/// Appends `run`'s glyph commands, pen starting at `x` on baseline `y`.
pub fn draw(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color) error{OutOfMemory}!void {
    try list.commands.ensureUnusedCapacity(gpa, run.glyphs.len);
    for (run.glyphs) |g| {
        list.commands.appendAssumeCapacity(.{ .glyph = .{ .font = g.font, .id = g.glyph, .size = run.size, .x = x + g.x + g.dx, .y = y + g.dy, .color = color, .synthetic = g.synthetic } });
    }
}

/// #796: a vertical run's glyph commands (`shapeVertical`), its line's
/// middle at `x`, its pen starting at `y` and going down. Each sideways
/// stretch is a group turned a quarter clockwise (its glyphs drawn from
/// their outlines, unhinted, as any turned text).
pub fn drawVertical(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < run.glyphs.len) {
        const g = run.glyphs[i];
        if (!g.sideways) {
            try list.add(gpa, .{ .glyph = .{ .font = g.font, .id = g.glyph, .size = run.size, .x = x + g.dx, .y = y + g.x + g.dy, .color = color, .synthetic = g.synthetic } });
            i += 1;
            continue;
        }
        var end = i;
        while (end < run.glyphs.len and run.glyphs[end].sideways) end += 1;
        // What the turned glyphs cover from their least to their most
        // (review of #796: offsets and order as shaped), an em to spare.
        var from = g.x + g.dx;
        var to = from;
        for (run.glyphs[i..end]) |s| {
            from = @min(from, s.x + s.dx, s.x);
            to = @max(to, s.x + s.dx + s.advance, s.x + s.advance);
        }
        const em = run.size;
        try list.add(gpa, .{ .push_group = .{
            .bounds = .{ .x = x - em, .y = y + from - em, .w = 2 * em, .h = to - from + 2 * em },
            .transform = .{ .a = 0, .b = 1, .c = -1, .d = 0, .e = x, .f = y },
        } });
        try list.commands.ensureUnusedCapacity(gpa, end - i + 1);
        for (run.glyphs[i..end]) |s| list.commands.appendAssumeCapacity(.{ .glyph = .{ .font = s.font, .id = s.glyph, .size = run.size, .x = s.x + s.dx, .y = s.dy, .color = color, .synthetic = s.synthetic } });
        list.commands.appendAssumeCapacity(.pop_group);
        i = end;
    }
}

/// `draw`, but only the glyphs whose box (pen to pen + advance) reaches
/// into `left`..`right`, and the zero-advance marks on them: text
/// scrolled past a view's edges costs no draw commands.
pub fn drawSpan(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color, left: f32, right: f32) error{OutOfMemory}!void {
    return drawColored(list, gpa, run, x, y, color, &.{}, left, right);
}

/// Bytes `start..end` of a run's text drawn in `color` (syntax
/// highlighting, say), and in `style` when the run was shaped with them
/// (`shapeStyled`).
pub const Colored = struct { start: u32, end: u32, color: Color, style: measure.Style = .{} };

/// `drawSpan`, each glyph in the color of the range in `ranges` (sorted,
/// not overlapping) holding its byte, `color` outside them.
pub fn drawColored(list: *DrawList, gpa: std.mem.Allocator, run: *const Run, x: f32, y: f32, color: Color, ranges: []const Colored, left: f32, right: f32) error{OutOfMemory}!void {
    // A zero-advance glyph (a combining mark) sits at an edge of its base
    // and inks over it: it is drawn exactly when its base is. One with no
    // base before it (a line starting with a mark) stands alone: drawn
    // when its own place is in the span.
    var base_drawn: ?bool = null;
    for (run.glyphs) |g| {
        const at = x + g.x;
        if (g.advance == 0) {
            if (!(base_drawn orelse (at >= left and at < right))) continue;
        } else {
            if (at >= right) {
                base_drawn = false; // nor its marks
                if (run.rtl) continue; // x doesn't rise with the byte
                break; // glyphs go left to right
            }
            const drawn = at + g.advance > left;
            base_drawn = drawn;
            if (!drawn) continue;
        }
        try list.commands.append(gpa, .{ .glyph = .{ .font = g.font, .id = g.glyph, .size = run.size, .x = at + g.dx, .y = y + g.dy, .color = colorAt(ranges, g.byte, color), .synthetic = g.synthetic } });
    }
}

/// The color of the range holding `byte`, else `color`.
fn colorAt(ranges: []const Colored, byte: u32, color: Color) Color {
    return if (spanAt(ranges, byte)) |r| r.color else color;
}

/// The style of the range holding `byte`, else plain.
fn styleAt(ranges: []const Colored, byte: u32) measure.Style {
    return if (spanAt(ranges, byte)) |r| r.style else .{};
}

/// The range holding `byte`, if any.
fn spanAt(ranges: []const Colored, byte: u32) ?Colored {
    // Glyphs come in visual order, not by byte: a search each.
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (ranges[mid].end <= byte) lo = mid + 1 else hi = mid;
    }
    return if (lo < ranges.len and ranges[lo].start <= byte) ranges[lo] else null;
}

/// Runs kept across frames, keyed by text, size and faces.
pub const Cache = struct {
    gpa: std.mem.Allocator,
    map: std.HashMapUnmanaged(Key, *Entry, KeyContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Runs found cached, and shaped (cache misses): for tests, the
    /// debug log and `stats`.
    hits: u64 = 0,
    misses: u64 = 0,
    /// Runs wrapped (`wrapped` not answered from the cache).
    wraps: u64 = 0,
    /// Runs dropped since the table was last rebuilt (`hash_map.compact`).
    removed: usize = 0,

    /// `faces`: a hash of the faces (ids, ligatures, style faces), the
    /// direction and the spans' styles.
    const Key = struct { text: []const u8, size: u32, faces: u64 };
    /// A cached run, its text, and its lines at the width last asked for
    /// (`wrapped`).
    const Entry = struct { text: []u8, run: Run, used: bool, lines: []wrap.Line = &.{}, lines_width: f32 = -1 };

    const KeyContext = struct {
        /// Hashes a cache key.
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(k.faces);
            h.update(std.mem.asBytes(&k.size));
            h.update(k.text);
            return h.final();
        }
        /// Whether two cache keys are the same.
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.size == b.size and a.faces == b.faces and std.mem.eql(u8, a.text, b.text);
        }
    };

    /// An empty cache.
    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .gpa = gpa };
    }

    /// Frees the cached runs.
    pub fn deinit(c: *Cache) void {
        var it = c.map.valueIterator();
        while (it.next()) |e| c.free(e.*);
        c.map.deinit(c.gpa);
    }

    fn free(c: *Cache, e: *Entry) void {
        c.gpa.free(e.lines);
        c.gpa.free(e.run.glyphs);
        c.gpa.free(e.text);
        c.gpa.destroy(e);
    }

    /// The run for `text` at `size` in `faces` (paragraph direction
    /// `base`, see `shape`), shaped on first use. Valid until the next
    /// `beginFrame`; the cache keeps its own copy of the text.
    pub fn get(c: *Cache, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction) error{OutOfMemory}!*const Run {
        return c.getStyled(faces, text, size, base, &.{});
    }

    /// `get` for a run shaped with styled spans (`shapeStyled`): kept
    /// apart by the spans' styles (not their colors) and the faces'
    /// style faces (and their `ligatures`).
    pub fn getStyled(c: *Cache, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction, spans: []const Colored) error{OutOfMemory}!*const Run {
        return c.getWith(faces, text, size, base, spans, .{});
    }

    /// `getStyled` with `shaping` (#1151), kept apart by it.
    pub fn getWith(c: *Cache, faces: []const Face, text: []const u8, size: f32, base: ?bidi.Direction, spans: []const Colored, shaping: Shaping) error{OutOfMemory}!*const Run {
        var ids = std.hash.Wyhash.init(0);
        if (!shaping.none()) {
            ids.update(std.mem.asBytes(&shaping.tracking));
            for (shaping.features) |ft| ids.update(&ft);
            ids.update(std.mem.asBytes(&shaping.features.len));
        }
        ids.update(&.{if (base) |d| @as(u8, @backingInt(d)) + 1 else 0});
        for (faces) |f| {
            ids.update(std.mem.asBytes(&f.id));
            ids.update(&.{@intFromBool(f.ligatures)});
            const s = f.styles orelse continue;
            for ([_]?Face{ s.bold, s.italic, s.bold_italic }) |v| {
                const id: u32 = if (v) |sf| sf.id else 0x10000;
                ids.update(std.mem.asBytes(&id));
                ids.update(&.{if (v) |sf| @intFromBool(sf.ligatures) else 2});
            }
        }
        // Unstyled spans (colors only) shape as none do.
        for (spans) |sp| if (sp.style != measure.Style{}) {
            ids.update(std.mem.asBytes(&sp.start));
            ids.update(std.mem.asBytes(&sp.end));
            ids.update(&.{@as(u8, @as(u2, @bitCast(sp.style)))});
        };
        const key: Key = .{ .text = text, .size = @bitCast(size), .faces = ids.final() };
        const slot = try c.map.getOrPut(c.gpa, key);
        if (slot.found_existing) {
            c.hits += 1;
            slot.value_ptr.*.used = true;
            return &slot.value_ptr.*.run;
        }
        // Until filled in, the new slot must not stay in the map.
        errdefer _ = c.map.remove(key);
        const e = try c.gpa.create(Entry);
        errdefer c.gpa.destroy(e);
        const copy = try c.gpa.dupe(u8, text);
        errdefer c.gpa.free(copy);
        e.* = .{ .text = copy, .run = try shapeWith(c.gpa, faces, text, size, base, spans, shaping), .used = true };
        // The key points at the cache's copy, not the caller's text.
        slot.key_ptr.text = copy;
        slot.value_ptr.* = e;
        c.misses += 1;
        return &e.run;
    }

    /// `run`'s lines no wider than `width` (`wrap.wrap`), kept with it:
    /// wrapped again only when the width changes. `run` must come from
    /// this cache (`get`). The lines are valid until the run is dropped
    /// (`beginFrame`) or wrapped at another width: one width is kept per
    /// text, so copy them before wrapping the same text twice.
    pub fn wrapped(c: *Cache, run: *const Run, width: f32) error{OutOfMemory}![]const wrap.Line {
        const e: *Entry = @alignCast(@fieldParentPtr("run", @constCast(run)));
        if (e.lines_width == width) return e.lines;
        var lines: std.ArrayList(wrap.Line) = .empty;
        defer lines.deinit(c.gpa);
        try wrap.wrap(c.gpa, run, e.text, width, &lines);
        const kept = try lines.toOwnedSlice(c.gpa);
        c.gpa.free(e.lines);
        e.lines = kept;
        e.lines_width = width;
        c.wraps += 1;
        return kept;
    }

    /// Starts a frame: drops the runs the last frame didn't ask for, and
    /// rebuilds the table when the drops pile up (see `hash_map.compact`).
    pub fn beginFrame(c: *Cache) void {
        var it = c.map.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr.*;
            if (e.used) {
                e.used = false;
                continue;
            }
            c.map.removeByPtr(kv.key_ptr);
            c.free(e);
            c.removed += 1;
        }
        compact(&c.map, c.gpa, &c.removed);
    }

    /// How many runs are kept.
    pub fn count(c: *const Cache) usize {
        return c.map.count();
    }
};

const testing = std.testing;
const Font = @import("../font/Font.zig");
const TestFont = @import("../font/test_font.zig").TestFont;

// Test font: units per em 1000; 'A' 'B' 'C' are glyphs 1-3 advancing 600,
// anything else is .notdef advancing 500.

test "#648: shaping with no faces gives an empty run, not a panic" {
    const r = try shape(testing.allocator, &.{}, "File \u{0627}\u{0644}", 14, null);
    defer testing.allocator.free(r.glyphs);
    try testing.expectEqual(0, r.glyphs.len);
    try testing.expectEqual(0, r.width);
}

test "USE vowel constraints: a ZWJ or ZWNJ between the two keeps them apart, other ignorables don't" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const cases = [_]struct { []const u8, usize }{
        .{ "\u{0D85}\u{0DCF}", 3 }, // forbidden: a dotted circle before the sign
        .{ "\u{0D85}\u{200D}\u{0DCF}", 3 },
        .{ "\u{0D85}\u{200C}\u{0DCF}", 3 },
        .{ "\u{0D85}\u{034F}\u{0DCF}", 4 }, // CGJ passed over
    };
    for (cases) |c| {
        var items: std.ArrayList(gsub.Item) = .empty;
        defer items.deinit(testing.allocator);
        var at: usize = 0;
        while (at < c[0].len) {
            const e = utf8.decode(c[0][at..]);
            try items.append(testing.allocator, .{ .glyph = 0, .byte = @intCast(at), .origin = @intCast(at) });
            at += e.len;
        }
        try useItems(testing.allocator, &f, c[0], &items);
        try testing.expectEqual(c[1], items.items.len);
    }
}

test "a run places each code point's glyph and remembers its byte" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(17, run.width);
    try testing.expectEqual(4, run.len);
    try testing.expectEqual(10, run.size);
    try testing.expectEqual(3, run.glyphs.len);
    for (run.glyphs, [_]f32{ 0, 6, 11 }, [_]u32{ 0, 1, 3 }, [_]u16{ 1, 0, 2 }) |g, x, byte, glyph| {
        try testing.expectEqual(x, g.x);
        try testing.expectEqual(byte, g.byte);
        try testing.expectEqual(glyph, g.glyph);
        try testing.expectEqual(3, g.font);
    }
    const empty = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "", 10, null);
    try testing.expectEqual(0, empty.glyphs.len);
    try testing.expectEqual(0, empty.width);
}

test "drawSpan draws only the glyphs that reach into the span" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    // At pen 100: A covers 100..106, é 106..111, B 111..117.
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    for ([_][2]f32{ .{ 105, 112 }, .{ 107, 110 }, .{ 106, 111 }, .{ 0, 100 }, .{ 117, 200 }, .{ 0, 1000 } }, [_][]const u16{ &.{ 1, 0, 2 }, &.{0}, &.{0}, &.{}, &.{}, &.{ 1, 0, 2 } }) |span, want| {
        list.commands.clearRetainingCapacity();
        try drawSpan(&list, testing.allocator, &run, 100, 20, Color.hex(0xffffff), span[0], span[1]);
        try testing.expectEqual(want.len, list.commands.items.len);
        for (list.commands.items, want) |c, glyph| try testing.expectEqual(glyph, c.glyph.id);
    }
}

test "drawColored: each glyph in the color of the range holding its byte" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // A, é (2 bytes), B: bytes 0, 1, 3.
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 3 }}, "A\u{e9}B", 10, null);
    defer testing.allocator.free(run.glyphs);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    const white = Color.hex(0xffffff);
    const red = Color.hex(0xff0000);
    const blue = Color.hex(0x0000ff);
    // Ranges sorted; bytes outside any are `color`.
    try drawColored(&list, testing.allocator, &run, 100, 20, white, &.{ .{ .start = 1, .end = 3, .color = red }, .{ .start = 3, .end = 9, .color = blue } }, 0, 1000);
    try testing.expectEqual(@as(usize, 3), list.commands.items.len);
    for (list.commands.items, [_]Color{ white, red, blue }) |c, want| try testing.expectEqual(want, c.glyph.color);
    // Cut like drawSpan: only é reaches into 107..110.
    list.commands.clearRetainingCapacity();
    try drawColored(&list, testing.allocator, &run, 100, 20, white, &.{.{ .start = 1, .end = 3, .color = red }}, 107, 110);
    try testing.expectEqual(@as(usize, 1), list.commands.items.len);
    try testing.expectEqual(red, list.commands.items[0].glyph.color);
}

test "drawing a run gives the same commands as drawing the text" {
    var t1: TestFont = .{};
    defer t1.deinit();
    var t2: TestFont = .{};
    defer t2.deinit();
    const primary = try Font.parse(try t1.build(false));
    const emoji = try Font.parse(try t2.build(true));
    const faces = [_]Face{ .{ .font = &primary, .id = 4 }, .{ .font = &emoji, .id = 9 } };
    const text = "A\u{1F600}z\xffB";
    var direct: DrawList = .{};
    defer direct.deinit(testing.allocator);
    const end = try measure.draw(&direct, testing.allocator, &faces, text, 2.5, 30, 10, Color.hex(0xffffff));
    const run = try shape(testing.allocator, &faces, text, 10, null);
    defer testing.allocator.free(run.glyphs);
    var shaped: DrawList = .{};
    defer shaped.deinit(testing.allocator);
    try draw(&shaped, testing.allocator, &run, 2.5, 30, Color.hex(0xffffff));
    try testing.expectEqualSlices(DrawList.Command, direct.commands.items, shaped.commands.items);
    try testing.expectEqual(end - 2.5, run.width);
    try testing.expectEqual(measure.width(&faces, text, 10), run.width);
}

test "the cache shapes once per text, size and faces, and drops what a frame didn't use" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const other = [_]Face{.{ .font = &f, .id = 1 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();

    var buf = "ABC".*;
    const a = try c.get(&faces, &buf, 10, null);
    try testing.expectEqual(a, try c.get(&faces, "ABC", 10, null)); // same bytes, other memory
    try testing.expectEqual(1, c.misses);
    try testing.expectEqual(1, c.hits);
    buf[0] = 'C'; // the caller's text changes; the cached run doesn't
    try testing.expectEqual(1, a.glyphs[0].glyph);
    try testing.expect(a != try c.get(&faces, "ABC", 12, null)); // another size
    try testing.expect(a != try c.get(&other, "ABC", 10, null)); // other faces
    _ = try c.get(&faces, "AB", 10, null);
    try testing.expectEqual(4, c.count());

    c.beginFrame(); // all four were used: kept
    try testing.expectEqual(4, c.count());
    _ = try c.get(&faces, "ABC", 10, null);
    c.beginFrame(); // only "ABC" at 10 was asked for
    try testing.expectEqual(1, c.count());
    try testing.expectEqual(4, c.misses);
    c.beginFrame();
    c.beginFrame(); // nothing asked for
    try testing.expectEqual(0, c.count());
}

test "runs coming and going don't fill the table with tombstones" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    var next: u64 = 0;
    for (0..1000) |_| {
        c.beginFrame();
        for (0..50) |_| {
            var buf: [20]u8 = undefined;
            _ = try c.get(&faces, try std.fmt.bufPrint(&buf, "{d}", .{next}), 10, null);
            next += 1;
        }
        try testing.expect(@import("../hash_map.zig").freeSlots(c.map) > 0);
    }
    try testing.expect(c.count() <= 100);
}

test "a kerned pair: the first glyph's advance takes the kerning, so carets and widths agree" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    const run = try shape(testing.allocator, &faces, "AV", 20, null);
    defer testing.allocator.free(run.glyphs);
    const k = measure.kern(faces[0], run.glyphs[0].glyph, faces[0], run.glyphs[1].glyph, 20);
    try testing.expect(k < 0);
    try testing.expectEqual(measure.advance(&sans, run.glyphs[0].glyph, 20) + k, run.glyphs[0].advance);
    try testing.expectEqual(run.glyphs[0].advance, run.glyphs[1].x);
    try testing.expectEqual(measure.width(&faces, "AV", 20), run.width);
}

test "a hidden placeholder (a word joiner drawn as a space) isn't kerned on either side" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var t: TestFont = .{};
    defer t.deinit();
    var f = try Font.parse(try t.build(false));
    // 'A' 1, space 4; a kern table pairing A with space both ways, -100.
    f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ ' ', 4 }, .{ 'A', 1 } }) };
    var kt: [32]u8 = undefined;
    for ([_]u16{ 0, 1, 0, 26, 1, 2, 12, 1, 0, 1, 4, @bitCast(@as(i16, -100)), 4, 1, @bitCast(@as(i16, -100)) }, 0..) |v, k| std.mem.writeInt(u16, kt[2 * k ..][0..2], v, .big);
    f.tables.kern = kt[0..30];
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const spaced = try shape(gpa, &faces, "A A", 10, null);
    try testing.expect(spaced.glyphs[0].advance < measure.advance(&f, 1, 10)); // real spaces kern
    const run = try shape(gpa, &faces, "A\u{2060}A", 10, null);
    try testing.expectEqual(3, run.glyphs.len);
    try testing.expectEqual(4, run.glyphs[1].glyph);
    try testing.expectEqual(measure.advance(&f, 1, 10), run.glyphs[0].advance);
    try testing.expectEqual(0, run.glyphs[1].advance);
    try testing.expectEqual(run.glyphs[0].advance, run.glyphs[2].x);
}

test "code ligatures: JetBrains Mono's arrow keeps a glyph per character; off when the face says so" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const run = try shape(testing.allocator, &.{.{ .font = &mono, .id = 0 }}, "a->b", 20, null);
    defer testing.allocator.free(run.glyphs);
    // Glyphs from hb-shape on the bundled font: a, spacer, arrow, b.
    try testing.expectEqual(4, run.glyphs.len);
    for (run.glyphs, [_]u16{ 189, 1742, 881, 214 }, [_]u32{ 0, 1, 2, 3 }) |g, want, byte| {
        try testing.expectEqual(want, g.glyph);
        try testing.expectEqual(byte, g.byte);
        try testing.expectEqual(12, g.advance); // monospaced, ligature or not
    }
    const plain = try shape(testing.allocator, &.{.{ .font = &mono, .id = 0, .ligatures = false }}, "->", 20, null);
    defer testing.allocator.free(plain.glyphs);
    try testing.expectEqual(mono.glyphIndex('-'), plain.glyphs[0].glyph);
    try testing.expectEqual(mono.glyphIndex('>'), plain.glyphs[1].glyph);
}

test "the cache keeps a run's lines at a width: wrapped once until the width changes" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    const r = try c.get(&faces, "AB CA BC", 10, null);
    const lines = try c.wrapped(r, 12);
    try testing.expect(lines.len > 1);
    try testing.expectEqual(1, c.wraps);
    try testing.expectEqual(lines.ptr, (try c.wrapped(r, 12)).ptr); // kept
    try testing.expectEqual(1, c.wraps);
    const wide = try c.wrapped(r, 1000);
    try testing.expectEqual(1, wide.len);
    try testing.expectEqual(2, c.wraps);
    c.beginFrame(); // still used: kept, lines and all
    try testing.expectEqual(1, (try c.wrapped(try c.get(&faces, "AB CA BC", 10, null), 1000)).len);
    try testing.expectEqual(2, c.wraps);
}

test "the cache keeps runs with and without ligatures apart" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    const on = try cache.get(&.{.{ .font = &mono, .id = 0 }}, "->", 20, null);
    const off = try cache.get(&.{.{ .font = &mono, .id = 0, .ligatures = false }}, "->", 20, null);
    try testing.expect(on.glyphs[1].glyph != off.glyphs[1].glyph);
}

test "substitution happens within each face's stretch of text" {
    var t: TestFont = .{};
    defer t.deinit();
    const test_face = try Font.parse(try t.build(false));
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    // 'A' comes from the test font, the arrow from JetBrains Mono.
    const run = try shape(testing.allocator, &.{ .{ .font = &test_face, .id = 1 }, .{ .font = &mono, .id = 2 } }, "A->", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(1, run.glyphs[0].font);
    try testing.expectEqual(1742, run.glyphs[1].glyph);
    try testing.expectEqual(881, run.glyphs[2].glyph);
}

test "each script's run is shaped with its own script's features" {
    // A GSUB table whose latn script's liga turns A (1) into B (2), and
    // whose grek script's turns α (7) into β (5).
    const words = [_]u16{
        1, 0, 10, 48, 74, // version, script, feature and lookup lists
        2, 0x6772, 0x656b, 14, 0x6c61, 0x746e, 26, // ScriptList: grek, latn
        4, 0, 0, 0xffff, 1, 1, // grek: default LangSys, feature 1
        4, 0, 0, 0xffff, 1, 0, // latn: feature 0
        2, 0x6c69, 0x6761, 14, 0x6c69, 0x6761, 20, // FeatureList: liga, liga
        0, 1, 0, // lookup 0
        0, 1, 1, // lookup 1
        2, 6, 26, // LookupList
        1, 0, 1, 8, 1, 6, 1, 1, 1, 1, // single, +1, coverage: glyph 1
        1, 0, 1, 8, 1, 6, 0xfffe, 1, 1, 7, // single, -2, coverage: glyph 7
    };
    var table: [words.len * 2]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u16, table[2 * i ..][0..2], w, .big);
    var t: TestFont = .{};
    defer t.deinit();
    var f = try Font.parse(try t.build(false));
    f.tables.gsub = &table;
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "A\u{3B1}A (\u{3B1})", 10, null);
    defer testing.allocator.free(run.glyphs);
    var got: [7]u16 = undefined;
    for (run.glyphs, &got) |g, *v| v.* = g.glyph;
    // Spaces and brackets go with the Latin around them; none is mapped.
    try testing.expectEqualSlices(u16, &.{ 2, 5, 2, 0, 0, 5, 0 }, got[0..run.glyphs.len]);
}

test "right-to-left text: Hebrew inside Latin is placed right to left, by level" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // A B א ב C: the Hebrew letters (.notdef here, 5 wide) show as ב א.
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "AB\u{5D0}\u{5D1}C", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expect(run.rtl);
    for (run.glyphs, [_]f32{ 0, 6, 17, 12, 22 }, [_]u8{ 0, 0, 1, 1, 0 }, [_]u32{ 0, 1, 2, 4, 6 }) |g, x, level, byte| {
        try testing.expectEqual(x, g.x);
        try testing.expectEqual(level, g.level);
        try testing.expectEqual(byte, g.byte);
    }
    try testing.expectEqual(28, run.width);
    const ltr = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "ABC", 10, null);
    defer testing.allocator.free(ltr.glyphs);
    try testing.expect(!ltr.rtl);
}

test "right-to-left: brackets mirror, marks are drawn from their base's pen" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    // A right-to-left paragraph: "(" shows as ")".
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, "\u{5D0}(", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(sans.glyphIndex(')'), run.glyphs[1].glyph);
    try testing.expect(run.glyphs[1].x < run.glyphs[0].x);
    // א with a point (zero advance): right to left a base and its marks
    // show in reverse, the marks first, so the point's pen is the base's
    // (its left edge on screen), as HarfBuzz places them; ב goes left
    // of them.
    var glyphs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .x = 0, .advance = 6, .byte = 0 },
        .{ .font = 0, .glyph = 2, .x = 0, .advance = 5, .byte = 1, .level = 1 },
        .{ .font = 0, .glyph = 3, .x = 0, .advance = 0, .byte = 3, .level = 1 },
        .{ .font = 0, .glyph = 4, .x = 0, .advance = 5, .byte = 5, .level = 1 },
    };
    try testing.expect(try placeVisually(testing.allocator, &glyphs));
    for (glyphs, [_]f32{ 0, 11, 11, 6 }) |g, x| try testing.expectEqual(x, g.x);
}

test "drawSpan draws right-to-left glyphs in the span wherever they are" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "AB\u{5D0}\u{5D1}C", 10, null);
    defer testing.allocator.free(run.glyphs);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    // Only ב (12..17) and א (17..22) reach into 13..21; א comes first in
    // the run but sits right of ב.
    try drawSpan(&list, testing.allocator, &run, 0, 0, Color.hex(0xffffff), 13, 21);
    try testing.expectEqual(2, list.commands.items.len);
}

test "a caller can fix the paragraph direction: code stays left to right" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // "א A": on its own a right-to-left paragraph (A left of א); fixed
    // left to right, א stays first.
    const auto = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, null);
    defer testing.allocator.free(auto.glyphs);
    try testing.expect(auto.glyphs[0].x > auto.glyphs[2].x);
    const ltr = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, .ltr);
    defer testing.allocator.free(ltr.glyphs);
    try testing.expectEqual(0, ltr.glyphs[0].x);
    try testing.expect(ltr.glyphs[2].x > ltr.glyphs[0].x);
    // The cache keeps the two apart.
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    const a = try cache.get(&.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, null);
    const b = try cache.get(&.{.{ .font = &f, .id = 0 }}, "\u{5D0} A", 10, .ltr);
    try testing.expect(a != b);
}

test "right to left: kerning goes between the pair as they show (the left one's advance)" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    // RLO A V: shown V A. The pair on screen is (V, A); V, on the left,
    // takes the kerning, and its box ends where A's starts.
    const run = try shape(testing.allocator, &faces, "\u{202E}AV", 20, null);
    defer testing.allocator.free(run.glyphs);
    const a = run.glyphs[run.glyphs.len - 2];
    const v = run.glyphs[run.glyphs.len - 1];
    const k = measure.kern(faces[0], v.glyph, faces[0], a.glyph, 20);
    try testing.expect(k < 0);
    try testing.expectEqual(measure.advance(&sans, a.glyph, 20), a.advance);
    try testing.expectEqual(measure.advance(&sans, v.glyph, 20) + k, v.advance);
    try testing.expectEqual(a.x, v.x + v.advance);
}

test "drawSpan: right to left, a mark of a base outside the span isn't drawn" {
    const glyphs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .x = 0, .advance = 5, .byte = 0, .level = 1 },
        .{ .font = 0, .glyph = 2, .x = 12, .advance = 5, .byte = 2, .level = 1 },
        .{ .font = 0, .glyph = 3, .x = 17, .advance = 0, .byte = 4, .level = 1 },
    };
    const run: Run = .{ .glyphs = &glyphs, .width = 17, .size = 10, .len = 6, .rtl = true };
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try drawSpan(&list, testing.allocator, &run, 0, 0, Color.hex(0xffffff), 0, 10);
    try testing.expectEqual(1, list.commands.items.len);
}

test "styled spans shape in their style's face, the rest made up, and draw so" {
    const bundled = @import("../font/bundled.zig");
    const mono = try Font.parse(bundled.mono);
    const bold = try Font.parse(bundled.mono_bold);
    const styles: measure.Styles = .{ .bold = .{ .font = &bold, .id = 1 } };
    const faces = [_]Face{.{ .font = &mono, .id = 0, .styles = &styles }};
    const red = Color.hex(0xff0000);
    // "a" plain, "xy" bold, "b" italic (no italic face: made up), "c"
    // bold italic (the bold slanted).
    const spans = [_]Colored{
        .{ .start = 1, .end = 3, .color = red, .style = .{ .bold = true } },
        .{ .start = 3, .end = 4, .color = red, .style = .{ .italic = true } },
        .{ .start = 4, .end = 5, .color = red, .style = .{ .bold = true, .italic = true } },
    };
    const run = try shapeStyled(testing.allocator, &faces, "axybc", 20, .ltr, &spans);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(5, run.glyphs.len);
    for (run.glyphs, [_]u16{ 0, 1, 1, 0, 1 }, [_]measure.Style{ .{}, .{}, .{}, .{ .italic = true }, .{ .italic = true } }) |g, id, made| {
        try testing.expectEqual(id, g.font);
        try testing.expectEqual(made, g.synthetic);
    }
    try testing.expectEqual(bold.glyphIndex('x'), run.glyphs[1].glyph);
    // The grid holds: every glyph one mono advance.
    for (run.glyphs) |g| try testing.expectApproxEqAbs(run.glyphs[0].advance, g.advance, 1e-4);

    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try drawColored(&list, testing.allocator, &run, 0, 10, Color.hex(0xffffff), &spans, -1e9, 1e9);
    try testing.expectEqual(measure.Style{ .italic = true }, list.commands.items[3].glyph.synthetic);
    try testing.expectEqual(measure.Style{}, list.commands.items[0].glyph.synthetic);
    list.clear();
    try draw(&list, testing.allocator, &run, 0, 10, red);
    try testing.expectEqual(measure.Style{ .italic = true }, list.commands.items[4].glyph.synthetic);
}

test "a style change splits a ligature" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const faces = [_]Face{.{ .font = &mono, .id = 0 }};
    const plain = try shapeStyled(testing.allocator, &faces, "->", 20, .ltr, &.{});
    defer testing.allocator.free(plain.glyphs);
    const split = try shapeStyled(testing.allocator, &faces, "->", 20, .ltr, &.{.{ .start = 1, .end = 2, .color = Color.hex(0), .style = .{ .bold = true } }});
    defer testing.allocator.free(split.glyphs);
    try testing.expect(plain.glyphs[1].glyph != mono.glyphIndex('>')); // the ligature
    try testing.expectEqual(mono.glyphIndex('-'), split.glyphs[0].glyph);
    try testing.expectEqual(mono.glyphIndex('>'), split.glyphs[1].glyph);
    try testing.expectEqual(measure.Style{ .bold = true }, split.glyphs[1].synthetic);
}

test "the cache keeps runs apart by their spans' styles and style faces, not their colors" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    const faces = [_]Face{.{ .font = &mono, .id = 0 }};
    const red = [_]Colored{.{ .start = 0, .end = 1, .color = Color.hex(0xff0000) }};
    const blue = [_]Colored{.{ .start = 0, .end = 1, .color = Color.hex(0x0000ff) }};
    const bold = [_]Colored{.{ .start = 0, .end = 1, .color = Color.hex(0xff0000), .style = .{ .bold = true } }};
    const plain = try cache.get(&faces, "ab", 20, null);
    try testing.expectEqual(plain, try cache.getStyled(&faces, "ab", 20, null, &red));
    try testing.expectEqual(plain, try cache.getStyled(&faces, "ab", 20, null, &blue));
    const b = try cache.getStyled(&faces, "ab", 20, null, &bold);
    try testing.expect(b != plain);
    try testing.expectEqual(measure.Style{ .bold = true }, b.glyphs[0].synthetic);
    const styles: measure.Styles = .{ .bold = .{ .font = &mono, .id = 5 } };
    const with_bold = [_]Face{.{ .font = &mono, .id = 0, .styles = &styles }};
    const real = try cache.getStyled(&with_bold, "ab", 20, null, &bold);
    try testing.expect(real != b);
    try testing.expectEqual(5, real.glyphs[0].font);
}

test "the cache keeps styled runs apart by their style faces' ligatures" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const bold = [_]Colored{.{ .start = 0, .end = 2, .color = Color.hex(0), .style = .{ .bold = true } }};
    const on: measure.Styles = .{ .bold = .{ .font = &mono, .id = 5 } };
    const off: measure.Styles = .{ .bold = .{ .font = &mono, .id = 5, .ligatures = false } };
    for ([_][2]*const measure.Styles{ .{ &on, &off }, .{ &off, &on } }) |order| {
        var cache: Cache = .init(testing.allocator);
        defer cache.deinit();
        for (order) |styles| {
            const faces = [_]Face{.{ .font = &mono, .id = 0, .styles = styles }};
            const run = try cache.getStyled(&faces, "->", 20, null, &bold);
            const ligature = run.glyphs[1].glyph != mono.glyphIndex('>');
            try testing.expectEqual(styles.bold.?.ligatures, ligature);
        }
    }
}

test "a styled run in the cache survives running out of memory anywhere" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const bold = [_]Colored{.{ .start = 1, .end = 3, .color = Color.hex(0), .style = .{ .bold = true } }};
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, font: *const Font, spans: []const Colored) !void {
            var cache: Cache = .init(gpa);
            defer cache.deinit();
            const r = try cache.getStyled(&.{.{ .font = font, .id = 0 }}, "a->b \u{5D0}", 20, null, spans);
            try testing.expectEqual(measure.Style{ .bold = true }, r.glyphs[1].synthetic);
        }
    }.f, .{ &mono, &bold });
}

test "golden: bold and italic, the bundled mono's own faces and made-up ones" {
    const bundled = @import("../font/bundled.zig");
    const Bitmap = @import("../render/Bitmap.zig");
    const Rasterizer = @import("../render/Rasterizer.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const software = @import("../render/software.zig");
    const golden = @import("../render/golden.zig");

    const w = 300;
    const h = 72;
    var px: [w * h]u32 = @splat(0xff1e1e2e);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const mono = try Font.parse(bundled.mono);
    const mono_bold = try Font.parse(bundled.mono_bold);
    const mono_italic = try Font.parse(bundled.mono_italic);
    const sans = try Font.parse(bundled.sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const styles: measure.Styles = .{
        .bold = .{ .font = &mono_bold, .id = try cache.addFont(mono_bold) },
        .italic = .{ .font = &mono_italic, .id = try cache.addFont(mono_italic) },
    };
    const mono_faces = [_]Face{.{ .font = &mono, .id = try cache.addFont(mono), .styles = &styles }};
    const sans_faces = [_]Face{.{ .font = &sans, .id = try cache.addFont(sans) }};

    const fg = Color.hex(0xcdd6f4);
    const B: measure.Style = .{ .bold = true };
    const I: measure.Style = .{ .italic = true };
    const BI: measure.Style = .{ .bold = true, .italic = true };
    // Each line: plain, bold, italic, bold italic words.
    const text = "plain bold italic both";
    const spans = [_]Colored{
        .{ .start = 6, .end = 10, .color = Color.hex(0xfab387), .style = B },
        .{ .start = 11, .end = 17, .color = Color.hex(0x9399b2), .style = I },
        .{ .start = 18, .end = 22, .color = Color.hex(0xf38ba8), .style = BI },
    };
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    for ([_][]const Face{ &mono_faces, &sans_faces }, [_]f32{ 22, 52 }, [_]f32{ 14, 15 }) |faces, y, size| {
        const run = try shapeStyled(testing.allocator, faces, text, size, .ltr, &spans);
        defer testing.allocator.free(run.glyphs);
        try drawColored(&list, testing.allocator, &run, 6, y, fg, &spans, -1e9, 1e9);
    }

    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    try golden.expectMatches(b, "text_bold_italic");
}

test "Greek and Cyrillic kern through their own scripts in Inter" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    // Inter's GPOS lists grek and cyrl scripts, each with its kern feature.
    for ([_][]const u8{ "\u{3A4}\u{3BF}", "\u{423}\u{43E}" }) |pair| {
        const run = try shape(testing.allocator, &faces, pair, 20, null);
        defer testing.allocator.free(run.glyphs);
        try testing.expect(run.glyphs[0].advance < measure.advance(&sans, run.glyphs[0].glyph, 20));
    }
    // Across a change of script, no kerning: "T" then "\u{3BF}" are two runs.
    const run = try shape(testing.allocator, &faces, "T\u{3BF}", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(measure.advance(&sans, run.glyphs[0].glyph, 20), run.glyphs[0].advance);
}

test "golden: Latin, Greek and Cyrillic in one line, each run in its own script" {
    const bundled = @import("../font/bundled.zig");
    const Bitmap = @import("../render/Bitmap.zig");
    const Rasterizer = @import("../render/Rasterizer.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const software = @import("../render/software.zig");
    const golden = @import("../render/golden.zig");

    const w = 460;
    const h = 72;
    var px: [w * h]u32 = @splat(0xffffffff);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const mono = try Font.parse(bundled.mono);
    const sans = try Font.parse(bundled.sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const mono_faces = [_]Face{.{ .font = &mono, .id = try cache.addFont(mono) }};
    const sans_faces = [_]Face{.{ .font = &sans, .id = try cache.addFont(sans) }};
    const text = "AVATAR \u{3A4}\u{3BF} \u{393}\u{3B5}\u{3B9}\u{3AC} (\u{423}\u{43E} \u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}) ffi -> !=";
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    for ([_][]const Face{ &sans_faces, &mono_faces }, [_]f32{ 26, 58 }) |faces, y| {
        const run = try shape(testing.allocator, faces, text, 18, null);
        defer testing.allocator.free(run.glyphs);
        try draw(&list, testing.allocator, &run, 6, y, Color.hex(0x1e1e2e));
    }

    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    try golden.expectMatches(b, "text_scripts");
}

test "shaping mixed scripts survives running out of memory anywhere" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, fs: []const Face) !void {
            const run = try shape(gpa, fs, "Hi \u{3A4}\u{3BF} (\u{41C}\u{438}\u{440}) \u{5D0}\u{5D1} e\u{301}", 16, null);
            gpa.free(run.glyphs);
        }
    }.f, .{@as([]const Face, &faces)});
}

test "a combining mark sits on its base (GPOS mark), takes no advance and no caret place" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    // Inter has no x with an acute: the mark stays a glyph of its own.
    const text = "x\u{301}y";
    const run = try shape(testing.allocator, &faces, text, 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(3, run.glyphs.len);
    const x = run.glyphs[0];
    const acute = run.glyphs[1];
    try testing.expectEqual(0, acute.advance);
    try testing.expectEqual(x.x + x.advance, acute.x);
    try testing.expectEqual(x.x + x.advance, run.glyphs[2].x);
    // Placed by Inter's anchors: back over the x (its height already
    // the x's).
    try testing.expect(acute.dx < -x.advance / 4);
    try testing.expectEqual(0, acute.dy);
    // Drawn where it was placed.
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try draw(&list, testing.allocator, &run, 100, 50, Color.hex(0));
    try testing.expectEqual(100 + acute.x + acute.dx, list.commands.items[1].glyph.x);
    try testing.expectEqual(50 + acute.dy, list.commands.items[1].glyph.y);
    list.commands.clearRetainingCapacity();
    try drawSpan(&list, testing.allocator, &run, 100, 50, Color.hex(0), 0, 1000);
    try testing.expectEqual(50 + acute.dy, list.commands.items[1].glyph.y);
    // Carets: before the x, after the accent, after the y; never between
    // the x and its accent.
    const hit = @import("hit.zig");
    try testing.expectEqual(0, hit.caretX(&run, text, 1));
    try testing.expectEqual(x.advance, hit.caretX(&run, text, 3));
    try testing.expectEqual(3, hit.hit(&run, text, x.advance * 0.9).at);
    // A tilde on a circumflex (mark-to-mark) goes up over it.
    const stacked = try shape(testing.allocator, &faces, "x\u{302}\u{303}", 20, null);
    defer testing.allocator.free(stacked.glyphs);
    try testing.expect(stacked.glyphs[2].dy < -2);
    try testing.expectEqual(x.advance, stacked.width);
}

test "a mark whose font gives it an advance takes none" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    // Inter's dot below has an advance in hmtx; GDEF calls it a mark.
    const run = try shape(testing.allocator, &faces, "x\u{323}", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expect(measure.advance(&sans, run.glyphs[1].glyph, 20) > 0);
    try testing.expectEqual(0, run.glyphs[1].advance);
    try testing.expectEqual(run.glyphs[0].advance, run.width);
}

test "a mark with no base before it (a line starting with one) is drawn at its own place" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    const run = try shape(testing.allocator, &faces, "\u{323}x", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(0, run.glyphs[0].advance);
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try drawSpan(&list, testing.allocator, &run, 0, 20, Color.hex(0), -std.math.inf(f32), std.math.inf(f32));
    try testing.expectEqual(2, list.commands.items.len);
    // Outside the span it isn't.
    list.commands.clearRetainingCapacity();
    try drawSpan(&list, testing.allocator, &run, 0, 20, Color.hex(0), 1, 1000);
    try testing.expectEqual(1, list.commands.items.len);
}

test "golden: accents as combining marks land where the precomposed letters have them" {
    const bundled = @import("../font/bundled.zig");
    const Bitmap = @import("../render/Bitmap.zig");
    const Rasterizer = @import("../render/Rasterizer.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const software = @import("../render/software.zig");
    const golden = @import("../render/golden.zig");
    const damage = @import("../render/damage.zig");

    const w = 240;
    const row = 34;
    const sans = try Font.parse(bundled.sans);
    const mono = try Font.parse(bundled.mono);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const sans_faces = [_]Face{.{ .font = &sans, .id = try cache.addFont(sans) }};
    const mono_faces = [_]Face{.{ .font = &mono, .id = try cache.addFont(mono) }};
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    // Each pair: precomposed (NFC), then decomposed (NFD): é (Inter
    // composes it in GSUB), ỗ (ô, then a tilde on it: mark-to-base), ṍ
    // and ǖ (a mark on a mark). Then letters no font precomposes: an
    // acute on x, a tilde on q, a tilde on a circumflex, an acute over a
    // dot below.
    const nfc = "caf\u{e9} \u{1ed7} \u{1e4d} \u{1d6}";
    const nfd = "cafe\u{301} o\u{302}\u{303} o\u{303}\u{301} u\u{308}\u{304}";
    const rows = [_]struct { []const u8, []const Face }{
        .{ nfc, &sans_faces },
        .{ nfd, &sans_faces },
        .{ nfc, &mono_faces },
        .{ nfd, &mono_faces },
        .{ "x\u{301} q\u{303} x\u{302}\u{303} e\u{323}\u{301}", &sans_faces },
    };
    var px: [w * row * rows.len]u32 = @splat(0xffffffff);
    var ink: [rows.len]?damage.Area = @splat(null);
    for (rows, 0..) |rw, k| {
        const strip = px[w * row * k ..][0 .. w * row];
        var b: Bitmap = .{ .pixels = strip, .width = w, .height = row, .stride = w };
        var list: DrawList = .{};
        defer list.deinit(testing.allocator);
        const run = try shape(testing.allocator, rw[1], rw[0], 20, null);
        defer testing.allocator.free(run.glyphs);
        try draw(&list, testing.allocator, &run, 6, 26, Color.hex(0x1e1e2e));
        try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
        // Every inked pixel is inside some command's damage bounds.
        for (0..row) |y| for (0..w) |x| {
            if (strip[y * w + x] == 0xffffffff) continue;
            ink[k] = damage.Area.join(ink[k], .{ .x0 = @intCast(x), .y0 = @intCast(y), .x1 = @intCast(x + 1), .y1 = @intCast(y + 1) });
            var covered = false;
            for (list.commands.items) |c| {
                const a = damage.bounds(c, cache.fonts.items) orelse continue;
                if (a.x0 <= x and x < a.x1 and a.y0 <= y and y < a.y1) covered = true;
            }
            try testing.expect(covered);
        };
    }
    // The decomposed accents reach as high and as far right as the
    // precomposed ones, to a pixel (the two are hinted apart); in Inter,
    // which has every one of them, hardly a pixel differs much.
    for ([_]usize{ 0, 2 }) |k| {
        const a = ink[k].?;
        const d = ink[k + 1].?;
        try testing.expect(@abs(a.y0 - d.y0) <= 1 and @abs(a.x1 - d.x1) <= 1);
    }
    var differ: usize = 0;
    var inked: usize = 0;
    for (px[0 .. w * row], px[w * row ..][0 .. w * row]) |p, q| {
        if (p != 0xffffffff) inked += 1;
        if (@abs(@as(i32, @intCast(p & 0xff)) - @as(i32, @intCast(q & 0xff))) > 96) differ += 1;
    }
    try testing.expect(differ * 20 < inked);
    try golden.expectMatches(.{ .pixels = &px, .width = w, .height = row * rows.len, .stride = w }, "text_marks");
}

/// Test helper: a cmap format 12 subtable mapping each (code point,
/// glyph) pair, sorted by code point.
fn cmap12(gpa: std.mem.Allocator, pairs: []const [2]u32) ![]const u8 {
    const out = try gpa.alloc(u8, 16 + 12 * pairs.len);
    std.mem.writeInt(u16, out[0..2], 12, .big);
    std.mem.writeInt(u16, out[2..4], 0, .big);
    std.mem.writeInt(u32, out[4..8], @intCast(out.len), .big);
    std.mem.writeInt(u32, out[8..12], 0, .big);
    std.mem.writeInt(u32, out[12..16], @intCast(pairs.len), .big);
    for (pairs, 0..) |p, i| {
        const at = out[16 + 12 * i ..];
        std.mem.writeInt(u32, at[0..4], p[0], .big);
        std.mem.writeInt(u32, at[4..8], p[0], .big);
        std.mem.writeInt(u32, at[8..12], p[1], .big);
    }
    return out;
}

/// Test helper: the test font with Arabic letters in its cmap (A, B, C
/// as before; beh 1,
/// alef 2, lam 3, fatha 4, ZWNJ 5, ZWJ 6) and an `arab` GSUB: each
/// form's feature adds to beh, alef and lam (isol 10, fina 20, medi 30,
/// init 40), and `rlig` makes lam (init) + alef (fina) glyph 7.
fn arabicFont(gpa: std.mem.Allocator) !Font {
    const test_otl = @import("../font/test_otl.zig");
    const b = test_otl.bytes;
    const single = struct {
        fn f(a: std.mem.Allocator, delta: u16) ![]const u8 {
            var t = b(a);
            try t.u16s(&.{ 1, 6, delta });
            try t.buf.appendSlice(a, try test_otl.coverage(a, &.{ 1, 2, 3 }));
            return t.buf.items;
        }
    }.f;
    // LigatureSubst: its coverage ({43}) at 8, its one set at 14: 7
    // from 43 + 22.
    var st = b(gpa);
    try st.u16s(&.{ 1, 8, 1, 14, 1, 1, 43, 1, 4, 7, 2, 22 });
    const gsub_table = try test_otl.layoutTable(gpa, "arab", &.{
        .{ .tag = "isol", .lookups = &.{0} },
        .{ .tag = "fina", .lookups = &.{1} },
        .{ .tag = "medi", .lookups = &.{2} },
        .{ .tag = "init", .lookups = &.{3} },
        .{ .tag = "rlig", .lookups = &.{4} },
    }, &.{
        .{ .kind = 1, .subtables = &.{try single(gpa, 10)} },
        .{ .kind = 1, .subtables = &.{try single(gpa, 20)} },
        .{ .kind = 1, .subtables = &.{try single(gpa, 30)} },
        .{ .kind = 1, .subtables = &.{try single(gpa, 40)} },
        .{ .kind = 4, .subtables = &.{st.buf.items} },
    });
    var f = try test_otl.fontWith(gpa, .{ .gsub = gsub_table });
    f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x41, 1 }, .{ 0x42, 2 }, .{ 0x43, 3 }, .{ 0x627, 2 }, .{ 0x628, 1 }, .{ 0x644, 3 }, .{ 0x64E, 4 }, .{ 0x200C, 5 }, .{ 0x200D, 6 } }) };
    return f;
}

test "#823: Khmer: marks keep their advance (no zeroing); a two-part vowel stays whole without both parts in the font" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // ក (1) and ិ (2), a mark by GDEF; ើ (3), with no U+17C1 in the font.
    var f = try @import("../font/test_otl.zig").fontWith(gpa, .{ .gdef = try @import("../font/test_otl.zig").gdefTable(gpa, &.{.{ 2, 2, 3 }}) });
    f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1780, 1 }, .{ 0x17B7, 2 }, .{ 0x17BE, 3 } }) };
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const a = try shape(gpa, &faces, "\u{1780}\u{17B7}", 1000, null);
    try testing.expectEqual(@as(usize, 2), a.glyphs.len);
    try testing.expect(a.glyphs[1].advance > 0);
    const b = try shape(gpa, &faces, "\u{1780}\u{17BE}", 1000, null);
    try testing.expectEqual(@as(usize, 2), b.glyphs.len);
    try testing.expectEqual(@as(u16, 3), b.glyphs[1].glyph);
}

test "#824: Myanmar: U+1026 split or composed as HarfBuzz normalizes it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var all = try @import("../font/test_otl.zig").fontWith(gpa, .{});
    all.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1025, 1 }, .{ 0x1026, 3 }, .{ 0x102E, 2 }, .{ 0x1036, 4 } }) };
    var parts = try @import("../font/test_otl.zig").fontWith(gpa, .{});
    parts.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1025, 1 }, .{ 0x102E, 2 } }) };
    var whole = try @import("../font/test_otl.zig").fontWith(gpa, .{});
    whole.cmap = .{ .format12 = try cmap12(gpa, &.{.{ 0x1026, 3 }}) };
    // As HarfBuzz: text with no mark isn't composed, so ဦ splits where
    // the font has the parts; with a mark, ဥ + ီ composes where it has
    // the whole.
    for ([_]struct { *const Font, []const u8, []const u16 }{
        .{ &all, "\u{1026}", &.{ 1, 2 } },
        .{ &all, "\u{1025}\u{102E}", &.{3} },
        .{ &all, "\u{1026}\u{1036}", &.{ 3, 4 } },
        // A mark first isn't counted (HarfBuzz's scan starts one in).
        .{ &all, "\u{1036}\u{1026}", &.{ 4, 1, 2 } },
        // The same after Latin: the Myanmar stretch is its own buffer.
        .{ &all, "A\u{1036}\u{1026}", &.{ 0, 4, 1, 2 } },
        .{ &parts, "\u{1025}\u{102E}", &.{ 1, 2 } },
        .{ &whole, "\u{1026}", &.{3} },
    }) |c| {
        const faces = [_]Face{.{ .font = c[0], .id = 0 }};
        const r = try shape(gpa, &faces, c[1], 1000, null);
        try testing.expectEqual(c[2].len, r.glyphs.len);
        for (c[2], r.glyphs) |g, got| try testing.expectEqual(g, got.glyph);
    }
}

/// Test helper: the test font with က 1, ာ 2 and U+25CC 5 and a GSUB
/// for `script_tag` whose one feature `tag` adds `delta` to glyph `from`.
fn myanmarFont(gpa: std.mem.Allocator, script_tag: *const [4]u8, tag: *const [4]u8, from: u16, delta: u16) !Font {
    const test_otl = @import("../font/test_otl.zig");
    var t = test_otl.bytes(gpa);
    try t.u16s(&.{ 1, 6, delta });
    try t.buf.appendSlice(gpa, try test_otl.coverage(gpa, &.{from}));
    const table = try test_otl.layoutTable(gpa, script_tag, &.{.{ .tag = tag, .lookups = &.{0} }}, &.{.{ .kind = 1, .subtables = &.{t.buf.items} }});
    var f = try test_otl.fontWith(gpa, .{ .gsub = table });
    f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1000, 1 }, .{ 0x102C, 2 }, .{ 0x25CC, 5 } }) };
    return f;
}

test "#824: Myanmar: rphf, pref, pstf and psts apply in a mym2 font; a mymr font gets the default shaper; ccmp runs before dotted circles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]struct { *const [4]u8, *const [4]u8, u16 }{
        .{ "mym2", "rphf", 11 }, .{ "mym2", "pref", 11 }, .{ "mym2", "pstf", 11 }, .{ "mym2", "psts", 11 },
        // An old-spec font: rphf isn't the default shaper's.
        .{ "mymr", "rphf", 1 },
    }) |c| {
        const f = try myanmarFont(gpa, c[0], c[1], 1, 10);
        const faces = [_]Face{.{ .font = &f, .id = 0 }};
        const r = try shape(gpa, &faces, "\u{1000}", 1000, null);
        try testing.expectEqual(@as(usize, 1), r.glyphs.len);
        try testing.expectEqual(c[2], r.glyphs[0].glyph);
    }
    // ာ alone: a broken cluster. ccmp (5 to 6) ran before its dotted
    // circle came, so the circle stays 5.
    const f = try myanmarFont(gpa, "mym2", "ccmp", 5, 1);
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const r = try shape(gpa, &faces, "\u{102C}", 1000, null);
    try testing.expectEqual(@as(usize, 2), r.glyphs.len);
    try testing.expectEqual(@as(u16, 5), r.glyphs[0].glyph);
}

test "#823, #824: Khmer and Myanmar kern once, through GPOS, not again pair by pair" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const test_otl = @import("../font/test_otl.zig");
    for ([_]struct { *const [4]u8, [2]u21 }{ .{ "khmr", .{ 0x1780, 0x1781 } }, .{ "mym2", .{ 0x1000, 0x1001 } } }) |c| {
        // PairPos format 1: glyph 1 then 2, the first's advance -100.
        var t = test_otl.bytes(gpa);
        try t.u16s(&.{ 1, 12, 4, 0, 1, 18, 1, 1, 1, 1, 2 });
        try t.u16s(&.{@bitCast(@as(i16, -100))});
        const table = try test_otl.layoutTable(gpa, c[0], &.{.{ .tag = "kern", .lookups = &.{0} }}, &.{.{ .kind = 2, .subtables = &.{t.buf.items} }});
        var f = try test_otl.fontWith(gpa, .{ .gpos = table });
        f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ c[1][0], 1 }, .{ c[1][1], 2 } }) };
        const faces = [_]Face{.{ .font = &f, .id = 0 }};
        var buf: [8]u8 = undefined;
        const n1 = try std.unicode.utf8Encode(c[1][0], &buf);
        const n2 = try std.unicode.utf8Encode(c[1][1], buf[n1..]);
        const alone = try shape(gpa, &faces, buf[0..n1], 1000, null);
        const pair = try shape(gpa, &faces, buf[0 .. n1 + n2], 1000, null);
        try testing.expectEqual(alone.glyphs[0].advance - 100, pair.glyphs[0].advance);
    }
}

test "Arabic: each letter takes its joining form, found in logical order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try arabicFont(arena.allocator());
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    for ([_]struct { []const u8, []const u16 }{
        // beh beh alef, space, beh: initial, medial, final; isolated.
        .{ "\u{628}\u{628}\u{627} \u{628}", &.{ 41, 31, 22, 0, 11 } },
        // A vowel sign between doesn't break the join; ZWNJ does, ZWJ
        // makes one (neither drawn: this font has no space for them).
        .{ "\u{628}\u{64E}\u{628}", &.{ 41, 4, 21 } },
        .{ "\u{628}\u{200C}\u{628}", &.{ 11, 11 } },
        .{ "\u{628}\u{200D}", &.{41} },
        // Inside Latin, the Arabic word still joins.
        .{ "AB \u{628}\u{628} C", &.{ 1, 2, 0, 41, 21, 0, 3 } },
    }) |c| {
        const run = try shape(testing.allocator, &faces, c[0], 10, null);
        defer testing.allocator.free(run.glyphs);
        var got: [16]u16 = undefined;
        for (run.glyphs, got[0..run.glyphs.len]) |g, *v| v.* = g.glyph;
        testing.expectEqualSlices(u16, c[1], got[0..run.glyphs.len]) catch |e| {
            std.debug.print("got {any}\n", .{got[0..run.glyphs.len]});
            return e;
        };
        try testing.expect(run.rtl);
    }
}

test "Arabic: lam-alef is one glyph; carets go between its letters, right to left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try arabicFont(arena.allocator());
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    const hit = @import("hit.zig");
    const text = "\u{644}\u{627}";
    const run = try shape(testing.allocator, &faces, text, 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(1, run.glyphs.len);
    try testing.expectEqual(7, run.glyphs[0].glyph);
    try testing.expectEqual(6, run.width);
    // Right to left: before the lam at the right edge, between the two
    // in the middle, after the alef at the left edge.
    try testing.expectEqual(6, hit.caretX(&run, text, 0));
    try testing.expectEqual(3, hit.caretX(&run, text, 2));
    try testing.expectEqual(0, hit.caretX(&run, text, 4));
    try testing.expectEqual(0, hit.hit(&run, text, 5.5).at);
    try testing.expectEqual(2, hit.hit(&run, text, 3.5).at);
    try testing.expectEqual(2, hit.hit(&run, text, 2.5).at);
    try testing.expectEqual(4, hit.hit(&run, text, 0.5).at);
    const spans = try hit.selection(testing.allocator, &run, text, 0, 2);
    defer testing.allocator.free(spans);
    try testing.expectEqualSlices(hit.Span, &.{.{ .x0 = 3, .x1 = 6 }}, spans);
}

test "Arabic in a font without it, or without its features, still draws" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const text = "\u{633}\u{644}\u{627}\u{645} \u{0644}\u{0627}";
    const run = try shape(testing.allocator, &.{.{ .font = &sans, .id = 0 }}, text, 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(7, run.glyphs.len);
    try testing.expect(run.rtl);
}

test "Arabic shaping survives running out of memory anywhere" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try arabicFont(arena.allocator());
    // Never resized in place: whether `testing.allocator` can shrink a
    // block where it is depends on what it handed out before, and a
    // shrink that can't falls back to an allocation, changing the count
    // `checkAllAllocationFailures` relies on from run to run.
    var no_resize: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn go(gpa: std.mem.Allocator, font: *const Font) !void {
            const run = try shape(gpa, &.{.{ .font = font, .id = 0 }}, "A \u{644}\u{627}\u{628}\u{628} B", 10, null);
            gpa.free(run.glyphs);
        }
    }.go, .{&f});
}

/// Test-only: Noto Sans Arabic Regular (SIL OFL 1.1, the license beside
/// it), committed so the Arabic tests always run. Never in an app: only
/// tests refer to it, and build.zig doesn't ship `testdata`.
const noto_sans_arabic = @embedFile("testdata/fonts/NotoSansArabic-Regular.ttf");

/// Test helper: a Noto Arabic family's regular face from the system
/// ("NotoNaskhArabic"), or null when it isn't installed. Free with
/// `testing.allocator`.
fn systemArabic(comptime family: []const u8) ?[]u8 {
    for ([_][]const u8{
        "/usr/share/fonts/truetype/noto/" ++ family ++ "-Regular.ttf",
        "/usr/share/fonts/noto/" ++ family ++ "-Regular.ttf",
        "/usr/share/fonts/google-noto/" ++ family ++ "-Regular.ttf",
    }) |path| {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(8 << 20)) catch continue;
    }
    return null;
}

test "Noto Sans Arabic: joined forms are the glyphs its presentation forms map to" {
    const f = try Font.parse(noto_sans_arabic);
    const faces = [_]Face{.{ .font = &f, .id = 0 }};
    // Each case: the text, and the presentation form (Arabic
    // Presentation Forms-B, the forms as characters) of each glyph the
    // shaper gives, by the font's own cmap. Isolated letters keep the
    // letter's own glyph (the font's presentation forms map to copies).
    for ([_]struct { []const u8, []const u21 }{
        // seen: isolated; then initial, medial, final in a row.
        .{ "\u{633}", &.{0x633} },
        .{ "\u{633}\u{633}\u{633}", &.{ 0xFEB3, 0xFEB4, 0xFEB2 } },
        // meem alef: initial, final; alef meem: both isolated.
        .{ "\u{645}\u{627}", &.{ 0xFEE3, 0xFE8E } },
        .{ "\u{627}\u{645}", &.{ 0x627, 0x645 } },
        // ZWNJ breaks a join; it is drawn as the font's space.
        .{ "\u{645}\u{200C}\u{645}", &.{ 0x645, ' ', 0x645 } },
        // lam alef: the required ligature, isolated and after a joining
        // letter.
        .{ "\u{644}\u{627}", &.{0xFEFB} },
        .{ "\u{633}\u{644}\u{627}", &.{ 0xFEB3, 0xFEFC } },
    }) |c| {
        const run = try shape(testing.allocator, &faces, c[0], 20, null);
        defer testing.allocator.free(run.glyphs);
        var want: [8]u16 = undefined;
        for (c[1], want[0..c[1].len]) |cp, *g| g.* = f.glyphIndex(cp);
        var got: [8]u16 = undefined;
        for (run.glyphs, got[0..run.glyphs.len]) |g, *v| v.* = g.glyph;
        testing.expectEqualSlices(u16, want[0..c[1].len], got[0..run.glyphs.len]) catch |e| {
            std.debug.print("case {any}: got {any}\n", .{ c[0], got[0..run.glyphs.len] });
            return e;
        };
    }
}

test "golden: Noto Sans Arabic joined, with marks, lam-alef and Latin, dark on light and light on dark" {
    const Bitmap = @import("../render/Bitmap.zig");
    const Rasterizer = @import("../render/Rasterizer.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    const software = @import("../render/software.zig");
    const golden = @import("../render/golden.zig");

    const w = 300;
    const row = 48;
    const arabic = try Font.parse(noto_sans_arabic);
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const faces = [_]Face{
        .{ .font = &sans, .id = try cache.addFont(sans) },
        .{ .font = &arabic, .id = try cache.addFont(arabic) },
    };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    // A greeting; Persian "I want" with a ZWNJ keeping the mi- prefix
    // apart; lam-alef alone; a vowelled bismillah (fatha, kasra, sukun,
    // shadda on shadda's base, a dagger alef); Arabic in a Latin line,
    // drawn left to right with the Arabic word right to left inside it.
    const lines = [_][]const u8{
        "\u{627}\u{644}\u{633}\u{644}\u{627}\u{645} \u{639}\u{644}\u{64A}\u{643}\u{645}",
        "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}",
        "\u{644}\u{627}",
        "\u{628}\u{650}\u{633}\u{652}\u{645}\u{650} \u{627}\u{644}\u{644}\u{651}\u{64E}\u{647}\u{650} \u{627}\u{644}\u{631}\u{651}\u{64E}\u{62D}\u{652}\u{645}\u{64E}\u{670}\u{646}\u{650}",
        "Hello 123 \u{639}\u{631}\u{628}\u{64A} world",
    };
    var px: [w * row * lines.len]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = row * lines.len, .stride = w };
    inline for (.{ .{ 0x4c4f69, 0xe6e9ef }, .{ 0xcdd6f4, 0x181825 } }, .{ "text_arabic_light", "text_arabic_dark" }) |fg_bg, name| {
        const bg = Color.hex(fg_bg[1]);
        @memset(&px, @as(u32, 0xff) << 24 | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b);
        var list: DrawList = .{};
        defer list.deinit(testing.allocator);
        for (lines, 0..) |line, k| {
            const run = try shape(testing.allocator, &faces, line, 24, null);
            defer testing.allocator.free(run.glyphs);
            // Right to left lines from the right edge, as a paragraph.
            const x: f32 = if (run.rtl) w - 8 - run.width else 8;
            try draw(&list, testing.allocator, &run, x, @floatFromInt(k * row + 32), Color.hex(fg_bg[0]));
        }
        try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
        try golden.expectMatches(b, name);
    }
}

test "Noto Naskh Arabic: lam-alef's alef, a glyph of no advance, is drawn over the lam" {
    const data = systemArabic("NotoNaskhArabic") orelse return error.SkipZigTest;
    defer testing.allocator.free(data);
    const f = try Font.parse(data);
    // The font's rlig gives lam and alef their lam-alef shapes (two
    // glyphs, the alef with no advance) rather than one ligature. Right
    // to left the alef is drawn first, from the lam's pen: its left
    // edge on screen, where the lam's shape leaves room for it.
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{644}\u{627}", 20, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    try testing.expectEqual(0, run.glyphs[1].advance);
    try testing.expectEqual(run.glyphs[0].x, run.glyphs[1].x);
}

test "ZWNJ, ZWJ and other default ignorables draw nothing and take no room" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The Arabic test font maps ZWNJ and ZWJ to glyphs 600 wide and has
    // no space: they're left out. The joins they make or break stay.
    const f = try arabicFont(arena.allocator());
    const run = try shape(testing.allocator, &.{.{ .font = &f, .id = 0 }}, "\u{628}\u{200C}\u{628}\u{200D}", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    try testing.expectEqual(11, run.glyphs[0].glyph);
    try testing.expectEqual(41, run.glyphs[1].glyph);
    // Inter has a space: they become it, with no advance, and stay in
    // the face's stretch (Inter maps neither).
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{ .{ .font = &sans, .id = 0 }, .{ .font = &f, .id = 1 } };
    const text = "a\u{200C}b\u{200B}\u{2060}c\u{FEFF}\u{200E}";
    const latin = try shape(testing.allocator, &faces, text, 20, null);
    defer testing.allocator.free(latin.glyphs);
    const plain = try shape(testing.allocator, &faces, "abc", 20, null);
    defer testing.allocator.free(plain.glyphs);
    try testing.expectEqual(plain.width, latin.width);
    for (latin.glyphs) |g| {
        try testing.expectEqual(0, g.font);
        if (g.glyph == sans.glyphIndex(' ')) try testing.expectEqual(0, g.advance);
    }
    try testing.expectEqual(8, latin.glyphs.len);
}

test "an emoji shows from a face with it in color; VS15 keeps it in text, VS16 asks for color" {
    var t: TestFont = .{};
    defer t.deinit();
    const text_font = try Font.parse(try t.build(true)); // U+1F600 in no color
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    const color_font = try Font.parse(data); // U+1F600 in color
    const faces = [_]Face{ .{ .font = &text_font, .id = 0 }, .{ .font = &color_font, .id = 1 } };
    for ([_]struct { []const u8, u16 }{
        .{ "\u{1F600}", 1 },
        .{ "\u{1F600}\u{FE0F}", 1 },
        .{ "\u{1F600}\u{FE0E}", 0 },
    }) |case| {
        const run = try shape(testing.allocator, &faces, case[0], 10, null);
        defer testing.allocator.free(run.glyphs);
        // The selector is drawn as nothing (neither font has a space).
        try testing.expectEqual(1, run.glyphs.len);
        try testing.expectEqual(case[1], run.glyphs[0].font);
        try testing.expectEqual(3, run.glyphs[0].glyph);
    }
}

/// Test helper: the color test font (test_font.colorFont) with emoji in
/// its cmap: man 1, woman 2, ZWJ 6, a skin tone 7, '1' 4, the keycap
/// mark (U+20E3) 6; its `ccmp` joins man ZWJ woman into glyph 5 (the
/// family, in color), man + skin tone and 1 + keycap into glyph 3, as
/// Noto Color Emoji's does (its sequences have no VS16: it maps none).
fn emojiFont(gpa: std.mem.Allocator, data: []const u8) !Font {
    const test_otl = @import("../font/test_otl.zig");
    // LigatureSubst: coverage {man, '1'} at 10; man's set at 18 with two
    // ligatures (set-relative 6 and 14), '1''s at 38 with one (4).
    var st = test_otl.bytes(gpa);
    try st.u16s(&.{ 1, 10, 2, 18, 38, 1, 2, 1, 4, 2, 6, 14, 5, 3, 6, 2, 3, 2, 7, 1, 4, 3, 2, 6 });
    var f = try Font.parse(data);
    f.tables.gsub = try test_otl.layoutTable(gpa, "DFLT", &.{.{ .tag = "ccmp", .lookups = &.{0} }}, &.{.{ .kind = 4, .subtables = &.{st.buf.items} }});
    f.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ '1', 4 }, .{ 0x200D, 6 }, .{ 0x20E3, 6 }, .{ 0x1F3FD, 7 }, .{ 0x1F468, 1 }, .{ 0x1F469, 2 } }) };
    return f;
}

test "an emoji ZWJ sequence, a skin tone or a keycap is one glyph, from the font's ligatures, and one caret stop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    const emoji = try emojiFont(gpa, data);
    // The text face has a skin tone swatch of its own (glyph 1), as
    // some text fonts do: inside an emoji's cluster it gives way.
    var t: TestFont = .{};
    defer t.deinit();
    var text_font = try Font.parse(try t.build(false));
    text_font.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ '1', 1 }, .{ 'A', 1 }, .{ 0x1F3FD, 1 } }) };
    const faces = [_]Face{ .{ .font = &text_font, .id = 0 }, .{ .font = &emoji, .id = 1 } };
    for ([_]struct { []const u8, u16 }{
        .{ "A\u{1F468}\u{200D}\u{1F469}A", 5 },
        .{ "A\u{1F468}\u{1F3FD}A", 3 },
        // The text face has '1', but VS16 asks for color; the selector,
        // which the color font doesn't map, isn't in the way.
        .{ "A1\u{FE0F}\u{20E3}A", 3 },
    }) |case| {
        const text = case[0];
        const run = try shape(testing.allocator, &faces, text, 10, null);
        defer testing.allocator.free(run.glyphs);
        try testing.expectEqual(3, run.glyphs.len);
        try testing.expectEqual(1, run.glyphs[1].font);
        try testing.expectEqual(case[1], run.glyphs[1].glyph);
        try testing.expectEqual(1, run.glyphs[1].byte);
        // The emoji is one grapheme cluster: no caret inside it.
        const hit = @import("hit.zig");
        const last = text.len - 1;
        for (2..last) |at| try testing.expectEqual(hit.caretX(&run, text, 1), hit.caretX(&run, text, at));
        try testing.expect(hit.caretX(&run, text, last) > hit.caretX(&run, text, 1));
    }
    // A skin tone alone is an emoji (Emoji_Presentation): the color
    // font's; with VS15, the text face's.
    for ([_]struct { []const u8, u16 }{ .{ "\u{1F3FD}", 1 }, .{ "\u{1F3FD}\u{FE0E}", 0 } }) |case| {
        const alone = try shape(testing.allocator, &faces, case[0], 10, null);
        defer testing.allocator.free(alone.glyphs);
        try testing.expectEqual(case[1], alone.glyphs[0].font);
    }
}

test "a face change doesn't restart grapheme clusters: U S C is a flag and a letter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    // Face 0 has U and C, face 1 S and C.
    var a = try Font.parse(data);
    a.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1F1E8, 2 }, .{ 0x1F1FA, 1 } }) };
    var b = try Font.parse(data);
    b.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 0x1F1E8, 2 }, .{ 0x1F1F8, 1 } }) };
    const faces = [_]Face{ .{ .font = &a, .id = 0 }, .{ .font = &b, .id = 1 } };
    const run = try shape(testing.allocator, &faces, "\u{1F1FA}\u{1F1F8}\u{1F1E8}", 10, null);
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(3, run.glyphs.len);
    // C starts a cluster of its own: the first face that has it.
    try testing.expectEqual(0, run.glyphs[2].font);
}

test "a long line of marks a fallback face maps is shaped without going back over it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    // The primary maps only the acute; the fallback both.
    var a = try Font.parse(data);
    a.cmap = .{ .format12 = try cmap12(gpa, &.{.{ 0x301, 1 }}) };
    var b = try Font.parse(data);
    b.cmap = .{ .format12 = try cmap12(gpa, &.{ .{ 'x', 2 }, .{ 0x301, 1 } }) };
    const faces = [_]Face{ .{ .font = &a, .id = 0 }, .{ .font = &b, .id = 1 } };
    const n = 2000;
    const text = try gpa.alloc(u8, 3 * n);
    for (0..n) |i| @memcpy(text[3 * i ..][0..3], "x\u{301}");
    test_cluster_steps = 0;
    const run = try shape(gpa, &faces, text, 10, null);
    try testing.expectEqual(2 * n, run.glyphs.len);
    for (run.glyphs) |g| try testing.expectEqual(1, g.font);
    try testing.expect(test_cluster_steps <= 2 * n);
}

test "a style change inside a cluster is kept: a mark made bold on its own" {
    const mono = try Font.parse(@import("../font/bundled.zig").mono);
    const faces = [_]Face{.{ .font = &mono, .id = 0 }};
    const run = try shapeStyled(testing.allocator, &faces, "x\u{323}", 20, null, &.{.{ .start = 1, .end = 3, .color = Color.hex(0), .style = .{ .bold = true } }});
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    try testing.expect(!run.glyphs[0].synthetic.bold);
    try testing.expect(run.glyphs[1].synthetic.bold);
}

test "a mark made bold on its own still sits on its base" {
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &sans, .id = 0 }};
    const plain = try shape(testing.allocator, &faces, "x\u{301}", 20, null);
    defer testing.allocator.free(plain.glyphs);
    const run = try shapeStyled(testing.allocator, &faces, "x\u{301}", 20, null, &.{.{ .start = 1, .end = 3, .color = Color.hex(0), .style = .{ .bold = true } }});
    defer testing.allocator.free(run.glyphs);
    try testing.expectEqual(2, run.glyphs.len);
    try testing.expect(run.glyphs[1].synthetic.bold);
    try testing.expect(plain.glyphs[1].dx < 0);
    try testing.expectEqual(plain.glyphs[1].x, run.glyphs[1].x);
    try testing.expectEqual(plain.glyphs[1].dx, run.glyphs[1].dx);
    try testing.expectEqual(plain.glyphs[1].dy, run.glyphs[1].dy);
}

test "Noto Color Emoji, where installed: sequences are one glyph each, drawn in color" {
    const gpa = testing.allocator;
    const path = "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf";
    const data = std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(64 << 20)) catch return error.SkipZigTest;
    defer gpa.free(data);
    const GlyphCache = @import("../font/GlyphCache.zig");
    var cache = GlyphCache.init(gpa, 8 << 20);
    defer cache.deinit();
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const noto = try Font.parse(data);
    try testing.expect(!noto.hasOutlines() and noto.hasColor());
    const faces = [_]Face{ .{ .font = &sans, .id = try cache.addFont(sans) }, .{ .font = &noto, .id = try cache.addFont(noto) } };
    // A family (ZWJ; Noto draws it in grays), a skin tone, a flag, a
    // keycap ('1' is Inter's, but VS16 asks for color), a heart with VS16.
    for ([_][]const u8{ "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{1F44D}\u{1F3FD}", "\u{1F1F0}\u{1F1EA}", "1\u{FE0F}\u{20E3}", "\u{2764}\u{FE0F}" }, 0..) |seq, k| {
        const run = try shape(gpa, &faces, seq, 32, null);
        defer gpa.free(run.glyphs);
        try testing.expectEqual(1, run.glyphs.len);
        const g = run.glyphs[0];
        try testing.expectEqual(faces[1].id, g.font);
        try testing.expect(noto.isColorGlyph(g.glyph));
        const p = (try cache.getPainted(g.font, g.glyph, 32, 0, .{}, .{ .r = 0, .g = 0, .b = 0 })).?;
        // Some pixel is neither gray nor clear: color.
        const colored = for (p.mask.color.?) |px| {
            const r: u8 = @truncate(px >> 16);
            const gr: u8 = @truncate(px >> 8);
            const b: u8 = @truncate(px);
            if (px >> 24 > 128 and (r != gr or gr != b)) break true;
        } else false;
        try testing.expect(colored or k == 0);
        // About an em across.
        try testing.expect(p.mask.width >= 28 and p.mask.width <= 44);
    }
}

test "shaping emoji sequences fails cleanly on every allocation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    const emoji = try emojiFont(arena.allocator(), data);
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{ .{ .font = &sans, .id = 0 }, .{ .font = &emoji, .id = 1 } };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, fs: []const Face) !void {
            for ([_][]const u8{ "a\u{1F468}\u{200D}\u{1F469} 1\u{FE0F}\u{20E3}\u{1F468}\u{1F3FD}", "\u{1F468}\u{1F3FD} \u{5D0}" }) |text| {
                const run = try shape(gpa, fs, text, 12, null);
                gpa.free(run.glyphs);
            }
        }
    }.f, .{@as([]const Face, &faces)});
}

// #796: test/vertical's corpus shaped top to bottom by zui and by
// HarfBuzz (expected.txt: glyph@cluster+y advance+x offset+y offset in
// font units, y up), in the same Noto Sans CJK subset, at a size of one
// em a pixel per unit. The data is read from the repo at test time.
test "#796: vertical lines shaped as HarfBuzz shapes them top to bottom: Noto Sans CJK" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "test/vertical", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, "NotoSansCJKjp-Subset.otf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    const expected = try dir.readFileAlloc(io, "expected.txt", gpa, .limited(1 << 20));
    defer gpa.free(expected);
    const f = try Font.parse(data);
    const faces = [_]measure.Face{.{ .font = &f, .id = 0 }};
    var lines = std.mem.splitScalar(u8, expected, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        const text = line[0..tab];
        const r = try shapeVertical(gpa, &faces, text, @floatFromInt(f.units_per_em));
        defer gpa.free(r.glyphs);
        try testing.expect(r.vertical);
        var records = std.mem.splitScalar(u8, line[tab + 1 ..], ' ');
        var i: usize = 0;
        while (records.next()) |rec| : (i += 1) {
            // glyph@cluster, then three signed numbers.
            const at = std.mem.indexOfScalar(u8, rec, '@').?;
            var nums: [4]i32 = undefined;
            var rest = rec[at + 1 ..];
            for (&nums, 0..) |*n, k| {
                var end: usize = 1;
                while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
                n.* = try std.fmt.parseInt(i32, rest[0..end], 10);
                rest = rest[end..];
                _ = k;
            }
            errdefer std.debug.print("line {s}: glyph {d}\n", .{ text, i });
            try testing.expect(i < r.glyphs.len);
            const g = r.glyphs[i];
            try testing.expectEqual(try std.fmt.parseInt(u16, rec[0..at], 10), g.glyph);
            try testing.expectEqual(@as(u32, @intCast(nums[0])), g.byte);
            try testing.expectEqual(@as(f32, @floatFromInt(-nums[1])), g.advance);
            try testing.expectEqual(@as(f32, @floatFromInt(nums[2])), g.dx);
            try testing.expectEqual(@as(f32, @floatFromInt(-nums[3])), g.dy);
            try testing.expect(!g.sideways);
        }
        try testing.expectEqual(i, r.glyphs.len);
        checked += 1;
    }
    try testing.expect(checked >= 70);
}

test "#796: a vertical line turns what isn't upright sideways, shaped as a horizontal run, and keeps its bytes" {
    const gpa = testing.allocator;
    const f = try Font.parse(noto_sans_arabic);
    const faces = [_]measure.Face{.{ .font = &f, .id = 3 }};
    // No vertical metrics in this font: upright glyphs advance the line's
    // height; Latin is sideways, its horizontal advances and kerning.
    const r = try shapeVertical(gpa, &faces, "AV", 20);
    defer gpa.free(r.glyphs);
    const h = try shape(gpa, &faces, "AV", 20, .ltr);
    defer gpa.free(h.glyphs);
    try testing.expect(r.vertical);
    try testing.expectEqual(h.glyphs.len, r.glyphs.len);
    for (r.glyphs, h.glyphs) |v, g| {
        try testing.expect(v.sideways);
        try testing.expectEqual(g.glyph, v.glyph);
        try testing.expectEqual(g.x, v.x);
        try testing.expectEqual(g.advance, v.advance);
        try testing.expectEqual(g.byte, v.byte);
    }
    try testing.expectEqual(h.width, r.width);
    // Upright and sideways stretches one after the other along the line.
    const m = try shapeVertical(gpa, &faces, "A\u{3002}B", 20);
    defer gpa.free(m.glyphs);
    try testing.expectEqual(3, m.glyphs.len);
    try testing.expect(m.glyphs[0].sideways and !m.glyphs[1].sideways and m.glyphs[2].sideways);
    try testing.expectEqual(@as(u32, 4), m.glyphs[2].byte);
    try testing.expectEqual(m.glyphs[0].advance, m.glyphs[1].x);
    const em: f32 = 20.0 / @as(f32, @floatFromInt(f.units_per_em));
    try testing.expectEqual(@as(f32, @floatFromInt(@as(i32, f.ascender) - f.descender)) * em, m.glyphs[1].advance);
    try testing.expectEqual(m.glyphs[1].x + m.glyphs[1].advance, m.glyphs[2].x);
    try testing.expectEqual(m.glyphs[2].x + m.glyphs[2].advance, m.width);
    // No faces: nothing, as `shape`.
    const none = try shapeVertical(gpa, &.{}, "A", 20);
    try testing.expectEqual(0, none.glyphs.len);
}

test "review of #796: a sideways stretch's group holds every glyph it turns, as shaped" {
    const gpa = testing.allocator;
    const f = try Font.parse(noto_sans_arabic);
    const faces = [_]measure.Face{.{ .font = &f, .id = 3 }};
    const r = try shapeVertical(gpa, &faces, "AVA", 20);
    defer gpa.free(r.glyphs);
    var list: DrawList = .{};
    defer list.deinit(gpa);
    try drawVertical(&list, gpa, &r, 50, 10, .hex(0));
    const b = list.commands.items[0].push_group.bounds;
    for (r.glyphs) |g| {
        try testing.expect(10 + g.x + g.dx >= b.y and 10 + g.x + g.dx + g.advance <= b.y + b.h);
    }
}

test "#796: shaping a vertical line runs out of memory cleanly" {
    const f = try Font.parse(noto_sans_arabic);
    const faces = [_]measure.Face{.{ .font = &f, .id = 3 }};
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, fc: []const measure.Face) !void {
            const r = try shapeVertical(gpa, fc, "Ab\u{3002}\u{300C}Cd", 16);
            gpa.free(r.glyphs);
        }
    }.run, .{&faces});
}

test "#1151: tracking widens a run by its glyphs and moves its carets; tnum gives Inter's figures one width" {
    const inter = try Font.parse(@import("../font/bundled.zig").sans);
    const faces = [_]Face{.{ .font = &inter, .id = 0 }};
    const plain = try shape(testing.allocator, &faces, "AVA", 20, null);
    defer testing.allocator.free(plain.glyphs);
    const wide = try shapeWith(testing.allocator, &faces, "AVA", 20, null, &.{}, .{ .tracking = 0.1 });
    defer testing.allocator.free(wide.glyphs);
    try testing.expectApproxEqAbs(plain.width + 3 * 2, wide.width, 1e-3);
    try testing.expectApproxEqAbs(plain.glyphs[2].x + 2 * 2, wide.glyphs[2].x, 1e-3);
    try testing.expectApproxEqAbs(@import("hit.zig").caretX(&plain, "AVA", 2) + 4, @import("hit.zig").caretX(&wide, "AVA", 2), 1e-3);
    // A mark stays over its base: moved with it.
    const acc = try shape(testing.allocator, &faces, "x\u{301}y", 20, null);
    defer testing.allocator.free(acc.glyphs);
    const acc_t = try shapeWith(testing.allocator, &faces, "x\u{301}y", 20, null, &.{}, .{ .tracking = 0.1 });
    defer testing.allocator.free(acc_t.glyphs);
    try testing.expectApproxEqAbs(acc.glyphs[1].x - acc.glyphs[0].x, acc_t.glyphs[1].x - acc_t.glyphs[0].x, 1e-3);
    // A hidden control keeps to the tracked pen: no caret goes back.
    const wj = try shapeWith(testing.allocator, &faces, "A\u{2060}A", 20, null, &.{}, .{ .tracking = 0.1 });
    defer testing.allocator.free(wj.glyphs);
    for (wj.glyphs[1..], 1..) |g, k| try testing.expect(g.x >= wj.glyphs[k - 1].x + wj.glyphs[k - 1].advance - 1e-3);
    // Hostile spacing held to ±1 em.
    const mad = try shapeWith(testing.allocator, &faces, "A", 20, null, &.{}, .{ .tracking = std.math.inf(f32) });
    defer testing.allocator.free(mad.glyphs);
    const one = try shape(testing.allocator, &faces, "A", 20, null);
    defer testing.allocator.free(one.glyphs);
    try testing.expectEqual(one.glyphs[0].advance, mad.glyphs[0].advance);
    // Proportional ones and eights differ; tabular ones don't.
    const ones = try shape(testing.allocator, &faces, "111", 20, null);
    defer testing.allocator.free(ones.glyphs);
    const eights = try shape(testing.allocator, &faces, "888", 20, null);
    defer testing.allocator.free(eights.glyphs);
    try testing.expect(ones.width != eights.width);
    const tnum = [_][4]u8{"tnum".*};
    const t1 = try shapeWith(testing.allocator, &faces, "111", 20, null, &.{}, .{ .features = &tnum });
    defer testing.allocator.free(t1.glyphs);
    const t8 = try shapeWith(testing.allocator, &faces, "888", 20, null, &.{}, .{ .features = &tnum });
    defer testing.allocator.free(t8.glyphs);
    try testing.expectApproxEqAbs(t1.width, t8.width, 1e-3);
}
