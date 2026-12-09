// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: builds small OpenType fonts in memory, encoded the way real
//! fonts are, so font tests don't depend on installed font files.

const std = @import("std");
const testing = std.testing;

/// Test helper: builds a font file in memory, big-endian, table by table.
pub const TestFont = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Family name in the name table (style is always "Regular").
    family: []const u8 = "Test Sans",
    /// post.isFixedPitch.
    fixed_pitch: bool = false,
    /// post.underlinePosition and underlineThickness, in font units.
    underline_position: i16 = 0,
    underline_thickness: i16 = 0,
    /// hhea vertical metrics, in font units.
    ascender: i16 = 800,
    descender: i16 = -200,
    line_gap: i16 = 90,
    /// PostScript outlines: an OpenType font with `cff_table` instead of
    /// glyf/loca.
    cff: bool = false,
    /// No outlines at all (no glyf, loca or CFF), as a font of color
    /// images only.
    no_outlines: bool = false,
    /// The cmap encoding record's (platform, encoding); null: Windows
    /// Unicode (BMP, or full with format 12).
    cmap_id: ?[2]u16 = null,
    /// An OS/2 table with these bytes, as given (`os2Table` builds one);
    /// null: none.
    os2: ?[]const u8 = null,
    /// More tables, as given (color ones: `colrTable`, `cpalTable`,
    /// `bitmapTables`).
    extra: []const Table = &.{},

    /// A table given whole: its tag and bytes.
    pub const Table = struct { tag: *const [4]u8, data: []const u8 };

    fn u16be(t: *TestFont, v: u16) !void {
        try t.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    fn u32be(t: *TestFont, v: u32) !void {
        try t.buf.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    fn i16be(t: *TestFont, v: i16) !void {
        try t.u16be(@bitCast(v));
    }
    fn zeros(t: *TestFont, n: usize) !void {
        try t.buf.appendNTimes(testing.allocator, 0, n);
    }

    /// cmap format 4 subtable: 'A'..'C' -> 1..3 by delta, U+03B1..U+03B2
    /// -> 7, 5 through glyphIdArray, plus the required 0xFFFF end segment.
    fn cmap4(t: *TestFont) !void {
        const start = t.buf.items.len;
        const seg_count = 3;
        try t.u16be(4); // format
        try t.u16be(0); // length, patched below
        try t.u16be(0); // language
        try t.u16be(seg_count * 2);
        try t.u16be(4); // searchRange (unused by us)
        try t.u16be(1); // entrySelector
        try t.u16be(2); // rangeShift
        for ([_]u16{ 'C', 0x3b2, 0xffff }) |v| try t.u16be(v); // endCode
        try t.u16be(0); // reservedPad
        for ([_]u16{ 'A', 0x3b1, 0xffff }) |v| try t.u16be(v); // startCode
        for ([_]i16{ 1 - 'A', 0, 1 }) |v| try t.i16be(v); // idDelta
        // idRangeOffset: segment 1 points into glyphIdArray, which starts
        // right after this array: 2 entries away, = 4 bytes.
        for ([_]u16{ 0, 4, 0 }) |v| try t.u16be(v);
        for ([_]u16{ 7, 5 }) |v| try t.u16be(v); // glyphIdArray
        const len: u16 = @intCast(t.buf.items.len - start);
        std.mem.writeInt(u16, t.buf.items[start + 2 ..][0..2], len, .big);
    }

    /// cmap format 12 subtable: U+1F600..U+1F601 -> 3..4.
    fn cmap12(t: *TestFont) !void {
        try t.u16be(12);
        try t.u16be(0);
        try t.u32be(16 + 12); // length
        try t.u32be(0); // language
        try t.u32be(1); // numGroups
        for ([_]u32{ 0x1f600, 0x1f601, 3 }) |v| try t.u32be(v);
    }

    /// A whole font: 8 glyphs, 2 hmtx long metrics, units per em 1000.
    pub fn build(t: *TestFont, format12: bool) ![]u8 {
        const base: []const *const [4]u8 = if (t.cff)
            &.{ "CFF ", "cmap", "head", "hhea", "hmtx", "maxp", "name", "post" }
        else if (t.no_outlines)
            &.{ "cmap", "head", "hhea", "hmtx", "maxp", "name", "post" }
        else
            &.{ "cmap", "head", "hhea", "hmtx", "maxp", "name", "post", "glyf", "loca" };
        const tag_buf = try testing.allocator.alloc(*const [4]u8, base.len + 1 + t.extra.len);
        defer testing.allocator.free(tag_buf);
        @memcpy(tag_buf[0..base.len], base);
        var n_tags = base.len;
        if (t.os2 != null) {
            tag_buf[n_tags] = "OS/2";
            n_tags += 1;
        }
        for (t.extra) |e| {
            tag_buf[n_tags] = e.tag;
            n_tags += 1;
        }
        const tags = tag_buf[0..n_tags];
        var glyf: TestFont = .{};
        defer glyf.deinit();
        var loca: [9]u32 = undefined;
        try glyf.glyphs(&loca);
        try t.u32be(if (t.cff) 0x4f54544f else 0x00010000); // 'OTTO' or TrueType outlines
        try t.u16be(@intCast(tags.len));
        try t.zeros(6); // searchRange, entrySelector, rangeShift
        const dir = t.buf.items.len;
        try t.zeros(16 * tags.len); // records, filled in as tables are written
        for (tags, 0..) |tag, i| {
            const off = t.buf.items.len;
            if (std.mem.eql(u8, tag, "cmap")) {
                try t.u16be(0);
                try t.u16be(1); // one encoding record
                const id: [2]u16 = t.cmap_id orelse .{ 3, if (format12) 10 else 1 }; // Windows: full Unicode or BMP
                try t.u16be(id[0]);
                try t.u16be(id[1]);
                try t.u32be(12); // subtable right after the record
                if (format12) try t.cmap12() else try t.cmap4();
            } else if (std.mem.eql(u8, tag, "head")) {
                try t.zeros(12);
                try t.u32be(0x5f0f3cf5); // magicNumber
                try t.u16be(0); // flags
                try t.u16be(1000); // unitsPerEm
                try t.zeros(36 - 20); // created, modified
                for ([_]i16{ -10, -200, 900, 800 }) |v| try t.i16be(v); // xMin, yMin, xMax, yMax
                try t.zeros(50 - 44);
                try t.i16be(1); // indexToLocFormat: long
                try t.i16be(0); // glyphDataFormat
            } else if (std.mem.eql(u8, tag, "hhea")) {
                try t.u32be(0x00010000);
                try t.i16be(t.ascender);
                try t.i16be(t.descender);
                try t.i16be(t.line_gap);
                try t.zeros(34 - 10);
                try t.u16be(2); // numberOfHMetrics
            } else if (std.mem.eql(u8, tag, "hmtx")) {
                try t.u16be(500); // glyph 0 advance
                try t.i16be(10);
                try t.u16be(600); // glyph 1 advance (and all after)
                try t.i16be(20);
                for (0..6) |g| try t.i16be(@intCast(30 + g)); // lsb for glyphs 2..7
            } else if (std.mem.eql(u8, tag, "maxp")) {
                try t.u32be(0x00005000); // version 0.5
                try t.u16be(8); // numGlyphs
            } else if (std.mem.eql(u8, tag, "name")) {
                // Windows, Unicode BMP, en-US: 1 family, 2 "Regular".
                const strings = [_][]const u8{ t.family, "Regular" };
                try t.u16be(0); // version
                try t.u16be(strings.len);
                try t.u16be(6 + 12 * strings.len); // storageOffset
                var pool_off: u16 = 0;
                for (strings, 1..) |str, id| {
                    for ([_]u16{ 3, 1, 0x409, @intCast(id), @intCast(2 * str.len), pool_off }) |v| try t.u16be(v);
                    pool_off += @intCast(2 * str.len);
                }
                for (strings) |str| for (str) |c| try t.u16be(c); // ASCII as UTF-16BE
            } else if (std.mem.eql(u8, tag, "post")) {
                try t.u32be(0x00030000); // version 3: no glyph names
                try t.zeros(4); // italicAngle
                try t.u16be(@bitCast(t.underline_position));
                try t.u16be(@bitCast(t.underline_thickness));
                try t.u32be(@intFromBool(t.fixed_pitch));
                try t.zeros(16);
            } else if (std.mem.eql(u8, tag, "glyf")) {
                try t.buf.appendSlice(testing.allocator, glyf.buf.items);
            } else if (std.mem.eql(u8, tag, "CFF ")) {
                try t.buf.appendSlice(testing.allocator, &cff_table);
            } else if (std.mem.eql(u8, tag, "OS/2")) {
                try t.buf.appendSlice(testing.allocator, t.os2.?);
            } else if (std.mem.eql(u8, tag, "loca")) {
                for (loca) |o| try t.u32be(o);
            } else for (t.extra) |e| {
                if (e.tag == tag) try t.buf.appendSlice(testing.allocator, e.data);
            }
            const len = t.buf.items.len - off;
            const rec = t.buf.items[dir + 16 * i ..][0..16];
            @memcpy(rec[0..4], tag);
            std.mem.writeInt(u32, rec[8..12], @intCast(off), .big);
            std.mem.writeInt(u32, rec[12..16], @intCast(len), .big);
            while (t.buf.items.len % 4 != 0) try t.buf.append(testing.allocator, 0);
        }
        return t.buf.items;
    }

    /// Simple glyph from absolute points, encoded the compact way real
    /// fonts are: short deltas where they fit, "same as before" for zero,
    /// repeat counts for runs of equal flags.
    fn simple(t: *TestFont, ends: []const u16, pts: []const [3]i16) !void {
        var x_min: i16 = std.math.maxInt(i16);
        var y_min: i16 = std.math.maxInt(i16);
        var x_max: i16 = std.math.minInt(i16);
        var y_max: i16 = std.math.minInt(i16);
        for (pts) |p| {
            x_min = @min(x_min, p[0]);
            x_max = @max(x_max, p[0]);
            y_min = @min(y_min, p[1]);
            y_max = @max(y_max, p[1]);
        }
        try t.i16be(@intCast(ends.len));
        for ([_]i16{ x_min, y_min, x_max, y_max }) |v| try t.i16be(v);
        for (ends) |e| try t.u16be(e);
        try t.u16be(0); // no instructions
        var flags: [64]u8 = undefined;
        var prev: [2]i16 = .{ 0, 0 };
        for (pts, 0..) |p, i| {
            var f: u8 = if (p[2] != 0) 0x01 else 0;
            inline for (.{ 0, 1 }, .{ 0x02, 0x04 }, .{ 0x10, 0x20 }) |axis, short, same| {
                const d = p[axis] - prev[axis];
                if (d == 0) f |= same else if (@abs(d) < 256) f |= short | (if (d > 0) @as(u8, same) else 0);
            }
            flags[i] = f;
            prev = .{ p[0], p[1] };
        }
        var i: usize = 0;
        while (i < pts.len) { // flags with repeat counts
            var run: usize = 1;
            while (i + run < pts.len and flags[i + run] == flags[i] and run < 255) run += 1;
            if (run > 1) {
                try t.buf.appendSlice(testing.allocator, &.{ flags[i] | 0x08, @intCast(run - 1) });
            } else try t.buf.append(testing.allocator, flags[i]);
            i += run;
        }
        inline for (.{ 0, 1 }, .{ 0x02, 0x04 }, .{ 0x10, 0x20 }) |axis, short, same| {
            var last: i16 = 0;
            for (pts, flags[0..pts.len]) |p, f| {
                const d = p[axis] - last;
                if (f & short != 0) {
                    try t.buf.append(testing.allocator, @intCast(@abs(d)));
                } else if (f & same == 0) try t.i16be(d);
                last = p[axis];
            }
        }
    }

    const Component = struct { glyph: u16, dx: i16, dy: i16, scale: ?f32 = null };

    fn composite(t: *TestFont, parts: []const Component) !void {
        try t.i16be(-1);
        try t.zeros(8); // bbox, unused by these tests
        for (parts, 0..) |c, i| {
            var flags: u16 = 0x0001 | 0x0002; // word args, xy values
            if (c.scale != null) flags |= 0x0008;
            if (i + 1 < parts.len) flags |= 0x0020; // more components
            try t.u16be(flags);
            try t.u16be(c.glyph);
            try t.i16be(c.dx);
            try t.i16be(c.dy);
            if (c.scale) |sc| try t.i16be(@intFromFloat(sc * 16384)); // F2Dot14
        }
    }

    /// Glyphs: 0 empty, 1 square, 2 triangle with a curve, 3 composite of
    /// 1 shifted and 1 scaled, 4 composite of itself, 5 empty, 6 contour
    /// that starts off-curve with two off-curve points in a row, 7 empty.
    fn glyphs(t: *TestFont, loca: *[9]u32) !void {
        for (0..8) |g| {
            loca[g] = @intCast(t.buf.items.len);
            switch (g) {
                1 => try t.simple(&.{3}, &.{ .{ 0, 0, 1 }, .{ 100, 0, 1 }, .{ 100, 100, 1 }, .{ 0, 100, 1 } }),
                2 => try t.simple(&.{2}, &.{ .{ 0, 0, 1 }, .{ 300, 0, 1 }, .{ 150, 400, 0 } }),
                3 => try t.composite(&.{ .{ .glyph = 1, .dx = 100, .dy = 50 }, .{ .glyph = 1, .dx = 0, .dy = 0, .scale = 0.5 } }),
                4 => try t.composite(&.{.{ .glyph = 4, .dx = 1, .dy = 1 }}),
                6 => try t.simple(&.{3}, &.{ .{ 0, 100, 0 }, .{ 0, 0, 1 }, .{ 100, 0, 0 }, .{ 100, 100, 0 } }),
                else => {},
            }
            while (t.buf.items.len % 2 != 0) try t.buf.append(testing.allocator, 0);
        }
        loca[8] = @intCast(t.buf.items.len);
    }

    pub fn deinit(t: *TestFont) void {
        t.buf.deinit(testing.allocator);
    }
};

/// An OS/2 table, version 4 (96 bytes), all zeros but its version and
/// `sxHeight` (at byte 86), in font units.
pub fn os2Table(x_height: i16) [96]u8 {
    var b: [96]u8 = @splat(0);
    std.mem.writeInt(u16, b[0..2], 4, .big);
    std.mem.writeInt(i16, b[86..88], x_height, .big);
    return b;
}

/// A CFF table, byte by byte: glyph 0 is empty; glyph 1 goes right 100,
/// up 100 along a straight cubic, and back left.
pub const cff_table = [_]u8{
    1, 0, 4, 1, // header: version 1.0, header size 4, offSize 1
    0, 1, 1, 1, 2, 'T', // Name INDEX: one name, "T"
    0, 1, 1, 1, 3, 160, 17, // Top DICT INDEX: one DICT, "21 CharStrings" (160 = 21 + 139)
    0, 0, // String INDEX: empty
    0,  0, // Global Subr INDEX: empty
    // CharStrings INDEX, at 21: a glyph per glyph of the font (8).
    0,  8,
    1,  1,
    2,  19,
    24, 25,
    26, 27,
    28, 29,
    14, // 0: endchar
    0x8b, 0x8b, 21, // 0 0 rmoveto
    0xef, 0x8b, 5, // 100 0 rlineto
    0x8b, 0xac, 0x8b, 0xac, 0x8b, 0xad, 8, // 0 33 0 33 0 34 rrcurveto
    0x27, 0x8b, 5, // -100 0 rlineto
    14, // endchar
    0x8c, 0x8d, 12, 10, 14, // 2: 1 2 add endchar (an operator we don't run)
    14, 14, 14, 14, 14, // 3-7: endchar
};

/// Test helper: a .ttc collection of `faces` (fonts from TestFont.build).
/// Each face's table offsets are moved to count from the collection's
/// start, as the format requires. Caller frees.
pub fn collection(faces: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    const header = 12 + 4 * faces.len;
    try out.appendSlice(testing.allocator, "ttcf\x00\x01\x00\x00");
    try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(faces.len))));
    var at = header;
    for (faces) |f| {
        try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(at))));
        at += f.len;
    }
    for (faces) |f| {
        const base: u32 = @intCast(out.items.len);
        try out.appendSlice(testing.allocator, f);
        const face = out.items[base..];
        const n = std.mem.readInt(u16, face[4..6], .big);
        for (0..n) |i| {
            const off = face[12 + 16 * i + 8 ..][0..4];
            std.mem.writeInt(u32, off, std.mem.readInt(u32, off, .big) + base, .big);
        }
    }
    return out.toOwnedSlice(testing.allocator);
}

/// A layer of a COLR base glyph: the glyph drawn and its CPAL palette
/// entry (0xFFFF: the text's color).
pub const ColrLayer = struct { glyph: u16, palette: u16 };
/// A COLR base glyph and its layers, bottom first.
pub const ColrBase = struct { glyph: u16, layers: []const ColrLayer };

/// A COLR table, version 0: `bases` (sorted by glyph) and their layers.
/// Caller frees.
pub fn colrTable(gpa: std.mem.Allocator, bases: []const ColrBase) ![]u8 {
    var b: Writer = .{ .gpa = gpa };
    errdefer b.buf.deinit(gpa);
    var layer_count: usize = 0;
    for (bases) |base| layer_count += base.layers.len;
    const bases_at = 14;
    const layers_at = bases_at + 6 * bases.len;
    try b.u16s(&.{ 0, @intCast(bases.len) });
    try b.u32s(&.{ bases_at, @intCast(layers_at) });
    try b.u16s(&.{@intCast(layer_count)});
    var first: u16 = 0;
    for (bases) |base| {
        try b.u16s(&.{ base.glyph, first, @intCast(base.layers.len) });
        first += @intCast(base.layers.len);
    }
    for (bases) |base| for (base.layers) |l| try b.u16s(&.{ l.glyph, l.palette });
    return b.buf.toOwnedSlice(gpa);
}

/// A CPAL table, version 0: palettes of `entries` colors each, from
/// `colors` (r, g, b, a; `colors.len` a whole number of palettes).
/// Caller frees.
pub fn cpalTable(gpa: std.mem.Allocator, entries: u16, colors: []const [4]u8) ![]u8 {
    var b: Writer = .{ .gpa = gpa };
    errdefer b.buf.deinit(gpa);
    const palettes = colors.len / entries;
    try b.u16s(&.{ 0, entries, @intCast(palettes), @intCast(colors.len) });
    try b.u32s(&.{@intCast(12 + 2 * palettes)});
    for (0..palettes) |p| try b.u16s(&.{@intCast(p * entries)});
    for (colors) |c| try b.buf.appendSlice(gpa, &.{ c[2], c[1], c[0], c[3] }); // BGRA
    return b.buf.toOwnedSlice(gpa);
}

/// A color bitmap glyph: its metrics in the strike's pixels and its PNG.
pub const BitmapGlyph = struct {
    width: u8,
    height: u8,
    bearing_x: i8 = 0,
    bearing_y: i8,
    advance: u8,
    png: []const u8,
};

/// How `bitmapTables` indexes its glyphs (CBLC index format 1 to 5).
/// Formats 2 and 5 keep one size of image and metrics in the index:
/// every glyph must have the first one's.
pub const Indexing = enum(u16) { offsets32 = 1, fixed = 2, offsets16 = 3, sparse = 4, fixed_sparse = 5 };

/// CBLC and CBDT tables: one strike at `ppem` holding `glyphs` from
/// glyph `first` on, indexed as `indexing` says; images in format 17
/// (small metrics), 18 (big metrics, `big`), or 19 (metrics in the
/// index) for formats 2 and 5. Caller frees both.
pub fn bitmapTables(gpa: std.mem.Allocator, ppem: u8, first: u16, glyphs: []const BitmapGlyph, indexing: Indexing, big: bool) !struct { cblc: []u8, cbdt: []u8 } {
    var data: Writer = .{ .gpa = gpa };
    errdefer data.buf.deinit(gpa);
    try data.u16s(&.{ 3, 0 });
    const fixed = indexing == .fixed or indexing == .fixed_sparse;
    const image_format: u16 = if (fixed) 19 else if (big) 18 else 17;
    var offsets: std.ArrayList(u32) = .empty;
    defer offsets.deinit(gpa);
    const start: u32 = @intCast(data.buf.items.len);
    for (glyphs) |g| {
        try offsets.append(gpa, @intCast(data.buf.items.len - start));
        switch (image_format) {
            17 => try data.buf.appendSlice(gpa, &.{ g.height, g.width, @bitCast(g.bearing_x), @bitCast(g.bearing_y), g.advance }),
            18 => try data.buf.appendSlice(gpa, &.{ g.height, g.width, @bitCast(g.bearing_x), @bitCast(g.bearing_y), g.advance, 0, 0, g.advance }),
            else => {},
        }
        try data.u32s(&.{@intCast(g.png.len)});
        try data.buf.appendSlice(gpa, g.png);
    }
    try offsets.append(gpa, @intCast(data.buf.items.len - start));
    const image_size: u32 = if (glyphs.len > 0) offsets.items[1] else 0;

    var loc: Writer = .{ .gpa = gpa };
    errdefer loc.buf.deinit(gpa);
    const last: u16 = @intCast(first + glyphs.len - 1);
    try loc.u16s(&.{ 3, 0 });
    try loc.u32s(&.{1}); // numSizes
    // BitmapSize: the subtable array right after it (8 + 48).
    try loc.u32s(&.{ 56, 0, 1, 0 });
    try loc.zeros(24); // hori and vert line metrics
    try loc.u16s(&.{ first, last });
    try loc.buf.appendSlice(gpa, &.{ ppem, ppem, 32, 1 });
    // IndexSubTableArray: one record, its subtable right after (8).
    try loc.u16s(&.{ first, last });
    try loc.u32s(&.{8});
    try loc.u16s(&.{ @backingInt(indexing), image_format });
    try loc.u32s(&.{start});
    const g0: BitmapGlyph = if (glyphs.len > 0) glyphs[0] else undefined;
    const big_metrics = [8]u8{ g0.height, g0.width, @bitCast(g0.bearing_x), @bitCast(g0.bearing_y), g0.advance, 0, 0, g0.advance };
    switch (indexing) {
        .offsets32 => try loc.u32s(offsets.items),
        .offsets16 => for (offsets.items) |o| try loc.u16s(&.{@intCast(o)}),
        .fixed => {
            try loc.u32s(&.{image_size});
            try loc.buf.appendSlice(gpa, &big_metrics);
        },
        .sparse => {
            try loc.u32s(&.{@intCast(glyphs.len)});
            for (offsets.items, 0..) |o, i| try loc.u16s(&.{ if (i < glyphs.len) first + @as(u16, @intCast(i)) else 0, @intCast(o) });
        },
        .fixed_sparse => {
            try loc.u32s(&.{image_size});
            try loc.buf.appendSlice(gpa, &big_metrics);
            try loc.u32s(&.{@intCast(glyphs.len)});
            for (0..glyphs.len) |i| try loc.u16s(&.{first + @as(u16, @intCast(i))});
        },
    }
    // indexTablesSize: the array and its subtable.
    std.mem.writeInt(u32, loc.buf.items[12..16], @intCast(loc.buf.items.len - 56), .big);
    return .{ .cblc = try loc.buf.toOwnedSlice(gpa), .cbdt = try data.buf.toOwnedSlice(gpa) };
}

/// Big-endian bytes for the table builders.
const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    fn u16s(w: *Writer, vs: []const u16) !void {
        for (vs) |v| try w.buf.appendSlice(w.gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    fn u32s(w: *Writer, vs: []const u32) !void {
        for (vs) |v| try w.buf.appendSlice(w.gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    fn zeros(w: *Writer, n: usize) !void {
        try w.buf.appendNTimes(w.gpa, 0, n);
    }
};

/// Test helper: a font with color glyphs, its file's bytes (caller
/// frees). Glyph 5 is COLR layers: the triangle (glyph 2) in the text's
/// color, the square (1) over it in red. Glyph 3 (U+1F600) is a CBDT
/// image: 4 × 4 px of half-transparent green at 4 ppem, standing on the
/// baseline. Glyph 1 is the square, in no color.
pub fn colorFont(gpa: std.mem.Allocator) ![]u8 {
    const colr = try colrTable(gpa, &.{.{ .glyph = 5, .layers = &.{ .{ .glyph = 2, .palette = 0xffff }, .{ .glyph = 1, .palette = 0 } } }});
    defer gpa.free(colr);
    const cpal = try cpalTable(gpa, 1, &.{.{ 255, 0, 0, 255 }});
    defer gpa.free(cpal);
    var px: [16]u32 = @splat(@import("../render/Bitmap.zig").pack(.{ .r = 0, .g = 255, .b = 0, .a = 128 }));
    const png = try @import("../render/png.zig").encode(gpa, .{ .pixels = &px, .width = 4, .height = 4, .stride = 4 });
    defer gpa.free(png);
    const b = try bitmapTables(gpa, 4, 3, &.{.{ .width = 4, .height = 4, .bearing_y = 4, .advance = 4, .png = png }}, .offsets32, false);
    defer gpa.free(b.cblc);
    defer gpa.free(b.cbdt);
    var t: TestFont = .{ .extra = &.{
        .{ .tag = "COLR", .data = colr },
        .{ .tag = "CPAL", .data = cpal },
        .{ .tag = "CBLC", .data = b.cblc },
        .{ .tag = "CBDT", .data = b.cbdt },
    } };
    defer t.deinit();
    return gpa.dupe(u8, try t.build(true));
}

test "a test font holds as many extra tables as it is given" {
    const tags = [_]*const [4]u8{ "Xaa0", "Xaa1", "Xaa2", "Xaa3", "Xaa4", "Xaa5", "Xaa6", "Xaa7" };
    var extra: [tags.len]TestFont.Table = undefined;
    for (&extra, tags) |*e, tag| e.* = .{ .tag = tag, .data = "data" };
    var t: TestFont = .{ .os2 = &os2Table(500), .extra = &extra };
    defer t.deinit();
    const font = try t.build(false);
    try testing.expectEqual(9 + 1 + tags.len, std.mem.readInt(u16, font[4..6], .big));
    try testing.expectEqualStrings("Xaa7", font[12 + 16 * 17 ..][0..4]);
}
