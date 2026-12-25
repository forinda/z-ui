// SPDX-License-Identifier: MIT

//! An OpenType / TrueType font file: table directory, global metrics,
//! character-to-glyph mapping (cmap) and horizontal advances (hmtx);
//! vertical advances and origins (vhea, vmtx, VORG; #796).
//!
//! Fonts are untrusted input. Every read is bounds-checked; malformed data
//! is error.InvalidFont at parse time or glyph 0 (.notdef) at lookup time,
//! never an out-of-bounds read. All numbers in the file are big-endian.
//!
//! Outlines (glyf/loca, or CFF/CFF2 in `cff.zig`) come out as path
//! commands in font units, y up: moveTo, lineTo, quadTo, close, on any
//! sink that has those methods. CFF's cubics are split into quadratics.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/otff
//! (table directory), .../head, .../hhea, .../maxp, .../cmap, .../hmtx,
//! .../glyf, .../loca, .../os2, .../vhea, .../vmtx, .../vorg

const std = @import("std");
const Cff = @import("cff.zig").Cff;
const Quadratics = @import("cff.zig").Quadratics;
const color = @import("color.zig");
const variations = @import("variations.zig");
const colr_v1 = @import("colr.zig");

const Font = @This();

/// The whole font file. Borrowed: must outlive the Font.
data: []const u8,
/// Design units per em; glyph coordinates are in these units.
units_per_em: u16,
num_glyphs: u16,
/// Typographic line metrics (hhea), in design units. Descender is negative.
ascender: i16,
descender: i16,
line_gap: i16,
/// loca offsets are u32 (true) or u16 / 2 (false).
long_loca: bool,
/// post.isFixedPitch: the font says it is monospaced.
fixed_pitch: bool,
/// post's underline: where it goes and how thick, in design units;
/// null when the font has no post table or gives no thickness.
underline: ?Underline = null,
/// Height of lowercase letters above the baseline, in design units:
/// OS/2's sxHeight, or null when the font doesn't say (no OS/2 table, a
/// version before 2, or one cut short). `GlyphCache.addFont` then
/// measures 'x'. Light autohinting snaps it to the pixel grid.
x_height: ?f32,
/// The bounding box of all glyphs (head), in design units.
bbox: Box,
/// PostScript outlines (`CFF ` or `CFF2`), when the font has them and
/// they parse.
cff: ?Cff,

num_h_metrics: u16,
hmtx: []const u8,
/// #796: vertical metrics (vhea's long metric count, vmtx) when both are
/// there and vmtx is as long as vhea says; else null.
vmtx: ?VMetrics = null,
/// #796: VORG (CFF fonts' vertical origins), when it reads whole.
vorg: ?[]const u8 = null,
cmap: Cmap,
/// Tables later stages read; null when absent.
tables: Tables,
/// The face's table records (16 bytes each), in `data`: in a
/// collection, this face's.
directory: []const u8 = &.{},
/// The instance drawn, for a variable font (`instance`): normalized
/// coordinates per axis, all zero for the default.
coords: variations.Coords = @splat(0),
/// Whether `coords` are other than the default's: outlines, advances and
/// metrics vary.
varied: bool = false,

/// post.underlinePosition (the underline's top from the baseline,
/// negative below it) and post.underlineThickness, in design units.
pub const Underline = struct { position: i16, thickness: i16 };

/// Where each table the font uses sits in its bytes.
pub const Tables = struct {
    glyf: ?[]const u8 = null,
    loca: ?[]const u8 = null,
    cff: ?[]const u8 = null,
    cff2: ?[]const u8 = null,
    kern: ?[]const u8 = null,
    gpos: ?[]const u8 = null,
    gsub: ?[]const u8 = null,
    gdef: ?[]const u8 = null,
    /// Family and style names; read with `names.zig`.
    name: ?[]const u8 = null,
    /// The whole cmap, for subtables other than the Unicode one.
    cmap: ?[]const u8 = null,
    /// Color glyphs (`color.zig`): layers of outlines and their palette,
    /// and PNG images with their index.
    colr: ?[]const u8 = null,
    cpal: ?[]const u8 = null,
    cbdt: ?[]const u8 = null,
    cblc: ?[]const u8 = null,
    /// Variations (`variations.zig`): axes, their maps, outline deltas,
    /// advance and metric deltas.
    fvar: ?[]const u8 = null,
    avar: ?[]const u8 = null,
    gvar: ?[]const u8 = null,
    hvar: ?[]const u8 = null,
    mvar: ?[]const u8 = null,
};

/// The chosen Unicode cmap subtable, already validated to fit its table.
const Cmap = union(enum) {
    none,
    format4: []const u8,
    format12: []const u8,
};

/// A glyph's horizontal metrics, in font units.
pub const HMetric = struct { advance: u16, lsb: i16 };

/// #796: vmtx and how many of its metrics are long ones.
pub const VMetrics = struct { table: []const u8, long: u16 };

/// A point in font units, y up.
pub const Point = struct { x: f32, y: f32 };

/// Glyph bounding box in font units, as stored in the glyf header.
pub const Box = struct { x_min: i16, y_min: i16, x_max: i16, y_max: i16 };

/// Composite glyphs nest at most this deep...
const max_depth = 8;
/// ...and expand to at most this many components, so a malicious font
/// cannot loop or explode.
const max_components = 1024;

/// Why a font couldn't be parsed or a glyph read.
pub const Error = error{ InvalidFont, Unsupported };

/// Parses the font in `data` (an .otf, .ttf, or the first face of a
/// .ttc collection). Borrows `data`.
pub fn parse(data: []const u8) Error!Font {
    return parseFace(data, 0);
}

/// Most faces a collection may list; real ones hold a few dozen.
pub const max_faces = 1024;

/// How many faces `data` holds: 1 for a single font, the face count for
/// a .ttc collection.
pub fn faceCount(data: []const u8) Error!u32 {
    if (be(u32, data, 0) != tagValue("ttcf")) return 1;
    const n = be(u32, data, 8) orelse return error.InvalidFont;
    if (n == 0 or n > max_faces or 12 + @as(u64, n) * 4 > data.len) return error.InvalidFont;
    return n;
}

/// Parses face `index` of `data` (0 for a single font). In a collection,
/// faces share the file and their table offsets count from its start.
/// Spec: https://learn.microsoft.com/typography/opentype/spec/otff#font-collections
pub fn parseFace(data: []const u8, index: u32) Error!Font {
    const count = try faceCount(data);
    if (index >= count) return error.InvalidFont;
    const start: usize = if (be(u32, data, 0) == tagValue("ttcf")) be(u32, data, 12 + 4 * @as(usize, index)).? else 0;
    switch (be(u32, data, start) orelse return error.InvalidFont) {
        0x00010000, tagValue("true"), tagValue("OTTO") => {},
        else => return error.InvalidFont,
    }
    const num_tables = be(u16, data, start + 4) orelse return error.InvalidFont;
    if (@as(u64, start) + 12 + @as(u64, num_tables) * 16 > data.len) return error.InvalidFont;

    // Every record must point inside the file, whether we use it or not.
    for (0..num_tables) |i| {
        const off = be(u32, data, start + 12 + i * 16 + 8).?;
        const len = be(u32, data, start + 12 + i * 16 + 12).?;
        if (@as(u64, off) + len > data.len) return error.InvalidFont;
    }
    const dir = data[start + 12 ..][0 .. @as(usize, num_tables) * 16];

    const head = findTable(data, dir, "head") orelse return error.InvalidFont;
    const hhea = findTable(data, dir, "hhea") orelse return error.InvalidFont;
    const maxp = findTable(data, dir, "maxp") orelse return error.InvalidFont;
    const hmtx = findTable(data, dir, "hmtx") orelse return error.InvalidFont;

    const units_per_em = be(u16, head, 18) orelse return error.InvalidFont;
    if (units_per_em < 16 or units_per_em > 16384) return error.InvalidFont;
    const loca_format = be(i16, head, 50) orelse return error.InvalidFont;
    const num_glyphs = be(u16, maxp, 4) orelse return error.InvalidFont;
    const num_h_metrics = be(u16, hhea, 34) orelse return error.InvalidFont;
    if (num_h_metrics > num_glyphs or (num_glyphs > 0 and num_h_metrics == 0)) return error.InvalidFont;
    const hmtx_len = 4 * @as(usize, num_h_metrics) + 2 * @as(usize, num_glyphs - num_h_metrics);
    if (hmtx.len < hmtx_len) return error.InvalidFont;

    return .{
        .data = data,
        .directory = dir,
        .units_per_em = units_per_em,
        .num_glyphs = num_glyphs,
        .ascender = be(i16, hhea, 4) orelse return error.InvalidFont,
        .descender = be(i16, hhea, 6) orelse return error.InvalidFont,
        .line_gap = be(i16, hhea, 8) orelse return error.InvalidFont,
        .long_loca = loca_format == 1,
        .bbox = .{
            .x_min = be(i16, head, 36) orelse return error.InvalidFont,
            .y_min = be(i16, head, 38) orelse return error.InvalidFont,
            .x_max = be(i16, head, 40) orelse return error.InvalidFont,
            .y_max = be(i16, head, 42) orelse return error.InvalidFont,
        },
        // A malformed CFF table leaves the font without outlines (it is
        // then skipped like any font we can't draw), not unreadable. Its
        // CharStrings must have one per glyph, as the spec requires.
        .cff = if (findTable(data, dir, "CFF2") orelse findTable(data, dir, "CFF ")) |t| cff: {
            const c = Cff.parse(t) catch break :cff null;
            break :cff if (c.charstrings.count == num_glyphs) c else null;
        } else null,
        .x_height = if (findTable(data, dir, "OS/2")) |os2| xHeight(os2) else null,
        .fixed_pitch = if (findTable(data, dir, "post")) |post| (be(u32, post, 12) orelse 0) != 0 else false,
        .underline = if (findTable(data, dir, "post")) |post| underlineOf(post) else null,
        .num_h_metrics = num_h_metrics,
        .hmtx = hmtx,
        .vmtx = vMetricsOf(findTable(data, dir, "vhea"), findTable(data, dir, "vmtx"), num_glyphs),
        .vorg = if (findTable(data, dir, "VORG")) |v| vorgOf(v) else null,
        .cmap = if (findTable(data, dir, "cmap")) |c| pickCmap(c) else .none,
        .tables = .{
            .glyf = findTable(data, dir, "glyf"),
            .loca = findTable(data, dir, "loca"),
            .cff = findTable(data, dir, "CFF "),
            .cff2 = findTable(data, dir, "CFF2"),
            .cmap = findTable(data, dir, "cmap"),
            .kern = findTable(data, dir, "kern"),
            .gpos = findTable(data, dir, "GPOS"),
            .gsub = findTable(data, dir, "GSUB"),
            .gdef = findTable(data, dir, "GDEF"),
            .name = findTable(data, dir, "name"),
            .colr = findTable(data, dir, "COLR"),
            .cpal = findTable(data, dir, "CPAL"),
            .cbdt = findTable(data, dir, "CBDT"),
            .cblc = findTable(data, dir, "CBLC"),
            .fvar = findTable(data, dir, "fvar"),
            .avar = findTable(data, dir, "avar"),
            .gvar = findTable(data, dir, "gvar"),
            .hvar = findTable(data, dir, "HVAR"),
            .mvar = findTable(data, dir, "MVAR"),
        },
    };
}

/// A variable font's axis (`fvar`).
pub const Axis = variations.Axis;
/// A value for one of its axes, in user units (wght 700).
pub const Setting = variations.Setting;

/// How many axes the font varies along (0: not a variable font).
pub fn axisCount(f: *const Font) u16 {
    return if (f.tables.fvar) |t| variations.axisCount(t) else 0;
}

/// Axis `i`: its tag, range and default; null past the last or for an
/// axis that isn't one.
pub fn axis(f: *const Font, i: u16) ?Axis {
    return variations.axis(f.tables.fvar orelse return null, i);
}

/// The font drawn at `settings` (axes not named at their default;
/// values clamped to their axis, unknown tags ignored): outlines (glyf
/// through gvar, CFF2 through blend), advances (HVAR) and line metrics
/// (MVAR) follow. A Font of its own, sharing the data: register it in
/// the glyph cache as another font, so its glyphs are cached apart. Of
/// a font that isn't variable, the font as it is.
pub fn instance(f: *const Font, settings: []const Setting) Font {
    var v = f.*;
    const fvar = f.tables.fvar orelse return v;
    v.coords = variations.normalize(fvar, f.tables.avar, settings);
    v.varied = !std.mem.allEqual(i16, &v.coords, 0);
    // MVAR's deltas move the metrics from the default's: the old
    // instance's taken off first.
    if (f.tables.mvar) |m| {
        const metric = struct {
            fn moved(value: i16, t: []const u8, old: *const variations.Coords, new: *const variations.Coords, tag: *const [4]u8) i16 {
                const d = variations.metricDelta(t, new, tag) - variations.metricDelta(t, old, tag);
                return @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(value)) + d), -32768, 32767));
            }
        }.moved;
        v.ascender = metric(f.ascender, m, &f.coords, &v.coords, "hasc");
        v.descender = metric(f.descender, m, &f.coords, &v.coords, "hdsc");
        v.line_gap = metric(f.line_gap, m, &f.coords, &v.coords, "hlgp");
        if (f.underline) |u| v.underline = .{
            .position = metric(u.position, m, &f.coords, &v.coords, "undo"),
            .thickness = metric(u.thickness, m, &f.coords, &v.coords, "unds"),
        };
        if (f.x_height) |x| {
            const d = variations.metricDelta(m, &v.coords, "xhgt") - variations.metricDelta(m, &f.coords, "xhgt");
            v.x_height = x + d;
        }
    }
    return v;
}

/// Whether we can draw this font's glyphs: TrueType (glyf) or CFF outlines.
pub fn hasOutlines(f: *const Font) bool {
    return f.hasGlyf() or f.cff != null;
}

/// Whether the font has color glyphs we can draw: COLR layers (of its
/// outlines: none without them) or CBDT images. A font of only images
/// (Noto Color Emoji) has no outlines but is drawable.
pub fn hasColor(f: *const Font) bool {
    return (f.tables.colr != null and f.hasOutlines()) or (f.tables.cbdt != null and f.tables.cblc != null);
}

/// Whether `glyph` draws in color (`colorLayers` or `colorBitmap` has
/// it): emoji presentation picks a face by this.
pub fn isColorGlyph(f: *const Font, glyph: u16) bool {
    return f.colorPaint(glyph) or f.colorLayers(glyph) != null or f.colorBitmap(glyph, 0) != null;
}

/// Whether `glyph` is a COLRv1 paint graph (`colr.zig`) the font has
/// outlines to draw.
pub fn colorPaint(f: *const Font, glyph: u16) bool {
    if (!f.hasOutlines()) return false;
    return colr_v1.rootOf(f.tables.colr orelse return false, glyph) != null;
}

/// `glyph`'s COLR layers, or null when it has none (`color.layers`), is
/// a COLRv1 glyph (which comes first, as the spec asks), or the font
/// has no outlines to draw them with.
pub fn colorLayers(f: *const Font, glyph: u16) ?color.Layers {
    if (!f.hasOutlines() or f.colorPaint(glyph)) return null;
    return color.layers(f.tables.colr orelse return null, glyph);
}

/// `glyph`'s CBDT image in the strike nearest `ppem` pixels, or null
/// (`color.bitmap`).
pub fn colorBitmap(f: *const Font, glyph: u16, ppem: f32) ?color.Bitmap {
    return color.bitmap(f.tables.cblc orelse return null, f.tables.cbdt orelse return null, glyph, ppem);
}

/// TrueType outlines: glyf and loca both. They win over CFF when a font
/// has both; without the pair, CFF is used.
fn hasGlyf(f: *const Font) bool {
    return f.tables.glyf != null and f.tables.loca != null;
}

/// Glyph for a Unicode code point; 0 (.notdef) when the font has none.
pub fn glyphIndex(f: *const Font, cp: u21) u16 {
    const g: u32 = switch (f.cmap) {
        .none => 0,
        .format4 => |t| format4Lookup(t, cp),
        .format12 => |t| format12Lookup(t, cp),
    };
    return if (g < f.num_glyphs) @intCast(g) else 0;
}

/// Glyph for a byte code through the font's symbol cmap subtable (3,0),
/// as 0xF000, 0xF100 or 0xF200 + code or the code itself, else its
/// Macintosh one (1,0); 0 when neither has it. PDF's symbolic TrueType
/// fonts are read this way.
pub fn symbolGlyph(f: *const Font, code: u8) u16 {
    const cmap = f.tables.cmap orelse return 0;
    for ([_][2]u16{ .{ 3, 0 }, .{ 1, 0 } }) |want| {
        const sub = subtable(cmap, want) orelse continue;
        const codes: []const u21 = if (want[0] == 3) &.{ 0xf000 + @as(u21, code), 0xf100 + @as(u21, code), 0xf200 + @as(u21, code), code } else &.{code};
        for (codes) |cp| {
            const g: u32 = switch (be(u16, sub, 0) orelse continue) {
                0 => if (be(u16, sub, 2)) |len| if (len >= 262 and len <= sub.len and cp < 256) sub[6 + cp] else 0 else 0,
                4 => if (validFormat4(sub)) |t| format4Lookup(t, cp) else 0,
                6 => format6: {
                    // Within its own length, which must hold its glyphs.
                    const len = be(u16, sub, 2) orelse break :format6 0;
                    if (len > sub.len) break :format6 0;
                    const own = sub[0..len];
                    const first = be(u16, own, 6) orelse break :format6 0;
                    const count = be(u16, own, 8) orelse break :format6 0;
                    if (10 + 2 * @as(usize, count) > len or cp < first or cp - first >= count) break :format6 0;
                    break :format6 be(u16, own, 10 + 2 * @as(usize, cp - first)) orelse 0;
                },
                else => 0,
            };
            if (g != 0 and g < f.num_glyphs) return @intCast(g);
        }
    }
    return 0;
}

/// The cmap subtable for (platform, encoding), if its record fits.
fn subtable(cmap: []const u8, id: [2]u16) ?[]const u8 {
    const n = be(u16, cmap, 2) orelse return null;
    for (0..n) |i| {
        const rec = 4 + i * 8;
        if (be(u16, cmap, rec) != id[0] or be(u16, cmap, rec + 2) != id[1]) continue;
        const off = be(u32, cmap, rec + 4) orelse return null;
        return if (off < cmap.len) cmap[off..] else null;
    }
    return null;
}

/// A format 4 subtable cut to its length, if its arrays fit.
fn validFormat4(sub: []const u8) ?[]const u8 {
    const len = be(u16, sub, 2) orelse return null;
    const seg_x2 = be(u16, sub, 6) orelse return null;
    if (len > sub.len or seg_x2 % 2 != 0 or 16 + 4 * @as(usize, seg_x2) > len) return null;
    return sub[0..len];
}

/// Advance width and left side bearing of a glyph, in design units.
/// Glyphs past the last long metric share its advance (monospace fonts
/// store a single one).
/// An instance's advance moves by HVAR's delta (`instance`).
pub fn hMetric(f: *const Font, glyph: u16) HMetric {
    if (glyph >= f.num_glyphs) return .{ .advance = 0, .lsb = 0 };
    const nh = f.num_h_metrics;
    var m: HMetric = if (glyph < nh) .{ .advance = be(u16, f.hmtx, 4 * @as(usize, glyph)).?, .lsb = be(i16, f.hmtx, 4 * @as(usize, glyph) + 2).? } else .{
        .advance = be(u16, f.hmtx, 4 * @as(usize, nh - 1)).?,
        .lsb = be(i16, f.hmtx, 4 * @as(usize, nh) + 2 * @as(usize, glyph - nh)).?,
    };
    if (f.varied) if (f.tables.hvar) |h| {
        const a = @round(@as(f32, @floatFromInt(m.advance)) + variations.advanceDelta(h, &f.coords, glyph));
        m.advance = @intFromFloat(std.math.clamp(a, 0, 65535));
    };
    return m;
}

/// #796: vmtx when vhea names a count of long metrics it holds, with a
/// top side bearing for every other glyph.
fn vMetricsOf(vhea: ?[]const u8, vmtx: ?[]const u8, num_glyphs: u16) ?VMetrics {
    const long = be(u16, vhea orelse return null, 34) orelse return null;
    const table = vmtx orelse return null;
    if (long == 0 or long > num_glyphs) return null;
    if (table.len < 4 * @as(usize, long) + 2 * @as(usize, num_glyphs - long)) return null;
    return .{ .table = table, .long = long };
}

/// #796: VORG whose records are all there.
fn vorgOf(v: []const u8) ?[]const u8 {
    if ((be(u16, v, 0) orelse return null) != 1) return null;
    const n = be(u16, v, 6) orelse return null;
    if (v.len < 8 + 4 * @as(usize, n)) return null;
    return v;
}

/// #796: how far the pen moves down a vertical line for a glyph, in
/// design units: vmtx's advance, else the line's height (ascender less
/// descender), as the issue's fallback and CSS's.
pub fn vAdvance(f: *const Font, glyph: u16) u16 {
    const m = f.vmtx orelse return f.lineHeight();
    if (glyph >= f.num_glyphs) return 0;
    return be(u16, m.table, 4 * @as(usize, @min(glyph, m.long - 1))).?;
}

/// The ascender less the descender, at least 0, at most 65535.
fn lineHeight(f: *const Font) u16 {
    return @intCast(std.math.clamp(@as(i32, f.ascender) - f.descender, 0, 65535));
}

/// #796: a glyph's vertical origin: how far above its baseline the top
/// of its vertical line box is, in design units (HarfBuzz's
/// `get_glyph_v_origin` y): VORG's, else vmtx's top side bearing above
/// the glyph's top (from its outline: a CFF glyph's, an instance's as
/// varied; review of #796), else the ascender. `gpa` holds one glyph's
/// points while its outline is read.
pub fn vOriginY(f: *const Font, gpa: std.mem.Allocator, glyph: u16) error{OutOfMemory}!i16 {
    if (f.vorg) |v| {
        const n = be(u16, v, 6).?;
        var lo: usize = 0;
        var hi: usize = n;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const g = be(u16, v, 8 + 4 * mid).?;
            if (g == glyph) return be(i16, v, 10 + 4 * mid).?;
            if (g < glyph) lo = mid + 1 else hi = mid;
        }
        return be(i16, v, 4).?;
    }
    if (f.vmtx) |m| if (glyph < f.num_glyphs) if (try f.glyphTop(gpa, glyph)) |top| {
        const at = if (glyph < m.long) 4 * @as(usize, glyph) + 2 else 4 * @as(usize, m.long) + 2 * @as(usize, glyph - m.long);
        const tsb = be(i16, m.table, at).?;
        return @intCast(std.math.clamp(@as(i32, tsb) + top, -32768, 32767));
    };
    return f.ascender;
}

/// The top of a glyph's ink, in design units: a default instance's glyf
/// header, else its outline's highest point (on or off the curve, as
/// HarfBuzz's extents); null for an empty or unreadable glyph.
fn glyphTop(f: *const Font, gpa: std.mem.Allocator, glyph: u16) error{OutOfMemory}!?i16 {
    if (!f.varied and f.hasGlyf()) return if (f.glyphData(glyph)) |d| be(i16, d, 8) else null;
    const Top = struct {
        y: ?f32 = null,
        fn see(t: *@This(), p: Point) void {
            t.y = @max(t.y orelse p.y, p.y);
        }
        pub fn moveTo(t: *@This(), p: Point) void {
            t.see(p);
        }
        pub fn lineTo(t: *@This(), p: Point) void {
            t.see(p);
        }
        pub fn quadTo(t: *@This(), c: Point, p: Point) void {
            t.see(c);
            t.see(p);
        }
        pub fn close(_: *@This()) void {}
    };
    var top: Top = .{};
    f.outline(gpa, glyph, &top) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const y = top.y orelse return null;
    return @intFromFloat(std.math.clamp(@ceil(y), -32768, 32767));
}

/// The glyph's bounding box, or null for empty glyphs (space). CFF
/// glyphs store none: the font's box stands in for every glyph.
/// ponytail: computing a CFF glyph's box means running its charstring;
/// the font's box only makes damage areas larger than they need be.
/// A color glyph's box is its layers' together, or its largest image's
/// (`color.Metrics`, scaled to font units, rounded outward).
pub fn glyphBox(f: *const Font, glyph: u16) ?Box {
    // A COLRv1 glyph: its clip box, else the font's (ponytail: the paint
    // graph's own bounds mean drawing it).
    if (f.colorPaint(glyph)) return colr_v1.clipBox(f.tables.colr.?, glyph) orelse f.bbox;
    if (f.colorLayers(glyph)) |l| {
        var box: ?Box = null;
        for (0..l.len()) |i| {
            const b = f.outlineBox(l.at(i).glyph) orelse continue;
            box = if (box) |a| .{ .x_min = @min(a.x_min, b.x_min), .y_min = @min(a.y_min, b.y_min), .x_max = @max(a.x_max, b.x_max), .y_max = @max(a.y_max, b.y_max) } else b;
        }
        return box;
    }
    if (f.colorBitmap(glyph, std.math.inf(f32))) |b| {
        const upem: f32 = @floatFromInt(f.units_per_em);
        const k = upem / @as(f32, @floatFromInt(@max(1, b.ppem)));
        const kx = upem / @as(f32, @floatFromInt(@max(1, b.ppem_x)));
        const m = b.metrics;
        const x0: f32 = @floatFromInt(m.bearing_x);
        const y1: f32 = @floatFromInt(m.bearing_y);
        const units = struct {
            fn round(v: f32) i16 {
                return @intFromFloat(std.math.clamp(v, -32768, 32767));
            }
        }.round;
        return .{
            .x_min = units(@floor(x0 * kx)),
            .y_min = units(@floor((y1 - @as(f32, @floatFromInt(m.height))) * k)),
            .x_max = units(@ceil((x0 + @as(f32, @floatFromInt(m.width))) * kx)),
            .y_max = units(@ceil(y1 * k)),
        };
    }
    return f.outlineBox(glyph);
}

/// The glyph's outline's box (`glyphBox` without color).
/// An instance's glyph: the font's box grown a quarter em each way,
/// which `outline` keeps its points inside.
/// ponytail: an exact box means the glyph's deltas each time it's asked
/// (damage areas, every frame); outlines move less than a quarter em
/// past the font's box in real fonts, and one that moves further is cut.
fn outlineBox(f: *const Font, glyph: u16) ?Box {
    const cff = !f.hasGlyf() and f.cff != null;
    if (cff and glyph >= f.num_glyphs) return null;
    const d = if (cff) "" else f.glyphData(glyph) orelse return null;
    if (f.varied) {
        const q: i32 = f.units_per_em / 4;
        const grow = struct {
            fn by(v: i16, k: i32) i16 {
                return @intCast(std.math.clamp(@as(i32, v) + k, -32768, 32767));
            }
        }.by;
        return .{ .x_min = grow(f.bbox.x_min, -q), .y_min = grow(f.bbox.y_min, -q), .x_max = grow(f.bbox.x_max, q), .y_max = grow(f.bbox.y_max, q) };
    }
    if (cff) return f.bbox;
    return .{
        .x_min = be(i16, d, 2) orelse return null,
        .y_min = be(i16, d, 4) orelse return null,
        .x_max = be(i16, d, 6) orelse return null,
        .y_max = be(i16, d, 8) orelse return null,
    };
}

/// Emits the glyph's outline to `sink`: closed contours of `moveTo(p)`,
/// `lineTo(p)`, `quadTo(control, p)`, `close()` in font units, y up.
/// `close` means "line back to the contour's start". Empty glyphs emit
/// nothing. `gpa` holds one glyph's points while decoding.
pub fn outline(f: *const Font, gpa: std.mem.Allocator, glyph: u16, sink: anytype) (Error || error{OutOfMemory})!void {
    // An instance's points kept inside the box `glyphBox` gives for it,
    // so damage areas hold whatever its deltas say.
    if (f.varied) {
        var kept: Clamped(@TypeOf(sink)) = .{ .sink = sink, .box = f.outlineBox(glyph) orelse return };
        return f.outlineIn(gpa, glyph, &kept);
    }
    return f.outlineIn(gpa, glyph, sink);
}

fn outlineIn(f: *const Font, gpa: std.mem.Allocator, glyph: u16, sink: anytype) (Error || error{OutOfMemory})!void {
    if (!f.hasGlyf()) if (f.cff) |*c| {
        var pen: Quadratics(@TypeOf(sink)) = .{ .sink = sink };
        return c.outlineAt(glyph, &f.coords, &pen);
    };
    var budget: Budget = .{};
    try f.outlineAt(gpa, glyph, sink, .{}, 0, &budget);
}

/// A sink whose points are clamped into `box` (a quadratic's control
/// point too: the curve stays in its hull, so in the box).
fn Clamped(comptime S: type) type {
    return struct {
        sink: S,
        box: Box,

        // A font's box upside down (untrusted `head`): the edges in
        // either order, never std.math.clamp's assertion.
        fn at(c: *const @This(), p: Point) Point {
            const b = c.box;
            return .{ .x = within(p.x, b.x_min, b.x_max), .y = within(p.y, b.y_min, b.y_max) };
        }
        fn within(v: f32, a: i16, b: i16) f32 {
            const lo: f32 = @floatFromInt(@min(a, b));
            const hi: f32 = @floatFromInt(@max(a, b));
            return @min(@max(v, lo), hi);
        }
        pub fn moveTo(c: *@This(), p: Point) void {
            c.sink.moveTo(c.at(p));
        }
        pub fn lineTo(c: *@This(), p: Point) void {
            c.sink.lineTo(c.at(p));
        }
        pub fn quadTo(c: *@This(), ctrl: Point, p: Point) void {
            c.sink.quadTo(c.at(ctrl), c.at(p));
        }
        pub fn close(c: *@This()) void {
            c.sink.close();
        }
        pub fn full(c: *const @This()) bool {
            return sinkFull(c.sink);
        }
    };
}

/// One outline's work, shared by a composite's components: how many
/// more it may name, and gvar's point deltas left (`variations.max_work`
/// for the whole glyph, not for each component).
const Budget = struct {
    components: u32 = max_components,
    work: usize = variations.max_work,
};

/// Affine map applied to a component: x' = xx*x + yx*y + dx,
/// y' = xy*x + yy*y + dy.
const Transform = struct {
    xx: f32 = 1,
    xy: f32 = 0,
    yx: f32 = 0,
    yy: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,

    fn apply(t: Transform, x: f32, y: f32) Point {
        return .{ .x = t.xx * x + t.yx * y + t.dx, .y = t.xy * x + t.yy * y + t.dy };
    }

    /// `outer` after `t`.
    fn then(t: Transform, outer: Transform) Transform {
        const o = outer.apply(t.dx, t.dy);
        return .{
            .xx = outer.xx * t.xx + outer.yx * t.xy,
            .xy = outer.xy * t.xx + outer.yy * t.xy,
            .yx = outer.xx * t.yx + outer.yx * t.yy,
            .yy = outer.xy * t.yx + outer.yy * t.yy,
            .dx = o.x,
            .dy = o.y,
        };
    }
};

fn outlineAt(f: *const Font, gpa: std.mem.Allocator, glyph: u16, sink: anytype, tr: Transform, depth: u32, budget: *Budget) (Error || error{OutOfMemory})!void {
    const d = f.glyphData(glyph) orelse return;
    const contours = be(i16, d, 0) orelse return error.InvalidFont;
    if (contours >= 0) return f.simpleOutline(gpa, glyph, d, @intCast(contours), sink, tr, &budget.work);

    // Composite: a list of other glyphs, each with an offset and maybe a
    // scale or 2x2 matrix.
    if (depth >= max_depth) return error.InvalidFont;
    // An instance moves each component's offset (gvar: a point per
    // component, then the four phantom points).
    var moved: [][2]f32 = &.{};
    defer gpa.free(moved);
    if (f.varied) if (f.tables.gvar) |gv| {
        var n: usize = 0;
        var at: usize = 10;
        while (true) : (n += 1) {
            const flags = be(u16, d, at) orelse return error.InvalidFont;
            if (n >= max_components) return error.InvalidFont;
            at += 4 + @as(usize, if (flags & 0x0001 != 0) 4 else 2) + @as(usize, if (flags & 0x0008 != 0) 2 else if (flags & 0x0040 != 0) 4 else if (flags & 0x0080 != 0) 8 else 0);
            if (flags & 0x0020 == 0) break;
        }
        moved = try gpa.alloc([2]f32, n + 1 + 4);
        @memset(moved, .{ 0, 0 });
        const orig = try gpa.alloc([2]f32, moved.len);
        defer gpa.free(orig);
        @memset(orig, .{ 0, 0 });
        try variations.glyphDeltasWithin(gpa, gv, &f.coords, glyph, orig, null, moved, &budget.work);
    };
    var k: usize = 0;
    var off: usize = 10;
    while (true) : (k += 1) {
        const flags = be(u16, d, off) orelse return error.InvalidFont;
        const child = be(u16, d, off + 2) orelse return error.InvalidFont;
        off += 4;
        var c: Transform = .{};
        const words = flags & 0x0001 != 0;
        const xy_values = flags & 0x0002 != 0;
        const a1: f32 = if (words) @floatFromInt(be(i16, d, off) orelse return error.InvalidFont) else @floatFromInt(be(i8, d, off) orelse return error.InvalidFont);
        const a2: f32 = if (words) @floatFromInt(be(i16, d, off + 2) orelse return error.InvalidFont) else @floatFromInt(be(i8, d, off + 1) orelse return error.InvalidFont);
        off += if (words) 4 else 2;
        // ponytail: point-matching placement (args are point indices, not
        // offsets) is rare; such components are placed at the origin.
        if (xy_values) {
            c.dx = a1;
            c.dy = a2;
            if (k < moved.len) {
                c.dx += moved[k][0];
                c.dy += moved[k][1];
            }
        }
        if (flags & 0x0008 != 0) { // one scale
            c.xx = try f2dot14(d, off);
            c.yy = c.xx;
            off += 2;
        } else if (flags & 0x0040 != 0) { // x and y scale
            c.xx = try f2dot14(d, off);
            c.yy = try f2dot14(d, off + 2);
            off += 4;
        } else if (flags & 0x0080 != 0) { // 2x2
            c.xx = try f2dot14(d, off);
            c.xy = try f2dot14(d, off + 2);
            c.yx = try f2dot14(d, off + 4);
            c.yy = try f2dot14(d, off + 6);
            off += 8;
        }
        if (budget.components == 0 or sinkFull(sink)) return error.InvalidFont;
        budget.components -= 1;
        try f.outlineAt(gpa, child, sink, c.then(tr), depth + 1, budget);
        if (flags & 0x0020 == 0) break; // no more components
    }
}

/// Whether `sink` says it can take no more (a sink with a budget has
/// `full`): a composite stops there instead of decoding the rest.
fn sinkFull(sink: anytype) bool {
    const T = @typeInfo(@TypeOf(sink)).pointer.child;
    return if (@hasDecl(T, "full")) sink.full() else false;
}

const GlyphPoint = struct { x: f32, y: f32, on: bool };

fn simpleOutline(f: *const Font, gpa: std.mem.Allocator, glyph: u16, d: []const u8, contours: usize, sink: anytype, tr: Transform, work: *usize) (Error || error{OutOfMemory})!void {
    if (contours == 0) return;
    const ends_at = 10;
    const n_points = @as(usize, be(u16, d, ends_at + 2 * (contours - 1)) orelse return error.InvalidFont) + 1;
    const ins_len = be(u16, d, ends_at + 2 * contours) orelse return error.InvalidFont;
    const flags_at = ends_at + 2 * contours + 2 + @as(usize, ins_len);

    // Pass 1: walk the flags to find where the x and y arrays start.
    var x_len: usize = 0;
    var off = flags_at;
    var i: usize = 0;
    while (i < n_points) {
        const flag = be(u8, d, off) orelse return error.InvalidFont;
        off += 1;
        var repeat: usize = 1;
        if (flag & 0x08 != 0) {
            repeat += be(u8, d, off) orelse return error.InvalidFont;
            off += 1;
        }
        const x_size: usize = if (flag & 0x02 != 0) 1 else if (flag & 0x10 != 0) 0 else 2;
        x_len += x_size * repeat;
        i += repeat;
    }
    if (i != n_points) return error.InvalidFont; // a repeat ran past the last point

    // Pass 2: decode points. Coordinates are deltas from the previous one.
    const pts = try gpa.alloc(GlyphPoint, n_points);
    defer gpa.free(pts);
    var f_off = flags_at;
    var x_off = off;
    var y_off = off + x_len;
    var x: i32 = 0;
    var y: i32 = 0;
    i = 0;
    while (i < n_points) {
        const flag = be(u8, d, f_off).?;
        f_off += 1;
        var repeat: usize = 1;
        if (flag & 0x08 != 0) {
            repeat += be(u8, d, f_off).?;
            f_off += 1;
        }
        for (0..repeat) |_| {
            x += try coordDelta(d, &x_off, flag, 0x02, 0x10);
            y += try coordDelta(d, &y_off, flag, 0x04, 0x20);
            pts[i] = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .on = flag & 0x01 != 0 };
            i += 1;
        }
    }

    // An instance: the points moved by gvar's deltas.
    if (f.varied) if (f.tables.gvar) |gv| {
        const ends = try gpa.alloc(u16, contours);
        defer gpa.free(ends);
        for (ends, 0..) |*e, c| e.* = be(u16, d, ends_at + 2 * c).?;
        const orig = try gpa.alloc([2]f32, n_points + 4);
        defer gpa.free(orig);
        const moved = try gpa.alloc([2]f32, n_points + 4);
        defer gpa.free(moved);
        for (orig[0..n_points], pts) |*o, p| o.* = .{ p.x, p.y };
        @memset(orig[n_points..], .{ 0, 0 });
        @memset(moved, .{ 0, 0 });
        variations.glyphDeltasWithin(gpa, gv, &f.coords, glyph, orig, ends, moved, work) catch |err| switch (err) {
            error.InvalidFont => return error.InvalidFont,
            error.OutOfMemory => return error.OutOfMemory,
        };
        for (pts, moved[0..n_points]) |*p, m| {
            p.x += m[0];
            p.y += m[1];
        }
    };

    var start: usize = 0;
    for (0..contours) |c| {
        const end = @as(usize, be(u16, d, ends_at + 2 * c).?);
        if (end < start or end >= n_points) return error.InvalidFont; // ends must increase
        emitContour(pts[start .. end + 1], sink, tr);
        start = end + 1;
    }
}

/// One coordinate delta: a byte with the sign in the flag, a repeat of
/// the previous value, or a signed word.
fn coordDelta(d: []const u8, off: *usize, flag: u8, short_bit: u8, same_bit: u8) Error!i32 {
    if (flag & short_bit != 0) {
        const v: i32 = be(u8, d, off.*) orelse return error.InvalidFont;
        off.* += 1;
        return if (flag & same_bit != 0) v else -v;
    }
    if (flag & same_bit != 0) return 0;
    const v = be(i16, d, off.*) orelse return error.InvalidFont;
    off.* += 2;
    return v;
}

/// TrueType contours are on-curve points joined by lines, with off-curve
/// control points making quadratic curves. Two off-curve points in a row
/// imply an on-curve point halfway between them.
fn emitContour(pts: []const GlyphPoint, sink: anytype, tr: Transform) void {
    // Start at the first on-curve point; if there is none, at the
    // midpoint between the last and first points.
    const first_on = for (pts, 0..) |p, k| {
        if (p.on) break k;
    } else null;
    const start: GlyphPoint = if (first_on) |k| pts[k] else midpoint(pts[pts.len - 1], pts[0]);
    const skip: usize = if (first_on) |k| k + 1 else 0;
    sink.moveTo(tr.apply(start.x, start.y));

    var ctrl: ?GlyphPoint = null;
    const count = if (first_on != null) pts.len - 1 else pts.len;
    for (0..count) |j| {
        const q = pts[(skip + j) % pts.len];
        if (q.on) {
            if (ctrl) |c| sink.quadTo(tr.apply(c.x, c.y), tr.apply(q.x, q.y)) else sink.lineTo(tr.apply(q.x, q.y));
            ctrl = null;
        } else {
            if (ctrl) |c| {
                const m = midpoint(c, q);
                sink.quadTo(tr.apply(c.x, c.y), tr.apply(m.x, m.y));
            }
            ctrl = q;
        }
    }
    if (ctrl) |c| sink.quadTo(tr.apply(c.x, c.y), tr.apply(start.x, start.y));
    sink.close();
}

fn midpoint(a: GlyphPoint, b: GlyphPoint) GlyphPoint {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2, .on = true };
}

fn f2dot14(d: []const u8, off: usize) Error!f32 {
    const v = be(i16, d, off) orelse return error.InvalidFont;
    return @as(f32, @floatFromInt(v)) / 16384.0;
}

/// The glyf bytes of a glyph, or null if it is empty or out of range.
fn glyphData(f: *const Font, glyph: u16) ?[]const u8 {
    if (glyph >= f.num_glyphs) return null;
    const loca = f.tables.loca orelse return null;
    const glyf = f.tables.glyf orelse return null;
    const start: usize, const end: usize = if (f.long_loca)
        .{ be(u32, loca, 4 * @as(usize, glyph)) orelse return null, be(u32, loca, 4 * @as(usize, glyph) + 4) orelse return null }
    else
        .{ 2 * @as(usize, be(u16, loca, 2 * @as(usize, glyph)) orelse return null), 2 * @as(usize, be(u16, loca, 2 * @as(usize, glyph) + 2) orelse return null) };
    if (start >= end or end > glyf.len) return null;
    return glyf[start..end];
}

/// Picks the best Unicode subtable: format 12 (all planes) over format 4
/// (BMP only). Subtables that don't fit their table are skipped.
fn pickCmap(cmap: []const u8) Cmap {
    const n = be(u16, cmap, 2) orelse return .none;
    var best: Cmap = .none;
    for (0..n) |i| {
        const rec = 4 + i * 8;
        const platform = be(u16, cmap, rec) orelse return best;
        const encoding = be(u16, cmap, rec + 2) orelse return best;
        const off = be(u32, cmap, rec + 4) orelse return best;
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (!unicode or off >= cmap.len) continue;
        const sub = cmap[off..];
        switch (be(u16, sub, 0) orelse continue) {
            4 => if (validFormat4(sub)) |t| {
                if (best == .none) best = .{ .format4 = t };
            },
            12 => {
                const len = be(u32, sub, 4) orelse continue;
                const groups = be(u32, sub, 12) orelse continue;
                if (len > sub.len or 16 + @as(u64, groups) * 12 > len) continue;
                best = .{ .format12 = sub[0..len] };
            },
            else => {},
        }
    }
    return best;
}

/// Format 4: segments of consecutive code points, binary searched by end.
fn format4Lookup(t: []const u8, cp: u21) u32 {
    if (cp > 0xffff) return 0;
    const seg_count = be(u16, t, 6).? / 2;
    const ends = 14;
    const starts = ends + 2 * @as(usize, seg_count) + 2; // skip reservedPad
    const deltas = starts + 2 * @as(usize, seg_count);
    const range_offsets = deltas + 2 * @as(usize, seg_count);

    // First segment whose end >= cp.
    var lo: usize = 0;
    var hi: usize = seg_count;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (be(u16, t, ends + 2 * mid).? < cp) lo = mid + 1 else hi = mid;
    }
    if (lo == seg_count) return 0;
    const start = be(u16, t, starts + 2 * lo).?;
    if (cp < start) return 0;
    const delta = be(u16, t, deltas + 2 * lo).?;
    const ro_pos = range_offsets + 2 * lo;
    const ro = be(u16, t, ro_pos).?;
    if (ro == 0) return (cp +% delta) & 0xffff;
    // idRangeOffset is relative to its own position in the table.
    const g = be(u16, t, ro_pos + ro + 2 * (cp - start)) orelse return 0;
    return if (g == 0) 0 else (g +% delta) & 0xffff;
}

/// Format 12: sorted groups of (start, end, first glyph).
fn format12Lookup(t: []const u8, cp: u21) u32 {
    const n = be(u32, t, 12).?;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const g = 16 + 12 * mid;
        const first = be(u32, t, g).?;
        const last = be(u32, t, g + 4).?;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else {
            // u64: a hostile start glyph near maxInt(u32) must not wrap; the
            // caller turns anything >= num_glyphs into glyph 0.
            return @min(@as(u64, be(u32, t, g + 8).?) + (cp - first), std.math.maxInt(u32));
        }
    }
    return 0;
}

fn findTable(data: []const u8, dir: []const u8, comptime name: *const [4]u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 16 <= dir.len) : (i += 16) {
        if (!std.mem.eql(u8, dir[i..][0..4], name)) continue;
        const off = be(u32, dir, i + 8).?;
        const len = be(u32, dir, i + 12).?;
        return data[off..][0..len]; // bounds checked in parse
    }
    return null;
}

/// post's underline; null when cut short or without a thickness.
fn underlineOf(post: []const u8) ?Underline {
    const thickness = be(i16, post, 10) orelse return null;
    if (thickness <= 0) return null;
    return .{ .position = be(i16, post, 8) orelse return null, .thickness = thickness };
}

/// OS/2's sxHeight (version 2 and later, at byte 86), when the table
/// holds it and it is positive.
/// Spec: https://learn.microsoft.com/typography/opentype/spec/os2#sxheight
fn xHeight(os2: []const u8) ?f32 {
    if ((be(u16, os2, 0) orelse return null) < 2) return null;
    const v = be(i16, os2, 86) orelse return null;
    return if (v > 0) @floatFromInt(v) else null;
}

fn tagValue(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

/// Big-endian read at `off`, or null if it would run past the end.
fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}

const testing = std.testing;

const test_font = @import("test_font.zig");
const TestFont = test_font.TestFont;
const names = @import("names.zig");

test "symbol and Macintosh cmaps give glyphs by byte code" {
    for ([_][2]u16{ .{ 3, 0 }, .{ 1, 0 } }) |id| {
        var t: TestFont = .{ .cmap_id = id };
        defer t.deinit();
        const data = try t.build(false);
        const f = try parse(data);
        try testing.expectEqual(1, f.symbolGlyph('A'));
        try testing.expectEqual(3, f.symbolGlyph('C'));
        try testing.expectEqual(0, f.symbolGlyph('D'));
        try testing.expectEqual(0, f.glyphIndex('A')); // not a Unicode cmap
    }
    var t: TestFont = .{};
    defer t.deinit();
    try testing.expectEqual(0, (try parse(try t.build(false))).symbolGlyph('A'));
}

test "parses global metrics" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(1000, f.units_per_em);
    try testing.expectEqual(8, f.num_glyphs);
    try testing.expectEqual(800, f.ascender);
    try testing.expectEqual(-200, f.descender);
    try testing.expectEqual(90, f.line_gap);
    try testing.expect(f.long_loca);
}

test "#796: vertical metrics: vmtx's advances, VORG's origins; without them the line's height and the ascender" {
    // vhea: numOfLongVerMetrics (offset 34) 2; vmtx: two long metrics
    // (advance, top side bearing) then 6 bearings; VORG: default 880,
    // glyph 3 at 900.
    var vhea: [36]u8 = @splat(0);
    std.mem.writeInt(u16, vhea[34..36], 2, .big);
    var vmtx: [2 * 4 + 6 * 2]u8 = @splat(0);
    std.mem.writeInt(u16, vmtx[0..2], 1000, .big);
    std.mem.writeInt(u16, vmtx[4..6], 1200, .big);
    const vorg = [_]u8{ 0, 1, 0, 0, 0x03, 0x70, 0, 1, 0, 3, 0x03, 0x84 };
    var t: TestFont = .{ .extra = &.{ .{ .tag = "vhea", .data = &vhea }, .{ .tag = "vmtx", .data = &vmtx }, .{ .tag = "VORG", .data = &vorg } } };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(1000, f.vAdvance(0));
    try testing.expectEqual(1200, f.vAdvance(1));
    try testing.expectEqual(1200, f.vAdvance(7)); // past the long ones: the last's
    try testing.expectEqual(880, try f.vOriginY(testing.allocator, 0));
    try testing.expectEqual(900, try f.vOriginY(testing.allocator, 3));
    // None of them: the line's height, origins at the ascender.
    var plain: TestFont = .{};
    defer plain.deinit();
    const g = try Font.parse(try plain.build(false));
    try testing.expectEqual(1000, g.vAdvance(1));
    try testing.expectEqual(800, try g.vOriginY(testing.allocator, 1));
    // vmtx without VORG: the top side bearing over the glyph's top.
    std.mem.writeInt(i16, vmtx[6..8], 50, .big);
    var no_vorg: TestFont = .{ .extra = &.{ .{ .tag = "vhea", .data = &vhea }, .{ .tag = "vmtx", .data = &vmtx } } };
    defer no_vorg.deinit();
    const h = try Font.parse(try no_vorg.build(false));
    try testing.expectEqual(50 + h.glyphBox(1).?.y_max, try h.vOriginY(testing.allocator, 1));
    // A CFF glyph's top is its outline's, not the font's box (review of
    // #796): the vertical origin moves with each glyph.
    var cff: TestFont = .{ .cff = true, .extra = &.{ .{ .tag = "vhea", .data = &vhea }, .{ .tag = "vmtx", .data = &vmtx } } };
    defer cff.deinit();
    const k = try Font.parse(try cff.build(false));
    var top: struct {
        y: f32 = -1e9,
        pub fn moveTo(s: *@This(), p: Point) void {
            s.y = @max(s.y, p.y);
        }
        pub fn lineTo(s: *@This(), p: Point) void {
            s.y = @max(s.y, p.y);
        }
        pub fn quadTo(s: *@This(), c: Point, p: Point) void {
            s.y = @max(s.y, @max(c.y, p.y));
        }
        pub fn close(_: *@This()) void {}
    } = .{};
    try k.outline(testing.allocator, 1, &top);
    try testing.expect(top.y < @as(f32, @floatFromInt(k.bbox.y_max)));
    try testing.expectEqual(50 + @as(i32, @intFromFloat(@ceil(top.y))), try k.vOriginY(testing.allocator, 1));
    // A vmtx shorter than vhea says, or a VORG cut short: not used.
    for ([_]usize{ 0, 4, 19 }) |n| {
        var cut: TestFont = .{ .extra = &.{ .{ .tag = "vhea", .data = &vhea }, .{ .tag = "vmtx", .data = vmtx[0..n] }, .{ .tag = "VORG", .data = vorg[0 .. n % 12] } } };
        defer cut.deinit();
        const c = try Font.parse(try cut.build(false));
        try testing.expectEqual(1000, c.vAdvance(1));
        try testing.expectEqual(800, try c.vOriginY(testing.allocator, 3));
    }
}

test "x-height comes from OS/2's sxHeight; a missing, old or short table gives none" {
    const os2 = @import("test_font.zig").os2Table(520);
    var t: TestFont = .{ .os2 = &os2 };
    defer t.deinit();
    try testing.expectEqual(520, (try Font.parse(try t.build(false))).x_height);
    var none: TestFont = .{};
    defer none.deinit();
    try testing.expectEqual(null, (try Font.parse(try none.build(false))).x_height);
    // Version 1 has no sxHeight; zero or negative isn't one.
    var old = os2;
    old[1] = 1;
    var zero = @import("test_font.zig").os2Table(0);
    var neg = @import("test_font.zig").os2Table(-5);
    for ([_][]const u8{ &old, &zero, &neg }) |table| {
        var f: TestFont = .{ .os2 = table };
        defer f.deinit();
        try testing.expectEqual(null, (try Font.parse(try f.build(false))).x_height);
    }
    // Every truncated OS/2 table: a font all the same, with no x-height
    // unless sxHeight is all there.
    for (0..os2.len + 1) |n| {
        var f: TestFont = .{ .os2 = os2[0..n] };
        defer f.deinit();
        const x = (try Font.parse(try f.build(false))).x_height;
        try testing.expectEqual(if (n >= 88) @as(?f32, 520) else null, x);
    }
}

test "cmap format 4 maps by delta and through glyphIdArray" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(1, f.glyphIndex('A'));
    try testing.expectEqual(3, f.glyphIndex('C'));
    try testing.expectEqual(7, f.glyphIndex(0x3b1));
    try testing.expectEqual(5, f.glyphIndex(0x3b2));
    try testing.expectEqual(0, f.glyphIndex('D')); // unmapped: .notdef
    try testing.expectEqual(0, f.glyphIndex(0x1f600)); // beyond the BMP
}

test "cmap format 12 maps beyond the BMP" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(true));
    try testing.expectEqual(3, f.glyphIndex(0x1f600));
    try testing.expectEqual(4, f.glyphIndex(0x1f601));
    try testing.expectEqual(0, f.glyphIndex(0x1f602));
}

test "hmtx advances repeat the last long metric" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqual(Font.HMetric{ .advance = 500, .lsb = 10 }, f.hMetric(0));
    try testing.expectEqual(Font.HMetric{ .advance = 600, .lsb = 20 }, f.hMetric(1));
    try testing.expectEqual(Font.HMetric{ .advance = 600, .lsb = 35 }, f.hMetric(7));
    try testing.expectEqual(Font.HMetric{ .advance = 0, .lsb = 0 }, f.hMetric(8)); // out of range
}

test "rejects what is not a font" {
    try testing.expectError(error.InvalidFont, Font.parse("hello, world"));
    var ttc = "ttcf".* ++ @as([8]u8, @splat(0)); // a collection of no fonts
    try testing.expectError(error.InvalidFont, Font.parse(&ttc));
}

test "post's underline position and thickness are read; none without a thickness" {
    var a: TestFont = .{ .underline_position = -150, .underline_thickness = 50 };
    defer a.deinit();
    const f = try Font.parse(try a.build(false));
    try testing.expectEqual(@as(?Underline, .{ .position = -150, .thickness = 50 }), f.underline);
    var b: TestFont = .{};
    defer b.deinit();
    try testing.expectEqual(null, (try Font.parse(try b.build(false))).underline);
}

test "a collection holds several faces, each parsed on its own" {
    var a: TestFont = .{};
    defer a.deinit();
    var b: TestFont = .{ .family = "Second", .fixed_pitch = true };
    defer b.deinit();
    const ttc = try test_font.collection(&.{ try a.build(false), try b.build(true) });
    defer testing.allocator.free(ttc);

    try testing.expectEqual(2, try Font.faceCount(ttc));
    try testing.expectEqual(1, try Font.faceCount(try a.build(false)));
    const first = try Font.parseFace(ttc, 0);
    const second = try Font.parseFace(ttc, 1);
    try testing.expectEqual(1, first.glyphIndex('A')); // format 4 cmap
    try testing.expectEqual(3, second.glyphIndex(0x1f600)); // format 12 cmap
    try testing.expect(!first.fixed_pitch);
    try testing.expect(second.fixed_pitch);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Second", names.family(second.tables.name.?, &buf).?);
    try testing.expectError(error.InvalidFont, Font.parseFace(ttc, 2));
    try testing.expectError(error.InvalidFont, Font.parseFace(try a.build(false), 1));
}

test "every truncated collection is rejected or safe" {
    var a: TestFont = .{};
    defer a.deinit();
    const ttc = try test_font.collection(&.{try a.build(false)});
    defer testing.allocator.free(ttc);
    for (0..ttc.len) |n| {
        _ = Font.faceCount(ttc[0..n]) catch {};
        const f = Font.parseFace(ttc[0..n], 0) catch continue;
        _ = f.glyphIndex('A');
    }
}

test "fonts with glyf outlines are drawable" {
    var t: TestFont = .{};
    defer t.deinit();
    try testing.expect((try Font.parse(try t.build(false))).hasOutlines());
}

test "every truncation is rejected or safe, never a crash" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    for (0..data.len) |n| {
        const f = Font.parse(data[0..n]) catch continue;
        // If it parsed, lookups must stay in bounds.
        _ = f.glyphIndex('A');
        _ = f.glyphIndex(0x3b1);
        _ = f.hMetric(7);
    }
}

test "corrupt offsets are rejected" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    // Point the first table record (cmap) past the end of the file.
    std.mem.writeInt(u32, data[12 + 8 ..][0..4], @intCast(data.len + 100), .big);
    try testing.expectError(error.InvalidFont, Font.parse(data));
}

/// Test helper: records path commands as text, e.g. "M0,0 L10,0 Z".
const PathText = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn put(p: *PathText, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(p.buf[p.len..], fmt, args) catch unreachable;
        p.len += out.len;
    }
    /// Starts a new contour at `a`.
    pub fn moveTo(p: *PathText, a: Point) void {
        p.put("M{d},{d} ", .{ a.x, a.y });
    }
    /// A line to `a`.
    pub fn lineTo(p: *PathText, a: Point) void {
        p.put("L{d},{d} ", .{ a.x, a.y });
    }
    /// A quadratic curve through control `c` to `a`.
    pub fn quadTo(p: *PathText, c: Point, a: Point) void {
        p.put("Q{d},{d},{d},{d} ", .{ c.x, c.y, a.x, a.y });
    }
    /// Closes the contour.
    pub fn close(p: *PathText) void {
        p.put("Z ", .{});
    }
    fn text(p: *const PathText) []const u8 {
        return std.mem.trimEnd(u8, p.buf[0..p.len], " ");
    }
};

fn outlineText(f: *const Font, glyph: u16) ![]const u8 {
    const S = struct {
        var path: PathText = .{};
    };
    S.path = .{};
    try f.outline(testing.allocator, glyph, &S.path);
    return S.path.text();
}

test "simple glyph outline" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqualStrings("M0,0 L100,0 L100,100 L0,100 Z", try outlineText(&f, 1));
    try testing.expectEqual(Box{ .x_min = 0, .y_min = 0, .x_max = 100, .y_max = 100 }, f.glyphBox(1).?);
}

test "off-curve points become quadratic curves" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqualStrings("M0,0 L300,0 Q150,400,0,0 Z", try outlineText(&f, 2));
}

test "contours starting off-curve, with implied on-curve midpoints" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    // Points: (0,100) off, (0,0) on, (100,0) off, (100,100) off.
    // Starts at the first on-curve point; (100,0)-(100,100) imply (100,50);
    // (100,100)-(0,100) imply (50,100); (0,100) curves back to the start.
    try testing.expectEqualStrings("M0,0 Q100,0,100,50 Q100,100,50,100 Q0,100,0,0 Z", try outlineText(&f, 6));
}

test "composite glyphs place their components" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqualStrings(
        "M100,50 L200,50 L200,150 L100,150 Z M0,0 L50,0 L50,50 L0,50 Z",
        try outlineText(&f, 3),
    );
}

test "an instance of a variable font: outlines through gvar (composites too), advances through HVAR, metrics through MVAR" {
    const data = try test_font.variableFont(testing.allocator);
    defer testing.allocator.free(data);
    const f = &try Font.parse(data);
    try testing.expectEqual(1, f.axisCount());
    try testing.expectEqualStrings("wght", &f.axis(0).?.tag);
    try testing.expect(!f.varied);
    try testing.expectEqualStrings("M0,0 L100,0 L100,100 L0,100 Z", try outlineText(f, 1));

    const bold = f.instance(&.{.{ .tag = "wght".*, .value = 900 }});
    try testing.expect(bold.varied);
    try testing.expectEqualStrings("M0,0 L140,0 L140,100 L0,100 Z", try outlineText(&bold, 1));
    try testing.expectEqual(@as(u16, 640), bold.hMetric(1).advance);
    try testing.expectEqual(@as(u16, 600), bold.hMetric(2).advance);
    try testing.expectEqual(@as(i16, 900), bold.ascender);
    try testing.expectEqualStrings(
        "M110,55 L250,55 L250,155 L110,155 Z M0,0 L70,0 L70,50 L0,50 Z",
        try outlineText(&bold, 3),
    );
    const semi = f.instance(&.{.{ .tag = "wght".*, .value = 650 }});
    try testing.expectEqualStrings("M0,0 L120,0 L120,100 L0,100 Z", try outlineText(&semi, 1));
    try testing.expectEqual(@as(u16, 620), semi.hMetric(1).advance);
    // Below the default: these deltas are for heavier weights only.
    const light = f.instance(&.{.{ .tag = "wght".*, .value = 100 }});
    try testing.expectEqualStrings("M0,0 L100,0 L100,100 L0,100 Z", try outlineText(&light, 1));
    // An instance of an instance: metrics from the default's.
    const back = bold.instance(&.{});
    try testing.expect(!back.varied);
    try testing.expectEqual(@as(i16, 800), back.ascender);
    try testing.expectEqual(@as(u16, 600), back.hMetric(1).advance);
    // A font that isn't variable: as it is.
    var plain_t: TestFont = .{};
    defer plain_t.deinit();
    const plain = try Font.parse(try plain_t.build(false));
    try testing.expect(!plain.instance(&.{.{ .tag = "wght".*, .value = 900 }}).varied);
    try testing.expectEqual(0, plain.axisCount());
}

test "self-referencing composites stop with an error" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, f.outline(testing.allocator, 4, &path));
}

test "empty glyphs have no outline and no box" {
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expectEqualStrings("", try outlineText(&f, 5));
    try testing.expectEqual(null, f.glyphBox(5));
    try testing.expectEqualStrings("", try outlineText(&f, 99)); // out of range
}

test "outlines of every truncated font are safe" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    for (0..data.len) |n| {
        const f = Font.parse(data[0..n]) catch continue;
        for (0..8) |g| {
            var path: PathText = .{};
            f.outline(testing.allocator, @intCast(g), &path) catch {};
            _ = f.glyphBox(@intCast(g));
        }
    }
}

test "CFF fonts (.otf) are drawable: cubics come out as quadratics" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    try testing.expect(f.hasOutlines());
    try testing.expectEqualStrings("M0,0 L100,0 Q100,49.25,100,100 L0,100 Z", try outlineText(&f, 1));
    try testing.expectEqualStrings("", try outlineText(&f, 0));
    // CFF glyphs have no box of their own: the font's (head) stands in.
    try testing.expectEqual(Box{ .x_min = -10, .y_min = -200, .x_max = 900, .y_max = 800 }, f.glyphBox(1).?);
}

test "a CFF table that doesn't parse leaves the font without outlines" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    const data = try t.build(false);
    tableBytes(data, "CFF ")[0] = 9; // an unknown major version
    const f = try Font.parse(data);
    try testing.expect(!f.hasOutlines());
    try testing.expectEqualStrings("", try outlineText(&f, 1));
}

test "outlines of every truncated CFF font are safe" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    const data = try t.build(false);
    for (0..data.len) |n| {
        const f = Font.parse(data[0..n]) catch continue;
        for (0..3) |g| {
            var path: PathText = .{};
            f.outline(testing.allocator, @intCast(g), &path) catch {};
            _ = f.glyphBox(@intCast(g));
        }
    }
}

test "a font of color images only is drawable; its glyphs are color ones" {
    const gpa = testing.allocator;
    const png = [_]u8{ 0x89, 'P', 'N', 'G' };
    const t = try test_font.bitmapTables(gpa, 20, 3, &.{.{ .width = 20, .height = 18, .bearing_x = 2, .bearing_y = 16, .advance = 22, .png = &png }}, .offsets32, false);
    defer gpa.free(t.cblc);
    defer gpa.free(t.cbdt);
    var tf: TestFont = .{ .extra = &.{ .{ .tag = "CBLC", .data = t.cblc }, .{ .tag = "CBDT", .data = t.cbdt } } };
    defer tf.deinit();
    var f = try Font.parse(try tf.build(true));
    f.tables.glyf = null; // no outlines, as Noto Color Emoji
    try testing.expect(!f.hasOutlines());
    try testing.expect(f.hasColor());
    try testing.expect(f.isColorGlyph(3));
    try testing.expect(!f.isColorGlyph(4));
    try testing.expectEqual(20, f.colorBitmap(3, 10).?.ppem);
    // Its box is the image's, in font units (1000 per em at 20 ppem: 50
    // a pixel): 2..22 px across, 16 px up to 2 px down.
    try testing.expectEqual(Box{ .x_min = 100, .y_min = -100, .x_max = 1100, .y_max = 800 }, f.glyphBox(3).?);
}

test "COLR layers in a face with no outlines are no color glyphs; its CBDT images still are" {
    const gpa = testing.allocator;
    const colr = try test_font.colrTable(gpa, &.{.{ .glyph = 5, .layers = &.{.{ .glyph = 1, .palette = color.foreground }} }});
    defer gpa.free(colr);
    var tf: TestFont = .{ .no_outlines = true, .extra = &.{.{ .tag = "COLR", .data = colr }} };
    defer tf.deinit();
    const f = try Font.parse(try tf.build(false));
    try testing.expect(!f.hasColor());
    try testing.expect(!f.isColorGlyph(5));
    try testing.expectEqual(null, f.colorLayers(5));
    const png = [_]u8{ 0x89, 'P', 'N', 'G' };
    const t = try test_font.bitmapTables(gpa, 20, 3, &.{.{ .width = 20, .height = 18, .bearing_y = 16, .advance = 22, .png = &png }}, .offsets32, false);
    defer gpa.free(t.cblc);
    defer gpa.free(t.cbdt);
    var both: TestFont = .{ .no_outlines = true, .extra = &.{ .{ .tag = "COLR", .data = colr }, .{ .tag = "CBLC", .data = t.cblc }, .{ .tag = "CBDT", .data = t.cbdt } } };
    defer both.deinit();
    const g = try Font.parse(try both.build(true));
    try testing.expect(g.hasColor());
    try testing.expect(g.isColorGlyph(3));
    try testing.expect(!g.isColorGlyph(5));
}

test "a COLR glyph is a color one; its box holds every layer" {
    const gpa = testing.allocator;
    const colr = try test_font.colrTable(gpa, &.{.{ .glyph = 5, .layers = &.{ .{ .glyph = 1, .palette = 0 }, .{ .glyph = 2, .palette = color.foreground } } }});
    defer gpa.free(colr);
    const cpal = try test_font.cpalTable(gpa, 1, &.{.{ 255, 0, 0, 255 }});
    defer gpa.free(cpal);
    var tf: TestFont = .{ .extra = &.{ .{ .tag = "COLR", .data = colr }, .{ .tag = "CPAL", .data = cpal } } };
    defer tf.deinit();
    const f = try Font.parse(try tf.build(false));
    try testing.expect(f.hasColor());
    try testing.expect(f.isColorGlyph(5));
    try testing.expect(!f.isColorGlyph(1));
    try testing.expectEqual(2, f.colorLayers(5).?.len());
    // Glyph 5 is empty; its layers: the square 0..100 and the triangle
    // 0..300 × 0..400.
    try testing.expectEqual(Box{ .x_min = 0, .y_min = 0, .x_max = 300, .y_max = 400 }, f.glyphBox(5).?);
}

/// Test helper: the bytes of table `tag` in a single (non-collection) font.
fn tableBytes(data: []u8, tag: *const [4]u8) []u8 {
    const n = std.mem.readInt(u16, data[4..6], .big);
    for (0..n) |i| {
        const rec = data[12 + 16 * i ..][0..16];
        if (!std.mem.eql(u8, rec[0..4], tag)) continue;
        const off = std.mem.readInt(u32, rec[8..12], .big);
        const len = std.mem.readInt(u32, rec[12..16], .big);
        return data[off..][0..len];
    }
    unreachable;
}

test "a font with no glyphs but some horizontal metrics is invalid, not a panic" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(false);
    std.mem.writeInt(u16, tableBytes(data, "maxp")[4..6], 0, .big); // numGlyphs = 0
    try testing.expectError(error.InvalidFont, Font.parse(data));
}

test "a cmap 12 group whose glyph ids run past u32 maps to glyph 0" {
    var t: TestFont = .{};
    defer t.deinit();
    const data = try t.build(true);
    // The one group, 0x1F600..0x1F601 -> 3: make its start glyph 0xFFFFFFFF.
    const cmap = tableBytes(data, "cmap");
    std.mem.writeInt(u32, cmap[12 + 16 + 8 ..][0..4], 0xffffffff, .big);
    const f = try Font.parse(data);
    try testing.expectEqual(0, f.glyphIndex(0x1f600));
    try testing.expectEqual(0, f.glyphIndex(0x1f601));
}

test "a CFF table with fewer glyphs than the font leaves it without outlines" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    const data = try t.build(false);
    const cff = tableBytes(data, "CFF ");
    cff[22] = 7; // CharStrings count 8 → 7 (the last glyph's offset becomes data)
    const f = try Font.parse(data);
    try testing.expect(!f.hasOutlines());
}

test "glyf without loca: CFF outlines are used, for the box too" {
    var t: TestFont = .{ .cff = true };
    defer t.deinit();
    var f = try Font.parse(try t.build(false));
    f.tables.glyf = "not used without loca";
    try testing.expect(f.hasOutlines());
    try testing.expectEqualStrings("M0,0 L100,0 Q100,49.25,100,100 L0,100 Z", try outlineText(&f, 1));
    try testing.expect(f.glyphBox(1) != null);
}

/// A cmap table with one (3,0) subtable, for symbolGlyph tests.
fn symbolCmap(comptime sub: []const u8) []const u8 {
    return &[_]u8{ 0, 0, 0, 1, 0, 3, 0, 0, 0, 0, 0, 12 } ++ sub;
}

test "review of #369: a format 6 subtable is read within its own length" {
    var t: TestFont = .{};
    defer t.deinit();
    var f = try parse(try t.build(false));
    // Length 10: no room for its one glyph; the 4 after it is another table's.
    f.tables.cmap = symbolCmap(&.{ 0, 6, 0, 10, 0, 0, 0, 0x41, 0, 1, 0, 3 });
    try testing.expectEqual(0, f.symbolGlyph('A'));
    f.tables.cmap = symbolCmap(&.{ 0, 6, 0, 12, 0, 0, 0, 0x41, 0, 1, 0, 3 });
    try testing.expectEqual(3, f.symbolGlyph('A'));
}

test "review of #369: symbol fonts are read at 0xF100 and 0xF200 too" {
    var t: TestFont = .{};
    defer t.deinit();
    var f = try parse(try t.build(false));
    f.tables.cmap = symbolCmap(&.{ 0, 6, 0, 12, 0, 0, 0xf1, 0x41, 0, 1, 0, 2 });
    try testing.expectEqual(2, f.symbolGlyph('A'));
    f.tables.cmap = symbolCmap(&.{ 0, 6, 0, 12, 0, 0, 0xf2, 0x41, 0, 1, 0, 2 });
    try testing.expectEqual(2, f.symbolGlyph('A'));
}

test "a composite stops at a sink that's full: its later components aren't decoded" {
    // A sink with a budget (COLRv1's) says when it's full; a composite
    // naming a huge outline a thousand times stops there.
    var t: TestFont = .{};
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const Counting = struct {
        calls: usize = 0,
        pub fn moveTo(s: *@This(), _: Point) void {
            s.calls += 1;
        }
        pub fn lineTo(s: *@This(), _: Point) void {
            s.calls += 1;
        }
        pub fn quadTo(s: *@This(), _: Point, _: Point) void {
            s.calls += 1;
        }
        pub fn close(s: *@This()) void {
            s.calls += 1;
        }
        pub fn full(s: *const @This()) bool {
            return s.calls >= 3;
        }
    };
    var sink: Counting = .{};
    try testing.expectError(error.InvalidFont, f.outline(testing.allocator, 3, &sink));
    try testing.expectEqual(5, sink.calls); // the first square, not the second
}

test "an instance's composite shares one gvar work budget across its components" {
    const data = try test_font.variableFont(testing.allocator);
    defer testing.allocator.free(data);
    const f = Font.parse(data) catch unreachable;
    const bold = f.instance(&.{.{ .tag = "wght".*, .value = 900 }});
    // Glyph 3's own tuple (1 axis + 6 points) and each square's (1 + 8):
    // 25 in all, past 20; no one call is.
    const Null = struct {
        pub fn moveTo(_: *@This(), _: Point) void {}
        pub fn lineTo(_: *@This(), _: Point) void {}
        pub fn quadTo(_: *@This(), _: Point, _: Point) void {}
        pub fn close(_: *@This()) void {}
    };
    var sink: Null = .{};
    var budget: Budget = .{ .work = 20 };
    try testing.expectError(error.InvalidFont, bold.outlineAt(testing.allocator, 3, &sink, .{}, 0, &budget));
    budget = .{ .work = 25 };
    try bold.outlineAt(testing.allocator, 3, &sink, .{}, 0, &budget);
    try testing.expectEqual(0, budget.work);
}

test "an instance's outline stays inside the box damage takes for it, whatever its deltas" {
    const gpa = testing.allocator;
    const fvar = try test_font.fvarTable(gpa, &.{.{ "wght", 100, 400, 900 }});
    defer gpa.free(fvar);
    // Glyph 1's right edge 30000 units further at wght 900.
    const gvar = try test_font.gvarTable(gpa, 1, &.{}, &.{
        &.{},
        &.{.{ .peak = &.{16384}, .xs = &.{ 0, 30000, 30000, 0, 0, 0, 0, 0 }, .ys = &.{ 0, 0, 0, 0, 0, 0, 0, 0 } }},
    });
    defer gpa.free(gvar);
    var t: TestFont = .{ .extra = &.{ .{ .tag = "fvar", .data = fvar }, .{ .tag = "gvar", .data = gvar } } };
    defer t.deinit();
    const f = try Font.parse(try t.build(false));
    const bold = f.instance(&.{.{ .tag = "wght".*, .value = 900 }});
    const box = bold.glyphBox(1).?;
    const Max = struct {
        x: f32 = -std.math.inf(f32),
        pub fn moveTo(s: *@This(), p: Point) void {
            s.x = @max(s.x, p.x);
        }
        pub fn lineTo(s: *@This(), p: Point) void {
            s.x = @max(s.x, p.x);
        }
        pub fn quadTo(s: *@This(), c: Point, p: Point) void {
            s.x = @max(s.x, @max(c.x, p.x));
        }
        pub fn close(_: *@This()) void {}
    };
    var m: Max = .{};
    try bold.outline(gpa, 1, &m);
    try testing.expect(m.x <= @as(f32, @floatFromInt(box.x_max)));
}

test "an instance of a font whose box is upside down outlines without a panic" {
    const data = try test_font.variableFont(testing.allocator);
    defer testing.allocator.free(data);
    var f = try Font.parse(data);
    f.bbox = .{ .x_min = 500, .y_min = 500, .x_max = -500, .y_max = -500 };
    const bold = f.instance(&.{.{ .tag = "wght".*, .value = 900 }});
    _ = try outlineText(&bold, 1);
}
