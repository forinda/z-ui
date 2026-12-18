// SPDX-License-Identifier: MIT

//! PDF fonts: how a string's bytes become codes, each code's glyph,
//! width and text. Simple fonts (one byte per code: an encoding of glyph
//! names, `Differences`, the font program's own cmap or built-in
//! encoding) and composite fonts (Type0: a CMap gives CIDs, the CIDFont
//! maps them to glyphs, `W` gives widths). Outlines come from the
//! embedded font program (TrueType, OpenType, bare CFF or Type 1) or, when there
//! is none, from zui's bundled fonts by each glyph's Unicode value.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 9.6 Simple fonts, 9.7 Composite fonts,
//! 9.8 Font descriptors, 9.9 Embedded font programs, 9.10 Extraction of
//! text content.
//!
//! Type 3 fonts keep their glyph procedures (`Font.type3`), which the
//! content stream interpreter runs.
//!
//! Type 1 programs (`FontFile`) are read by `type1.zig`.
//!
//! ponytail: the standard 14
//! fonts are Inter (sans and serif alike) and JetBrains Mono (Courier),
//! with Inter's widths unless the font gives `Widths`. Predefined CMaps
//! other than Identity-H/V read two-byte codes as CIDs; vertical writing
//! is drawn horizontally.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const cmap_mod = @import("cmap.zig");
const encodings = @import("encodings.zig");
const path = @import("../../render/path.zig");
const ZFont = @import("../../font/Font.zig");
const Cff = @import("../../font/cff.zig").Cff;
const Type1 = @import("type1.zig").Type1;
const bundled = @import("../../font/bundled.zig");
const test_pdf = @import("test_pdf.zig");
const test_font = @import("../../font/test_font.zig");
const testing = std.testing;

const Dict = syntax.Dict;
const Code = cmap_mod.Code;

/// Most bytes an embedded font program decodes to.
pub const max_program = 32 << 20;
/// Most `W` entries read.
const max_widths = 1 << 16;

/// Why a font couldn't be used at all.
pub const Error = File.Error;

/// The glyph outlines a font draws with.
pub const Face = union(enum) {
    /// TrueType or OpenType: embedded, or bundled as a fallback.
    sfnt: ZFont,
    /// A bare CFF program (`FontFile3` Type1C or CIDFontType0C).
    cff: Cff,
    /// A Type 1 program (`FontFile`).
    type1: Type1,
};

/// A Type 3 font's glyph procedures.
pub const Type3 = struct {
    /// Each code's procedure (the CharProcs entry, a stream).
    procs: [256]?syntax.Object = @splat(null),
    /// Glyph space to text space.
    matrix: path.Transform = .{ .a = 0.001, .d = 0.001 },
    /// What the procedures use; null: the page's.
    resources: ?Dict = null,
};

/// `rs` as ranges sorted and apart, later ones winning where they
/// overlap, as the W array's later entries do.
fn disjoint(a: std.mem.Allocator, rs: []WRange) error{OutOfMemory}![]const WRange {
    var apart = true;
    for (1..@max(rs.len, 1)) |i| if (rs[i].lo <= rs[i - 1].hi) {
        apart = false;
    };
    if (apart) return rs;
    var first: u32 = std.math.maxInt(u32);
    var last: u32 = 0;
    for (rs) |r| {
        first = @min(first, r.lo);
        last = @max(last, r.hi);
    }
    if (last - first < 1 << 16) {
        // Each CID's width: the entries applied last first, each CID set
        // once (`next` skips those already set, so overlapping entries
        // cost each CID once), then runs of one width.
        const span = last - first + 1;
        const t = try a.alloc(f32, span);
        @memset(t, std.math.nan(f32));
        const next = try a.alloc(u32, span + 1);
        for (next, 0..) |*x, k| x.* = @intCast(k);
        var i = rs.len;
        while (i > 0) {
            i -= 1;
            const r = rs[i];
            var k = unset(next, r.lo - first);
            while (k <= r.hi - first) : (k = unset(next, k + 1)) {
                t[k] = r.w;
                next[k] = k + 1;
            }
        }
        var out: std.ArrayList(WRange) = .empty;
        for (t, 0..) |w, k| {
            if (std.math.isNan(w)) continue;
            const cid = first + @as(u32, @intCast(k));
            if (out.items.len > 0 and out.items[out.items.len - 1].hi + 1 == cid and out.items[out.items.len - 1].w == w) {
                out.items[out.items.len - 1].hi = cid;
            } else try out.append(a, .{ .lo = cid, .hi = cid, .w = w });
        }
        return out.items;
    }
    // ponytail: overlapping ranges spread over more than 65536 CIDs keep
    // the first of those overlapping, not the last; no real font has them.
    std.mem.sort(WRange, rs, {}, struct {
        fn lessThan(_: void, x: WRange, y: WRange) bool {
            return x.lo < y.lo;
        }
    }.lessThan);
    var out: std.ArrayList(WRange) = .empty;
    for (rs) |r| if (out.items.len == 0 or r.lo > out.items[out.items.len - 1].hi) try out.append(a, r);
    return out.items;
}

/// The first CID index at or after `k` not yet set (`next[k] == k`),
/// shortening the paths it follows.
fn unset(next: []u32, k: u32) u32 {
    var root = k;
    while (next[root] != root) root = next[root];
    var x = k;
    while (next[x] != root) {
        const n = next[x];
        next[x] = root;
        x = n;
    }
    return root;
}

/// Widths of CIDs `lo` to `hi`, in ems.
const WRange = struct { lo: u32, hi: u32, w: f32 };

/// A font, ready to turn a string's bytes into glyphs. Its memory is the
/// file's arena.
pub const Font = struct {
    face: Face,
    /// Font units to em (text space before the font size).
    scale: f32,
    /// Type0: codes from `encoding` (null: Identity, two bytes), CIDs to
    /// glyphs through `cid_to_gid` (null: the same number).
    composite: bool = false,
    encoding: ?cmap_mod.CMap = null,
    cid_to_gid: ?[]const u8 = null,
    /// The face is CFF and CID-keyed: CIDs through its charset.
    cff_cids: bool = false,
    /// Those CIDs' glyphs, by CID (`Cff.cidTable`).
    cid_gids: []const u16 = &.{},
    widths_w: []const WRange = &.{},
    dw: f32 = 1,
    to_unicode: ?cmap_mod.CMap = null,
    /// Simple fonts: each code's glyph, Unicode value (0: none) and width
    /// in ems (null: the glyph's advance).
    glyphs: [256]u16 = @splat(0),
    unicodes: [256]u21 = @splat(0),
    widths: [256]?f32 = @splat(null),
    /// No embedded program: glyphs come from a bundled font.
    fallback: bool = false,
    /// A fallback for a bold font (bundled fonts are regular): drawn
    /// with its outline stroked too.
    bold: bool = false,
    /// A Type 3 font: glyphs drawn by content streams of their own.
    type3: ?*const Type3 = null,

    /// The code at `i.*` in `s`, moving `i` past it.
    pub fn next(f: *const Font, s: []const u8, i: *usize) ?Code {
        if (!f.composite) {
            if (i.* >= s.len) return null;
            i.* += 1;
            return .{ .value = s[i.* - 1], .len = 1 };
        }
        if (f.encoding) |*e| return e.next(s, i);
        if (i.* >= s.len) return null;
        const two = i.* + 1 < s.len;
        const v: u32 = if (two) @as(u32, s[i.*]) << 8 | s[i.* + 1] else s[i.*];
        i.* += if (two) 2 else 1;
        return .{ .value = v, .len = if (two) 2 else 1 };
    }

    fn cidOf(f: *const Font, c: Code) u32 {
        if (f.encoding) |*e| return e.cid(c.value, c.len) orelse 0;
        return c.value;
    }

    /// The glyph code `c` draws.
    pub fn glyph(f: *const Font, c: Code) u16 {
        if (!f.composite) return f.glyphs[@intCast(c.value & 0xff)];
        if (f.fallback) {
            var buf: [cmap_mod.max_text]u21 = undefined;
            const t = f.text(c, &buf);
            return if (t.len > 0) f.face.sfnt.glyphIndex(t[0]) else 0;
        }
        const cid = f.cidOf(c);
        if (f.cff_cids) return if (cid < f.cid_gids.len) f.cid_gids[cid] else 0;
        if (f.cid_to_gid) |m| {
            const at = @as(u64, cid) * 2;
            if (at + 1 >= m.len) return 0;
            return @as(u16, m[@intCast(at)]) << 8 | m[@intCast(at + 1)];
        }
        return std.math.cast(u16, cid) orelse 0;
    }

    /// The glyphs code `c` draws, in `out`: one, or a fallback font's
    /// letters for a ligature it hasn't (fi, fl, ff, ffi, ffl).
    pub fn glyphRun(f: *const Font, c: Code, out: *[3]u16) []const u16 {
        out[0] = f.glyph(c);
        if (!f.fallback or f.composite or out[0] != 0) return out[0..1];
        const letters: []const u8 = switch (f.unicodes[@intCast(c.value & 0xff)]) {
            0xfb00 => "ff",
            0xfb01 => "fi",
            0xfb02 => "fl",
            0xfb03 => "ffi",
            0xfb04 => "ffl",
            else => return out[0..1],
        };
        for (letters, 0..) |l, k| out[k] = f.face.sfnt.glyphIndex(l);
        return out[0..letters.len];
    }

    /// How far code `c` moves the pen, in ems.
    pub fn width(f: *const Font, c: Code) f32 {
        if (f.composite) {
            const cid = f.cidOf(c);
            // The ranges are sorted and apart: the one holding the CID.
            var lo: usize = 0;
            var hi: usize = f.widths_w.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const r = f.widths_w[mid];
                if (cid < r.lo) hi = mid else if (cid > r.hi) lo = mid + 1 else return r.w;
            }
            return f.dw;
        }
        if (f.widths[@intCast(c.value & 0xff)]) |w| return w;
        return f.advance(f.glyph(c));
    }

    /// Glyph `g`'s own advance, in ems.
    pub fn advance(f: *const Font, g: u16) f32 {
        return switch (f.face) {
            .sfnt => |s| @as(f32, @floatFromInt(s.hMetric(g).advance)) * f.scale,
            // ponytail: a bare CFF's widths are in its charstrings; PDFs
            // that embed one give Widths, so this is rarely reached.
            .cff => 0.5,
            .type1 => |*t| t.advance(g) * f.scale,
        };
    }

    /// The text code `c` stands for, in `out` (empty: unknown).
    pub fn text(f: *const Font, c: Code, out: *[cmap_mod.max_text]u21) []const u21 {
        if (f.to_unicode) |*t| {
            const s = t.text(c.value, c.len, out);
            if (s.len > 0) return s;
        }
        if (f.composite) return out[0..0];
        const u = f.unicodes[@intCast(c.value & 0xff)];
        if (u == 0) return out[0..0];
        out[0] = u;
        return out[0..1];
    }

    /// Glyph `g`'s outline, in ems (y up), added to `out`.
    pub fn outline(f: *const Font, a: std.mem.Allocator, g: u16, out: *std.ArrayList(path.Segment)) error{OutOfMemory}!void {
        var sink: Sink = .{ .a = a, .out = out, .scale = f.scale };
        switch (f.face) {
            .sfnt => |*s| s.outline(a, g, &sink) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            },
            .cff => |*c| c.outline(g, &sink) catch {},
            .type1 => |*t| t.outline(g, &sink) catch {},
        }
        if (sink.oom) return error.OutOfMemory;
    }
};

/// Collects an outline's segments, scaled to ems.
const Sink = struct {
    a: std.mem.Allocator,
    out: *std.ArrayList(path.Segment),
    scale: f32,
    oom: bool = false,

    fn pt(s: *Sink, p: ZFont.Point) path.Point {
        return .{ .x = p.x * s.scale, .y = p.y * s.scale };
    }
    fn add(s: *Sink, seg: path.Segment) void {
        s.out.append(s.a, seg) catch {
            s.oom = true;
        };
    }
    pub fn moveTo(s: *Sink, p: ZFont.Point) void {
        s.add(.{ .move = s.pt(p) });
    }
    pub fn lineTo(s: *Sink, p: ZFont.Point) void {
        s.add(.{ .line = s.pt(p) });
    }
    pub fn quadTo(s: *Sink, c: ZFont.Point, p: ZFont.Point) void {
        s.add(.{ .quad = .{ .c = s.pt(c), .to = s.pt(p) } });
    }
    pub fn cubicTo(s: *Sink, c1: ZFont.Point, c2: ZFont.Point, p: ZFont.Point) void {
        s.add(.{ .cubic = .{ .c1 = s.pt(c1), .c2 = s.pt(c2), .to = s.pt(p) } });
    }
    pub fn close(s: *Sink) void {
        s.add(.close);
    }
};

fn num(file: *File, o: ?syntax.Object) Error!?f64 {
    const v = (try file.resolve(o orelse return null)).number() orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

fn nameOf(file: *File, o: ?syntax.Object) Error!?[]const u8 {
    return switch (try file.resolve(o orelse return null)) {
        .name => |n| n,
        else => null,
    };
}

/// The decoded data of the stream `o` refers to.
fn streamData(file: *File, o: ?syntax.Object, limit: usize) Error!?[]const u8 {
    const s = try file.resolve(o orelse return null);
    if (s != .stream) return null;
    const d = file.decode(file.a, s.stream, limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (d.image == null) d.data else null;
}

/// An allocator charging what it hands out to a budget (`File.kept_left`),
/// failing past it (`over`). Nothing is given back: the document's arena
/// keeps it all until the document closes.
const Charged = struct {
    child: std.mem.Allocator,
    left: *usize,
    over: bool = false,

    fn allocator(c: *Charged) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = std.mem.Allocator.noFree } };
    }

    fn take(c: *Charged, n: usize) bool {
        if (n > c.left.*) {
            c.over = true;
            return false;
        }
        c.left.* -= n;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Charged = @ptrCast(@alignCast(ctx));
        if (!c.take(len)) return null;
        return c.child.rawAlloc(len, al, ra) orelse {
            c.left.* += len; // refused below: nothing kept
            return null;
        };
    }

    fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const c: *Charged = @ptrCast(@alignCast(ctx));
        const more = len -| m.len;
        if (!c.take(more)) return false;
        if (c.child.rawResize(m, al, len, ra)) return true;
        c.left.* += more;
        return false;
    }

    fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const c: *Charged = @ptrCast(@alignCast(ctx));
        const more = len -| m.len;
        if (!c.take(more)) return null;
        return c.child.rawRemap(m, al, len, ra) orelse {
            c.left.* += more;
            return null;
        };
    }
};

/// The embedded font program in descriptor `fd`, parsed.
fn program(file: *File, fd: ?Dict) Error!?Face {
    const d = fd orelse return null;
    if (try streamData(file, d.get("FontFile"), max_program)) |data| {
        const s = try file.resolve(d.get("FontFile").?);
        const len1: ?usize = if (s.stream.dict.get("Length1")) |l| len: {
            const n = (try file.resolve(l)).number() orelse break :len null;
            break :len if (n >= 0 and n < @as(f64, @floatFromInt(data.len))) @intFromFloat(n) else null;
        } else null;
        // What it decrypts stays with the document: charged to its budget.
        var charged: Charged = .{ .child = file.a, .left = &file.kept_left };
        return .{ .type1 = Type1.parse(charged.allocator(), data, len1) catch |e| switch (e) {
            error.OutOfMemory => if (charged.over) return null else return error.OutOfMemory,
            else => return null,
        } };
    }
    if (try streamData(file, d.get("FontFile2"), max_program)) |data| {
        return .{ .sfnt = ZFont.parse(data) catch return null };
    }
    if (d.get("FontFile3")) |ff| {
        const data = try streamData(file, ff, max_program) orelse return null;
        if (ZFont.parse(data)) |s| return .{ .sfnt = s } else |_| {}
        return .{ .cff = Cff.parse(data) catch return null };
    }
    return null;
}

fn fallbackFace(base: []const u8, flags: u32) Face {
    const mono = std.mem.indexOf(u8, base, "Courier") != null or std.mem.indexOf(u8, base, "Mono") != null or flags & 1 != 0;
    return .{ .sfnt = ZFont.parse(if (mono) bundled.mono else bundled.sans) catch unreachable };
}

fn scaleOf(face: Face) f32 {
    return switch (face) {
        .sfnt => |s| 1 / @as(f32, @floatFromInt(s.units_per_em)),
        // ponytail: the FontMatrix is taken to be the usual 1/1000.
        .cff => 0.001,
        .type1 => |t| t.scale,
    };
}

/// Reads the font dictionary `d`. Allocates in the file's arena.
pub fn load(file: *File, d: Dict) Error!Font {
    const subtype = try nameOf(file, d.get("Subtype")) orelse "Type1";
    if (std.mem.eql(u8, subtype, "Type0")) return loadComposite(file, d);
    const base = try nameOf(file, d.get("BaseFont")) orelse "";
    const fd = try file.dictOf(d.get("FontDescriptor"));
    const flags: u32 = if (fd) |x| @intFromFloat(std.math.clamp(try num(file, x.get("Flags")) orelse 0, 0, 1 << 30)) else 0;
    const symbolic = flags & 4 != 0 and flags & 32 == 0;
    const embedded = if (std.mem.eql(u8, subtype, "Type3")) null else try program(file, fd);
    const face = embedded orelse fallbackFace(base, flags);
    var f: Font = .{ .face = face, .scale = scaleOf(face), .fallback = embedded == null };
    if (f.fallback) f.bold = try isBold(file, base, fd, flags);

    // Each code's glyph name: the base encoding, then Differences.
    var names: [256]?[]const u8 = @splat(null);
    const enc = try file.resolve(d.get("Encoding") orelse .null);
    const enc_dict: ?Dict = if (enc == .dict) enc.dict else null;
    const base_name = if (enc == .name) enc.name else if (enc_dict) |e| try nameOf(file, e.get("BaseEncoding")) else null;
    const has_encoding = enc != .null;
    const builtin_cff = (f.face == .cff or f.face == .type1) and base_name == null;
    if (!builtin_cff and !(symbolic and !has_encoding)) {
        const b: encodings.Base = if (base_name) |n|
            (if (std.mem.eql(u8, n, "WinAnsiEncoding")) .win_ansi else if (std.mem.eql(u8, n, "MacRomanEncoding")) .mac_roman else .standard)
        else
            .standard;
        for (&names, 0..) |*n, code| n.* = encodings.name(b, @intCast(code));
    }
    if (enc_dict) |e| if (e.get("Differences")) |diffs| {
        const arr = try file.resolve(diffs);
        if (arr == .array) {
            var code: i64 = 0;
            for (arr.array) |x| switch (try file.resolve(x)) {
                .integer => |v| code = v,
                .name => |n| {
                    if (code >= 0 and code < 256) names[@intCast(code)] = n;
                    code +|= 1; // a code at the top of i64 can't overflow
                },
                else => {},
            };
        }
    };

    for (0..256) |code| {
        const c: u8 = @intCast(code);
        const name = names[code];
        var u: u21 = if (name) |n| encodings.unicode(n) orelse 0 else 0;
        var g: u16 = 0;
        switch (f.face) {
            .sfnt => |*s| {
                if (!f.fallback and symbolic and !has_encoding) {
                    g = s.symbolGlyph(c);
                } else {
                    if (u != 0) g = s.glyphIndex(u);
                    if (g == 0 and !f.fallback) g = s.symbolGlyph(c);
                }
            },
            .cff => |*cf| {
                // A name found is the glyph, .notdef (0) too.
                const named = if (name) |n| cf.glyphNamed(n) else null;
                g = named orelse (cf.glyphForCode(c) orelse 0);
                if (u == 0) if (cf.glyphName(g)) |n| {
                    u = encodings.unicode(n) orelse 0;
                };
            },
            .type1 => |*t| {
                // A name found is the glyph, .notdef (0) too.
                const named = if (name) |n| t.glyphNamed(n) else null;
                g = named orelse (t.glyphForCode(c) orelse 0);
                if (u == 0) if (t.glyphName(g)) |n| {
                    u = encodings.unicode(n) orelse 0;
                };
            },
        }
        f.glyphs[code] = g;
        f.unicodes[code] = u;
    }

    if (std.mem.eql(u8, subtype, "Type3")) {
        const t3 = try file.a.create(Type3);
        t3.* = .{ .resources = try file.dictOf(d.get("Resources")) };
        const m = try file.resolve(d.get("FontMatrix") orelse .null);
        if (m == .array and m.array.len == 6) matrix: {
            var v: [6]f32 = undefined;
            for (&v, m.array) |*x, e| {
                const y = (try file.resolve(e)).number() orelse break :matrix;
                if (!std.math.isFinite(y) or @abs(y) > 1e6) break :matrix;
                x.* = @floatCast(y);
            }
            t3.matrix = .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
        }
        if (try file.dictOf(d.get("CharProcs"))) |procs| for (&t3.procs, names) |*p, n| {
            p.* = procs.get(n orelse continue);
        };
        f.type3 = t3;
    }

    // Widths: Widths from FirstChar, else MissingWidth, else the glyph's.
    const first = try num(file, d.get("FirstChar")) orelse 0;
    const unit: f64 = if (std.mem.eql(u8, subtype, "Type3")) type3: {
        const m = try file.resolve(d.get("FontMatrix") orelse .null);
        if (m == .array and m.array.len == 6) if ((try file.resolve(m.array[0])).number()) |x| if (std.math.isFinite(x)) break :type3 x;
        break :type3 0.001;
    } else 0.001;
    const ws = try file.resolve(d.get("Widths") orelse .null);
    if (ws == .array) {
        const missing: ?f64 = if (fd) |x| try num(file, x.get("MissingWidth")) else null;
        if (missing) |m| f.widths = @splat(@floatCast(m * unit));
        for (ws.array, 0..) |w, k| {
            const code = first + @as(f64, @floatFromInt(k));
            if (code < 0 or code > 255) continue;
            if ((try file.resolve(w)).number()) |v| if (std.math.isFinite(v)) {
                f.widths[@intFromFloat(code)] = @floatCast(v * unit);
            };
        }
    }
    f.to_unicode = try toUnicode(file, d);
    return f;
}

fn isBold(file: *File, base: []const u8, fd: ?Dict, flags: u32) Error!bool {
    if (flags & 0x40000 != 0) return true; // ForceBold
    if (fd) |x| if (try num(file, x.get("FontWeight"))) |w| if (w >= 600) return true;
    for ([_][]const u8{ "Bold", "Black", "Heavy", "Semibold", "Demi" }) |n| if (std.mem.indexOf(u8, base, n) != null) return true;
    return false;
}

fn toUnicode(file: *File, d: Dict) Error!?cmap_mod.CMap {
    const data = try streamData(file, d.get("ToUnicode"), 4 << 20) orelse return null;
    var cm = try cmap_mod.parse(file.a, data);
    cm.default_len = 2;
    return cm;
}

fn loadComposite(file: *File, d: Dict) Error!Font {
    const kids = try file.resolve(d.get("DescendantFonts") orelse .null);
    const cid_font: Dict = if (kids == .array and kids.array.len > 0) try file.dictOf(kids.array[0]) orelse .{} else .{};
    const fd = try file.dictOf(cid_font.get("FontDescriptor"));
    const embedded = try program(file, fd);
    const base = try nameOf(file, d.get("BaseFont")) orelse "";
    const face = embedded orelse fallbackFace(base, 0);
    var f: Font = .{ .face = face, .scale = scaleOf(face), .composite = true, .fallback = embedded == null };
    if (f.fallback) f.bold = try isBold(file, base, fd, 0);
    if (f.face == .cff) f.cff_cids = f.face.cff.cid;
    if (f.cff_cids) f.cid_gids = try f.face.cff.cidTable(file.a);

    const enc = try file.resolve(d.get("Encoding") orelse .null);
    if (enc == .stream) {
        if (try streamData(file, d.get("Encoding"), 4 << 20)) |data| f.encoding = try cmap_mod.parse(file.a, data);
    }
    const map = try file.resolve(cid_font.get("CIDToGIDMap") orelse .null);
    if (map == .stream) f.cid_to_gid = try streamData(file, cid_font.get("CIDToGIDMap"), 1 << 20);

    if (try num(file, cid_font.get("DW"))) |dw| f.dw = @floatCast(dw / 1000);
    const w = try file.resolve(cid_font.get("W") orelse .null);
    if (w == .array) {
        var list: std.ArrayList(WRange) = .empty;
        var k: usize = 0;
        const items = w.array;
        while (k < items.len and list.items.len < max_widths) {
            const lo = try num(file, items[k]) orelse break;
            if (k + 1 >= items.len) break;
            const second = try file.resolve(items[k + 1]);
            if (lo < 0 or lo > std.math.maxInt(u32)) break;
            const start: u32 = @intFromFloat(lo);
            if (second == .array) {
                // c [w1 w2 ...]: consecutive CIDs from c.
                for (second.array, 0..) |x, j| {
                    if (list.items.len >= max_widths) break;
                    const v = (try file.resolve(x)).number() orelse continue;
                    if (!std.math.isFinite(v)) continue;
                    const cid = std.math.add(u32, start, @intCast(j)) catch break;
                    try list.append(file.a, .{ .lo = cid, .hi = cid, .w = @floatCast(v / 1000) });
                }
                k += 2;
            } else {
                // c_first c_last w: one width for a range.
                if (k + 2 >= items.len) break;
                const hi = second.number() orelse break;
                const v = try num(file, items[k + 2]) orelse break;
                if (hi < lo or hi > std.math.maxInt(u32)) break;
                try list.append(file.a, .{ .lo = start, .hi = @intFromFloat(hi), .w = @floatCast(v / 1000) });
                k += 3;
            }
        }
        f.widths_w = try disjoint(file.a, list.items);
    }
    f.to_unicode = try toUnicode(file, d);
    return f;
}

/// The font of `objects`' object 2 (object 1 is a catalog).
fn testFont(arena: *std.heap.ArenaAllocator, objects: []const []const u8) !Font {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    var f = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    const file = try a.create(File);
    file.* = f;
    _ = &f;
    const d = try file.dictOf(.{ .ref = .{ .num = 2, .gen = 0 } }) orelse return error.TestNoFont;
    return load(file, d);
}

fn stream(a: std.mem.Allocator, extra: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Length {d} {s} >>\nstream\n{s}\nendstream", .{ data.len, extra, data });
}

fn codeOf(c: u8) Code {
    return .{ .value = c, .len = 1 };
}

fn textOf(f: *const Font, c: Code) []const u21 {
    const S = struct {
        var buf: [cmap_mod.max_text]u21 = undefined;
    };
    return f.text(c, &S.buf);
}

test "a standard 14 font: glyphs from the bundled fonts by name, Widths, Differences, text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sans = try ZFont.parse(bundled.sans);
    const mono = try ZFont.parse(bundled.mono);
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /Euro] >> /FirstChar 65 /LastChar 66 /Widths [700 800] /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 32 /MissingWidth 250 >>",
    });
    try testing.expect(!f.composite);
    try testing.expectEqual(sans.glyphIndex(0x20ac), f.glyph(codeOf('A')));
    try testing.expectEqual(sans.glyphIndex('B'), f.glyph(codeOf('B')));
    try testing.expectEqual(sans.glyphIndex(0xe9), f.glyph(codeOf(0xe9))); // WinAnsi é
    try testing.expectEqual(0.7, f.width(codeOf('A')));
    try testing.expectEqual(0.8, f.width(codeOf('B')));
    try testing.expectEqual(0.25, f.width(codeOf('C')));
    try testing.expectEqualSlices(u21, &.{0x20ac}, textOf(&f, codeOf('A')));
    try testing.expectEqualSlices(u21, &.{'B'}, textOf(&f, codeOf('B')));
    // Courier: the mono font; no Widths: the bundled font's.
    const c = try testFont(&arena, &.{"<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold >>"});
    try testing.expectEqual(mono.glyphIndex('x'), c.glyph(codeOf('x')));
    const adv: f32 = @floatFromInt(mono.hMetric(mono.glyphIndex('x')).advance);
    try testing.expectApproxEqAbs(adv / @as(f32, @floatFromInt(mono.units_per_em)), c.width(codeOf('x')), 1e-6);
    // Standard Encoding by default: 0x27 is quoteright.
    try testing.expectEqualSlices(u21, &.{0x2019}, textOf(&c, codeOf(0x27)));
}

test "a fallback font: ligatures as their letters, bold from the name or flags" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sans = try ZFont.parse(bundled.sans);
    const f = try testFont(&arena, &.{"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding << /Differences [65 /fi] >> >>"});
    try testing.expect(f.bold);
    var buf: [3]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{ sans.glyphIndex('f'), sans.glyphIndex('i') }, f.glyphRun(codeOf('A'), &buf));
    try testing.expectEqualSlices(u16, &.{sans.glyphIndex('B')}, f.glyphRun(codeOf('B'), &buf));
    const g = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 262178 >>", // ForceBold
    });
    try testing.expect(g.bold);
    const h = try testFont(&arena, &.{"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"});
    try testing.expect(!h.bold);
}

test "W widths: ranges and lists looked up fast; later entries win" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [3 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /X /DW 500 /W [1 [100 200] 10 20 300 15 [400]] >>",
    });
    const w = struct {
        fn of(font: Font, cid: u32) f32 {
            return font.width(.{ .value = cid, .len = 2 });
        }
    }.of;
    try testing.expectApproxEqAbs(0.1, w(f, 1), 1e-6);
    try testing.expectApproxEqAbs(0.2, w(f, 2), 1e-6);
    try testing.expectApproxEqAbs(0.5, w(f, 3), 1e-6);
    try testing.expectApproxEqAbs(0.3, w(f, 10), 1e-6);
    try testing.expectApproxEqAbs(0.4, w(f, 15), 1e-6); // overlaps 10-20: later wins
    try testing.expectApproxEqAbs(0.3, w(f, 16), 1e-6);
    try testing.expectApproxEqAbs(0.5, w(f, 21), 1e-6);
    for (1..f.widths_w.len) |i| try testing.expect(f.widths_w[i].lo > f.widths_w[i - 1].hi); // sorted, apart
}

test "an embedded TrueType font: by Unicode when nonsymbolic, by byte when symbolic" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: test_font.TestFont = .{};
    defer t.deinit();
    const plain = try a.dupe(u8, try t.build(false));
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+Test /Encoding /WinAnsiEncoding /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 32 /FontFile2 4 0 R >>",
        try stream(a, "", plain),
    });
    try testing.expectEqual(1, f.glyph(codeOf('A')));
    try testing.expectEqual(3, f.glyph(codeOf('C')));
    try testing.expectEqual(0, f.glyph(codeOf('D')));
    try testing.expectEqual(0.6, f.width(codeOf('A'))); // the font's advance: no Widths
    var segs: std.ArrayList(path.Segment) = .empty;
    try f.outline(a, f.glyph(codeOf('A')), &segs);
    try testing.expect(segs.items.len > 0);
    var s: test_font.TestFont = .{ .cmap_id = .{ 3, 0 } };
    defer s.deinit();
    const symbol = try a.dupe(u8, try s.build(false));
    const g = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /TrueType /BaseFont /Sym /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile2 4 0 R >>",
        try stream(a, "", symbol),
    });
    try testing.expectEqual(2, g.glyph(codeOf('B')));
}

test "a bare CFF font: its built-in encoding, or names through Differences" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prog = try stream(a, "/Subtype /Type1C", &test_font.cff_table);
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile3 4 0 R >>",
        prog,
    });
    // ISOAdobe charset, Standard Encoding: ' ' is "space", glyph 1.
    try testing.expectEqual(1, f.glyph(codeOf(' ')));
    try testing.expectEqualSlices(u21, &.{' '}, textOf(&f, codeOf(' ')));
    var segs: std.ArrayList(path.Segment) = .empty;
    try f.outline(a, 1, &segs);
    try testing.expect(segs.items.len > 0);
    const g = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /Encoding << /Differences [65 /exclam] >> /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile3 4 0 R >>",
        prog,
    });
    try testing.expectEqual(2, g.glyph(codeOf('A'))); // exclam: SID 2, glyph 2
}

test "#451: a Type 1 program (FontFile): its glyphs drawn, widths from hsbw, names through its encoding or Differences" {
    const type1 = @import("type1.zig");
    const op = type1.op;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try type1.testProgram(a, &.{
        .{ ".notdef", &.{ 0, 250, op.hsbw, op.endchar } },
        .{ "A", &.{ 50, 600, op.hsbw, 0, 0, op.rmoveto, 500, op.hlineto, 700, op.vlineto, op.closepath, op.endchar } },
        .{ "B", &.{ 0, 450, op.hsbw, 0, 0, op.rmoveto, 100, op.hlineto, op.closepath, op.endchar } },
    }, &.{}, false);
    const prog = try std.fmt.allocPrint(a, "<< /Length {d} /Length1 0 /Length2 0 /Length3 0 >>\nstream\n{s}\nendstream", .{ data.len, data });
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile 4 0 R >>",
        prog,
    });
    try testing.expect(!f.fallback);
    const g = f.glyph(codeOf('A'));
    try testing.expectEqual(1, g);
    try testing.expectEqualSlices(u21, &.{'A'}, textOf(&f, codeOf('A')));
    try testing.expectApproxEqAbs(@as(f32, 0.6), f.width(codeOf('A')), 1e-6);
    var segs: std.ArrayList(path.Segment) = .empty;
    try f.outline(a, g, &segs);
    try testing.expectEqual(4, segs.items.len);
    try testing.expectApproxEqAbs(@as(f32, 0.55), segs.items[2].line.x, 1e-6);
    // Differences name glyphs over the program's own encoding.
    const d = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /Encoding << /Differences [65 /B] >> /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile 4 0 R >>",
        prog,
    });
    try testing.expectEqual(2, d.glyph(codeOf('A')));
    // Differences naming .notdef: glyph 0, not the code's own glyph.
    const nd = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /Encoding << /Differences [65 /.notdef] >> /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile 4 0 R >>",
        prog,
    });
    try testing.expectEqual(0, nd.glyph(codeOf('A')));
    // A broken program: the bundled font, as before.
    const broken = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 32 /FontFile 4 0 R >>",
        "<< /Length 4 >>\nstream\njunk\nendstream",
    });
    try testing.expect(broken.fallback);
}

test "a Type 1 program's decoding is charged to the document's budget" {
    const type1 = @import("type1.zig");
    const op = type1.op;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try type1.testProgram(a, &.{.{ "A", &.{ 0, 600, op.hsbw, op.endchar } }}, &.{}, false);
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+T /FontDescriptor 3 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile 4 0 R >>",
        try stream(a, "", data),
    } });
    var file = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    const d = try file.dictOf(.{ .ref = .{ .num = 2, .gen = 0 } }) orelse return error.TestNoFont;
    const before = file.kept_left;
    const f = try load(&file, d);
    try testing.expect(!f.fallback);
    try testing.expect(file.kept_left < before);
    // A growth the allocator below refuses gives its charge back.
    {
        var left: usize = 100;
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        var c: Charged = .{ .child = failing.allocator(), .left = &left };
        try testing.expectError(error.OutOfMemory, c.allocator().alloc(u8, 40));
        try testing.expectEqual(100, left);
    }
    // Too little left: the program isn't read, the bundled font stands in.
    file.kept_left = 8;
    const g = try load(&file, d);
    try testing.expect(g.fallback);
}

test "a Type0 font: Identity-H, W widths, CIDToGIDMap, ToUnicode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: test_font.TestFont = .{};
    defer t.deinit();
    const prog = try a.dupe(u8, try t.build(false));
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /BaseFont /T /Encoding /Identity-H /DescendantFonts [3 0 R] /ToUnicode 6 0 R >>",
        "<< /Type /Font /Subtype /CIDFontType2 /FontDescriptor 4 0 R /W [1 [700 710] 5 6 900] /DW 500 /CIDToGIDMap 7 0 R >>",
        "<< /Type /FontDescriptor /Flags 4 /FontFile2 5 0 R >>",
        try stream(a, "", prog),
        try stream(a, "", "1 begincodespacerange <0000> <FFFF> endcodespacerange 1 beginbfrange <0001> <0002> <0058> endbfrange"),
        try stream(a, "", "\x00\x00\x00\x03\x00\x02"),
    };
    const f = try testFont(&arena, &objects);
    try testing.expect(f.composite);
    var i: usize = 0;
    const c1 = f.next("\x00\x01\x00\x05", &i).?;
    try testing.expectEqual(Code{ .value = 1, .len = 2 }, c1);
    try testing.expectEqual(Code{ .value = 5, .len = 2 }, f.next("\x00\x01\x00\x05", &i).?);
    try testing.expectEqual(3, f.glyph(c1)); // through CIDToGIDMap
    try testing.expectEqual(2, f.glyph(.{ .value = 2, .len = 2 }));
    try testing.expectEqual(0, f.glyph(.{ .value = 9, .len = 2 })); // past the map
    try testing.expectEqual(0.7, f.width(c1));
    try testing.expectEqual(0.71, f.width(.{ .value = 2, .len = 2 }));
    try testing.expectEqual(0.9, f.width(.{ .value = 6, .len = 2 }));
    try testing.expectEqual(0.5, f.width(.{ .value = 9, .len = 2 }));
    try testing.expectEqualSlices(u21, &.{'Y'}, textOf(&f, .{ .value = 2, .len = 2 }));
    // CIDToGIDMap /Identity, the default.
    var objs2 = objects;
    objs2[1] = "<< /Type /Font /Subtype /CIDFontType2 /FontDescriptor 4 0 R >>";
    const g = try testFont(&arena, &objs2);
    try testing.expectEqual(2, g.glyph(.{ .value = 2, .len = 2 }));
    try testing.expectEqual(1, g.width(.{ .value = 2, .len = 2 })); // DW 1000
}

test "an embedded CMap: one-byte codes to CIDs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try testFont(&arena, &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /T /Encoding 3 0 R /DescendantFonts [<< /Subtype /CIDFontType2 /W [10 [300]] >>] >>",
        try stream(a, "/Type /CMap", "1 begincodespacerange <00> <FF> endcodespacerange 1 begincidrange <41> <5a> 10 endcidrange"),
    });
    var i: usize = 0;
    const c = f.next("AB", &i).?;
    try testing.expectEqual(Code{ .value = 'A', .len = 1 }, c);
    try testing.expectEqual(0.3, f.width(c)); // CID 10
}

test "broken fonts load as something, or fail; nothing crashes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: test_font.TestFont = .{};
    defer t.deinit();
    const prog = try testing.allocator.dupe(u8, try t.build(false));
    defer testing.allocator.free(prog);
    var prng: std.Random.DefaultPrng = .init(2394);
    const r = prng.random();
    const dicts = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType2 /FontDescriptor 3 0 R /W [1 [700 710] 5 6 900 2] /DW 500 >>] /ToUnicode 4 0 R >>",
        "<< /Type /Font /Subtype /TrueType /FirstChar 250 /LastChar 300 /Widths [1 2 3] /Encoding << /Differences [65 /A 300 /B /C] >> /FontDescriptor 3 0 R >>",
        "<< /Type /Font /Subtype /Type1 /FontDescriptor << /FontFile3 4 0 R >> >>",
        "<< /Type /Font /Subtype /Type3 /FontMatrix [0.01 0 0 0.01 0 0] /FirstChar 0 /LastChar 1 /Widths [100 200] >>",
    };
    for (0..1500) |k| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const body = try a.dupe(u8, dicts[k % dicts.len]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| body[r.uintLessThan(usize, body.len)] = "<>[]/ 0129RnW"[r.uintLessThan(usize, 13)];
        const font_prog = try a.dupe(u8, prog);
        for (0..r.uintLessThan(usize, 8)) |_| font_prog[r.uintLessThan(usize, font_prog.len)] = r.int(u8);
        const f = testFont(&arena, &.{
            body,
            "<< /Type /FontDescriptor /Flags 4 /FontFile2 5 0 R >>",
            try stream(a, "", "1 beginbfchar <0001> <0041> endbfchar"),
            try stream(a, "", font_prog),
        }) catch continue;
        var i: usize = 0;
        while (f.next("\x00\x01\x41\xff\x00", &i)) |c| {
            _ = f.width(c);
            _ = textOf(&f, c);
            var segs: std.ArrayList(path.Segment) = .empty;
            f.outline(a, f.glyph(c), &segs) catch {};
        }
    }
}

test "review of #369: many W entries over the same CIDs cost each CID once, the last winning" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try a.alloc(WRange, max_widths);
    for (rs, 0..) |*r, i| r.* = .{ .lo = @intCast(i % 2), .hi = 65535, .w = @floatFromInt(i) };
    rs[rs.len - 1] = .{ .lo = 10, .hi = 20, .w = -1 };
    const out = try disjoint(a, rs);
    try testing.expectEqualSlices(WRange, &.{
        .{ .lo = 0, .hi = 9, .w = max_widths - 2 },
        .{ .lo = 10, .hi = 20, .w = -1 },
        .{ .lo = 21, .hi = 65535, .w = max_widths - 2 },
    }, out);
}
