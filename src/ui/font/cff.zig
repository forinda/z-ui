// SPDX-License-Identifier: MIT

//! CFF and CFF2 outlines: the PostScript-flavoured glyphs of OpenType
//! fonts (`.otf`, the `CFF ` and `CFF2` tables).
//!
//! A CFF table is a small file of its own: a header, INDEXes (counted
//! arrays of byte strings) and DICTs (operands then an operator, like
//! PostScript). The Top DICT says where the glyphs' charstrings are; a
//! Private DICT holds local subroutines. CID-keyed fonts have several
//! font dicts, each with its own Private DICT, and FDSelect says which a
//! glyph uses. CFF2 (variable fonts) has the same pieces with 32-bit
//! counts, no `endchar`, and `blend` to vary values between masters.
//!
//! A glyph is a Type 2 charstring: a tiny stack machine whose operators
//! draw lines and cubic Béziers relative to the current point, skip hints,
//! and call shared subroutines. `Cff.outline` runs it and emits `moveTo`,
//! `lineTo`, `cubicTo`, `close` in font units, y up; `Quadratics` turns
//! the cubics into the quadratics the rasterizer draws.
//!
//! Fonts are untrusted input: every read is bounds-checked, the operand
//! stack, subroutine nesting and the work per glyph are bounded, and a
//! malformed glyph is error.InvalidFont, never a crash.
//!
//! ponytail: seac accents (`endchar` with four operands,
//! from old Type 1 conversions) draw nothing extra; a FontMatrix other
//! than the standard 1/1000 is not applied (OpenType asks for unitsPerEm
//! to match it); the arithmetic and storage operators of CFF charstrings
//! (12 3..30: and, add, put, get, random...) are error.Unsupported:
//! implementing them is a small stack machine plus a 32-entry transient
//! array, worth it once a font needs them.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/cff,
//! .../cff2, .../cff2charstr, Adobe TN 5176 (CFF) and TN 5177 (Type 2
//! charstrings).

const std = @import("std");
const variations = @import("variations.zig");
const Point = @import("Font.zig").Point;
const cff_strings = @import("cff_strings.zig");

/// `InvalidFont`: the table or a charstring is malformed (bad offsets,
/// stack overflow, a CFF glyph without `endchar`, too many steps).
/// `Unsupported`: well-formed, but uses something we don't run (an
/// arithmetic or storage charstring operator, a charstring type other
/// than 2).
pub const Error = error{ InvalidFont, Unsupported };

/// Deepest subroutine nesting (the spec's limit).
const max_depth = 10;
/// Most operators and operands one glyph may run, subroutines included,
/// so a malicious font can't loop for long.
const max_steps = 1 << 16;

/// A counted array of byte strings: the CFF INDEX.
const Index = struct {
    table: []const u8 = &.{},
    count: u32 = 0,
    off_size: u8 = 1,
    /// Where the offset array starts.
    offsets: usize = 0,
    /// Offsets count from the byte before the data: `base + 1` is the first.
    base: usize = 0,

    /// The INDEX at `at`, and where the bytes after it start.
    fn parse(table: []const u8, at: usize, cff2: bool) Error!struct { Index, usize } {
        const count: u32 = if (cff2) be(u32, table, at) orelse return error.InvalidFont else be(u16, table, at) orelse return error.InvalidFont;
        const hdr: usize = if (cff2) 4 else 2;
        if (count == 0) return .{ .{ .table = table }, at + hdr };
        const off_size = byte(table, at + hdr) orelse return error.InvalidFont;
        if (off_size < 1 or off_size > 4) return error.InvalidFont;
        const offsets = at + hdr + 1;
        const offsets_end = @as(u64, offsets) + (@as(u64, count) + 1) * off_size;
        if (offsets_end > table.len) return error.InvalidFont;
        var idx: Index = .{ .table = table, .count = count, .off_size = off_size, .offsets = offsets, .base = @intCast(offsets_end - 1) };
        const last = idx.offset(count);
        if (idx.offset(0) != 1 or @as(u64, idx.base) + last > table.len) return error.InvalidFont;
        return .{ idx, idx.base + last };
    }

    fn offset(idx: Index, i: u32) usize {
        var v: usize = 0;
        for (idx.table[idx.offsets + @as(usize, i) * idx.off_size ..][0..idx.off_size]) |b| v = v << 8 | b;
        return v;
    }

    /// Item `i`, or null if out of range or malformed.
    fn get(idx: Index, i: u32) ?[]const u8 {
        if (i >= idx.count) return null;
        const a = idx.offset(i);
        const b = idx.offset(i + 1);
        // Within the INDEX's data (its last offset), which parse checked
        // against the table; equal offsets are an empty item.
        if (a < 1 or b < a or b > idx.offset(idx.count)) return null;
        return idx.table[idx.base + a .. idx.base + b];
    }

    /// Subroutine numbers are stored minus a bias that depends on the count.
    fn bias(idx: Index) i32 {
        return if (idx.count < 1240) 107 else if (idx.count < 33900) 1131 else 32768;
    }
};

/// The DICT entries we use (offsets from the table's start, except Subrs:
/// from its Private DICT).
const Dict = struct {
    charstrings: ?u32 = null,
    private: ?struct { size: u32, offset: u32 } = null,
    fd_array: ?u32 = null,
    fd_select: ?u32 = null,
    subrs: ?u32 = null,
    vstore: ?u32 = null,
    vsindex: u32 = 0,
    charstring_type: i32 = 2,
    charset: u32 = 0,
    encoding: u32 = 0,
    ros: bool = false,

    fn parse(d: []const u8) Error!Dict {
        var out: Dict = .{};
        var stack: [513]f64 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < d.len) {
            const b0 = d[i];
            if (b0 <= 27) { // an operator
                var op: u16 = b0;
                i += 1;
                if (b0 == 12) {
                    op = 1200 + @as(u16, byte(d, i) orelse return error.InvalidFont);
                    i += 1;
                }
                const top = stack[0..n];
                switch (op) {
                    17 => out.charstrings = try unsigned(top, 1),
                    18 => out.private = .{ .size = try unsigned(top, 2), .offset = try unsigned(top, 1) },
                    19 => out.subrs = try unsigned(top, 1),
                    22 => out.vsindex = try unsigned(top, 1),
                    24 => out.vstore = try unsigned(top, 1),
                    15 => out.charset = try unsigned(top, 1),
                    16 => out.encoding = try unsigned(top, 1),
                    1230 => out.ros = true,
                    1206 => out.charstring_type = @intFromFloat(try last(top, 1)),
                    1236 => out.fd_array = try unsigned(top, 1),
                    1237 => out.fd_select = try unsigned(top, 1),
                    else => {}, // hints, names, metrics: not ours to read
                }
                n = 0;
                continue;
            }
            if (n == stack.len) return error.InvalidFont;
            stack[n], i = try dictNumber(d, i);
            n += 1;
        }
        return out;
    }

    /// The operand `back` places from the top (1 = last), as an offset.
    fn unsigned(top: []const f64, back: usize) Error!u32 {
        const v = try last(top, back);
        if (v < 0 or v > std.math.maxInt(u32)) return error.InvalidFont;
        return @intFromFloat(v);
    }

    fn last(top: []const f64, back: usize) Error!f64 {
        if (top.len < back) return error.InvalidFont;
        return top[top.len - back];
    }
};

/// A DICT operand at `i`, and where the next starts. Reals are skipped
/// (read as 0): no entry we use is one.
fn dictNumber(d: []const u8, i: usize) Error!struct { f64, usize } {
    const b0 = d[i];
    switch (b0) {
        32...246 => return .{ @floatFromInt(@as(i32, b0) - 139), i + 1 },
        247...250 => return .{ @floatFromInt((@as(i32, b0) - 247) * 256 + (byte(d, i + 1) orelse return error.InvalidFont) + 108), i + 2 },
        251...254 => return .{ @floatFromInt(-(@as(i32, b0) - 251) * 256 - @as(i32, byte(d, i + 1) orelse return error.InvalidFont) - 108), i + 2 },
        28 => return .{ @floatFromInt(be(i16, d, i + 1) orelse return error.InvalidFont), i + 3 },
        29 => return .{ @floatFromInt(be(i32, d, i + 1) orelse return error.InvalidFont), i + 5 },
        30 => { // real: nibbles up to an 0xf
            var j = i + 1;
            while (j < d.len) : (j += 1) {
                if (d[j] & 0x0f == 0x0f or d[j] >> 4 == 0x0f) return .{ 0, j + 1 };
            }
            return error.InvalidFont;
        },
        else => return error.InvalidFont,
    }
}

/// A parsed `CFF ` or `CFF2` table: where the charstrings and subroutines
/// are. Borrows the table.
pub const Cff = struct {
    table: []const u8,
    cff2: bool,
    charstrings: Index,
    gsubrs: Index,
    /// Non-CID fonts: the one Private DICT's subrs and vsindex.
    lsubrs: Index = .{},
    vsindex: u32 = 0,
    /// CID-keyed fonts (and every CFF2): the font dicts, and the FDSelect
    /// offset (none: every glyph uses font dict 0).
    fd_array: ?Index = null,
    fd_select: ?u32 = null,
    /// CFF2: the VariationStore's offset, for the region counts `blend` needs.
    vstore: ?u32 = null,
    /// The String INDEX: the strings of SIDs from 391 on.
    strings: Index = .{},
    /// The charset (glyph → SID, or CID): 0 is ISOAdobe, 1 and 2 the
    /// expert charsets, else an offset.
    charset: u32 = 0,
    /// The built-in encoding (code → glyph): 0 is Standard Encoding, 1
    /// Expert Encoding, else an offset. CID-keyed fonts have none.
    encoding: u32 = 0,
    /// CID-keyed (the Top DICT has a ROS): the charset maps glyphs to CIDs.
    cid: bool = false,

    /// Parses a `CFF ` (version 1) or `CFF2` table.
    pub fn parse(table: []const u8) Error!Cff {
        const major = byte(table, 0) orelse return error.InvalidFont;
        const hdr_size = byte(table, 2) orelse return error.InvalidFont;
        var top: []const u8 = undefined;
        var gsubrs_at: usize = undefined;
        var strings: Index = .{};
        switch (major) {
            1 => {
                _, const top_at = try Index.parse(table, hdr_size, false); // Name INDEX
                const tops, const strings_at = try Index.parse(table, top_at, false);
                top = tops.get(0) orelse return error.InvalidFont; // OpenType: one font
                strings, gsubrs_at = try Index.parse(table, strings_at, false); // String INDEX
            },
            2 => {
                const len = be(u16, table, 3) orelse return error.InvalidFont;
                if (@as(usize, hdr_size) + len > table.len) return error.InvalidFont;
                top = table[hdr_size..][0..len];
                gsubrs_at = @as(usize, hdr_size) + len;
            },
            else => return error.Unsupported,
        }
        const cff2 = major == 2;
        const dict = try Dict.parse(top);
        if (dict.charstring_type != 2) return error.Unsupported;
        var c: Cff = .{
            .table = table,
            .cff2 = cff2,
            .gsubrs = (try Index.parse(table, gsubrs_at, cff2))[0],
            .charstrings = (try Index.parse(table, dict.charstrings orelse return error.InvalidFont, cff2))[0],
            .fd_select = dict.fd_select,
            .vstore = dict.vstore,
            .strings = strings,
            .charset = dict.charset,
            .encoding = dict.encoding,
            .cid = dict.ros,
        };
        if (dict.fd_array) |at| {
            c.fd_array = (try Index.parse(table, at, cff2))[0];
        } else if (cff2) {
            return error.InvalidFont; // CFF2 requires an FDArray
        } else if (dict.private) |p| {
            c.lsubrs, c.vsindex = try c.private(p.offset, p.size);
        }
        return c;
    }

    /// The string with SID `sid`: a standard string or the font's own.
    pub fn string(c: *const Cff, sid: u32) ?[]const u8 {
        if (sid < cff_strings.count) return cff_strings.strings[sid];
        return c.strings.get(sid - cff_strings.count);
    }

    /// Glyph `glyph`'s name (not in CID-keyed fonts).
    pub fn glyphName(c: *const Cff, glyph: u32) ?[]const u8 {
        if (c.cid) return null;
        var it = c.charsetIds();
        while (it.next()) |e| if (e[0] == glyph) return c.string(e[1]);
        return null;
    }

    /// The glyph named `name`, if the charset has it.
    pub fn glyphNamed(c: *const Cff, name: []const u8) ?u16 {
        if (c.cid) return null;
        var it = c.charsetIds();
        while (it.next()) |e| if (std.mem.eql(u8, c.string(e[1]) orelse continue, name)) return @intCast(e[0]);
        return null;
    }

    /// The glyph with CID `cid` (CID-keyed fonts).
    pub fn glyphForCid(c: *const Cff, cid: u32) ?u16 {
        if (!c.cid) return null;
        var it = c.charsetIds();
        while (it.next()) |e| if (e[1] == cid) return @intCast(e[0]);
        return null;
    }

    /// Each CID's glyph (0: none), for CIDs up to the charset's largest
    /// below 65536, allocated with `a`; empty unless the font is
    /// CID-keyed. For lookups per glyph: `glyphForCid` walks the charset.
    pub fn cidTable(c: *const Cff, a: std.mem.Allocator) error{OutOfMemory}![]u16 {
        if (!c.cid) return &.{};
        var top: u32 = 0;
        var it = c.charsetIds();
        while (it.next()) |e| if (e[1] < 1 << 16) {
            top = @max(top, e[1]);
        };
        const t = try a.alloc(u16, top + 1);
        @memset(t, 0);
        it = c.charsetIds();
        while (it.next()) |e| if (e[1] < t.len and t[e[1]] == 0) {
            t[e[1]] = @intCast(e[0]);
        };
        return t;
    }

    fn glyphForSid(c: *const Cff, sid: u32) ?u16 {
        var it = c.charsetIds();
        while (it.next()) |e| if (e[1] == sid) return @intCast(e[0]);
        return null;
    }

    /// `g` if the CharStrings INDEX has it (an encoding may name more
    /// glyphs than there are), else null.
    fn glyphIn(c: *const Cff, g: usize) ?u16 {
        return if (g < c.charstrings.count) @intCast(g) else null;
    }

    /// The glyph the font's built-in encoding gives `code`.
    /// ponytail: Expert Encoding (predefined encoding 1) gives nothing;
    /// only old expert fonts use it.
    pub fn glyphForCode(c: *const Cff, code: u8) ?u16 {
        if (c.cid or c.cff2) return null;
        switch (c.encoding) {
            0 => {
                const sid = cff_strings.standard_encoding[code];
                return if (sid == 0) null else c.glyphForSid(sid);
            },
            1 => return null,
            else => {},
        }
        const t = c.table;
        const at: usize = c.encoding;
        const format = byte(t, at) orelse return null;
        const n = byte(t, at + 1) orelse return null;
        var sups_at: usize = undefined;
        switch (format & 0x7f) {
            0 => {
                for (0..n) |i| if ((byte(t, at + 2 + i) orelse return null) == code) return c.glyphIn(i + 1);
                sups_at = at + 2 + n;
            },
            1 => {
                var glyph: usize = 1;
                for (0..n) |i| {
                    const first = byte(t, at + 2 + 2 * i) orelse return null;
                    const left = byte(t, at + 3 + 2 * i) orelse return null;
                    if (code >= first and code <= @as(u16, first) + left) return c.glyphIn(glyph + code - first);
                    glyph += @as(usize, left) + 1;
                }
                sups_at = at + 2 + 2 * @as(usize, n);
            },
            else => return null,
        }
        if (format & 0x80 == 0) return null;
        // Supplements: more codes, each for a glyph by its SID.
        const sups = byte(t, sups_at) orelse return null;
        for (0..sups) |i| {
            const rec = sups_at + 1 + 3 * i;
            if ((byte(t, rec) orelse return null) != code) continue;
            return c.glyphForSid(be(u16, t, rec + 1) orelse return null);
        }
        return null;
    }

    /// Each glyph's SID (or CID) in the charset, from glyph 0.
    fn charsetIds(c: *const Cff) CharsetIds {
        const format: u8 = if (c.charset > 2) byte(c.table, c.charset) orelse 0xff else 0;
        return .{ .c = c, .format = format, .i = @as(usize, c.charset) + 1 };
    }

    const CharsetIds = struct {
        c: *const Cff,
        format: u8,
        /// Where the next entry is read.
        i: usize,
        glyph: u32 = 0,
        /// In a range: the next id, and how many are left.
        id: u32 = 0,
        left: u32 = 0,

        fn next(it: *CharsetIds) ?struct { u32, u32 } {
            const g = it.glyph;
            if (g >= it.c.charstrings.count or it.c.cff2) return null;
            it.glyph += 1;
            if (g == 0) return .{ 0, 0 }; // .notdef
            const t = it.c.table;
            switch (it.c.charset) {
                0 => return .{ g, g }, // ISOAdobe: glyph i is SID i
                1, 2 => return null, // ponytail: the expert charsets, for old expert fonts
                else => {},
            }
            switch (it.format) {
                0 => {
                    const id = be(u16, t, it.i) orelse return null;
                    it.i += 2;
                    return .{ g, id };
                },
                1, 2 => {
                    if (it.left == 0) {
                        it.id = be(u16, t, it.i) orelse return null;
                        const n: u32 = if (it.format == 1) byte(t, it.i + 2) orelse return null else be(u16, t, it.i + 2) orelse return null;
                        it.left = n + 1;
                        it.i += if (it.format == 1) 3 else 4;
                    }
                    it.left -= 1;
                    it.id += 1;
                    return .{ g, it.id - 1 };
                },
                else => return null,
            }
        }
    };

    /// The subrs and vsindex of the Private DICT at `offset`.
    fn private(c: *const Cff, offset: u32, size: u32) Error!struct { Index, u32 } {
        if (@as(u64, offset) + size > c.table.len) return error.InvalidFont;
        const d = try Dict.parse(c.table[offset..][0..size]);
        const subrs_at = @as(u64, offset) + (d.subrs orelse return .{ .{}, d.vsindex });
        if (subrs_at > c.table.len) return error.InvalidFont;
        const subrs = (try Index.parse(c.table, @intCast(subrs_at), c.cff2))[0];
        return .{ subrs, d.vsindex };
    }

    /// The local subrs and vsindex glyph `glyph` uses.
    fn localFor(c: *const Cff, glyph: u16) Error!struct { Index, u32 } {
        const fds = c.fd_array orelse return .{ c.lsubrs, c.vsindex };
        const fd = if (c.fd_select) |at| try c.selectFd(at, glyph) else 0;
        const d = try Dict.parse(fds.get(fd) orelse return error.InvalidFont);
        const p = d.private orelse return .{ .{}, 0 };
        return c.private(p.offset, p.size);
    }

    /// FDSelect: the font dict of `glyph` (formats 0, 3 and CFF2's 4).
    fn selectFd(c: *const Cff, at: u32, glyph: u16) Error!u32 {
        const t = c.table;
        switch (byte(t, at) orelse return error.InvalidFont) {
            0 => return byte(t, @as(usize, at) + 1 + glyph) orelse error.InvalidFont,
            3, 4 => |format| {
                const wide = format == 4; // u32 counts and glyphs, u16 font dicts
                const n: u32 = if (wide) be(u32, t, @as(usize, at) + 1) orelse return error.InvalidFont else be(u16, t, @as(usize, at) + 1) orelse return error.InvalidFont;
                const ranges: usize = @as(usize, at) + if (wide) @as(usize, 5) else 3;
                const rec: usize = if (wide) 6 else 3;
                // The ranges and their sentinel must fit, so the search's
                // offsets can't overflow (on 32-bit targets either).
                const sentinel: u64 = if (wide) 4 else 2;
                if (@as(u64, ranges) + @as(u64, n) * rec + sentinel > t.len) return error.InvalidFont;
                // Binary search for the last range starting at or before glyph.
                var lo: u32 = 0;
                var hi: u32 = n;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const first: u32 = if (wide) be(u32, t, ranges + mid * rec) orelse return error.InvalidFont else be(u16, t, ranges + mid * rec) orelse return error.InvalidFont;
                    if (first <= glyph) lo = mid + 1 else hi = mid;
                }
                if (lo == 0) return error.InvalidFont;
                const r = ranges + (lo - 1) * rec;
                // The glyph must come before the next range (or the sentinel).
                const next: u32 = if (wide) be(u32, t, r + rec) orelse return error.InvalidFont else be(u16, t, r + rec) orelse return error.InvalidFont;
                if (glyph >= next) return error.InvalidFont;
                return if (wide) be(u16, t, r + 4) orelse error.InvalidFont else byte(t, r + 2) orelse error.InvalidFont;
            },
            else => return error.InvalidFont,
        }
    }

    /// CFF2: how many regions item variation data `vsindex` blends, which
    /// is how many deltas follow each blended value; their scalars at
    /// `coords` into `scalars`.
    fn regions(c: *const Cff, vsindex: u32, coords: *const variations.Coords, scalars: []f32) Error!u32 {
        const at: usize = c.vstore orelse return error.InvalidFont;
        const len = be(u16, c.table, at) orelse return error.InvalidFont;
        // Only the store's own bytes, as long as it says it is.
        if (@as(u64, at) + 2 + len > c.table.len) return error.InvalidFont;
        const t = c.table[at + 2 ..][0..len];
        if (be(u16, t, 0) != 1) return error.InvalidFont; // format 1
        const count = be(u16, t, 6) orelse return error.InvalidFont;
        if (vsindex >= count) return error.InvalidFont;
        const data = be(u32, t, 8 + 4 * @as(usize, vsindex)) orelse return error.InvalidFont;
        if (@as(u64, data) + 6 > t.len) return error.InvalidFont;
        const n = be(u16, t, @as(usize, @intCast(data)) + 4) orelse return error.InvalidFont;
        // Its region indexes inside the store: malformed data isn't a
        // blend of zeros.
        if (@as(u64, data) + 6 + 2 * @as(u64, n) > t.len) return error.InvalidFont;
        // A count no blend could use (past the stack) is caught by blend.
        if (n <= scalars.len) {
            const store: variations.Store = .{ .t = t };
            // Null now only past the work budget: no variation.
            if (store.scalars(coords, @intCast(vsindex), scalars) == null) @memset(scalars[0..n], 0);
        }
        return n;
    }

    /// Runs glyph `glyph`'s charstring, emitting its contours to `pen`:
    /// `moveTo(p)`, `lineTo(p)`, `cubicTo(c1, c2, p)`, `close()`, in font
    /// units, y up. Out-of-range glyphs draw nothing. A CFF (not CFF2)
    /// charstring must end with `endchar`, else `InvalidFont`.
    pub fn outline(c: *const Cff, glyph: u16, pen: anytype) Error!void {
        const zero: variations.Coords = @splat(0);
        return c.outlineAt(glyph, &zero, pen);
    }

    /// `outline` of a variable font's instance (CFF2: `blend` at
    /// `coords`, normalized as `variations.normalize` gives them).
    pub fn outlineAt(c: *const Cff, glyph: u16, coords: *const variations.Coords, pen: anytype) Error!void {
        const cs = c.charstrings.get(glyph) orelse return;
        const lsubrs, const vsindex = try c.localFor(glyph);
        var m: Machine(@TypeOf(pen)) = .{ .cff = c, .pen = pen, .lsubrs = lsubrs, .max_stack = if (c.cff2) 513 else 48, .coords = coords };
        if (c.cff2) m.regions = c.regions(vsindex, coords, &m.scalars) catch null;
        const ended = try m.run(cs, 0);
        if (!c.cff2 and !ended) return error.InvalidFont;
        m.closePath();
    }
};

/// The Type 2 charstring interpreter for one glyph.
fn Machine(comptime Pen: type) type {
    return struct {
        const M = @This();

        cff: *const Cff,
        pen: Pen,
        lsubrs: Index,
        max_stack: usize,
        /// CFF2: deltas per blended value (null: no variation store).
        regions: ?u32 = null,
        /// CFF2: the instance's coordinates, and the scalar of each of
        /// the current item variation data's regions at them.
        coords: *const variations.Coords,
        scalars: [512]f32 = @splat(0),
        stack: [513]f32 = undefined,
        n: usize = 0,
        x: f32 = 0,
        y: f32 = 0,
        open: bool = false,
        stems: u32 = 0,
        steps: u32 = 0,
        /// CFF2: a vsindex or a blend seen. The spec allows one vsindex,
        /// before any blend: so the regions are weighed at most twice.
        varied: bool = false,

        /// Runs `code`; true when the glyph ended (`endchar`).
        fn run(m: *M, code: []const u8, depth: u32) Error!bool {
            if (depth > max_depth) return error.InvalidFont;
            var i: usize = 0;
            while (i < code.len) {
                m.steps += 1;
                if (m.steps > max_steps) return error.InvalidFont;
                const b0 = code[i];
                if (b0 >= 32 or b0 == 28) { // a number
                    if (m.n == m.max_stack) return error.InvalidFont;
                    m.stack[m.n], i = try number(code, i);
                    m.n += 1;
                    continue;
                }
                i += 1;
                const s = m.stack[0..m.n];
                switch (b0) {
                    1, 3, 18, 23 => m.stems += @intCast(s.len / 2), // hstem, vstem, hstemhm, vstemhm
                    19, 20 => { // hintmask, cntrmask: operands are an implied vstem
                        m.stems += @intCast(s.len / 2);
                        i += (m.stems + 7) / 8;
                        if (i > code.len) return error.InvalidFont;
                    },
                    21 => { // rmoveto (a leading width is ignored)
                        if (s.len < 2) return error.InvalidFont;
                        m.moveTo(s[s.len - 2], s[s.len - 1]);
                    },
                    22 => m.moveTo(try lastOf(s), 0), // hmoveto
                    4 => m.moveTo(0, try lastOf(s)), // vmoveto
                    5 => { // rlineto
                        if (s.len < 2 or s.len % 2 != 0) return error.InvalidFont;
                        var k: usize = 0;
                        while (k < s.len) : (k += 2) m.line(s[k], s[k + 1]);
                    },
                    6, 7 => { // hlineto, vlineto: alternating
                        if (s.len < 1) return error.InvalidFont;
                        var horizontal = b0 == 6;
                        for (s) |d| {
                            if (horizontal) m.line(d, 0) else m.line(0, d);
                            horizontal = !horizontal;
                        }
                    },
                    8 => { // rrcurveto
                        if (s.len < 6 or s.len % 6 != 0) return error.InvalidFont;
                        var k: usize = 0;
                        while (k < s.len) : (k += 6) m.curve(s[k..][0..6].*);
                    },
                    24 => { // rcurveline: curves, then a line
                        if (s.len < 8 or (s.len - 2) % 6 != 0) return error.InvalidFont;
                        var k: usize = 0;
                        while (k < s.len - 2) : (k += 6) m.curve(s[k..][0..6].*);
                        m.line(s[k], s[k + 1]);
                    },
                    25 => { // rlinecurve: lines, then a curve
                        if (s.len < 8 or (s.len - 6) % 2 != 0) return error.InvalidFont;
                        var k: usize = 0;
                        while (k < s.len - 6) : (k += 2) m.line(s[k], s[k + 1]);
                        m.curve(s[k..][0..6].*);
                    },
                    26, 27 => { // vvcurveto, hhcurveto: an odd count leads with the other axis
                        const vertical = b0 == 26;
                        var k: usize = s.len % 4;
                        if (k > 1 or s.len < 4) return error.InvalidFont;
                        var first: f32 = if (k == 1) s[0] else 0;
                        while (k < s.len) : (k += 4) {
                            const d = s[k..][0..4];
                            if (vertical) {
                                m.curve(.{ first, d[0], d[1], d[2], 0, d[3] });
                            } else m.curve(.{ d[0], first, d[1], d[2], d[3], 0 });
                            first = 0;
                        }
                    },
                    30, 31 => { // vhcurveto, hvcurveto: alternating, a 5th value on the last
                        if (s.len < 4 or s.len % 4 > 1) return error.InvalidFont;
                        var horizontal = b0 == 31;
                        var k: usize = 0;
                        while (s.len - k >= 4) : (k += 4) {
                            const d = s[k..][0..4];
                            const extra: f32 = if (s.len - k == 5) s[k + 4] else 0;
                            if (horizontal) {
                                m.curve(.{ d[0], 0, d[1], d[2], extra, d[3] });
                            } else m.curve(.{ 0, d[0], d[1], d[2], d[3], extra });
                            horizontal = !horizontal;
                        }
                    },
                    10, 29 => { // callsubr, callgsubr
                        const subrs = if (b0 == 10) m.lsubrs else m.cff.gsubrs;
                        const v = try lastOf(s);
                        m.n -= 1;
                        if (@abs(v) > 1 << 30) return error.InvalidFont;
                        const k = @as(i64, @intFromFloat(v)) + subrs.bias();
                        if (k < 0 or k > std.math.maxInt(u32)) return error.InvalidFont;
                        const sub = subrs.get(@intCast(k)) orelse return error.InvalidFont;
                        if (try m.run(sub, depth + 1)) return true;
                        continue; // the stack carries across calls
                    },
                    11 => { // return
                        if (m.cff.cff2) return error.InvalidFont;
                        return false;
                    },
                    14 => { // endchar
                        if (m.cff.cff2) return error.InvalidFont;
                        return true;
                    },
                    15 => { // vsindex (CFF2)
                        if (!m.cff.cff2 or m.varied) return error.InvalidFont;
                        m.varied = true;
                        const v = try lastOf(s);
                        if (v < 0 or v > 0xffff) return error.InvalidFont;
                        m.regions = m.cff.regions(@intFromFloat(v), m.coords, &m.scalars) catch return error.InvalidFont;
                    },
                    16 => { // blend (CFF2): each default plus its deltas times the regions' scalars
                        if (!m.cff.cff2) return error.InvalidFont;
                        const k = m.regions orelse return error.InvalidFont;
                        m.varied = true;
                        const count_f = try lastOf(s);
                        if (count_f < 0 or count_f > 513) return error.InvalidFont;
                        const count: usize = @intFromFloat(count_f);
                        const used = count * (@as(usize, k) + 1);
                        if (used > s.len - 1) return error.InvalidFont;
                        const base = s.len - 1 - used;
                        const deltas = s[base + count ..][0 .. count * k];
                        for (s[base..][0..count], 0..) |*v, j| {
                            for (deltas[j * k ..][0..k], m.scalars[0..k]) |dv, sc| v.* += dv * sc;
                        }
                        m.n = base + count;
                        continue; // the blended values stay as operands
                    },
                    12 => {
                        const op = byte(code, i) orelse return error.InvalidFont;
                        i += 1;
                        try m.flex(op, s);
                    },
                    else => return error.InvalidFont, // reserved
                }
                m.n = 0;
            }
            return false;
        }

        /// The escaped operators: the flex family (12 34..37), two curves drawn
        /// as curves, and dotsection (12 0).
        fn flex(m: *M, op: u8, s: []const f32) Error!void {
            switch (op) {
                35 => { // flex: dx1 dy1 ... dx6 dy6 fd
                    if (s.len != 13) return error.InvalidFont;
                    m.curve(s[0..6].*);
                    m.curve(s[6..12].*);
                },
                34 => { // hflex: dx1 dx2 dy2 dx3 dx4 dx5 dx6
                    if (s.len != 7) return error.InvalidFont;
                    m.curve(.{ s[0], 0, s[1], s[2], s[3], 0 });
                    m.curve(.{ s[4], 0, s[5], -s[2], s[6], 0 });
                },
                36 => { // hflex1: dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6
                    if (s.len != 9) return error.InvalidFont;
                    m.curve(.{ s[0], s[1], s[2], s[3], s[4], 0 });
                    m.curve(.{ s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]) });
                },
                37 => { // flex1: dx1 dy1 ... dx5 dy5 d6; the last point returns on one axis
                    if (s.len != 11) return error.InvalidFont;
                    var dx: f32 = 0;
                    var dy: f32 = 0;
                    var k: usize = 0;
                    while (k < 10) : (k += 2) {
                        dx += s[k];
                        dy += s[k + 1];
                    }
                    m.curve(s[0..6].*);
                    if (@abs(dx) > @abs(dy)) {
                        m.curve(.{ s[6], s[7], s[8], s[9], s[10], -dy });
                    } else m.curve(.{ s[6], s[7], s[8], s[9], -dx, s[10] });
                },
                0 => if (m.cff.cff2) return error.InvalidFont, // dotsection: deprecated, a no-op
                // The arithmetic and storage operators (and, add, put,
                // random...): valid in CFF, gone from CFF2, unused by
                // fonts made this century.
                else => return error.Unsupported,
            }
        }

        fn moveTo(m: *M, dx: f32, dy: f32) void {
            m.closePath();
            m.x += dx;
            m.y += dy;
            m.pen.moveTo(.{ .x = m.x, .y = m.y });
            m.open = true;
        }

        /// Drawing before any move starts a contour where the pen is.
        fn begin(m: *M) void {
            if (m.open) return;
            m.pen.moveTo(.{ .x = m.x, .y = m.y });
            m.open = true;
        }

        fn line(m: *M, dx: f32, dy: f32) void {
            m.begin();
            m.x += dx;
            m.y += dy;
            m.pen.lineTo(.{ .x = m.x, .y = m.y });
        }

        /// A cubic from relative steps: to the first control point, the
        /// second, then the end.
        fn curve(m: *M, d: [6]f32) void {
            m.begin();
            const c1: Point = .{ .x = m.x + d[0], .y = m.y + d[1] };
            const c2: Point = .{ .x = c1.x + d[2], .y = c1.y + d[3] };
            m.x = c2.x + d[4];
            m.y = c2.y + d[5];
            m.pen.cubicTo(c1, c2, .{ .x = m.x, .y = m.y });
        }

        fn closePath(m: *M) void {
            if (!m.open) return;
            m.pen.close();
            m.open = false;
        }
    };
}

fn lastOf(s: []const f32) Error!f32 {
    if (s.len == 0) return error.InvalidFont;
    return s[s.len - 1];
}

/// A charstring operand at `i`, and where the next starts.
fn number(code: []const u8, i: usize) Error!struct { f32, usize } {
    const b0 = code[i];
    switch (b0) {
        32...246 => return .{ @floatFromInt(@as(i32, b0) - 139), i + 1 },
        247...250 => return .{ @floatFromInt((@as(i32, b0) - 247) * 256 + (byte(code, i + 1) orelse return error.InvalidFont) + 108), i + 2 },
        251...254 => return .{ @floatFromInt(-(@as(i32, b0) - 251) * 256 - @as(i32, byte(code, i + 1) orelse return error.InvalidFont) - 108), i + 2 },
        28 => return .{ @floatFromInt(be(i16, code, i + 1) orelse return error.InvalidFont), i + 3 },
        255 => { // 16.16 fixed
            const v = be(i32, code, i + 1) orelse return error.InvalidFont;
            return .{ @as(f32, @floatFromInt(v)) / 65536, i + 5 };
        },
        else => unreachable, // operators are handled by the caller
    }
}

/// Adapts a pen with `cubicTo` to a sink with `quadTo` (the rasterizer's,
/// the font tests'): each cubic becomes a few quadratics, as many as keep
/// them within `tolerance` font units of it, up to 16. Best effort past
/// that: only a curve spanning tens of thousands of units (far beyond a
/// glyph's em) needs more, and stays within about 1.5 units with 16.
pub fn Quadratics(comptime Sink: type) type {
    return struct {
        const Q = @This();
        /// A fiftieth of a pixel at 100 px per 1000-unit em.
        const tolerance = 0.2;

        sink: Sink,
        cur: Point = .{ .x = 0, .y = 0 },

        /// Starts a contour at `p` (font units, y up), the current point.
        pub fn moveTo(q: *Q, p: Point) void {
            q.cur = p;
            q.sink.moveTo(p);
        }
        /// A line from the current point to `p`, the new current point.
        pub fn lineTo(q: *Q, p: Point) void {
            q.cur = p;
            q.sink.lineTo(p);
        }
        /// Closes the contour (back to its start); the sink draws the line.
        pub fn close(q: *Q) void {
            q.sink.close();
        }
        /// A cubic from the current point through controls `c1`, `c2` to
        /// `p`, sent to the sink as quadratics; `p` is the new current point.
        pub fn cubicTo(q: *Q, c1: Point, c2: Point, p: Point) void {
            const p0 = q.cur;
            // A single quadratic is off by at most sqrt(3)/36 * |p3 - 3 c2 +
            // 3 c1 - p0|; splitting into n pieces divides that by n^3.
            const ex = p.x - 3 * c2.x + 3 * c1.x - p0.x;
            const ey = p.y - 3 * c2.y + 3 * c1.y - p0.y;
            const err = @sqrt(3.0) / 36.0 * @sqrt(ex * ex + ey * ey);
            const pieces: u32 = if (!(err > tolerance)) 1 else @intFromFloat(@min(16, @ceil(std.math.cbrt(err / tolerance))));
            const n: f32 = @floatFromInt(pieces);
            var prev = p0;
            var prev_d = deriv(p0, c1, c2, p, 0);
            for (1..pieces + 1) |k| {
                const t: f32 = @as(f32, @floatFromInt(k)) / n;
                const end = if (k == pieces) p else at(p0, c1, c2, p, t);
                const d = deriv(p0, c1, c2, p, t);
                // The piece's own cubic control points, then the quadratic
                // whose control point is the average of the two tangents'.
                const h = 1 / (3 * n);
                const a: Point = .{ .x = prev.x + prev_d.x * h, .y = prev.y + prev_d.y * h };
                const b: Point = .{ .x = end.x - d.x * h, .y = end.y - d.y * h };
                const ctrl: Point = .{
                    .x = (3 * (a.x + b.x) - prev.x - end.x) / 4,
                    .y = (3 * (a.y + b.y) - prev.y - end.y) / 4,
                };
                q.sink.quadTo(ctrl, end);
                prev = end;
                prev_d = d;
            }
            q.cur = p;
        }

        fn at(p0: Point, c1: Point, c2: Point, p3: Point, t: f32) Point {
            const u = 1 - t;
            const w0 = u * u * u;
            const w1 = 3 * u * u * t;
            const w2 = 3 * u * t * t;
            const w3 = t * t * t;
            return .{ .x = w0 * p0.x + w1 * c1.x + w2 * c2.x + w3 * p3.x, .y = w0 * p0.y + w1 * c1.y + w2 * c2.y + w3 * p3.y };
        }

        fn deriv(p0: Point, c1: Point, c2: Point, p3: Point, t: f32) Point {
            const u = 1 - t;
            const w0 = 3 * u * u;
            const w1 = 6 * u * t;
            const w2 = 3 * t * t;
            return .{
                .x = w0 * (c1.x - p0.x) + w1 * (c2.x - c1.x) + w2 * (p3.x - c2.x),
                .y = w0 * (c1.y - p0.y) + w1 * (c2.y - c1.y) + w2 * (p3.y - c2.y),
            };
        }
    };
}

fn byte(d: []const u8, off: usize) ?u8 {
    return if (off < d.len) d[off] else null;
}

fn be(comptime T: type, d: []const u8, off: usize) ?T {
    const n = @sizeOf(T);
    if (off > d.len or d.len - off < n) return null;
    return std.mem.readInt(T, d[off..][0..n], .big);
}

const testing = std.testing;

/// Test helper: assembles a charstring from text, "100 0 rmoveto 50
/// hlineto endchar": integers (encoded with `28`, a 16-bit number),
/// decimals (`255`, 16.16 fixed), operator names, and `#hh` raw bytes
/// (hint masks).
fn asm_(comptime text: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |tok| {
            if (tok[0] == '#') {
                out = out ++ [_]u8{std.fmt.parseInt(u8, tok[1..], 16) catch unreachable};
            } else if (std.mem.indexOfScalar(u8, tok, '.') != null) {
                const v: f64 = std.fmt.parseFloat(f64, tok) catch unreachable;
                const fixed: i32 = @intFromFloat(v * 65536);
                out = out ++ [_]u8{255} ++ std.mem.toBytes(std.mem.nativeToBig(i32, fixed));
            } else if (std.fmt.parseInt(i16, tok, 10)) |v| {
                out = out ++ [_]u8{28} ++ std.mem.toBytes(std.mem.nativeToBig(i16, v));
            } else |_| {
                out = out ++ opBytes(tok);
            }
        }
        const final = out;
        break :blk final;
    };
}

fn opBytes(comptime name: []const u8) []const u8 {
    const ops = .{
        .{ "hstem", 1 },      .{ "vstem", 3 },      .{ "vmoveto", 4 },     .{ "rlineto", 5 },
        .{ "hlineto", 6 },    .{ "vlineto", 7 },    .{ "rrcurveto", 8 },   .{ "callsubr", 10 },
        .{ "return", 11 },    .{ "endchar", 14 },   .{ "vsindex", 15 },    .{ "blend", 16 },
        .{ "hstemhm", 18 },   .{ "hintmask", 19 },  .{ "cntrmask", 20 },   .{ "rmoveto", 21 },
        .{ "hmoveto", 22 },   .{ "vstemhm", 23 },   .{ "rcurveline", 24 }, .{ "rlinecurve", 25 },
        .{ "vvcurveto", 26 }, .{ "hhcurveto", 27 }, .{ "callgsubr", 29 },  .{ "vhcurveto", 30 },
        .{ "hvcurveto", 31 },
    };
    const escaped = .{ .{ "dotsection", 0 }, .{ "hflex", 34 }, .{ "flex", 35 }, .{ "hflex1", 36 }, .{ "flex1", 37 }, .{ "and", 3 } };
    for (ops) |o| if (std.mem.eql(u8, o[0], name)) return &[_]u8{o[1]};
    for (escaped) |o| if (std.mem.eql(u8, o[0], name)) return &[_]u8{ 12, o[1] };
    @compileError("unknown operator " ++ name);
}

/// Test helper: builds CFF and CFF2 tables.
const Builder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(b: *Builder) void {
        b.buf.deinit(testing.allocator);
    }
    fn bytes(b: *Builder, s: []const u8) !void {
        try b.buf.appendSlice(testing.allocator, s);
    }
    fn int(b: *Builder, comptime T: type, v: T) !void {
        try b.bytes(&std.mem.toBytes(std.mem.nativeToBig(T, v)));
    }
    /// An INDEX (CFF2: 32-bit count) with the smallest offset size.
    fn index(b: *Builder, items: []const []const u8, cff2: bool) !void {
        if (cff2) try b.int(u32, @intCast(items.len)) else try b.int(u16, @intCast(items.len));
        if (items.len == 0) return;
        var total: usize = 1;
        for (items) |it| total += it.len;
        const off_size: u8 = if (total <= 0xff) 1 else if (total <= 0xffff) 2 else 4;
        try b.bytes(&.{off_size});
        var off: u32 = 1;
        for (0..items.len + 1) |i| {
            switch (off_size) {
                1 => try b.bytes(&.{@intCast(off)}),
                2 => try b.int(u16, @intCast(off)),
                else => try b.int(u32, off),
            }
            if (i < items.len) off += @intCast(items[i].len);
        }
        for (items) |it| try b.bytes(it);
    }
};

/// A DICT number in the 5-byte form (29), so offsets can be patched in
/// without changing a DICT's length.
fn dictInt(v: i32) [5]u8 {
    return [_]u8{29} ++ std.mem.toBytes(std.mem.nativeToBig(i32, v));
}

/// Test helper: a CFF table (version 1). With `fds`, a CID-keyed font:
/// font dict `i` has local subrs `fds[i]`, glyph `g` uses font dict
/// `select[g]` (FDSelect format 3).
const Cff1 = struct {
    charstrings: []const []const u8,
    gsubrs: []const []const u8 = &.{},
    lsubrs: []const []const u8 = &.{},
    fds: ?[]const []const []const u8 = null,
    select: []const u8 = &.{},
    /// FDSelect format: 0 (a font dict per glyph), 3 or 4 (ranges).
    select_format: u8 = 3,
    /// The String INDEX: SIDs from 391 on.
    strings: []const []const u8 = &.{},
    /// A charset's bytes (format first); none: the ISOAdobe charset.
    charset: []const u8 = &.{},
    /// An encoding's bytes (format first); none: Standard Encoding.
    encoding: []const u8 = &.{},

    fn build(s: Cff1) ![]u8 {
        // Offsets are written in the fixed-length form, so the first pass
        // finds them and the second writes them.
        var offs: [5]i32 = .{ 0, 0, 0, 0, 0 }; // CharStrings, Private or FDArray, FDSelect, charset, Encoding
        for (0..2) |pass| {
            var b: Builder = .{};
            errdefer b.deinit();
            try b.bytes(&.{ 1, 0, 4, 4 }); // version 1.0, header size, offSize
            try b.index(&.{"Test"}, false);
            const cid = dictInt(0) ++ dictInt(0) ++ dictInt(0) ++ [_]u8{ 12, 30 } ++ // ROS
                dictInt(offs[1]) ++ [_]u8{ 12, 36 } ++ // FDArray
                dictInt(offs[2]) ++ [_]u8{ 12, 37 } ++ // FDSelect
                dictInt(offs[0]) ++ [_]u8{17} ++ // CharStrings
                dictInt(offs[3]) ++ [_]u8{15}; // charset
            const plain = dictInt(6) ++ dictInt(offs[1]) ++ [_]u8{18} ++ // Private
                dictInt(offs[0]) ++ [_]u8{17} ++ // CharStrings
                dictInt(offs[3]) ++ [_]u8{15} ++ // charset
                dictInt(offs[4]) ++ [_]u8{16}; // Encoding
            try b.index(&.{if (s.fds != null) &cid else &plain}, false);
            try b.index(s.strings, false);
            try b.index(s.gsubrs, false);
            offs[0] = @intCast(b.buf.items.len);
            try b.index(s.charstrings, false);
            if (s.fds) |fds| {
                // Private DICTs, each followed by its subrs, then the
                // FDArray pointing at them, then FDSelect.
                var privs: [8]i32 = undefined;
                for (fds, 0..) |subrs, i| {
                    privs[i] = @intCast(b.buf.items.len);
                    try b.bytes(&(dictInt(6) ++ [_]u8{19}));
                    try b.index(subrs, false);
                }
                var dicts: [8][11]u8 = undefined;
                var items: [8][]const u8 = undefined;
                for (0..fds.len) |i| {
                    dicts[i] = dictInt(6) ++ dictInt(privs[i]) ++ [_]u8{18};
                    items[i] = &dicts[i];
                }
                offs[1] = @intCast(b.buf.items.len);
                try b.index(items[0..fds.len], false);
                offs[2] = @intCast(b.buf.items.len);
                try b.bytes(&.{s.select_format});
                if (s.select_format == 0) {
                    try b.bytes(s.select);
                } else {
                    // Formats 3 and 4: a range per run of equal font dicts
                    // (format 4: 32-bit glyphs and counts, 16-bit dicts).
                    const wide = s.select_format == 4;
                    var ranges: u32 = 0;
                    for (s.select, 0..) |fd, g| {
                        if (g == 0 or s.select[g - 1] != fd) ranges += 1;
                    }
                    if (wide) try b.int(u32, ranges) else try b.int(u16, @intCast(ranges));
                    for (s.select, 0..) |fd, g| {
                        if (g != 0 and s.select[g - 1] == fd) continue;
                        if (wide) try b.int(u32, @intCast(g)) else try b.int(u16, @intCast(g));
                        if (wide) try b.int(u16, fd) else try b.bytes(&.{fd});
                    }
                    // Sentinel.
                    if (wide) try b.int(u32, @intCast(s.select.len)) else try b.int(u16, @intCast(s.select.len));
                }
            } else {
                offs[1] = @intCast(b.buf.items.len);
                try b.bytes(&(dictInt(6) ++ [_]u8{19})); // Subrs, right after
                try b.index(s.lsubrs, false);
            }
            if (s.charset.len > 0) {
                offs[3] = @intCast(b.buf.items.len);
                try b.bytes(s.charset);
            }
            if (s.encoding.len > 0) {
                offs[4] = @intCast(b.buf.items.len);
                try b.bytes(s.encoding);
            }
            if (pass == 1) return b.buf.toOwnedSlice(testing.allocator);
            b.deinit();
        }
        unreachable;
    }
};

/// Test helper: a CFF2 table with one font dict, its local subrs, and a
/// variation store whose item variation data `vsindex` has `regions[vsindex]`
/// regions.
const Cff2 = struct {
    charstrings: []const []const u8,
    gsubrs: []const []const u8 = &.{},
    lsubrs: []const []const u8 = &.{},
    regions: []const u16 = &.{2},
    /// Declare the variation store shorter than its header.
    short_store: bool = false,

    fn build(s: Cff2) ![]u8 {
        var offs: [3]i32 = .{ 0, 0, 0 };
        for (0..2) |pass| {
            var b: Builder = .{};
            errdefer b.deinit();
            const top = dictInt(offs[0]) ++ [_]u8{17} ++ // CharStrings
                dictInt(offs[1]) ++ [_]u8{ 12, 36 } ++ // FDArray
                dictInt(offs[2]) ++ [_]u8{24}; // VariationStore
            try b.bytes(&.{ 2, 0, 5 });
            try b.int(u16, top.len);
            try b.bytes(&top);
            try b.index(s.gsubrs, true);
            offs[2] = @intCast(b.buf.items.len);
            // VariationStore: length, then an ItemVariationStore: header,
            // item variation data (each with its region indexes), then a
            // region list with as many regions as the largest count, one
            // axis each.
            var max_regions: u16 = 0;
            for (s.regions) |r| max_regions = @max(max_regions, r);
            var data_len: usize = 0;
            for (s.regions) |r| data_len += 6 + 2 * @as(usize, r);
            const header = 8 + 4 * s.regions.len;
            const list_at = header + data_len;
            const ivs_len: usize = list_at + 4 + 6 * @as(usize, max_regions);
            try b.int(u16, if (s.short_store) 4 else @intCast(ivs_len));
            try b.int(u16, 1); // format
            try b.int(u32, @intCast(list_at)); // regionListOffset
            try b.int(u16, @intCast(s.regions.len));
            var at: usize = header;
            for (s.regions) |r| {
                try b.int(u32, @intCast(at));
                at += 6 + 2 * @as(usize, r);
            }
            for (s.regions) |r| {
                try b.int(u16, 0); // itemCount
                try b.int(u16, 0); // wordDeltaCount
                try b.int(u16, r); // regionIndexCount
                for (0..r) |i| try b.int(u16, @intCast(i));
            }
            try b.int(u16, 1); // axisCount
            try b.int(u16, max_regions);
            for (0..max_regions) |_| try b.bytes(&.{ 0, 0, 0x40, 0, 0x40, 0 }); // start 0, peak 1, end 1 (F2DOT14)
            offs[0] = @intCast(b.buf.items.len);
            try b.index(s.charstrings, true);
            const priv: i32 = @intCast(b.buf.items.len);
            try b.bytes(&(dictInt(6) ++ [_]u8{19}));
            try b.index(s.lsubrs, true);
            offs[1] = @intCast(b.buf.items.len);
            const fd = dictInt(6) ++ dictInt(priv) ++ [_]u8{18};
            try b.index(&.{&fd}, true);
            if (pass == 1) return b.buf.toOwnedSlice(testing.allocator);
            b.deinit();
        }
        unreachable;
    }
};

/// Test helper: records path commands as text, cubics included.
const PathText = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn put(p: *PathText, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(p.buf[p.len..], fmt, args) catch return; // full: fuzzing
        p.len += out.len;
    }
    pub fn moveTo(p: *PathText, a: Point) void {
        p.put("M{d},{d} ", .{ a.x, a.y });
    }
    pub fn lineTo(p: *PathText, a: Point) void {
        p.put("L{d},{d} ", .{ a.x, a.y });
    }
    pub fn cubicTo(p: *PathText, c1: Point, c2: Point, a: Point) void {
        p.put("C{d},{d},{d},{d},{d},{d} ", .{ c1.x, c1.y, c2.x, c2.y, a.x, a.y });
    }
    pub fn close(p: *PathText) void {
        p.put("Z ", .{});
    }
    fn text(p: *const PathText) []const u8 {
        return std.mem.trimEnd(u8, p.buf[0..p.len], " ");
    }
};

fn outlineOf(table: []const u8, glyph: u16) ![]const u8 {
    const S = struct {
        var path: PathText = .{};
    };
    S.path = .{};
    const c = try Cff.parse(table);
    try c.outline(glyph, &S.path);
    return S.path.text();
}

test "lines, moves and the width before the first move" {
    const t = try (Cff1{
        .charstrings = &.{
            asm_("endchar"),
            // 500 is the advance width, before the first stack-clearing operator.
            asm_("500 100 0 rmoveto 200 0 rlineto 0 300 rlineto -200 0 rlineto endchar"),
            asm_("50 hmoveto 100 200 -100 hlineto 300 vmoveto 10 20 vlineto endchar"),
        },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("", try outlineOf(t, 0));
    try testing.expectEqualStrings("M100,0 L300,0 L300,300 L100,300 Z", try outlineOf(t, 1));
    // hlineto alternates: horizontal 100, vertical 200, horizontal -100.
    try testing.expectEqualStrings("M50,0 L150,0 L150,200 L50,200 Z M50,500 L50,510 L70,510 Z", try outlineOf(t, 2));
    try testing.expectEqualStrings("", try outlineOf(t, 9)); // out of range: nothing
}

test "every curve operator" {
    const t = try (Cff1{
        .charstrings = &.{
            asm_("0 0 rmoveto 10 0 20 10 0 20 rrcurveto endchar"),
            // hhcurveto with a leading dy1; vvcurveto with a leading dx1.
            asm_("0 0 rmoveto 5 10 20 30 40 hhcurveto 7 10 20 30 40 vvcurveto endchar"),
            // hvcurveto: horizontal start, then alternating; last has a 5th arg.
            asm_("0 0 rmoveto 10 20 30 40 50 60 70 80 9 hvcurveto endchar"),
            asm_("0 0 rmoveto 10 20 30 40 50 60 70 80 vhcurveto endchar"),
            asm_("0 0 rmoveto 1 2 3 4 5 6 7 8 rcurveline 1 2 3 4 5 6 7 8 rlinecurve endchar"),
        },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 C10,0,30,10,30,30 Z", try outlineOf(t, 0));
    try testing.expectEqualStrings("M0,0 C10,5,30,35,70,35 C77,45,97,75,97,115 Z", try outlineOf(t, 1));
    try testing.expectEqualStrings("M0,0 C10,0,30,30,30,70 C30,120,90,190,170,199 Z", try outlineOf(t, 2));
    try testing.expectEqualStrings("M0,0 C0,10,20,40,60,40 C110,40,170,110,170,190 Z", try outlineOf(t, 3));
    try testing.expectEqualStrings("M0,0 C1,2,4,6,9,12 L16,20 L17,22 C20,26,25,32,32,40 Z", try outlineOf(t, 4));
}

test "flex operators draw their two curves" {
    const t = try (Cff1{
        .charstrings = &.{
            asm_("0 0 rmoveto 1 2 3 4 5 6 7 8 9 10 11 12 50 flex endchar"),
            asm_("0 0 rmoveto 10 20 5 30 40 50 60 hflex endchar"),
            asm_("0 0 rmoveto 10 1 20 2 30 40 50 3 60 hflex1 endchar"),
            // flex1: |dx| > |dy| overall, so d6 is dx and y comes back.
            asm_("0 0 rmoveto 10 1 10 1 10 1 10 1 10 1 10 flex1 endchar"),
        },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 C1,2,4,6,9,12 C16,20,25,30,36,42 Z", try outlineOf(t, 0));
    try testing.expectEqualStrings("M0,0 C10,0,30,5,60,5 C100,5,150,0,210,0 Z", try outlineOf(t, 1));
    try testing.expectEqualStrings("M0,0 C10,1,30,3,60,3 C100,3,150,6,210,0 Z", try outlineOf(t, 2));
    try testing.expectEqualStrings("M0,0 C10,1,20,2,30,3 C40,4,50,5,60,0 Z", try outlineOf(t, 3));
}

test "hints are skipped, hint masks with their bytes" {
    const t = try (Cff1{
        .charstrings = &.{
            // Width, then 3 hstems (7 numbers), 1 vstem pair given to hintmask
            // as an implied vstem: 4 stems, so one mask byte.
            asm_("500 0 10 20 10 40 10 hstemhm 0 10 hintmask #ff 0 0 rmoveto 10 hlineto endchar"),
            // 9 stems: two mask bytes.
            asm_("0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 vstem hintmask #ff #ff 0 0 rmoveto 10 hlineto cntrmask #00 #00 endchar"),
        },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 0));
    try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 1));
}

test "local and global subroutines, with their biases" {
    // Fewer than 1240 subrs: the bias is 107, so subr 0 is called as -107.
    const t = try (Cff1{
        .charstrings = &.{asm_("0 0 rmoveto -107 callsubr -106 callgsubr endchar")},
        .lsubrs = &.{asm_("10 0 rlineto return")},
        .gsubrs = &.{ asm_("0 10 rlineto return"), asm_("-107 callgsubr -10 0 rlineto return") },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 L10,10 L0,10 Z", try outlineOf(t, 0));
}

test "endchar inside a subroutine ends the glyph" {
    const t = try (Cff1{
        .charstrings = &.{asm_("0 0 rmoveto -107 callsubr 99 99 rlineto endchar")},
        .lsubrs = &.{asm_("10 0 rlineto endchar")},
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 0));
}

test "CID-keyed fonts pick each glyph's local subrs through FDSelect" {
    const t = try (Cff1{
        .charstrings = &.{
            asm_("endchar"),
            asm_("0 0 rmoveto -107 callsubr endchar"),
            asm_("0 0 rmoveto -107 callsubr endchar"),
        },
        .fds = &.{ &.{asm_("10 hlineto return")}, &.{asm_("20 vlineto return")} },
        .select = &.{ 0, 0, 1 },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 1));
    try testing.expectEqualStrings("M0,0 L0,20 Z", try outlineOf(t, 2));
}

test "CFF2: an instance blends each value with its deltas times the regions' scalars" {
    const t = try (Cff2{
        .charstrings = &.{
            // 10 20 (deltas 1 2, 3 4) 2 blend: at 1, 13 27; at 0.5, 11.5 23.5.
            asm_("0 0 rmoveto 10 20 1 2 3 4 2 blend rlineto"),
        },
        .regions = &.{2},
    }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var coords: variations.Coords = @splat(0);
    const S = struct {
        fn text(cff: *const Cff, at: *const variations.Coords) ![]const u8 {
            const Q = struct {
                var path: PathText = .{};
            };
            Q.path = .{};
            try cff.outlineAt(0, at, &Q.path);
            return Q.path.text();
        }
    };
    try testing.expectEqualStrings("M0,0 L10,20 Z", try S.text(&c, &coords));
    coords[0] = 16384;
    try testing.expectEqualStrings("M0,0 L13,27 Z", try S.text(&c, &coords));
    coords[0] = 8192;
    try testing.expectEqualStrings("M0,0 L11.5,23.5 Z", try S.text(&c, &coords));
    coords[0] = -8192; // the regions run 0..1: nothing below
    try testing.expectEqualStrings("M0,0 L10,20 Z", try S.text(&c, &coords));
}

test "CFF2: no endchar, blend keeps the default values" {
    const t = try (Cff2{
        .charstrings = &.{
            asm_("100 0 rmoveto 50 0 rlineto"),
            // Two regions: each blended value carries two deltas.
            // blend of 2 values: 10 20 (deltas 1 2 3 4) 2 blend → 10 20.
            asm_("0 0 rmoveto 10 20 1 2 3 4 2 blend rlineto -107 callsubr"),
            // vsindex 1 picks the data with 3 regions.
            asm_("1 vsindex 0 0 rmoveto 5 7 8 9 1 blend 0 rlineto"),
        },
        .lsubrs = &.{asm_("0 30 rlineto")},
        .regions = &.{ 2, 3 },
    }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M100,0 L150,0 Z", try outlineOf(t, 0));
    try testing.expectEqualStrings("M0,0 L10,20 L10,50 Z", try outlineOf(t, 1));
    try testing.expectEqualStrings("M0,0 L5,0 Z", try outlineOf(t, 2));
}

test "fixed-point numbers" {
    const t = try (Cff1{ .charstrings = &.{asm_("0 0 rmoveto 10.5 -0.25 rlineto endchar")} }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10.5,-0.25 Z", try outlineOf(t, 0));
}

test "malformed charstrings are errors" {
    const t = try (Cff1{
        .charstrings = &.{
            asm_("0 0 rmoveto 10 rlineto endchar"), // odd rlineto
            asm_("0 0 rmoveto 5 callsubr endchar"), // no such subr
            asm_("0 0 rmoveto -107 callsubr endchar"), // calls itself forever
            asm_("rmoveto endchar"), // missing operands
            asm_("1 2 and endchar"), // an arithmetic operator: not supported
        },
        .lsubrs = &.{asm_("-107 callsubr return")},
    }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    for (0..4) |g| try testing.expectError(error.InvalidFont, c.outline(@intCast(g), &path));
    try testing.expectError(error.Unsupported, c.outline(4, &path));
}

test "an operand stack overflow is an error" {
    const ones = comptime blk: {
        var s: []const u8 = "";
        for (0..49) |_| s = s ++ "1 ";
        break :blk s;
    };
    const t = try (Cff1{ .charstrings = &.{asm_(ones ++ "endchar")} }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path));
}

test "truncated and corrupted tables never crash" {
    const t = try (Cff1{
        .charstrings = &.{ asm_("endchar"), asm_("0 0 rmoveto -107 callsubr -107 callgsubr 10 20 30 40 50 60 rrcurveto endchar") },
        .lsubrs = &.{asm_("10 0 rlineto return")},
        .gsubrs = &.{asm_("0 10 rlineto return")},
    }).build();
    defer testing.allocator.free(t);
    const t2 = try (Cff2{ .charstrings = &.{asm_("0 0 rmoveto 10 20 1 2 3 4 2 blend rlineto -107 callsubr")}, .lsubrs = &.{asm_("0 30 rlineto")} }).build();
    defer testing.allocator.free(t2);
    for ([_][]const u8{ t, t2 }) |table| {
        for (0..table.len) |n| {
            const c = Cff.parse(table[0..n]) catch continue;
            var path: PathText = .{};
            for (0..3) |g| c.outline(@intCast(g), &path) catch {};
        }
        const copy = try testing.allocator.dupe(u8, table);
        defer testing.allocator.free(copy);
        var prng: std.Random.DefaultPrng = .init(34);
        for (0..4000) |_| {
            @memcpy(copy, table);
            for (0..3) |_| copy[prng.random().uintLessThan(usize, copy.len)] = prng.random().int(u8);
            const c = Cff.parse(copy) catch continue;
            var path: PathText = .{};
            for (0..3) |g| c.outline(@intCast(g), &path) catch {};
        }
    }
}

test "cubics become quadratics that stay within the tolerance" {
    const Record = struct {
        pts: [64][2]Point = undefined,
        n: usize = 0,
        start: Point = undefined,
        pub fn moveTo(r: *@This(), p: Point) void {
            r.start = p;
        }
        pub fn lineTo(_: *@This(), _: Point) void {}
        pub fn quadTo(r: *@This(), c: Point, p: Point) void {
            r.pts[r.n] = .{ c, p };
            r.n += 1;
        }
        pub fn close(_: *@This()) void {}
    };
    const Q = Quadratics(*Record);
    const cases = [_][4]Point{
        .{ .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 500 }, .{ .x = 1000, .y = 500 }, .{ .x = 1000, .y = 0 } }, // a big arch
        .{ .{ .x = 0, .y = 0 }, .{ .x = 1000, .y = 1000 }, .{ .x = 0, .y = 1000 }, .{ .x = 1000, .y = 0 } }, // a loop
        .{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{ .x = 20, .y = 0 }, .{ .x = 30, .y = 0 } }, // a straight line
    };
    for (cases) |cs| {
        var rec: Record = .{};
        var q: Q = .{ .sink = &rec };
        q.moveTo(cs[0]);
        q.cubicTo(cs[1], cs[2], cs[3]);
        try testing.expect(rec.n >= 1 and rec.n <= 16);
        try testing.expectEqual(cs[3], rec.pts[rec.n - 1][1]); // ends exactly at the end
        // Sample both curves: each quadratic piece covers 1/n of t.
        var worst: f32 = 0;
        var prev = cs[0];
        for (rec.pts[0..rec.n], 0..) |piece, k| {
            for (0..21) |j| {
                const u: f32 = @as(f32, @floatFromInt(j)) / 20;
                const v = 1 - u;
                const qx = v * v * prev.x + 2 * v * u * piece[0].x + u * u * piece[1].x;
                const qy = v * v * prev.y + 2 * v * u * piece[0].y + u * u * piece[1].y;
                const t = (@as(f32, @floatFromInt(k)) + u) / @as(f32, @floatFromInt(rec.n));
                const c = Q.at(cs[0], cs[1], cs[2], cs[3], t);
                worst = @max(worst, @sqrt((qx - c.x) * (qx - c.x) + (qy - c.y) * (qy - c.y)));
            }
            prev = piece[1];
        }
        try testing.expect(worst <= 0.2 + 1e-3); // the tolerance, plus float rounding
    }
}

test "dotsection is a no-op" {
    const t = try (Cff1{ .charstrings = &.{asm_("0 0 rmoveto dotsection 10 hlineto dotsection endchar")} }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 0));
}

test "FDSelect formats 0 and 4" {
    for ([_]u8{ 0, 4 }) |format| {
        const t = try (Cff1{
            .charstrings = &.{ asm_("endchar"), asm_("0 0 rmoveto -107 callsubr endchar"), asm_("0 0 rmoveto -107 callsubr endchar") },
            .fds = &.{ &.{asm_("10 hlineto return")}, &.{asm_("20 vlineto return")} },
            .select = &.{ 0, 1, 0 },
            .select_format = format,
        }).build();
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("M0,0 L0,20 Z", try outlineOf(t, 1));
        try testing.expectEqualStrings("M0,0 L10,0 Z", try outlineOf(t, 2));
    }
}

test "subroutine biases for 1240 and more subrs" {
    // 1240 subrs: the bias is 1131. Only the first and last draw.
    var subrs: [1240][]const u8 = undefined;
    for (&subrs) |*x| x.* = asm_("return");
    subrs[0] = asm_("10 hlineto return");
    subrs[1239] = asm_("20 vlineto return");
    const t = try (Cff1{ .charstrings = &.{asm_("0 0 rmoveto -1131 callsubr 108 callsubr endchar")}, .lsubrs = &subrs }).build();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("M0,0 L10,0 L10,20 Z", try outlineOf(t, 0));
}

test "CFF2: a vsindex past the variation data, or a blend short of operands, is an error" {
    const t = try (Cff2{
        .charstrings = &.{
            asm_("5 vsindex 0 0 rmoveto"),
            asm_("0 0 rmoveto 10 20 1 2 3 2 blend rlineto"), // two values need 2 + 2 * 2 operands
        },
    }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path));
    try testing.expectError(error.InvalidFont, c.outline(1, &path));
}

test "an INDEX item can't reach past the INDEX's data" {
    // Offsets 1, 2, 5, 3: the data ends at 3, so item 1 (2..5) reaches
    // into the bytes after the INDEX.
    const t = [_]u8{ 0, 3, 1, 1, 2, 5, 3, 'a', 'b', 'c', 'd' };
    const idx, _ = try Index.parse(&t, 0, false);
    try testing.expectEqualStrings("a", idx.get(0).?);
    try testing.expectEqual(null, idx.get(1));
}

test "a CFF glyph must end with endchar" {
    const t = try (Cff1{ .charstrings = &.{asm_("0 0 rmoveto 10 hlineto")} }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path));
}

test "CFF2: region counts come from inside the declared variation store" {
    const t = try (Cff2{ .charstrings = &.{asm_("0 0 rmoveto 10 20 1 2 1 blend rlineto")}, .short_store = true }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path));
}

test "standard strings and Standard Encoding match the spec's landmarks" {
    try testing.expectEqualStrings(".notdef", cff_strings.strings[0]);
    try testing.expectEqualStrings("parenleft", cff_strings.strings[9]);
    try testing.expectEqualStrings("exclamdown", cff_strings.strings[96]);
    try testing.expectEqualStrings("exclamsmall", cff_strings.strings[229]);
    try testing.expectEqualStrings("001.000", cff_strings.strings[379]);
    try testing.expectEqualStrings("Semibold", cff_strings.strings[390]);
    try testing.expectEqualStrings("quoteright", cff_strings.strings[cff_strings.standard_encoding[39]]);
    try testing.expectEqualStrings("germandbls", cff_strings.strings[cff_strings.standard_encoding[251]]);
    try testing.expectEqual(0, cff_strings.standard_encoding[176]);
}

test "charsets name glyphs: formats 0, 1 and 2, standard and custom strings" {
    const glyphs = [_][]const u8{ asm_("endchar"), asm_("endchar"), asm_("endchar"), asm_("endchar") };
    // Format 0: a SID per glyph after .notdef: A, the font's "my.glyph", a.
    const t0 = try (Cff1{ .charstrings = &glyphs, .strings = &.{"my.glyph"}, .charset = &.{ 0, 0, 34, 1, 135, 0, 66 } }).build();
    defer testing.allocator.free(t0);
    const c0 = try Cff.parse(t0);
    try testing.expectEqual(1, c0.glyphNamed("A"));
    try testing.expectEqual(2, c0.glyphNamed("my.glyph"));
    try testing.expectEqual(3, c0.glyphNamed("a"));
    try testing.expectEqual(0, c0.glyphNamed(".notdef"));
    try testing.expectEqual(null, c0.glyphNamed("B"));
    try testing.expectEqualStrings("my.glyph", c0.glyphName(2).?);
    try testing.expectEqual(null, c0.glyphName(9));
    // Format 1 (u8 counts) and 2 (u16): ranges of SIDs: A, B, C.
    for ([_][]const u8{ &.{ 1, 0, 34, 2 }, &.{ 2, 0, 34, 0, 2 } }) |cs| {
        const t = try (Cff1{ .charstrings = &glyphs, .charset = cs }).build();
        defer testing.allocator.free(t);
        const c = try Cff.parse(t);
        try testing.expectEqual(3, c.glyphNamed("C"));
        try testing.expectEqualStrings("B", c.glyphName(2).?);
    }
    // No charset: ISOAdobe, glyph i is SID i.
    const ti = try (Cff1{ .charstrings = &glyphs }).build();
    defer testing.allocator.free(ti);
    try testing.expectEqual(3, (try Cff.parse(ti)).glyphNamed("quotedbl"));
}

test "built-in encodings: formats 0 and 1, supplements, Standard Encoding" {
    const glyphs = [_][]const u8{ asm_("endchar"), asm_("endchar"), asm_("endchar"), asm_("endchar") };
    const charset = [_]u8{ 0, 0, 34, 0, 35, 0, 66 }; // A, B, a
    // Format 0: codes 0x41, 0x42 for glyphs 1, 2; a supplement: 200 is "a".
    const t0 = try (Cff1{ .charstrings = &glyphs, .charset = &charset, .encoding = &.{ 0x80, 2, 0x41, 0x42, 1, 200, 0, 66 } }).build();
    defer testing.allocator.free(t0);
    const c0 = try Cff.parse(t0);
    try testing.expectEqual(1, c0.glyphForCode(0x41));
    try testing.expectEqual(2, c0.glyphForCode(0x42));
    try testing.expectEqual(3, c0.glyphForCode(200));
    try testing.expectEqual(null, c0.glyphForCode(0x43));
    // Format 1: a range from 'x' for three glyphs.
    const t1 = try (Cff1{ .charstrings = &glyphs, .charset = &charset, .encoding = &.{ 1, 1, 'x', 2 } }).build();
    defer testing.allocator.free(t1);
    const c1 = try Cff.parse(t1);
    try testing.expectEqual(1, c1.glyphForCode('x'));
    try testing.expectEqual(3, c1.glyphForCode('z'));
    // Standard Encoding: through the glyphs' names.
    const ts = try (Cff1{ .charstrings = &glyphs, .charset = &charset }).build();
    defer testing.allocator.free(ts);
    const cs = try Cff.parse(ts);
    try testing.expectEqual(2, cs.glyphForCode('B'));
    try testing.expectEqual(3, cs.glyphForCode('a'));
    try testing.expectEqual(null, cs.glyphForCode('b'));
}

test "CID-keyed fonts: glyphs by CID through the charset" {
    const t = try (Cff1{
        .charstrings = &.{ asm_("endchar"), asm_("endchar"), asm_("endchar") },
        .fds = &.{&.{}},
        .select = &.{ 0, 0, 0 },
        .charset = &.{ 2, 0x03, 0xe8, 0, 1 }, // format 2: CIDs 1000, 1001
    }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    try testing.expect(c.cid);
    try testing.expectEqual(2, c.glyphForCid(1001));
    try testing.expectEqual(0, c.glyphForCid(0));
    try testing.expectEqual(null, c.glyphForCid(5));
    // The same as a table, built once: 0 where no glyph has the CID.
    const table = try c.cidTable(testing.allocator);
    defer testing.allocator.free(table);
    try testing.expectEqual(1002, table.len);
    try testing.expectEqual(1, table[1000]);
    try testing.expectEqual(2, table[1001]);
    try testing.expectEqual(0, table[5]);
}

test "charsets and encodings that run off the table: nothing, no crash" {
    const glyphs = [_][]const u8{ asm_("endchar"), asm_("endchar"), asm_("endchar") };
    const t = try (Cff1{ .charstrings = &glyphs, .charset = &.{ 0, 0 }, .encoding = &.{ 1, 200 } }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    try testing.expectEqual(null, c.glyphNamed("A"));
    try testing.expectEqual(null, c.glyphName(2));
    try testing.expectEqual(null, c.glyphForCode('A'));
}

test "review of #369: an encoding's glyph past the CharStrings is no glyph" {
    const glyphs = [_][]const u8{ asm_("endchar"), asm_("endchar") };
    const charset = [_]u8{ 0, 0, 34 };
    // Format 0: codes 'A', 'B' for glyphs 1, 2; only 0 and 1 exist.
    const t0 = try (Cff1{ .charstrings = &glyphs, .charset = &charset, .encoding = &.{ 0, 2, 'A', 'B' } }).build();
    defer testing.allocator.free(t0);
    const c0 = try Cff.parse(t0);
    try testing.expectEqual(1, c0.glyphForCode('A'));
    try testing.expectEqual(null, c0.glyphForCode('B'));
    // Format 1: a range from 'x' for three glyphs.
    const t1 = try (Cff1{ .charstrings = &glyphs, .charset = &charset, .encoding = &.{ 1, 1, 'x', 2 } }).build();
    defer testing.allocator.free(t1);
    const c1 = try Cff.parse(t1);
    try testing.expectEqual(1, c1.glyphForCode('x'));
    try testing.expectEqual(null, c1.glyphForCode('y'));
}

test "CFF2: vsindex at most once, before any blend (each one weighs the regions again)" {
    const t = try (Cff2{
        .charstrings = &.{
            asm_("1 vsindex 1 vsindex 0 0 rmoveto"),
            asm_("0 0 rmoveto 5 7 8 1 blend 0 rlineto 1 vsindex"),
            asm_("1 vsindex 0 0 rmoveto 5 7 8 9 1 blend 0 rlineto"),
        },
        .regions = &.{ 2, 3 },
    }).build();
    defer testing.allocator.free(t);
    const c = try Cff.parse(t);
    var path: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path));
    try testing.expectError(error.InvalidFont, c.outline(1, &path));
    try testing.expectEqualStrings("M0,0 L5,0 Z", try outlineOf(t, 2));
}

test "CFF2: item variation data whose region indexes run past the store is an error, not a blend of zeros" {
    const t = try (Cff2{
        .charstrings = &.{asm_("0 0 rmoveto 10 20 1 2 3 4 2 blend rlineto")},
        .regions = &.{2},
    }).build();
    defer testing.allocator.free(t);
    var c = try Cff.parse(t);
    var path: PathText = .{};
    try c.outline(0, &path);
    // The store's length cut inside data 0's two region indexes.
    const at = c.vstore.?;
    const store = t[at + 2 ..];
    const data = std.mem.readInt(u32, store[8..12], .big);
    const cut = try testing.allocator.dupe(u8, t);
    defer testing.allocator.free(cut);
    std.mem.writeInt(u16, cut[at..][0..2], @intCast(data + 6 + 1), .big);
    c.table = cut;
    var path2: PathText = .{};
    try testing.expectError(error.InvalidFont, c.outline(0, &path2));
}
