// SPDX-License-Identifier: MIT

//! `zui.media.djvu` (#980): DjVu 3 documents (DjVu3 Specification, Lizardtech
//! 2005): a single page (FORM:DJVU) or a bundled document (FORM:DJVM, its
//! DIRM directory naming each component's offset), each page composed from
//! its layers: the foreground mask (Sjbz, JB2, `jb2.zig`, with a shared
//! dictionary from a Djbz chunk of its own or an INCL'd FORM:DJVI), the
//! background (BG44, IW44, `iw44.zig`, or BGjp, JPEG) at a subsample of 1 to
//! 12, the foreground colours (FG44 at its subsample, or FGbz: a palette and a
//! colour per JB2 blit); the text layer (TXTz, BZZ-coded, or TXTa) as words
//! with their boxes, for search.
//!
//! Untrusted input: every chunk inside what holds it (`iff.zig`), at most
//! `max_pages` pages, components only at the DIRM's offsets and of the kinds
//! it says, an INCL naming a component of this file (else `Malformed`); an
//! indirect document (its components other files) `Unsupported`; a page's
//! layers held to `Options.max_pixels`; the text's zones to `max_zones`,
//! nested at most 8 deep (the zone kinds' depth), each within the text.
//!
//! ponytail: an Smmr (fax G4) mask, FGjp and the INFO gamma aren't read; an
//! INCL'd dictionary is decoded again for each page that names it.

const std = @import("std");
const iff = @import("iff.zig");
const bzz = @import("bzz.zig");
const jb2 = @import("jb2.zig");
const iw44 = @import("iw44.zig");
const jpeg = @import("../jpeg.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

pub const max_pages = 10000;
pub const max_zones = 1 << 20;
/// The most bytes a BZZ-coded chunk (a directory, a text layer, a palette's indices) may decode to.
pub const max_bzz = 16 << 20;

/// Whether `bytes` start as a DjVu document: "AT&T", then a FORM of a page (DJVU) or a bundle (DJVM).
pub fn isDjvu(bytes: []const u8) bool {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..8], "AT&TFORM")) return false;
    return std.mem.eql(u8, bytes[12..16], "DJVU") or std.mem.eql(u8, bytes[12..16], "DJVM");
}

pub const Options = struct {
    /// The most pixels a page, or a layer of it, may have.
    max_pixels: u64 = 1 << 26,
};

/// What a page's INFO chunk says.
pub const Info = struct {
    width: u16,
    height: u16,
    dpi: u16,
    /// Quarter turns clockwise to show it upright: 0 to 3.
    turns: u2,
};

/// A word (or the smallest zone holding text) on a page: its text and its box, in pixels, rows up from the bottom.
pub const Word = struct {
    text: []const u8,
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// Opaque 0xffRRGGBB, rows top first.
    pixels: []u32,

    pub fn deinit(i: Image, gpa: std.mem.Allocator) void {
        gpa.free(i.pixels);
    }
};

pub const Document = struct {
    /// Holds the page list and the shared components' ids.
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    /// Each page's FORM:DJVU.
    pages: []iff.Chunk,
    /// The bundled components (id, chunk) INCL chunks name.
    shared: []Component,
    opts: Options,

    const Component = struct { id: []const u8, form: iff.Chunk };

    /// The document in `bytes` (borrowed); `deinit` frees what it keeps of it.
    pub fn open(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
        var d: Document = .{ .arena = .init(gpa), .bytes = bytes, .pages = &.{}, .shared = &.{}, .opts = opts };
        errdefer d.arena.deinit();
        const a = d.arena.allocator();
        const top = try iff.top(bytes);
        if (std.mem.eql(u8, &top.kind, "DJVU")) {
            d.pages = try a.dupe(iff.Chunk, &.{top});
            return d;
        }
        if (!std.mem.eql(u8, &top.kind, "DJVM")) return error.Unsupported;
        var it = iff.Iterator.of(bytes, top);
        const dirm = (try it.next()) orelse return error.Malformed;
        if (!std.mem.eql(u8, &dirm.id, "DIRM")) return error.Malformed;
        try directory(gpa, &d, top, dirm.data);
        return d;
    }

    pub fn deinit(d: *Document) void {
        d.arena.deinit();
    }

    pub fn pageCount(d: *const Document) usize {
        return d.pages.len;
    }

    /// Page `i`'s INFO.
    pub fn info(d: *const Document, i: usize) Error!Info {
        var it = iff.Iterator.of(d.bytes, d.pages[i]);
        while (try it.next()) |c| if (std.mem.eql(u8, &c.id, "INFO")) return infoOf(c.data);
        return error.Malformed;
    }

    /// Page `i` composed, unturned. The caller frees it.
    pub fn render(d: *const Document, gpa: std.mem.Allocator, i: usize) Error!Image {
        return renderPage(gpa, d, d.pages[i]);
    }

    /// Page `i`'s words, in `arena` (none without a text layer).
    pub fn words(d: *const Document, arena: std.mem.Allocator, i: usize) Error![]Word {
        var it = iff.Iterator.of(d.bytes, d.pages[i]);
        while (try it.next()) |c| {
            if (std.mem.eql(u8, &c.id, "TXTz")) {
                const raw = try bzz.decode(arena, c.data, max_bzz);
                return textWords(arena, raw);
            }
            if (std.mem.eql(u8, &c.id, "TXTa")) return textWords(arena, c.data);
        }
        return &.{};
    }
};

fn infoOf(b: []const u8) Error!Info {
    if (b.len < 4) return error.Malformed;
    const w = std.mem.readInt(u16, b[0..2], .big);
    const h = std.mem.readInt(u16, b[2..4], .big);
    if (w == 0 or h == 0) return error.Malformed;
    // Older files stop short of the dpi and flags: 300 dpi, upright.
    const dpi: u16 = if (b.len >= 8) std.mem.readInt(u16, b[6..8], .little) else 300;
    const flags: u8 = if (b.len >= 10) b[9] else 1;
    const turns: u2 = switch (flags & 7) {
        6 => 3, // 90° counter-clockwise
        2 => 2,
        5 => 1, // 90° clockwise
        else => 0,
    };
    return .{ .width = w, .height = h, .dpi = if (dpi < 25 or dpi > 6000) 300 else dpi, .turns = turns };
}

/// A DJVM's pages and shared components from its DIRM, into `d`.
fn directory(gpa: std.mem.Allocator, d: *Document, top: iff.Chunk, dirm: []const u8) Error!void {
    const bytes = d.bytes;
    const a = d.arena.allocator();
    if (dirm.len < 3) return error.Malformed;
    if (dirm[0] & 0x80 == 0) return error.Unsupported; // indirect: its components are other files
    const n = std.mem.readInt(u16, dirm[1..3], .big);
    if (n == 0 or n > max_pages * 2) return error.Malformed;
    if (dirm.len < 3 + @as(usize, n) * 4) return error.Malformed;
    const raw = try bzz.decode(gpa, dirm[3 + @as(usize, n) * 4 ..], max_bzz);
    defer gpa.free(raw);
    // Sizes (INT24 each), flags (a byte each), then each id, name and title as flagged.
    if (raw.len < @as(usize, n) * 4) return error.Malformed;
    const flags = raw[@as(usize, n) * 3 ..][0..n];
    var at: usize = @as(usize, n) * 4;
    var pages: std.ArrayList(iff.Chunk) = .empty;
    var shared: std.ArrayList(Document.Component) = .empty;
    const top_start = @intFromPtr(top.data.ptr) - @intFromPtr(bytes.ptr);
    const top_end = top_start + top.data.len;
    for (0..n) |k| {
        const id = try zstr(raw, &at);
        if (flags[k] & 0x80 != 0) _ = try zstr(raw, &at);
        if (flags[k] & 0x40 != 0) _ = try zstr(raw, &at);
        const off = std.mem.readInt(u32, dirm[3 + k * 4 ..][0..4], .big);
        if (off < top_start or off >= top_end) return error.Malformed;
        const c = try iff.at(bytes[0..top_end], off);
        if (!std.mem.eql(u8, &c.id, "FORM")) return error.Malformed;
        switch (flags[k] & 0x3f) {
            1 => {
                if (!std.mem.eql(u8, &c.kind, "DJVU")) return error.Malformed;
                if (pages.items.len >= max_pages) return error.TooLarge;
                try pages.append(a, c);
            },
            // The id is in `raw`, freed on return: kept a copy.
            0 => if (std.mem.eql(u8, &c.kind, "DJVI")) try shared.append(a, .{ .id = try a.dupe(u8, id), .form = c }),
            else => {}, // thumbnails and others
        }
    }
    if (pages.items.len == 0) return error.Malformed;
    // Review of #1112: pages' and shared components' FORMs never overlap (one listed twice, or one nested in
    // another), so finding every page's INFO and every component's Djbz reads the file once at most.
    const ranges = try a.alloc([2]usize, pages.items.len + shared.items.len);
    for (pages.items, ranges[0..pages.items.len]) |c, *r| r.* = .{ c.offset, @intFromPtr(c.data.ptr) - @intFromPtr(bytes.ptr) + c.data.len };
    for (shared.items, ranges[pages.items.len..]) |c, *r| r.* = .{ c.form.offset, @intFromPtr(c.form.data.ptr) - @intFromPtr(bytes.ptr) + c.form.data.len };
    std.mem.sortUnstable([2]usize, ranges, {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0];
        }
    }.lt);
    for (ranges[0 .. ranges.len - 1], ranges[1..]) |x, y| if (y[0] < x[1]) return error.Malformed;
    d.pages = pages.items;
    d.shared = shared.items;
}

fn zstr(b: []const u8, at: *usize) Error![]const u8 {
    const end = std.mem.indexOfScalarPos(u8, b, at.*, 0) orelse return error.Malformed;
    defer at.* = end + 1;
    return b[at.*..end];
}

fn renderPage(gpa: std.mem.Allocator, d: *const Document, page: iff.Chunk) Error!Image {
    const bytes = d.bytes;
    var it = iff.Iterator.of(bytes, page);
    var inf: ?Info = null;
    var sjbz: ?[]const u8 = null;
    var djbz: ?[]const u8 = null;
    var fgbz: ?[]const u8 = null;
    var bgjp: ?[]const u8 = null;
    var fg: ?iw44.Layer = null;
    defer if (fg) |*l| l.deinit();
    var bg: ?iw44.Layer = null;
    defer if (bg) |*l| l.deinit();
    const Included = struct { form: iff.Chunk, scanned: bool = false, djbz: ?[]const u8 = null };
    var by_id: std.StringHashMapUnmanaged(Included) = .empty;
    defer by_id.deinit(gpa);
    while (try it.next()) |c| {
        const id = &c.id;
        if (std.mem.eql(u8, id, "INFO")) {
            inf = try infoOf(c.data);
        } else if (std.mem.eql(u8, id, "Sjbz")) {
            sjbz = c.data;
        } else if (std.mem.eql(u8, id, "Djbz")) {
            djbz = c.data;
        } else if (std.mem.eql(u8, id, "INCL")) {
            // Review of #1112: each component looked up and scanned once a page, however many INCLs name it.
            if (by_id.count() == 0) for (d.shared) |sh| {
                const e = try by_id.getOrPut(gpa, sh.id);
                if (!e.found_existing) e.value_ptr.* = .{ .form = sh.form };
            };
            const e = by_id.getPtr(c.data) orelse return error.Malformed;
            if (!e.scanned) {
                e.scanned = true;
                var sub = iff.Iterator.of(bytes, e.form);
                while (try sub.next()) |sc| if (std.mem.eql(u8, &sc.id, "Djbz")) {
                    e.djbz = sc.data;
                };
            }
            if (e.djbz) |b| djbz = b;
        } else if (std.mem.eql(u8, id, "FGbz")) {
            fgbz = c.data;
        } else if (std.mem.eql(u8, id, "BG44")) {
            if (bg == null) bg = iw44.Layer.init(gpa);
            try bg.?.chunk(c.data, d.opts.max_pixels);
        } else if (std.mem.eql(u8, id, "FG44")) {
            if (fg == null) fg = iw44.Layer.init(gpa);
            try fg.?.chunk(c.data, d.opts.max_pixels);
        } else if (std.mem.eql(u8, id, "BGjp")) {
            bgjp = c.data;
        } else if (std.mem.eql(u8, id, "Smmr")) {
            return error.Unsupported;
        }
    }
    const info = inf orelse return error.Malformed;
    const w: u32 = info.width;
    const h: u32 = info.height;
    if (@as(u64, w) * h > d.opts.max_pixels) return error.TooLarge;
    const out = try gpa.alloc(u32, @as(usize, w) * h);
    errdefer gpa.free(out);

    // The background: white unless a layer gives one.
    @memset(out, 0xffffffff);
    if (bg) |*l| {
        const px = try l.render(gpa);
        defer gpa.free(px);
        try spread(out, w, h, px, l.width, l.height);
    } else if (bgjp) |j| {
        const img = jpeg.decode(gpa, j, .{ .max_pixels = d.opts.max_pixels }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            else => error.Malformed,
        };
        defer img.deinit(gpa);
        try spread(out, w, h, img.pixels, img.width, img.height);
    }

    const mask_data = sjbz orelse return .{ .width = w, .height = h, .pixels = out };
    var lib: ?jb2.Library = null;
    defer if (lib) |*l| l.deinit(gpa);
    if (djbz) |dict| lib = try jb2.decodeLibrary(gpa, dict, null, d.opts.max_pixels);
    var pal: ?Palette = if (fgbz) |p| try Palette.read(gpa, p) else null;
    defer if (pal) |*p| p.deinit(gpa);
    var painting: Painting = .{ .out = out, .w = w, .h = h, .pal = if (pal) |*p| p else undefined };
    const painter: ?jb2.Painter = if (pal != null) .{ .ctx = &painting, .paint = Painting.paint } else null;
    const mask = try jb2.decodePage(gpa, mask_data, if (lib) |*l| l else null, d.opts.max_pixels, painter);
    defer mask.deinit(gpa);
    if (mask.w != w or mask.h != h) return error.Malformed;

    if (pal != null) {
        // Painted as each blit was placed.
    } else if (fg) |*l| {
        const px = try l.render(gpa);
        defer gpa.free(px);
        const f = try factor(w, h, l.width, l.height);
        // Review of #1112: rows bottom up, as DjVu stores them: the layer's cells line up with the page's
        // bottom edge, a partial cell at the top.
        const dy = l.height * f - h;
        for (0..h) |y| for (0..w) |x| if (mask.px[y * w + x] != 0) {
            out[y * w + x] = px[@min((y + dy) / f, l.height - 1) * l.width + @min(x / f, l.width - 1)];
        };
    } else {
        for (out, mask.px) |*o, m| if (m != 0) {
            o.* = 0xff000000;
        };
    }
    return .{ .width = w, .height = h, .pixels = out };
}

/// The subsample a layer of `lw` × `lh` is of a page of `w` × `h`: each side its page's rounded up.
fn factor(w: u32, h: u32, lw: u32, lh: u32) Error!u32 {
    var f: u32 = 1;
    while (f <= 12) : (f += 1) if ((w + f - 1) / f == lw and (h + f - 1) / f == lh) return f;
    return error.Malformed;
}

/// A layer at its subsample laid over the whole page, each page pixel the layer's under its centre, bilinearly.
fn spread(out: []u32, w: u32, h: u32, px: []const u32, lw: u32, lh: u32) Error!void {
    const f = try factor(w, h, lw, lh);
    if (f == 1) {
        @memcpy(out, px[0..out.len]);
        return;
    }
    // The layer's cells lined up with the page's bottom edge (rows bottom up), as the foreground's.
    const dy = lh * f - h;
    for (0..h) |y| {
        // The page pixel's centre in the layer's pixels, less a half: fixed point, 8 bits.
        const fy: i64 = @max(0, @as(i64, @intCast((2 * (y + dy) + 1) * 256 / (2 * f))) - 128);
        const y0: usize = @min(@as(usize, @intCast(fy >> 8)), lh - 1);
        const y1 = @min(y0 + 1, lh - 1);
        const ty: u32 = @intCast(fy & 255);
        for (0..w) |x| {
            const fx: i64 = @max(0, @as(i64, @intCast((2 * x + 1) * 256 / (2 * f))) - 128);
            const x0: usize = @min(@as(usize, @intCast(fx >> 8)), lw - 1);
            const x1 = @min(x0 + 1, lw - 1);
            const tx: u32 = @intCast(fx & 255);
            var o: u32 = 0xff000000;
            inline for (.{ 16, 8, 0 }) |sh| {
                const c00 = (px[y0 * lw + x0] >> sh) & 255;
                const c01 = (px[y0 * lw + x1] >> sh) & 255;
                const c10 = (px[y1 * lw + x0] >> sh) & 255;
                const c11 = (px[y1 * lw + x1] >> sh) & 255;
                const top = c00 * (256 - tx) + c01 * tx;
                const bot = c10 * (256 - tx) + c11 * tx;
                o |= ((top * (256 - ty) + bot * ty + 32768) >> 16) << sh;
            }
            out[y * w + x] = o;
        }
    }
}

/// FGbz: a palette, and (when its version's top bit says so) a colour index per JB2 blit.
const Palette = struct {
    colours: []u32,
    indices: []u16,

    fn read(gpa: std.mem.Allocator, data: []const u8) Error!Palette {
        if (data.len < 3) return error.Malformed;
        const n = std.mem.readInt(u16, data[1..3], .big);
        if (n == 0 or data.len - 3 < @as(usize, n) * 3) return error.Malformed;
        const colours = try gpa.alloc(u32, n);
        errdefer gpa.free(colours);
        for (colours, 0..) |*c, i| {
            const p = data[3 + i * 3 ..][0..3];
            c.* = 0xff000000 | @as(u32, p[2]) << 16 | @as(u32, p[1]) << 8 | p[0];
        }
        if (data[0] & 0x80 == 0) return .{ .colours = colours, .indices = &.{} };
        const rest = data[3 + @as(usize, n) * 3 ..];
        if (rest.len < 3) return error.Malformed;
        const count = std.mem.readInt(u24, rest[0..3], .big);
        const raw = try bzz.decode(gpa, rest[3..], @min(max_bzz, @as(usize, count) * 2));
        defer gpa.free(raw);
        if (raw.len != @as(usize, count) * 2) return error.Malformed;
        const indices = try gpa.alloc(u16, count);
        for (indices, 0..) |*x, i| {
            x.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .big);
            if (x.* >= n) {
                gpa.free(indices);
                return error.Malformed;
            }
        }
        return .{ .colours = colours, .indices = indices };
    }

    fn deinit(p: *Palette, gpa: std.mem.Allocator) void {
        gpa.free(p.colours);
        gpa.free(p.indices);
    }
};

/// Each blit's black pixels in its palette colour, later blits over earlier ones; a blit with no index the
/// palette's first colour.
const Painting = struct {
    out: []u32,
    w: u32,
    h: u32,
    pal: *const Palette,

    fn paint(ctx: *anyopaque, blit: usize, b: *const jb2.Bitmap, left: i64, top: i64) jb2.Error!void {
        const p: *Painting = @ptrCast(@alignCast(ctx));
        const c = p.pal.colours[if (blit < p.pal.indices.len) p.pal.indices[blit] else 0];
        for (0..b.h) |yy| {
            const y = top + @as(i64, @intCast(yy));
            if (y < 0 or y >= p.h) continue;
            for (0..b.w) |xx| {
                const x = left + @as(i64, @intCast(xx));
                if (x < 0 or x >= p.w) continue;
                if (b.px[yy * b.w + xx] != 0) p.out[@as(usize, @intCast(y)) * p.w + @as(usize, @intCast(x))] = c;
            }
        }
    }
};

/// TXTa's (or TXTz's, decoded) zones: the deepest ones holding text, as words.
fn textWords(arena: std.mem.Allocator, b: []const u8) Error![]Word {
    if (b.len < 3) return &.{};
    const len = std.mem.readInt(u24, b[0..3], .big);
    if (len > b.len - 3) return error.Malformed;
    const text = b[3..][0..len];
    // Checked once: a layer not UTF-8 gives no words (spans and search take UTF-8), and each word
    // only needs its ends on characters, whatever zones overlap.
    if (!std.unicode.utf8ValidateSlice(text)) return &.{};
    var r: Reader = .{ .b = b, .at = 3 + @as(usize, len), .text = text };
    if (r.at >= b.len) return &.{};
    r.at += 1; // version
    var out: std.ArrayList(Word) = .empty;
    if (r.at < b.len) _ = try r.one(arena, &out, null, null, 0);
    return out.items;
}

const Zone = struct { kind: u8, x0: i64, y0: i64, x1: i64, y1: i64, start: i64, len: i64 };

fn clampI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

const Reader = struct {
    b: []const u8,
    at: usize,
    text: []const u8,
    count: usize = 0,
    used: usize = 0,

    fn int(r: *Reader, comptime I: type) Error!I {
        const n = @divExact(@typeInfo(I).int.bits, 8);
        if (r.b.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return std.mem.readInt(I, r.b[r.at..][0..n], .big);
    }

    /// One zone and its children; `prev` its previous sibling, `parent` its parent.
    fn one(r: *Reader, arena: std.mem.Allocator, out: *std.ArrayList(Word), parent: ?Zone, prev: ?Zone, depth: u8) Error!Zone {
        if (depth > 8) return error.Malformed;
        r.count += 1;
        if (r.count > max_zones) return error.TooLarge;
        const kind = try r.int(u8);
        if (kind < 1 or kind > 7) return error.Malformed;
        const dx: i64 = @as(i64, try r.int(u16)) - 0x8000;
        const dy: i64 = @as(i64, try r.int(u16)) - 0x8000;
        const zw: i64 = @as(i64, try r.int(u16)) - 0x8000;
        const zh: i64 = @as(i64, try r.int(u16)) - 0x8000;
        const ds: i64 = @as(i64, try r.int(u16)) - 0x8000;
        const len: i64 = try r.int(u24);
        const kids = try r.int(u24);
        var z: Zone = .{ .kind = kind, .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .start = 0, .len = len };
        // Positions as DjVuLibre writes them (rows up): from the previous sibling's lower left (page,
        // paragraph, line) or lower right (the rest), else from the parent's upper left.
        if (prev) |p| {
            if (kind == 1 or kind == 4 or kind == 5) {
                z.x0 = p.x0 + dx;
                z.y0 = p.y0 - dy - zh;
            } else {
                z.x0 = p.x1 + dx;
                z.y0 = p.y0 + dy;
            }
            z.start = p.start + p.len + ds;
        } else if (parent) |p| {
            z.x0 = p.x0 + dx;
            z.y0 = p.y1 - dy - zh;
            z.start = p.start + ds;
        } else {
            z.x0 = dx;
            z.y0 = dy;
            z.start = ds;
        }
        z.x1 = z.x0 + zw;
        z.y1 = z.y0 + zh;
        var last: ?Zone = null;
        for (0..kids) |_| last = try r.one(arena, out, z, last, depth + 1);
        if (kids == 0 and len > 0) {
            if (z.start < 0 or z.start + len > r.text.len) return error.Malformed;
            // Zones' text read at most a few times the text's length in all (trimming walks it).
            r.used += @intCast(len);
            if (r.used > 4 * r.text.len + 4096) return error.TooLarge;
            const start: usize = @intCast(z.start);
            const end: usize = @intCast(z.start + len);
            const on_chars = r.text[start] & 0xc0 != 0x80 and (end == r.text.len or r.text[end] & 0xc0 != 0x80);
            const t = std.mem.trim(u8, r.text[start..end], " \t\r\n\x0b\x1d\x1e\x1f\x00");
            // Each step at most 2^16 from the last, at most `max_zones` of them: within an i64, held to an i32.
            if (t.len > 0 and on_chars) try out.append(arena, .{ .text = t, .x0 = clampI32(z.x0), .y0 = clampI32(z.y0), .x1 = clampI32(z.x1), .y1 = clampI32(z.y1) });
        }
        return z;
    }
};

test {
    _ = @import("zp.zig");
    _ = @import("bzz.zig");
    _ = @import("jb2.zig");
    _ = @import("iw44.zig");
    _ = @import("test_djvu.zig");
}

const T = @import("test_djvu.zig");

fn renderRef(file: []const u8, page: usize, ref_bytes: []const u8) !struct { worst: u32, differ: usize } {
    const gpa = std.testing.allocator;
    var d = try Document.open(gpa, file, .{});
    defer d.deinit();
    const img = try d.render(gpa, page);
    defer img.deinit(gpa);
    const r = try T.ref(gpa, ref_bytes);
    defer r.deinit(gpa);
    try std.testing.expectEqual(r.w, img.width);
    try std.testing.expectEqual(r.h, img.height);
    const c = T.compare(r, img.pixels);
    return .{ .worst = c.worst, .differ = c.differ };
}

test "djvu (#980): bilevel, photo and FGbz compound pages exactly as ddjvu draws them" {
    inline for (.{ .{ "text.djvu", "text.ref.pbm" }, .{ "photo.djvu", "photo.ref.ppm" }, .{ "gray.djvu", "gray.ref.ppm" }, .{ "compound.djvu", "compound.ref.ppm" } }) |f| {
        const c = try renderRef(@embedFile("../testdata/djvu/" ++ f[0]), 0, @embedFile("../testdata/djvu/" ++ f[1]));
        try std.testing.expectEqual(@as(usize, 0), c.differ);
    }
}

test "djvu: an FG44 compound (foreground at 1/12, background at 1/4) and a BGjp page within ddjvu's scaling of the layers" {
    try nearRef(@embedFile("../testdata/djvu/compound2.djvu"), @embedFile("../testdata/djvu/compound2.ref.ppm"));
}

test "djvu: a BGjp page: the JPEG at its subsample under the mask's black" {
    // ddjvu built without libjpeg leaves BGjp out: the page against the JPEG decoded alone.
    const gpa = std.testing.allocator;
    const file = @embedFile("../testdata/djvu/bgjp.djvu");
    var d = try Document.open(gpa, file, .{});
    defer d.deinit();
    const img = try d.render(gpa, 0);
    defer img.deinit(gpa);
    var it = iff.Iterator.of(file, try iff.top(file));
    const j = while (try it.next()) |c| {
        if (std.mem.eql(u8, &c.id, "BGjp")) break c.data;
    } else unreachable;
    const bg = try jpeg.decode(gpa, j, .{});
    defer bg.deinit(gpa);
    const want = try gpa.alloc(u32, img.pixels.len);
    defer gpa.free(want);
    try spread(want, 200, 90, bg.pixels, bg.width, bg.height);
    const mask = try T.ref(gpa, @embedFile("../testdata/djvu/text.ref.pbm"));
    defer mask.deinit(gpa);
    for (img.pixels, want, mask.px) |got, w, m| try std.testing.expectEqual(if (m == 0xff000000) 0xff000000 else w, got);
}

fn nearRef(file: []const u8, ref_bytes: []const u8) !void {
    const gpa = std.testing.allocator;
    var d = try Document.open(gpa, file, .{});
    defer d.deinit();
    const img = try d.render(gpa, 0);
    defer img.deinit(gpa);
    const r = try T.ref(gpa, ref_bytes);
    defer r.deinit(gpa);
    // Each layer is exact (iw44's tests); a subsampled one spread over the page lined up with its bottom edge
    // (review of #1112), within ddjvu's rounding.
    var sum: u64 = 0;
    var far: usize = 0;
    for (img.pixels, r.px) |a, b| {
        var most: u32 = 0;
        inline for (.{ 16, 8, 0 }) |sh| {
            const dd: u32 = @abs(@as(i32, @intCast((a >> sh) & 255)) - @as(i32, @intCast((b >> sh) & 255)));
            sum += dd;
            most = @max(most, dd);
        }
        far += @intFromBool(most > 64);
    }
    try std.testing.expect(sum / (img.pixels.len * 3) <= 1);
    try std.testing.expectEqual(@as(usize, 0), far);
}

test "djvu: a bundled document's pages, their INFO, and a text layer's words with their boxes" {
    const gpa = std.testing.allocator;
    const c1 = try renderRef(@embedFile("../testdata/djvu/bundle.djvu"), 0, @embedFile("../testdata/djvu/text.ref.pbm"));
    const c2 = try renderRef(@embedFile("../testdata/djvu/bundle.djvu"), 1, @embedFile("../testdata/djvu/photo.ref.ppm"));
    try std.testing.expectEqual(@as(usize, 0), c1.differ + c2.differ);
    var d = try Document.open(gpa, @embedFile("../testdata/djvu/bundle.djvu"), .{});
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 2), d.pageCount());
    const i = try d.info(1);
    try std.testing.expectEqual(Info{ .width = 96, .height = 64, .dpi = 100, .turns = 0 }, i);

    var z = try Document.open(gpa, @embedFile("../testdata/djvu/zones.djvu"), .{});
    defer z.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ws = try z.words(arena.allocator(), 0);
    // As djvused print-txt gives them (zones.sexp): rows up from the bottom.
    const want = [_]Word{
        .{ .text = "ABCDE", .x0 = 3, .y0 = 70, .x1 = 40, .y1 = 86 },
        .{ .text = "jEBCA", .x0 = 50, .y0 = 72, .x1 = 120, .y1 = 85 },
        .{ .text = "D", .x0 = 5, .y0 = 50, .x1 = 15, .y1 = 66 },
        .{ .text = "A", .x0 = 16, .y0 = 51, .x1 = 30, .y1 = 65 },
        .{ .text = "B", .x0 = 40, .y0 = 52, .x1 = 100, .y1 = 64 },
        .{ .text = "CAB", .x0 = 10, .y0 = 20, .x1 = 60, .y1 = 40 },
        .{ .text = "jade", .x0 = 70, .y0 = 21, .x1 = 170, .y1 = 39 },
        .{ .text = "ACED", .x0 = 12, .y0 = 5, .x1 = 90, .y1 = 18 },
    };
    try std.testing.expectEqual(want.len, ws.len);
    for (want, ws) |a, b| {
        try std.testing.expectEqualStrings(a.text, b.text);
        try std.testing.expectEqual([4]i32{ a.x0, a.y0, a.x1, a.y1 }, [4]i32{ b.x0, b.y0, b.x1, b.y1 });
    }
}

test "djvu: pages INCLuding a shared dictionary (FORM:DJVI's Djbz) as ddjvu draws them; an INCL naming nothing malformed" {
    const file = @embedFile("../testdata/djvu/shared.djvu");
    const c1 = try renderRef(file, 0, @embedFile("../testdata/djvu/shared1.ref.pbm"));
    const c2 = try renderRef(file, 1, @embedFile("../testdata/djvu/shared2.ref.pbm"));
    try std.testing.expectEqual(@as(usize, 0), c1.differ + c2.differ);
    // The INCL's id changed to one no component has.
    const gpa = std.testing.allocator;
    const bad = try gpa.dupe(u8, file);
    defer gpa.free(bad);
    const at = std.mem.indexOf(u8, bad, "INCL").? + 8;
    bad[at] = 'X';
    var d = try Document.open(gpa, bad, .{});
    defer d.deinit();
    try std.testing.expectError(error.Malformed, d.render(gpa, 0));
}

test "djvu: an indirect document Unsupported; a page past the pixel cap TooLarge; INFO's turns and old short INFO chunks" {
    const gpa = std.testing.allocator;
    const file = @embedFile("../testdata/djvu/bundle.djvu");
    const ind = try gpa.dupe(u8, file);
    defer gpa.free(ind);
    ind[std.mem.indexOf(u8, ind, "DIRM").? + 8] &= 0x7f; // the bundled bit cleared
    try std.testing.expectError(error.Unsupported, Document.open(gpa, ind, .{}));
    var d = try Document.open(gpa, @embedFile("../testdata/djvu/photo.djvu"), .{ .max_pixels = 96 * 64 - 1 });
    defer d.deinit();
    try std.testing.expectError(error.TooLarge, d.render(gpa, 0));
    try std.testing.expectEqual(@as(u2, 1), (try infoOf(&.{ 0, 1, 0, 1, 26, 0, 44, 1, 22, 5 })).turns);
    try std.testing.expectEqual(@as(u2, 3), (try infoOf(&.{ 0, 1, 0, 1, 26, 0, 44, 1, 22, 6 })).turns);
    try std.testing.expectEqual(@as(u2, 2), (try infoOf(&.{ 0, 1, 0, 1, 26, 0, 44, 1, 22, 2 })).turns);
    const old = try infoOf(&.{ 0, 8, 0, 4, 20, 0 });
    try std.testing.expectEqual(@as(u16, 300), old.dpi);
    try std.testing.expectError(error.Malformed, infoOf(&.{ 0, 0, 0, 4 }));
}

fn everything(gpa: std.mem.Allocator, file: []const u8) !void {
    var d = try Document.open(gpa, file, .{ .max_pixels = 1 << 20 });
    defer d.deinit();
    for (0..d.pageCount()) |i| {
        if (d.render(gpa, i)) |img| img.deinit(gpa) else |e| if (e == error.OutOfMemory) return e;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = d.words(arena.allocator(), i) catch |e| if (e == error.OutOfMemory) return e;
        _ = d.info(i) catch {};
    }
}

test "djvu: every prefix and flipped bytes of documents never panic; out of memory anywhere leaks nothing" {
    const gpa = std.testing.allocator;
    inline for (.{ "bundle.djvu", "compound.djvu", "zones.djvu", "shared.djvu", "compound2.djvu" }) |name| {
        const file = @embedFile("../testdata/djvu/" ++ name);
        var n: usize = 0;
        while (n < file.len) : (n += 1 + file.len / 300) everything(gpa, file[0..n]) catch {};
        const buf = try gpa.dupe(u8, file);
        defer gpa.free(buf);
        var prng = std.Random.DefaultPrng.init(7);
        for (0..150) |_| {
            @memcpy(buf, file);
            buf[prng.random().uintLessThan(usize, buf.len)] ^= prng.random().int(u8) | 1;
            everything(gpa, buf) catch {};
        }
    }
    inline for (.{ "shared.djvu", "zones.djvu", "compound.djvu" }) |name| {
        try std.testing.checkAllAllocationFailures(gpa, everything, .{@embedFile("../testdata/djvu/" ++ name)});
    }
}

test "djvu: a bundle whose directory names titles for its pages: each title read past, the pages where they were" {
    const c = try renderRef(@embedFile("../testdata/djvu/titled.djvu"), 1, @embedFile("../testdata/djvu/photo.ref.ppm"));
    try std.testing.expectEqual(@as(usize, 0), c.differ);
}

test "djvu: a text layer's words not UTF-8 left out (security review of #980)" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // TXTa: the text "\x80AB", version 1, a page zone holding one word zone over all of it.
    const text = "\x80AB";
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try b.appendSlice(gpa, &.{ 0, 0, text.len });
    try b.appendSlice(gpa, text);
    try b.append(gpa, 1);
    const zone = struct {
        fn put(l: *std.ArrayList(u8), g: std.mem.Allocator, kind: u8, start: i32, len: u24, kids: u24) !void {
            try l.append(g, kind);
            for ([_]u16{ 0x8000, 0x8000, 0x8000 + 10, 0x8000 + 10, @intCast(0x8000 + start) }) |v| try l.appendSlice(g, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
            for ([_]u24{ len, kids }) |v| try l.appendSlice(g, &std.mem.toBytes(std.mem.nativeToBig(u24, v))[0..3].*);
        }
    }.put;
    try zone(&b, gpa, 1, 0, text.len, 1);
    try zone(&b, gpa, 6, 0, text.len, 0);
    const ws = try textWords(arena.allocator(), b.items);
    try std.testing.expectEqual(@as(usize, 0), ws.len);
}

test "djvu: overlapping word zones read the text a bounded number of times; a word cutting a character left out (security review of #980)" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const zone = struct {
        fn put(l: *std.ArrayList(u8), g: std.mem.Allocator, kind: u8, start: i32, len: u24, kids: u24) !void {
            try l.append(g, kind);
            for ([_]u16{ 0x8000, 0x8000, 0x8000 + 10, 0x8000 + 10, @intCast(0x8000 + start) }) |v| try l.appendSlice(g, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
            for ([_]u24{ len, kids }) |v| try l.appendSlice(g, &std.mem.toBytes(std.mem.nativeToBig(u24, v))[0..3].*);
        }
    }.put;
    // 4000 bytes of text, 2000 words each over all of it: refused once their reads pass the bound.
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try b.appendSlice(gpa, &.{ 0, 0x0f, 0xa0 });
    try b.appendNTimes(gpa, 'a', 4000);
    try b.append(gpa, 1);
    try zone(&b, gpa, 1, 0, 4000, 2000);
    for (0..2000) |k| try zone(&b, gpa, 6, if (k == 0) 0 else -4000, 4000, 0);
    try std.testing.expectError(error.TooLarge, textWords(arena.allocator(), b.items));
    // "é" split: a word of its second byte left out, one of the whole kept.
    b.clearRetainingCapacity();
    try b.appendSlice(gpa, &.{ 0, 0, 3, 'x', 0xc3, 0xa9, 1 });
    try zone(&b, gpa, 1, 0, 3, 2);
    try zone(&b, gpa, 6, 2, 1, 0); // its second byte
    try zone(&b, gpa, 6, -2, 2, 0); // the whole of it, from the end of the one before
    const ws = try textWords(arena.allocator(), b.items);
    try std.testing.expectEqual(@as(usize, 1), ws.len);
}

test "review of #1112: a directory listing one page FORM twice, or one inside another, is malformed" {
    const gpa = std.testing.allocator;
    const file = @embedFile("../testdata/djvu/bundle.djvu");
    var good = try Document.open(gpa, file, .{});
    defer good.deinit();
    try std.testing.expect(good.pageCount() >= 2);
    const bad = try gpa.dupe(u8, file);
    defer gpa.free(bad);
    const dirm = std.mem.indexOf(u8, bad, "DIRM").? + 8;
    @memcpy(bad[dirm + 7 ..][0..4], bad[dirm + 3 ..][0..4]);
    try std.testing.expectError(error.Malformed, Document.open(gpa, bad, .{}));
}
