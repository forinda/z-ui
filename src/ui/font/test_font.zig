// SPDX-License-Identifier: MIT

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

// Font variations (`variations.zig`): tables in memory.

fn put(b: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime T: type, v: T) !void {
    var x: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &x, v, .big);
    try b.appendSlice(gpa, &x);
}

fn f2dot14(v: f32) i16 {
    return @intFromFloat(@round(v * 16384));
}

/// An fvar table of axes: tag, min, default, max.
pub fn fvarTable(gpa: std.mem.Allocator, axes: []const struct { *const [4]u8, f32, f32, f32 }) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    for ([_]u16{ 1, 0, 16, 2, @intCast(axes.len), 20, 0, 0 }) |v| try put(&b, gpa, u16, v);
    for (axes) |a| {
        try b.appendSlice(gpa, a[0]);
        inline for (.{ a[1], a[2], a[3] }) |v| try put(&b, gpa, i32, @intFromFloat(v * 65536));
        try put(&b, gpa, u16, 0); // flags
        try put(&b, gpa, u16, 256); // nameID
    }
    return b.toOwnedSlice(gpa);
}

/// An avar table: per axis, its (from, to) pairs.
pub fn avarTable(gpa: std.mem.Allocator, maps: []const []const [2]f32) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    for ([_]u16{ 1, 0, 0, @intCast(maps.len) }) |v| try put(&b, gpa, u16, v);
    for (maps) |m| {
        try put(&b, gpa, u16, @intCast(m.len));
        for (m) |p| for (p) |v| try put(&b, gpa, i16, f2dot14(v));
    }
    return b.toOwnedSlice(gpa);
}

/// Item variation data: its region indexes, how many leading values
/// are wide (`long`: 32 and 16 bits, else 16 and 8), and its rows.
pub const ItemData = struct { regions: []const u16, words: u16, long: bool = false, rows: []const []const i32 };

/// An item variation store over one axis: regions (start, peak, end in
/// F2Dot14) and item variation data.
pub fn itemStore(gpa: std.mem.Allocator, regions: []const [3]i16, data: []const ItemData) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    const header = 8 + 4 * data.len;
    try put(&b, gpa, u16, 1);
    try put(&b, gpa, u32, 0); // region list offset, patched below
    try put(&b, gpa, u16, @intCast(data.len));
    try b.appendNTimes(gpa, 0, 4 * data.len);
    for (data, 0..) |d, i| {
        std.mem.writeInt(u32, b.items[8 + 4 * i ..][0..4], @intCast(b.items.len), .big);
        try put(&b, gpa, u16, @intCast(d.rows.len));
        try put(&b, gpa, u16, d.words | if (d.long) @as(u16, 0x8000) else 0);
        try put(&b, gpa, u16, @intCast(d.regions.len));
        for (d.regions) |r| try put(&b, gpa, u16, r);
        for (d.rows) |row| for (row, 0..) |v, k| {
            if (k < d.words) {
                if (d.long) try put(&b, gpa, i32, v) else try put(&b, gpa, i16, @intCast(v));
            } else if (d.long) try put(&b, gpa, i16, @intCast(v)) else try put(&b, gpa, i8, @intCast(v));
        };
    }
    std.debug.assert(header <= b.items.len);
    std.mem.writeInt(u32, b.items[2..6], @intCast(b.items.len), .big);
    try put(&b, gpa, u16, 1); // axisCount
    try put(&b, gpa, u16, @intCast(regions.len));
    for (regions) |r| for (r) |v| try put(&b, gpa, i16, v);
    return b.toOwnedSlice(gpa);
}

/// An HVAR table over `store`; `map` (outer, inner per glyph) or none.
pub fn hvarTable(gpa: std.mem.Allocator, store: []const u8, map: ?[]const [2]u16) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    try put(&b, gpa, u16, 1);
    try put(&b, gpa, u16, 0);
    try put(&b, gpa, u32, 20);
    try put(&b, gpa, u32, if (map != null) @intCast(20 + store.len) else 0);
    try put(&b, gpa, u32, 0);
    try put(&b, gpa, u32, 0);
    try b.appendSlice(gpa, store);
    if (map) |m| {
        try b.append(gpa, 0); // format 0
        try b.append(gpa, 0x3f); // 4-byte entries, 16 inner bits
        try put(&b, gpa, u16, @intCast(m.len));
        for (m) |e| try put(&b, gpa, u32, (@as(u32, e[0]) << 16) | e[1]);
    }
    return b.toOwnedSlice(gpa);
}

/// An MVAR table over `store`: records of tag, outer, inner.
pub fn mvarTable(gpa: std.mem.Allocator, store: []const u8, recs: []const struct { *const [4]u8, u16, u16 }) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    for ([_]u16{ 1, 0, 0, 8, @intCast(recs.len), @intCast(12 + 8 * recs.len) }) |v| try put(&b, gpa, u16, v);
    for (recs) |r| {
        try b.appendSlice(gpa, r[0]);
        try put(&b, gpa, u16, r[1]);
        try put(&b, gpa, u16, r[2]);
    }
    try b.appendSlice(gpa, store);
    return b.toOwnedSlice(gpa);
}

/// One tuple of a glyph's variations: a shared peak or its own (with a
/// start and end: an intermediate region), its points (null: all) and
/// deltas.
pub const Tuple = struct {
    shared: ?u16 = null,
    peak: []const i16 = &.{},
    start: ?[]const i16 = null,
    end: ?[]const i16 = null,
    points: ?[]const u16 = null,
    xs: []const i32,
    ys: []const i32,
};

fn deltas(b: *std.ArrayList(u8), gpa: std.mem.Allocator, vs: []const i32) !void {
    for (vs) |v| if (v >= -128 and v <= 127) {
        try b.append(gpa, 0); // one byte
        try put(b, gpa, i8, @intCast(v));
    } else if (v >= -32768 and v <= 32767) {
        try b.append(gpa, 0x40);
        try put(b, gpa, i16, @intCast(v));
    } else {
        try b.append(gpa, 0xc0);
        try put(b, gpa, i32, v);
    };
}

/// A gvar table: `axes` axes, shared tuples, and per glyph its tuples.
pub fn gvarTable(gpa: std.mem.Allocator, axes: u16, shared: []const []const i16, glyphs: []const []const Tuple) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    const shared_at = 20 + 4 * (glyphs.len + 1);
    const array_at = shared_at + 2 * axes * shared.len;
    for ([_]u16{ 1, 0, axes, @intCast(shared.len) }) |v| try put(&b, gpa, u16, v);
    try put(&b, gpa, u32, @intCast(shared_at));
    try put(&b, gpa, u16, @intCast(glyphs.len));
    try put(&b, gpa, u16, 1); // long offsets
    try put(&b, gpa, u32, @intCast(array_at));
    try b.appendNTimes(gpa, 0, 4 * (glyphs.len + 1));
    for (shared) |t| for (t) |v| try put(&b, gpa, i16, v);
    for (glyphs, 0..) |tuples, g| {
        std.mem.writeInt(u32, b.items[20 + 4 * g ..][0..4], @intCast(b.items.len - array_at), .big);
        var heads: std.ArrayList(u8) = .empty;
        defer heads.deinit(gpa);
        var ser: std.ArrayList(u8) = .empty;
        defer ser.deinit(gpa);
        for (tuples) |t| {
            const before = ser.items.len;
            if (t.points) |pts| {
                try ser.append(gpa, @intCast(pts.len));
                var last: u16 = 0;
                for (pts) |p| {
                    try ser.append(gpa, 0x80); // one word
                    try put(&ser, gpa, u16, p - last);
                    last = p;
                }
            }
            try deltas(&ser, gpa, t.xs);
            try deltas(&ser, gpa, t.ys);
            var idx: u16 = if (t.shared) |s| s else 0x8000;
            if (t.start != null) idx |= 0x4000;
            if (t.points != null) idx |= 0x2000;
            try put(&heads, gpa, u16, @intCast(ser.items.len - before));
            try put(&heads, gpa, u16, idx);
            if (t.shared == null) for (t.peak) |v| try put(&heads, gpa, i16, v);
            if (t.start) |s| {
                for (s) |v| try put(&heads, gpa, i16, v);
                for (t.end.?) |v| try put(&heads, gpa, i16, v);
            }
        }
        try put(&b, gpa, u16, @intCast(tuples.len));
        try put(&b, gpa, u16, @intCast(4 + heads.items.len));
        try b.appendSlice(gpa, heads.items);
        try b.appendSlice(gpa, ser.items);
    }
    std.mem.writeInt(u32, b.items[20 + 4 * glyphs.len ..][0..4], @intCast(b.items.len - array_at), .big);
    return b.toOwnedSlice(gpa);
}

/// A variable font: TestFont's glyphs with wght 100..400..900; at 900
/// glyph 1 (A)'s right edge 40 further, its advance 40 more, glyph 2
/// (B)'s apex 60 higher and 30 right, glyph 3 (C)'s first component 10
/// right and 5 up, the ascender 100 higher. Owned by the caller.
pub fn variableFont(gpa: std.mem.Allocator) ![]u8 {
    const fvar = try fvarTable(gpa, &.{.{ "wght", 100, 400, 900 }});
    defer gpa.free(fvar);
    const gvar = try gvarTable(gpa, 1, &.{}, &.{
        &.{}, // glyph 0
        &.{.{ .peak = &.{16384}, .xs = &.{ 0, 40, 40, 0, 0, 0, 0, 0 }, .ys = &.{ 0, 0, 0, 0, 0, 0, 0, 0 } }},
        &.{.{ .peak = &.{16384}, .points = &.{2}, .xs = &.{30}, .ys = &.{60} }},
        &.{.{ .peak = &.{16384}, .xs = &.{ 10, 0, 0, 0, 0, 0 }, .ys = &.{ 5, 0, 0, 0, 0, 0 } }},
    });
    defer gpa.free(gvar);
    const store = try itemStore(gpa, &.{.{ 0, 16384, 16384 }}, &.{
        .{ .regions = &.{0}, .words = 1, .rows = &.{ &.{0}, &.{40}, &.{0}, &.{0}, &.{0}, &.{0}, &.{0}, &.{0} } },
        .{ .regions = &.{0}, .words = 1, .rows = &.{&.{100}} },
    });
    defer gpa.free(store);
    const hvar = try hvarTable(gpa, store, null);
    defer gpa.free(hvar);
    const mvar = try mvarTable(gpa, store, &.{.{ "hasc", 1, 0 }});
    defer gpa.free(mvar);
    var t: TestFont = .{ .extra = &.{ .{ .tag = "fvar", .data = fvar }, .{ .tag = "gvar", .data = gvar }, .{ .tag = "HVAR", .data = hvar }, .{ .tag = "MVAR", .data = mvar } } };
    defer t.deinit();
    return gpa.dupe(u8, try t.build(false));
}

/// A COLRv1 color stop: offset, palette entry (0xFFFF the text's
/// color), alpha.
pub const ColorStop = struct { offset: f32, palette: u16, alpha: f32 = 1 };

/// A COLRv1 paint, as `colrV1Table` writes it.
pub const Paint = union(enum) {
    layers: struct { first: u32, count: u8 },
    solid: struct { palette: u16, alpha: f32 = 1 },
    /// Points p0, p1, p2 (x, y each).
    linear: struct { stops: []const ColorStop, extend: u8 = 0, p: [6]i16 },
    radial: struct { stops: []const ColorStop, extend: u8 = 0, c0: [2]i16, r0: u16, c1: [2]i16, r1: u16 },
    sweep: struct { stops: []const ColorStop, center: [2]i16, start: f32, end: f32 },
    glyph: struct { glyph: u16, paint: *const Paint },
    colr_glyph: u16,
    /// xx, yx, xy, yy, dx, dy.
    transform: struct { m: [6]f32, paint: *const Paint },
    translate: struct { dx: i16, dy: i16, paint: *const Paint },
    scale: struct { sx: f32, sy: f32, paint: *const Paint },
    /// In half turns (1: 180°), counter-clockwise, about (cx, cy).
    rotate: struct { angle: f32, cx: i16 = 0, cy: i16 = 0, paint: *const Paint },
    skew: struct { x: f32, y: f32, paint: *const Paint },
    composite: struct { mode: u8, source: *const Paint, backdrop: *const Paint },
};

/// A COLRv1 base glyph: its root paint and, optionally, its clip box.
pub const V1Base = struct { glyph: u16, paint: Paint, clip: ?[4]i16 = null };

fn put24(b: *std.ArrayList(u8), gpa: std.mem.Allocator, v: usize) !void {
    try b.appendSlice(gpa, &.{ @intCast(v >> 16), @intCast((v >> 8) & 0xff), @intCast(v & 0xff) });
}

fn patch24(b: *std.ArrayList(u8), at: usize, v: usize) void {
    b.items[at] = @intCast(v >> 16);
    b.items[at + 1] = @intCast((v >> 8) & 0xff);
    b.items[at + 2] = @intCast(v & 0xff);
}

fn colorLine(b: *std.ArrayList(u8), gpa: std.mem.Allocator, extend: u8, stops: []const ColorStop) !void {
    try b.append(gpa, extend);
    try put(b, gpa, u16, @intCast(stops.len));
    for (stops) |s| {
        try put(b, gpa, i16, f2dot14(s.offset));
        try put(b, gpa, u16, s.palette);
        try put(b, gpa, i16, f2dot14(s.alpha));
    }
}

/// Writes paint `p` at the end of `b`, its children and color lines
/// after it; returns where it starts.
fn writePaint(b: *std.ArrayList(u8), gpa: std.mem.Allocator, p: Paint) !usize {
    const at = b.items.len;
    const Child = struct { slot: usize, paint: *const Paint };
    var kids: [2]Child = undefined;
    var n_kids: usize = 0;
    var line: ?struct { slot: usize, extend: u8, stops: []const ColorStop } = null;
    switch (p) {
        .layers => |l| {
            try b.append(gpa, 1);
            try b.append(gpa, l.count);
            try put(b, gpa, u32, l.first);
        },
        .solid => |s| {
            try b.append(gpa, 2);
            try put(b, gpa, u16, s.palette);
            try put(b, gpa, i16, f2dot14(s.alpha));
        },
        .linear => |l| {
            try b.append(gpa, 4);
            line = .{ .slot = b.items.len, .extend = l.extend, .stops = l.stops };
            try put24(b, gpa, 0);
            for (l.p) |v| try put(b, gpa, i16, v);
        },
        .radial => |r| {
            try b.append(gpa, 6);
            line = .{ .slot = b.items.len, .extend = r.extend, .stops = r.stops };
            try put24(b, gpa, 0);
            for ([_]i16{ r.c0[0], r.c0[1] }) |v| try put(b, gpa, i16, v);
            try put(b, gpa, u16, r.r0);
            for ([_]i16{ r.c1[0], r.c1[1] }) |v| try put(b, gpa, i16, v);
            try put(b, gpa, u16, r.r1);
        },
        .sweep => |s| {
            try b.append(gpa, 8);
            line = .{ .slot = b.items.len, .extend = 0, .stops = s.stops };
            try put24(b, gpa, 0);
            try put(b, gpa, i16, s.center[0]);
            try put(b, gpa, i16, s.center[1]);
            try put(b, gpa, i16, f2dot14(s.start));
            try put(b, gpa, i16, f2dot14(s.end));
        },
        .glyph => |g| {
            try b.append(gpa, 10);
            kids[0] = .{ .slot = b.items.len, .paint = g.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put(b, gpa, u16, g.glyph);
        },
        .colr_glyph => |g| {
            try b.append(gpa, 11);
            try put(b, gpa, u16, g);
        },
        .transform => |t| {
            try b.append(gpa, 12);
            kids[0] = .{ .slot = b.items.len, .paint = t.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put24(b, gpa, 7); // the affine right after this paint
            for (t.m) |v| try put(b, gpa, i32, @intFromFloat(@round(v * 65536)));
        },
        .translate => |t| {
            try b.append(gpa, 14);
            kids[0] = .{ .slot = b.items.len, .paint = t.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put(b, gpa, i16, t.dx);
            try put(b, gpa, i16, t.dy);
        },
        .scale => |s| {
            try b.append(gpa, 16);
            kids[0] = .{ .slot = b.items.len, .paint = s.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put(b, gpa, i16, f2dot14(s.sx));
            try put(b, gpa, i16, f2dot14(s.sy));
        },
        .rotate => |r| {
            // About the origin: PaintRotate; else PaintRotateAroundCenter.
            const centered = r.cx != 0 or r.cy != 0;
            try b.append(gpa, if (centered) 26 else 24);
            kids[0] = .{ .slot = b.items.len, .paint = r.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put(b, gpa, i16, f2dot14(r.angle));
            if (centered) {
                try put(b, gpa, i16, r.cx);
                try put(b, gpa, i16, r.cy);
            }
        },
        .skew => |s| {
            try b.append(gpa, 28);
            kids[0] = .{ .slot = b.items.len, .paint = s.paint };
            n_kids = 1;
            try put24(b, gpa, 0);
            try put(b, gpa, i16, f2dot14(s.x));
            try put(b, gpa, i16, f2dot14(s.y));
        },
        .composite => |c| {
            try b.append(gpa, 32);
            kids[0] = .{ .slot = b.items.len, .paint = c.source };
            try put24(b, gpa, 0);
            try b.append(gpa, c.mode);
            kids[1] = .{ .slot = b.items.len, .paint = c.backdrop };
            try put24(b, gpa, 0);
            n_kids = 2;
        },
    }
    if (line) |l| {
        patch24(b, l.slot, b.items.len - at);
        try colorLine(b, gpa, l.extend, l.stops);
    }
    for (kids[0..n_kids]) |k| {
        const child = try writePaint(b, gpa, k.paint.*);
        patch24(b, k.slot, child - at);
    }
    return at;
}

/// A COLR table, version 1: `bases` (sorted by glyph) with their root
/// paints and clip boxes, and a layer list. No v0 records. Caller frees.
pub fn colrV1Table(gpa: std.mem.Allocator, bases: []const V1Base, layers: []const Paint) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    try put(&b, gpa, u16, 1);
    try put(&b, gpa, u16, 0);
    try put(&b, gpa, u32, 0);
    try put(&b, gpa, u32, 0);
    try put(&b, gpa, u16, 0);
    const list_at = 34;
    const layers_at = list_at + 4 + 6 * bases.len;
    var clips: usize = 0;
    for (bases) |x| clips += @intFromBool(x.clip != null);
    const clips_at = layers_at + 4 + 4 * layers.len;
    try put(&b, gpa, u32, @intCast(list_at));
    try put(&b, gpa, u32, @intCast(layers_at));
    try put(&b, gpa, u32, if (clips > 0) @intCast(clips_at) else 0);
    try put(&b, gpa, u32, 0);
    try put(&b, gpa, u32, 0);
    std.debug.assert(b.items.len == list_at);
    try put(&b, gpa, u32, @intCast(bases.len));
    for (bases) |x| {
        try put(&b, gpa, u16, x.glyph);
        try put(&b, gpa, u32, 0);
    }
    try put(&b, gpa, u32, @intCast(layers.len));
    try b.appendNTimes(gpa, 0, 4 * layers.len);
    if (clips > 0) {
        try b.append(gpa, 1);
        try put(&b, gpa, u32, @intCast(clips));
        for (bases) |x| if (x.clip != null) {
            try put(&b, gpa, u16, x.glyph);
            try put(&b, gpa, u16, x.glyph);
            try put24(&b, gpa, 0);
        };
        var k: usize = 0;
        for (bases) |x| if (x.clip) |box| {
            patch24(&b, clips_at + 5 + 7 * k + 4, b.items.len - clips_at);
            try b.append(gpa, 1);
            for (box) |v| try put(&b, gpa, i16, v);
            k += 1;
        };
    }
    for (bases, 0..) |x, i| {
        const at = try writePaint(&b, gpa, x.paint);
        std.mem.writeInt(u32, b.items[list_at + 4 + 6 * i + 2 ..][0..4], @intCast(at - list_at), .big);
    }
    for (layers, 0..) |l, i| {
        const at = try writePaint(&b, gpa, l);
        std.mem.writeInt(u32, b.items[layers_at + 4 + 4 * i ..][0..4], @intCast(at - layers_at), .big);
    }
    return b.toOwnedSlice(gpa);
}

/// Test helper: a font with COLRv1 glyphs (caller frees), palette 0 red,
/// 1 blue. Glyph 5: the square (glyph 1) in red. Glyph 7: the triangle
/// (2) in the text's color under the square in red, as layers. Glyph 8:
/// the square moved 100 units right. Glyph 9: the square, red at its
/// left edge to blue at its right. Glyph 10: itself (a cycle). Glyph 11:
/// the square inside the triangle, blue (clipped by both). Glyph 12:
/// layers that each name two more, 40 deep. Glyph 13: the square
/// scaled 1.5× about its center (clip box -50..150).
pub fn colrV1Font(gpa: std.mem.Allocator) ![]u8 {
    const red: Paint = .{ .solid = .{ .palette = 0 } };
    const blue: Paint = .{ .solid = .{ .palette = 1 } };
    const fg: Paint = .{ .solid = .{ .palette = 0xffff } };
    const square_red: Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    const square_blue: Paint = .{ .glyph = .{ .glyph = 1, .paint = &blue } };
    const triangle_fg: Paint = .{ .glyph = .{ .glyph = 2, .paint = &fg } };
    const ramp: Paint = .{ .linear = .{ .stops = &.{ .{ .offset = 0, .palette = 0 }, .{ .offset = 1, .palette = 1 } }, .p = .{ 0, 0, 100, 0, 0, 100 } } };
    // Layer list: 0, 1 glyph 7's; 2.. the bomb's (entry i names i+1, i+2).
    var layers: [2 + 42]Paint = undefined;
    layers[0] = triangle_fg;
    layers[1] = square_red;
    for (2..44) |i| layers[i] = if (i < 42) .{ .layers = .{ .first = @intCast(i + 1), .count = 2 } } else square_red;
    const colr = try colrV1Table(gpa, &.{
        .{ .glyph = 5, .paint = square_red },
        .{ .glyph = 7, .paint = .{ .layers = .{ .first = 0, .count = 2 } } },
        .{ .glyph = 8, .paint = .{ .translate = .{ .dx = 100, .dy = 0, .paint = &square_red } } },
        .{ .glyph = 9, .paint = .{ .glyph = .{ .glyph = 1, .paint = &ramp } } },
        .{ .glyph = 10, .paint = .{ .colr_glyph = 10 } },
        .{ .glyph = 11, .paint = .{ .glyph = .{ .glyph = 2, .paint = &square_blue } } },
        .{ .glyph = 12, .paint = .{ .layers = .{ .first = 2, .count = 1 } } },
        .{ .glyph = 13, .paint = .{ .scale = .{ .sx = 1.5, .sy = 1.5, .paint = &.{ .translate = .{ .dx = -50, .dy = -50, .paint = &square_red } } } }, .clip = .{ -50, -50, 150, 150 } },
    }, &layers);
    defer gpa.free(colr);
    const cpal = try cpalTable(gpa, 2, &.{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 255 } });
    defer gpa.free(cpal);
    var t: TestFont = .{ .extra = &.{ .{ .tag = "COLR", .data = colr }, .{ .tag = "CPAL", .data = cpal } } };
    defer t.deinit();
    return gpa.dupe(u8, try t.build(true));
}
