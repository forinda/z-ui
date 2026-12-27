// SPDX-License-Identifier: MIT

//! The HEIF container (#975): the primary image item of an ISO/IEC
//! 23008-12 file in ISO/IEC 14496-12 (ISOBMFF) boxes, with its coded
//! bitstreams and properties, for a codec to decode; and those coded as
//! JPEG (HEIF Annex H) or AV1 (AVIF, #976) decoded here.
//!
//! Spec: ISO/IEC 23008-12:2022 (HEIF), ISO/IEC 14496-12:2022 (ISOBMFF
//! § 8.11: meta, hdlr, pitm, iloc, iinf, iref, idat; § 8.11.14 iprp),
//! ISO/IEC 23000-22 (MIAF) for the order of transformations; AV1 Image
//! File Format (AVIF) 1.1 for AV1 items, ITU-T H.273 for `nclx`.
//!
//! `parse` reads `ftyp` (a HEIF brand), then the file-level `meta`: its
//! `hdlr` (`pict`), `pitm` (the primary item), `iinf`'s `infe` entries
//! (versions 2 and 3), `iloc` (versions 0 to 2; extents in the file or
//! in `idat`, construction methods 0 and 1), `iref` (versions 0 and 1)
//! and `iprp`'s `ipco` and `ipma`. The primary item is a coded image
//! (`jpeg`, `av01`, `hvc1`/`hev1`) or a `grid` of them; its `ispe`,
//! `colr` (an ICC profile, and `nclx` coded colour), `clap`, `irot` and
//! `imir` in the order associated, `av1C`/`hvcC`/`jpgC` configuration,
//! and an alpha auxiliary image (`auxl`, `auxC`; `prem` premultiplied)
//! are given as a `Container`. Thumbnails and metadata items are passed
//! over. `decode` decodes JPEG items and AV1 ones (`media.av1`: av1C's
//! OBUs then the item's, turned to colour by nclx's matrix and range,
//! else the sequence header's), puts grids together, applies the alpha,
//! the profile and the transformations; HEVC is `Unsupported`.
//!
//! Untrusted input: every box's size checked against what holds it
//! (64-bit sizes too), boxes read only at the levels the spec puts them
//! (no recursion), counts bounded (`max_items`, `max_properties`,
//! `max_extents`), a grid's size, and its tiles' together, checked
//! against `Options.max_pixels` before anything is decoded, a grid's tile
//! never a grid (so references can't loop).
// ponytail: derived images other than grids (iden, iovl), image
// sequences (tracks), protected items, external data references and
// construction method 2 are `Unsupported`; nclx's primaries and
// transfer aren't applied (sRGB assumed), its matrix only for AV1; AV1's
// a1op/lsel/a1lx and film grain aren't read; a premultiplied image's JPEG items'
// own ICC profile isn't applied (only colr's is, once the alpha is
// known: the JPEG decoder would map premultiplied colour).

const std = @import("std");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const icc = @import("icc.zig");
const av1 = @import("av1/av1.zig");
const test_icc = @import("test_icc.zig");

/// Why a file couldn't be read.
pub const Error = error{
    /// Not a HEIF file, or a broken one.
    Malformed,
    /// Valid, but what this reader doesn't: a codec not here yet, a kind
    /// of item or an essential property it doesn't know.
    Unsupported,
    /// Over `Options.max_pixels` or one of the counts' bounds.
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

pub const Options = struct {
    /// The most pixels the image may have; a grid's tiles together may
    /// have four times that.
    max_pixels: u64 = 1 << 26,
};

/// At most this many items, properties and extents (all items' together)
/// are read.
pub const max_items = 4096;
pub const max_properties = 4096;
pub const max_extents = 1 << 16;

/// A coded image's codec.
pub const Codec = enum { jpeg, av1, hevc };

/// One coded image: its bitstream and what the codec needs.
pub const Coded = struct {
    codec: Codec,
    /// The item's data, its extents in order.
    data: []const u8,
    /// Its configuration property's body (`av1C`, `hvcC`, `jpgC`), or empty.
    config: []const u8,
    /// Its `ispe`.
    width: u32,
    height: u32,
};

/// An image as coded: one item, or a grid's tiles in rows, top first.
pub const Picture = struct {
    tiles: []const Coded,
    columns: u32 = 1,
    rows: u32 = 1,
    /// The size it is put together at (a grid's output size).
    width: u32,
    height: u32,
};

/// A fraction of a `clap`.
pub const Fraction = struct { n: i64, d: i64 };

/// A `clap`: the clean aperture's sides and its centre's offset from the
/// picture's.
pub const Clap = struct { width: Fraction, height: Fraction, x: Fraction, y: Fraction };

/// What's done to the picture once decoded, in order.
pub const Transform = union(enum) {
    /// `clap`: the clean aperture's sides and its centre's offset from
    /// the picture's.
    crop: Clap,
    /// `irot`: quarter turns anticlockwise.
    rotate: u2,
    /// `imir`: 0 flips top to bottom, 1 left to right.
    mirror: u1,
};

/// H.273's code points, as a `colr` box of type `nclx` gives them.
pub const Nclx = struct {
    primaries: u16,
    transfer: u16,
    matrix: u16,
    full_range: bool,
};

/// The primary image of a file, as `parse` found it.
pub const Container = struct {
    arena: std.heap.ArenaAllocator,
    color: Picture,
    alpha: ?Picture = null,
    /// The colour is premultiplied by the alpha (`prem`).
    premultiplied: bool = false,
    /// Its ICC profile, from `colr`.
    profile: ?[]const u8 = null,
    /// Its coded colour (a `colr` of type `nclx`): an AV1 item's matrix and
    /// range in place of its sequence header's.
    nclx: ?Nclx = null,
    transforms: []const Transform = &.{},

    pub fn deinit(c: *Container) void {
        c.arena.deinit();
    }
};

/// The brands that name HEIF images (ISO/IEC 23008-12 Annex B, MIAF, AVIF).
const brands = [_]*const [4]u8{ "mif1", "mif2", "msf1", "heic", "heix", "heim", "heis", "hevc", "hevx", "avif", "avis" };

/// Whether `bytes` start with an `ftyp` box naming a HEIF brand.
pub fn isHeif(bytes: []const u8) bool {
    return ftypNames(bytes, &brands);
}

/// Whether `bytes` are HEIF whose brands name AV1 images (AVIF § 9.1:
/// `avif` for still images, `avis` for sequences).
pub fn isAvif(bytes: []const u8) bool {
    return ftypNames(bytes, &.{ "avif", "avis" });
}

fn ftypNames(bytes: []const u8, names: []const *const [4]u8) bool {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[4..8], "ftyp")) return false;
    // A size of 1: the 64-bit size follows the type, the brands after it.
    var size: u64 = std.mem.readInt(u32, bytes[0..4], .big);
    var head: usize = 8;
    if (size == 1) {
        if (bytes.len < 24) return false;
        size = std.mem.readInt(u64, bytes[8..16], .big);
        head = 16;
    }
    if (size < head + 8 or size > bytes.len) return false;
    // The major brand, the minor version, then the compatible brands.
    var at: usize = head;
    while (at + 4 <= size) : (at += if (at == head) 8 else 4) {
        for (names) |b| if (std.mem.eql(u8, bytes[at..][0..4], b)) return true;
    }
    return false;
}

/// A box: its type and what's inside its header.
const Box = struct { kind: [4]u8, body: []const u8 };

/// The boxes one after another in `bytes`, each's size checked against
/// what's left: 1 a 64-bit size after the type, 0 the rest.
const Boxes = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(it: *Boxes) Error!?Box {
        if (it.at == it.bytes.len) return null;
        const rest = it.bytes[it.at..];
        if (rest.len < 8) return error.Malformed;
        const size32 = std.mem.readInt(u32, rest[0..4], .big);
        var header: usize = 8;
        var size: u64 = size32;
        if (size32 == 1) {
            if (rest.len < 16) return error.Malformed;
            size = std.mem.readInt(u64, rest[8..16], .big);
            header = 16;
        } else if (size32 == 0) size = rest.len;
        if (size < header or size > rest.len) return error.Malformed;
        it.at += @intCast(size);
        return .{ .kind = rest[4..8].*, .body = rest[header..@intCast(size)] };
    }
};

/// A full box's version and flags, and what follows them.
const Full = struct { version: u8, flags: u24, r: Reader };

fn full(body: []const u8) Error!Full {
    if (body.len < 4) return error.Malformed;
    return .{ .version = body[0], .flags = std.mem.readInt(u24, body[1..4], .big), .r = .{ .buf = body[4..] } };
}

/// Big-endian fields, each checked against the bytes.
const Reader = struct {
    buf: []const u8,
    at: usize = 0,

    fn int(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        if (r.buf.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return std.mem.readInt(T, r.buf[r.at..][0..n], .big);
    }

    /// An unsigned field of 0, 4 or 8 bytes (iloc's).
    fn sized(r: *Reader, size: u8) Error!u64 {
        return switch (size) {
            0 => 0,
            4 => try r.int(u32),
            8 => try r.int(u64),
            else => error.Malformed,
        };
    }

    fn tag(r: *Reader) Error![4]u8 {
        if (r.buf.len - r.at < 4) return error.Malformed;
        defer r.at += 4;
        return r.buf[r.at..][0..4].*;
    }
};

fn is(kind: [4]u8, comptime name: *const [4]u8) bool {
    return std.mem.eql(u8, &kind, name);
}

const Extent = struct { offset: u64, length: u64 };

const Item = struct {
    id: u32,
    kind: [4]u8,
    protected: bool,
    /// iloc's: the construction method, the data reference, the base.
    method: u8 = 0,
    external: bool = false,
    base: u64 = 0,
    extents: ?[]const Extent = null,
    props: ?[]const Assoc = null,
    /// Its data once read.
    data: ?[]const u8 = null,
};

const Assoc = struct { index: u16, essential: bool };

const Ref = struct { kind: [4]u8, from: u32, to: []const u32 };

/// The properties zui reads, so an essential one isn't refused.
const known = [_]*const [4]u8{ "ispe", "colr", "pixi", "irot", "imir", "clap", "auxC", "av1C", "hvcC", "jpgC", "pasp" };

/// The alpha auxiliary types (23008-12 § 6.6.2.1.1; HEVC's older one).
const alpha_types = [_][]const u8{ "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha", "urn:mpeg:hevc:2015:auxid:1" };

const Parser = struct {
    a: std.mem.Allocator,
    bytes: []const u8,
    opts: Options,
    items: std.ArrayList(Item) = .empty,
    ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    props: std.ArrayList(Box) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    idat: ?[]const u8 = null,
    extents: usize = 0,
    /// Bytes copied to join items' extents.
    joined: u64 = 0,

    fn find(p: *Parser, id: u32) ?*Item {
        const i = p.ids.get(id) orelse return null;
        return &p.items.items[i];
    }

    fn iinf(p: *Parser, body: []const u8) Error!void {
        var f = try full(body);
        _ = if (f.version == 0) try f.r.int(u16) else try f.r.int(u32);
        var boxes: Boxes = .{ .bytes = f.r.buf[f.r.at..] };
        while (try boxes.next()) |b| {
            if (!is(b.kind, "infe")) continue;
            var e = try full(b.body);
            // Versions 0 and 1 have no item type: not images.
            if (e.version < 2) continue;
            const id: u32 = if (e.version == 2) try e.r.int(u16) else try e.r.int(u32);
            const protection = try e.r.int(u16);
            const kind = try e.r.tag();
            if (p.items.items.len == max_items) return error.TooLarge;
            const gop = try p.ids.getOrPut(p.a, id);
            if (gop.found_existing) return error.Malformed;
            gop.value_ptr.* = @intCast(p.items.items.len);
            try p.items.append(p.a, .{ .id = id, .kind = kind, .protected = protection != 0 });
        }
    }

    fn iloc(p: *Parser, body: []const u8) Error!void {
        var f = try full(body);
        if (f.version > 2) return error.Unsupported;
        const sizes = try f.r.int(u8);
        const more = try f.r.int(u8);
        const offset_size = sizes >> 4;
        const length_size = sizes & 0xf;
        const base_size = more >> 4;
        const index_size: u8 = if (f.version == 0) 0 else more & 0xf;
        const count: u32 = if (f.version < 2) try f.r.int(u16) else try f.r.int(u32);
        for (0..count) |_| {
            const id: u32 = if (f.version < 2) try f.r.int(u16) else try f.r.int(u32);
            const method: u8 = if (f.version == 0) 0 else @truncate(try f.r.int(u16) & 0xf);
            const dref = try f.r.int(u16);
            const base = try f.r.sized(base_size);
            const n = try f.r.int(u16);
            if (n > max_extents - p.extents) return error.TooLarge;
            p.extents += n;
            const list = try p.a.alloc(Extent, n);
            for (list) |*e| {
                _ = try f.r.sized(index_size);
                e.* = .{ .offset = try f.r.sized(offset_size), .length = try f.r.sized(length_size) };
            }
            const item = p.find(id) orelse continue;
            if (item.extents != null) return error.Malformed;
            item.method = method;
            item.external = dref != 0;
            item.base = base;
            item.extents = list;
        }
    }

    fn iprp(p: *Parser, body: []const u8) Error!void {
        var boxes: Boxes = .{ .bytes = body };
        var ipco: ?[]const u8 = null;
        var maps: std.ArrayList([]const u8) = .empty;
        while (try boxes.next()) |b| {
            if (is(b.kind, "ipco")) {
                if (ipco != null) return error.Malformed;
                ipco = b.body;
            } else if (is(b.kind, "ipma")) try maps.append(p.a, b.body);
        }
        var props: Boxes = .{ .bytes = ipco orelse return error.Malformed };
        while (try props.next()) |b| {
            if (p.props.items.len == max_properties) return error.TooLarge;
            try p.props.append(p.a, b);
        }
        for (maps.items) |m| {
            var f = try full(m);
            const count = try f.r.int(u32);
            for (0..count) |_| {
                const id: u32 = if (f.version < 1) try f.r.int(u16) else try f.r.int(u32);
                const n = try f.r.int(u8);
                const list = try p.a.alloc(Assoc, n);
                for (list) |*s| {
                    const v: u16 = if (f.flags & 1 != 0) try f.r.int(u16) else try f.r.int(u8);
                    const top: u16 = if (f.flags & 1 != 0) 0x8000 else 0x80;
                    s.* = .{ .index = v & (top - 1), .essential = v & top != 0 };
                    if (s.index > p.props.items.len) return error.Malformed;
                }
                const item = p.find(id) orelse continue;
                if (item.props != null) return error.Malformed;
                item.props = list;
            }
        }
    }

    fn iref(p: *Parser, body: []const u8) Error!void {
        var f = try full(body);
        if (f.version > 1) return error.Unsupported;
        var boxes: Boxes = .{ .bytes = f.r.buf[f.r.at..] };
        while (try boxes.next()) |b| {
            var r: Reader = .{ .buf = b.body };
            const from: u32 = if (f.version == 0) try r.int(u16) else try r.int(u32);
            const n = try r.int(u16);
            const to = try p.a.alloc(u32, n);
            for (to) |*t| t.* = if (f.version == 0) try r.int(u16) else try r.int(u32);
            try p.refs.append(p.a, .{ .kind = b.kind, .from = from, .to = to });
        }
    }

    /// The body of the first property of `kind` associated with `item`.
    fn prop(p: *Parser, item: *const Item, comptime kind: *const [4]u8) ?[]const u8 {
        for (item.props orelse return null) |s| {
            if (s.index == 0) continue;
            const b = p.props.items[s.index - 1];
            if (is(b.kind, kind)) return b.body;
        }
        return null;
    }

    /// An essential property zui doesn't read means the item can't be shown.
    fn checkEssentials(p: *Parser, item: *const Item) Error!void {
        outer: for (item.props orelse return) |s| {
            if (!s.essential or s.index == 0) continue;
            const kind = p.props.items[s.index - 1].kind;
            for (known) |k| if (std.mem.eql(u8, &kind, k)) continue :outer;
            return error.Unsupported;
        }
    }

    fn refFrom(p: *Parser, from: u32, comptime kind: *const [4]u8) ?Ref {
        for (p.refs.items) |r| if (r.from == from and is(r.kind, kind)) return r;
        return null;
    }

    /// The item's data: its extents, joined when there are several.
    fn dataOf(p: *Parser, item: *Item) Error![]const u8 {
        if (item.data) |d| return d;
        const extents = item.extents orelse return error.Malformed;
        if (item.external) return error.Unsupported;
        const src: []const u8 = switch (item.method) {
            0 => p.bytes,
            1 => p.idat orelse return error.Malformed,
            else => return error.Unsupported,
        };
        var total: u64 = 0;
        for (extents) |e| total += (try slice(src, item.base, e)).len;
        const data = if (extents.len == 1) try slice(src, item.base, extents[0]) else blk: {
            // Joins are copies: held to a few times the file.
            if (total > (p.bytes.len *| 4 +| (1 << 20)) -| p.joined) return error.TooLarge;
            p.joined += total;
            const out = try p.a.alloc(u8, @intCast(total));
            var at: usize = 0;
            for (extents) |e| {
                const s = try slice(src, item.base, e);
                @memcpy(out[at..][0..s.len], s);
                at += s.len;
            }
            break :blk out;
        };
        item.data = data;
        return data;
    }

    /// A coded image item.
    fn coded(p: *Parser, item: *Item) Error!Coded {
        if (item.protected) return error.Unsupported;
        const codec: Codec = if (is(item.kind, "jpeg"))
            .jpeg
        else if (is(item.kind, "av01"))
            .av1
        else if (is(item.kind, "hvc1") or is(item.kind, "hev1"))
            .hevc
        else
            return error.Unsupported;
        try p.checkEssentials(item);
        const size = try p.ispe(item);
        if (@as(u64, size[0]) * size[1] > p.opts.max_pixels) return error.TooLarge;
        const config = switch (codec) {
            .jpeg => p.prop(item, "jpgC"),
            .av1 => p.prop(item, "av1C"),
            .hevc => p.prop(item, "hvcC"),
        } orelse "";
        return .{ .codec = codec, .data = try p.dataOf(item), .config = config, .width = size[0], .height = size[1] };
    }

    fn ispe(p: *Parser, item: *const Item) Error![2]u32 {
        var f = try full(p.prop(item, "ispe") orelse return error.Malformed);
        const w = try f.r.int(u32);
        const h = try f.r.int(u32);
        if (w == 0 or h == 0) return error.Malformed;
        return .{ w, h };
    }

    /// An image item: coded, or a grid of coded ones.
    fn picture(p: *Parser, item: *Item) Error!Picture {
        if (!is(item.kind, "grid")) {
            const c = try p.a.alloc(Coded, 1);
            c[0] = try p.coded(item);
            return .{ .tiles = c, .width = c[0].width, .height = c[0].height };
        }
        if (item.protected) return error.Unsupported;
        try p.checkEssentials(item);
        var r: Reader = .{ .buf = try p.dataOf(item) };
        if (try r.int(u8) != 0) return error.Unsupported;
        const flags = try r.int(u8);
        const rows = @as(u32, try r.int(u8)) + 1;
        const columns = @as(u32, try r.int(u8)) + 1;
        const w: u32 = if (flags & 1 != 0) try r.int(u32) else try r.int(u16);
        const h: u32 = if (flags & 1 != 0) try r.int(u32) else try r.int(u16);
        if (w == 0 or h == 0) return error.Malformed;
        if (@as(u64, w) * h > p.opts.max_pixels) return error.TooLarge;
        const ref = p.refFrom(item.id, "dimg") orelse return error.Malformed;
        if (ref.to.len != rows * columns) return error.Malformed;
        const tiles = try p.a.alloc(Coded, ref.to.len);
        // The bytes the tiles give the codec, together: a tile named many
        // times is decoded as many times.
        var coded_bytes: u64 = 0;
        for (tiles, ref.to, 0..) |*t, id, i| {
            // A tile that's a grid (the grid itself, one naming it) is
            // refused by `coded`: references can't loop.
            t.* = try p.coded(p.find(id) orelse return error.Malformed);
            if (i == 0) {
                // Covering the output, and the tiles together within the
                // cap, before any is read further or decoded.
                if (@as(u64, columns) * t.width < w or @as(u64, rows) * t.height < h) return error.Malformed;
                if (@as(u128, rows * columns) * t.width * t.height > @as(u128, p.opts.max_pixels) * 4) return error.TooLarge;
            } else if (t.width != tiles[0].width or t.height != tiles[0].height) return error.Malformed;
            coded_bytes += t.config.len + t.data.len;
            if (coded_bytes > p.bytes.len *| 4 +| (1 << 20)) return error.TooLarge;
        }
        return .{ .tiles = tiles, .columns = columns, .rows = rows, .width = w, .height = h };
    }

    /// The item's clap, irot and imir in the order associated, each at
    /// most once (MIAF; each copies the picture).
    fn transforms(p: *Parser, item: *const Item) Error![]const Transform {
        var list: std.ArrayList(Transform) = .empty;
        var seen: [3]bool = @splat(false);
        for (item.props orelse &.{}) |s| {
            if (s.index == 0) continue;
            const b = p.props.items[s.index - 1];
            const which: usize = if (is(b.kind, "clap")) 0 else if (is(b.kind, "irot")) 1 else if (is(b.kind, "imir")) 2 else continue;
            if (seen[which]) return error.Malformed;
            seen[which] = true;
            if (is(b.kind, "irot")) {
                if (b.body.len < 1) return error.Malformed;
                try list.append(p.a, .{ .rotate = @truncate(b.body[0]) });
            } else if (is(b.kind, "imir")) {
                if (b.body.len < 1) return error.Malformed;
                try list.append(p.a, .{ .mirror = @truncate(b.body[0]) });
            } else if (is(b.kind, "clap")) {
                var r: Reader = .{ .buf = b.body };
                var v: [8]i64 = undefined;
                for (&v, 0..) |*x, i| x.* = if (i == 4 or i == 6) try r.int(i32) else try r.int(u32);
                for ([_]usize{ 1, 3, 5, 7 }) |i| if (v[i] == 0) return error.Malformed;
                try list.append(p.a, .{ .crop = .{ .width = .{ .n = v[0], .d = v[1] }, .height = .{ .n = v[2], .d = v[3] }, .x = .{ .n = v[4], .d = v[5] }, .y = .{ .n = v[6], .d = v[7] } } });
            }
        }
        return list.items;
    }

    /// The body of the item's first `colr` of colour type `a` or `b`
    /// (an item may have an ICC profile and coded colour both).
    fn colrOf(p: *Parser, item: *const Item, a: *const [4]u8, b: *const [4]u8) ?[]const u8 {
        for (item.props orelse return null) |s| {
            if (s.index == 0) continue;
            const x = p.props.items[s.index - 1];
            if (!is(x.kind, "colr") or x.body.len < 4) continue;
            if (std.mem.eql(u8, x.body[0..4], a) or std.mem.eql(u8, x.body[0..4], b)) return x.body[4..];
        }
        return null;
    }

    fn profileOf(p: *Parser, item: *const Item) ?[]const u8 {
        return p.colrOf(item, "prof", "rICC");
    }

    fn nclxOf(p: *Parser, item: *const Item) ?Nclx {
        const b = p.colrOf(item, "nclx", "nclx") orelse return null;
        // One shorter than its 7 bytes says nothing.
        if (b.len < 7) return null;
        return .{
            .primaries = std.mem.readInt(u16, b[0..2], .big),
            .transfer = std.mem.readInt(u16, b[2..4], .big),
            .matrix = std.mem.readInt(u16, b[4..6], .big),
            .full_range = b[6] & 0x80 != 0,
        };
    }
};

/// The extent's bytes in `src`; a length of 0 the rest.
fn slice(src: []const u8, base: u64, e: Extent) Error![]const u8 {
    const start = base +| e.offset;
    if (start > src.len) return error.Malformed;
    const rest = src[@intCast(start)..];
    if (e.length == 0) return rest;
    if (e.length > rest.len) return error.Malformed;
    return rest[0..@intCast(e.length)];
}

/// Reads the primary image's items and properties; nothing decoded. The
/// container borrows `bytes`.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Container {
    if (!isHeif(bytes)) return error.Malformed;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var p: Parser = .{ .a = arena.allocator(), .bytes = bytes, .opts = opts };
    // The file-level meta, past the ftyp and anything before it.
    var top: Boxes = .{ .bytes = bytes };
    const meta = while (try top.next()) |b| {
        if (is(b.kind, "meta")) break b.body;
    } else return error.Malformed;
    const m = try full(meta);
    var hdlr: ?[]const u8 = null;
    var pitm: ?[]const u8 = null;
    var iinf: ?[]const u8 = null;
    var iloc: ?[]const u8 = null;
    var iref: ?[]const u8 = null;
    var iprp: ?[]const u8 = null;
    var boxes: Boxes = .{ .bytes = m.r.buf };
    while (try boxes.next()) |b| {
        const slot: *?[]const u8 = if (is(b.kind, "hdlr")) &hdlr else if (is(b.kind, "pitm")) &pitm else if (is(b.kind, "iinf")) &iinf else if (is(b.kind, "iloc")) &iloc else if (is(b.kind, "iref")) &iref else if (is(b.kind, "iprp")) &iprp else if (is(b.kind, "idat")) &p.idat else continue;
        if (slot.* != null) return error.Malformed;
        slot.* = b.body;
    }
    var h = try full(hdlr orelse return error.Malformed);
    _ = try h.r.int(u32);
    if (!is(try h.r.tag(), "pict")) return error.Unsupported;
    var pi = try full(pitm orelse return error.Malformed);
    const primary_id: u32 = if (pi.version == 0) try pi.r.int(u16) else try pi.r.int(u32);
    try p.iinf(iinf orelse return error.Malformed);
    try p.iloc(iloc orelse return error.Malformed);
    if (iprp) |b| try p.iprp(b);
    if (iref) |b| try p.iref(b);

    const primary = p.find(primary_id) orelse return error.Malformed;
    var c: Container = .{ .arena = undefined, .color = try p.picture(primary) };
    c.transforms = try p.transforms(primary);
    c.profile = p.profileOf(primary) orelse if (is(primary.kind, "grid")) blk: {
        const first = p.refFrom(primary.id, "dimg").?.to[0];
        break :blk p.profileOf(p.find(first).?);
    } else null;
    c.nclx = p.nclxOf(primary) orelse if (is(primary.kind, "grid")) blk: {
        const first = p.refFrom(primary.id, "dimg").?.to[0];
        break :blk p.nclxOf(p.find(first).?);
    } else null;
    for (p.refs.items) |r| {
        if (!is(r.kind, "auxl") or std.mem.indexOfScalar(u32, r.to, primary_id) == null) continue;
        const aux = p.find(r.from) orelse continue;
        var f = try full(p.prop(aux, "auxC") orelse continue);
        const name = f.r.buf[f.r.at..];
        const urn = name[0 .. std.mem.indexOfScalar(u8, name, 0) orelse name.len];
        for (alpha_types) |t| {
            if (std.mem.eql(u8, urn, t)) break;
        } else continue;
        c.alpha = try p.picture(aux);
        if (p.refFrom(primary_id, "prem")) |pr| c.premultiplied = std.mem.indexOfScalar(u32, pr.to, aux.id) != null;
        break;
    }
    c.arena = arena;
    return c;
}

/// Decodes the primary image: JPEG and AV1 items; HEVC `Unsupported`.
/// The caller frees it with `Image.deinit`.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    var c = try parse(gpa, bytes, opts);
    defer c.deinit();
    // A premultiplied colour is mapped through its profile only once the
    // alpha is known (straight, then premultiplied again), after it.
    const prem = c.alpha != null and c.premultiplied;
    var img = try render(gpa, c.color, opts, c.profile == null and !prem, c.nclx);
    errdefer img.deinit(gpa);
    const profile: ?icc.Transform = if (c.profile) |bytes_| if (icc.parse(bytes_)) |prof| blk: {
        const t: icc.Transform = .init(prof);
        break :blk if (t.identity) null else t;
    } else |_| null else null;
    if (!prem) if (profile) |t| t.mapPixels(img.pixels);
    if (c.alpha) |pic| {
        // The alpha's range is its own sequence header's.
        const alpha = try render(gpa, pic, opts, false, null);
        defer alpha.deinit(gpa);
        if (alpha.width != img.width or alpha.height != img.height) return error.Malformed;
        for (img.pixels, alpha.pixels) |*px, al| {
            const a: u32 = (al >> 16) & 0xff;
            const ch = [3]u32{ (px.* >> 16) & 0xff, (px.* >> 8) & 0xff, px.* & 0xff };
            var out: u32 = a << 24;
            for (ch, 0..) |v, i| {
                const m = if (c.premultiplied) @min(v, a) else (v * a + 127) / 255;
                out |= m << @intCast(16 - 8 * i);
            }
            px.* = out;
        }
    }
    if (prem) if (profile) |t| mapPremultiplied(&t, img.pixels);
    for (c.transforms) |t| {
        const next = try apply(gpa, img, t);
        img.deinit(gpa);
        img = next;
    }
    return img;
}

/// Premultiplied pixels through `t`: each made straight, mapped, then
/// premultiplied again (a profile's curves bend straight colour).
fn mapPremultiplied(t: *const icc.Transform, pixels: []u32) void {
    for (pixels) |*p| {
        const a = p.* >> 24;
        if (a == 0) continue;
        var ch: [3]u8 = undefined;
        for (&ch, 0..) |*c, i| c.* = @intCast(@min(255, (((p.* >> @intCast(16 - 8 * i)) & 0xff) * 255 + a / 2) / a));
        const o = t.map8(ch);
        var out: u32 = a << 24;
        for (o, 0..) |v, i| out |= ((@as(u32, v) * a + 127) / 255) << @intCast(16 - 8 * i);
        p.* = out;
    }
}

/// A picture's tiles decoded and put together.
fn render(gpa: std.mem.Allocator, pic: Picture, opts: Options, profile: bool, nclx: ?Nclx) Error!Image {
    if (pic.tiles.len == 1 and pic.tiles[0].width == pic.width and pic.tiles[0].height == pic.height)
        return decodeTile(gpa, pic.tiles[0], opts, profile, nclx);
    const pixels = try gpa.alloc(u32, @as(usize, pic.width) * pic.height);
    errdefer gpa.free(pixels);
    for (pic.tiles, 0..) |t, i| {
        const tile = try decodeTile(gpa, t, opts, profile, nclx);
        defer tile.deinit(gpa);
        const x0 = (i % pic.columns) * t.width;
        const y0 = (i / pic.columns) * t.height;
        if (x0 >= pic.width or y0 >= pic.height) continue;
        const w = @min(t.width, pic.width - x0);
        for (0..@min(t.height, pic.height - y0)) |y|
            @memcpy(pixels[(y0 + y) * pic.width + x0 ..][0..w], tile.pixels[y * t.width ..][0..w]);
    }
    return .{ .width = pic.width, .height = pic.height, .pixels = pixels };
}

fn decodeTile(gpa: std.mem.Allocator, t: Coded, opts: Options, profile: bool, nclx: ?Nclx) Error!Image {
    switch (t.codec) {
        .jpeg => {},
        .av1 => return decodeAv1(gpa, t, opts, nclx),
        .hevc => return error.Unsupported,
    }
    // jpgC: the JPEG's header, before each item's data.
    const joined = if (t.config.len == 0) null else try std.mem.concat(gpa, u8, &.{ t.config, t.data });
    defer if (joined) |j| gpa.free(j);
    // HEIF's own transforms turn it, not Exif's orientation.
    const img = try jpeg.decode(gpa, joined orelse t.data, .{ .max_pixels = opts.max_pixels, .orient = false, .profile = profile });
    if (img.width != t.width or img.height != t.height) {
        img.deinit(gpa);
        return error.Malformed;
    }
    return img;
}

/// An AV1 item (AVIF, ISO/IEC 23000-22 and the AV1 Image File Format):
/// av1C's configuration OBUs, then the item's, decoded as a still and
/// turned to colour by nclx's matrix and range, else its sequence
/// header's.
fn decodeAv1(gpa: std.mem.Allocator, t: Coded, opts: Options, nclx: ?Nclx) Error!Image {
    const joined = if (t.config.len > 4) try std.mem.concat(gpa, u8, &.{ t.config[4..], t.data }) else null;
    defer if (joined) |j| gpa.free(j);
    var pic = av1.decodeStill(gpa, joined orelse t.data, .{ .max_pixels = opts.max_pixels }) catch |err| return switch (err) {
        error.Truncated => error.Malformed,
        else => |e| e,
    };
    defer pic.deinit();
    if (pic.width[0] != t.width or pic.height[0] != t.height) return error.Malformed;
    var colour: av1.Colour = .of(&pic);
    if (nclx) |n| colour = .{ .matrix = @truncate(@min(n.matrix, 255)), .full_range = n.full_range };
    const pixels = try av1.toPixels(gpa, &pic, colour);
    return .{ .width = t.width, .height = t.height, .pixels = pixels };
}

/// A clean aperture in a `width` × `height` picture: its left, top, right
/// and bottom pixels, as libheif rounds them (down); null outside it.
pub fn cropRect(c: Clap, width: u32, height: u32) ?[4]u32 {
    const x = edges(c.x, c.width, width) orelse return null;
    const y = edges(c.y, c.height, height) orelse return null;
    return .{ x[0], y[0], x[1], y[1] };
}

/// The first and last pixel of a clean aperture `side` across `size`, its
/// centre `off` from the picture's: (size − 1)/2 + off ∓ (side − 1)/2,
/// in exact fractions.
fn edges(off: Fraction, side: Fraction, size: u32) ?[2]u32 {
    if (off.d <= 0 or side.d <= 0) return null;
    const on: i128 = off.n;
    const od: i128 = off.d;
    const sn: i128 = side.n;
    const sd: i128 = side.d;
    const s: i128 = size;
    const den = 2 * od * sd;
    const first = @divFloor(2 * on * sd + s * od * sd - sn * od, den);
    const last = @divFloor(2 * on * sd + (s - 2) * od * sd + sn * od, den);
    if (first < 0 or last >= s or last < first) return null;
    return .{ @intCast(first), @intCast(last) };
}

/// One transformation done to `img`, into a new image.
fn apply(gpa: std.mem.Allocator, img: Image, t: Transform) Error!Image {
    const w: usize = img.width;
    const h: usize = img.height;
    switch (t) {
        .crop => |c| {
            const r = cropRect(c, img.width, img.height) orelse return error.Malformed;
            const cw = r[2] - r[0] + 1;
            const ch = r[3] - r[1] + 1;
            const out = try gpa.alloc(u32, @as(usize, cw) * ch);
            for (0..ch) |y| @memcpy(out[y * cw ..][0..cw], img.pixels[(r[1] + y) * w + r[0] ..][0..cw]);
            return .{ .width = cw, .height = ch, .pixels = out };
        },
        .rotate => |q| {
            const out = try gpa.alloc(u32, w * h);
            const ow = if (q & 1 != 0) h else w;
            for (0..h) |y| for (0..w) |x| {
                const d: [2]usize = switch (q) {
                    0 => .{ x, y },
                    1 => .{ y, w - 1 - x },
                    2 => .{ w - 1 - x, h - 1 - y },
                    3 => .{ h - 1 - y, x },
                };
                out[d[1] * ow + d[0]] = img.pixels[y * w + x];
            };
            return .{ .width = @intCast(ow), .height = @intCast(w * h / ow), .pixels = out };
        },
        .mirror => |axis| {
            const out = try gpa.alloc(u32, w * h);
            for (0..h) |y| for (0..w) |x| {
                const d: [2]usize = if (axis == 0) .{ x, h - 1 - y } else .{ w - 1 - x, y };
                out[d[1] * w + d[0]] = img.pixels[y * w + x];
            };
            return .{ .width = img.width, .height = img.height, .pixels = out };
        },
    }
}

const testing = std.testing;

fn premultiplied(gpa: std.mem.Allocator, rgba: []const u8) ![]u32 {
    const out = try gpa.alloc(u32, rgba.len / 4);
    for (out, 0..) |*o, i| {
        const p = rgba[i * 4 ..][0..4];
        const a: u32 = p[3];
        o.* = a << 24 | ((@as(u32, p[0]) * a + 127) / 255) << 16 | ((@as(u32, p[1]) * a + 127) / 255) << 8 | ((@as(u32, p[2]) * a + 127) / 255);
    }
    return out;
}

/// The largest difference of a channel between two images' pixels.
fn maxDiff(a: []const u32, b: []const u32) u32 {
    var most: u32 = 0;
    for (a, b) |x, y| {
        var s: u5 = 0;
        while (true) : (s += 8) {
            const p: i32 = @intCast((x >> s) & 0xff);
            const q: i32 = @intCast((y >> s) & 0xff);
            most = @max(most, @abs(p - q));
            if (s == 24) break;
        }
    }
    return most;
}

fn expectFixture(comptime name: []const u8, comptime ref: []const u8, w: u32, h: u32) !void {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("testdata/heif/" ++ name ++ ".heif"), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(w, img.width);
    try testing.expectEqual(h, img.height);
    const want = try premultiplied(gpa, @embedFile("testdata/heif/" ++ ref ++ ".rgba"));
    defer gpa.free(want);
    // Pillow's JPEG decoder is libjpeg-turbo's; jpeg.zig's rounds alike.
    try testing.expect(maxDiff(want, img.pixels) <= 2);
}

test "heif (#975): JPEG items: one, in two extents with 64-bit and zero sizes, a grid, alpha, clap irot imir, as Pillow and ffmpeg see them" {
    try expectFixture("jpeg", "jpeg", 40, 24);
    try expectFixture("large", "jpeg", 40, 24);
    try expectFixture("tail", "jpeg", 40, 24);
    try expectFixture("grid", "grid", 60, 30);
    try expectFixture("alpha", "alpha", 24, 16);
    try expectFixture("turned", "turned", 20, 30);
    try testing.expect(isHeif(@embedFile("testdata/heif/jpeg.heif")) and isHeif(@embedFile("testdata/heif/av1.heif")));
}

test "heif (#975): an AV1 item is parsed, its bitstream and av1C given, its four bytes no frame to decode" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/heif/av1.heif");
    var c = try parse(gpa, file, .{});
    defer c.deinit();
    try testing.expectEqual(@as(usize, 1), c.color.tiles.len);
    const t = c.color.tiles[0];
    try testing.expectEqual(Codec.av1, t.codec);
    try testing.expectEqualSlices(u8, "\x12\x00\x0a\x0b", t.data);
    try testing.expectEqualSlices(u8, "\x81\x00\x0c\x00", t.config);
    try testing.expectEqual(@as(u32, 64), t.width);
    try testing.expectEqual(@as(u32, 48), c.color.height);
    try testing.expect(c.alpha == null and c.profile == null and c.transforms.len == 0);
    try testing.expectError(error.Malformed, decode(gpa, file, .{}));
}

/// `file` with the first `from` after `at` (a box's type, an item's) made `to`.
fn retagged(buf: []u8, file: []const u8, from: []const u8, to: []const u8) []u8 {
    const out = buf[0..file.len];
    @memcpy(out, file);
    const i = std.mem.indexOf(u8, out, from).?;
    @memcpy(out[i..][0..to.len], to);
    return out;
}

test "heif (#975): hostile files: box sizes lying, 64-bit ones too, a grid naming itself, a grid over the cap before any decode" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/heif/jpeg.heif");
    var buf: [8192]u8 = undefined;
    const ftyp = std.mem.readInt(u32, file[0..4], .big);
    {
        const f = retagged(&buf, file, "", "");
        std.mem.writeInt(u32, f[ftyp..][0..4], 0xfffffff0, .big); // meta past the file
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
        std.mem.writeInt(u32, f[ftyp..][0..4], 7, .big); // under its header
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
        std.mem.writeInt(u32, f[ftyp..][0..4], 1, .big); // a 64-bit size past the file
        std.mem.writeInt(u64, f[ftyp + 8 ..][0..8], std.math.maxInt(u64), .big);
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
        std.mem.writeInt(u64, f[ftyp + 8 ..][0..8], 15, .big); // a 64-bit size under its header
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
    }
    try testing.expectError(error.Unsupported, decode(gpa, @embedFile("testdata/heif/cycle.heif"), .{}));
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("testdata/heif/huge.heif"), .{}));
    try testing.expectError(error.TooLarge, decode(gpa, file, .{ .max_pixels = 40 * 24 - 1 }));
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("testdata/heif/grid.heif"), .{ .max_pixels = 60 * 30 - 1 }));
    // The tiles together over four times the cap: 4 × 512 > 4 × 500.
    try testing.expectError(error.TooLarge, decode(gpa, @embedFile("testdata/heif/grid.heif"), .{ .max_pixels = 2047 / 4 - 12 }));
}

test "heif (#975): what's missing or unknown: no pitm, no ispe, another handler, an unknown essential property, a codec not here, not HEIF" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/heif/jpeg.heif");
    var buf: [8192]u8 = undefined;
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "pitm", "xitm"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "ispe", "xspe"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "iloc", "xloc"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "iinf", "xinf"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "hdlr", "xdlr"), .{}));
    try testing.expectError(error.Unsupported, decode(gpa, retagged(&buf, file, "pict", "vide"), .{}));
    try testing.expectError(error.Unsupported, decode(gpa, retagged(&buf, file, "\x00\x01\x00\x00jpeg", "\x00\x01\x00\x00hvc1"), .{}));
    try testing.expectError(error.Unsupported, decode(gpa, retagged(&buf, file, "\x00\x01\x00\x00jpeg", "\x00\x01\x00\x00iovl"), .{}));
    const turned = @embedFile("testdata/heif/turned.heif");
    try testing.expectError(error.Unsupported, decode(gpa, retagged(&buf, turned, "irot", "xrot"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "ftyp", "ftyq"), .{}));
    {
        // Brands that aren't HEIF's: an MP4.
        const f = retagged(&buf, file, "", "");
        var at: usize = 8;
        while (at < std.mem.readInt(u32, f[0..4], .big)) : (at += 4) @memcpy(f[at..][0..4], "isom");
        try testing.expect(!isHeif(f));
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
    }
    try testing.expect(!isHeif("\x00\x00\x00\x10ftypmif1"));
    // The alpha item without its auxC type: shown opaque.
    {
        const img = try decode(gpa, retagged(&buf, @embedFile("testdata/heif/alpha.heif"), "auxC", "xuxC"), .{});
        defer img.deinit(gpa);
        for (img.pixels) |px| try testing.expectEqual(@as(u32, 0xff), px >> 24);
    }
    // A clap reaching past the picture.
    {
        var c = try parse(gpa, turned, .{});
        defer c.deinit();
        const clap = c.transforms[0].crop;
        try testing.expect(cropRect(clap, 40, 24) != null);
        try testing.expect(cropRect(clap, 30, 24) == null);
        try testing.expect(cropRect(clap, 40, 19) == null);
        try testing.expectEqual([4]u32{ 3, 3, 32, 22 }, cropRect(clap, 40, 24).?);
    }
}

test "heif (#975 review): a transform repeated refused; tiles naming one item many times held to the file's bytes" {
    const gpa = testing.allocator;
    var buf: [8192]u8 = undefined;
    const turned = @embedFile("testdata/heif/turned.heif");
    try testing.expectError(error.Malformed, parse(gpa, retagged(&buf, turned, "imir", "irot"), .{}));
    try testing.expectError(error.Malformed, parse(gpa, retagged(&buf, turned, "irot", "clap"), .{}));
    try testing.expectError(error.TooLarge, parse(gpa, @embedFile("testdata/heif/refs.heif"), .{}));
}

test "heif (#975): rotations and mirrors move each pixel where libheif does" {
    const gpa = testing.allocator;
    // 3 × 2:  0 1 2 / 3 4 5
    var px = [_]u32{ 0, 1, 2, 3, 4, 5 };
    const img: Image = .{ .width = 3, .height = 2, .pixels = &px };
    const cases = [_]struct { t: Transform, w: u32, want: [6]u32 }{
        .{ .t = .{ .rotate = 0 }, .w = 3, .want = .{ 0, 1, 2, 3, 4, 5 } },
        .{ .t = .{ .rotate = 1 }, .w = 2, .want = .{ 2, 5, 1, 4, 0, 3 } },
        .{ .t = .{ .rotate = 2 }, .w = 3, .want = .{ 5, 4, 3, 2, 1, 0 } },
        .{ .t = .{ .rotate = 3 }, .w = 2, .want = .{ 3, 0, 4, 1, 5, 2 } },
        .{ .t = .{ .mirror = 0 }, .w = 3, .want = .{ 3, 4, 5, 0, 1, 2 } },
        .{ .t = .{ .mirror = 1 }, .w = 3, .want = .{ 2, 1, 0, 5, 4, 3 } },
    };
    for (cases) |c| {
        const out = try apply(gpa, img, c.t);
        defer out.deinit(gpa);
        try testing.expectEqual(c.w, out.width);
        try testing.expectEqual(6 / c.w, out.height);
        try testing.expectEqualSlices(u32, &c.want, out.pixels);
    }
}

test "heif (#975): every prefix and byte flips decode or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "jpeg.heif", "large.heif", "grid.heif", "alpha.heif", "turned.heif", "av1.heif", "cycle.heif", "huge.heif", "mono.avif", "alpha_av1.avif" }) |name| {
        const file = @embedFile("testdata/heif/" ++ name);
        for (0..file.len) |n| {
            if (decode(gpa, file[0..n], .{})) |img| img.deinit(gpa) else |_| {}
        }
        var copy: [file.len]u8 = file.*;
        var rnd: std.Random.DefaultPrng = .init(975);
        for (0..600) |_| {
            const at = rnd.random().uintLessThan(usize, copy.len);
            const was = copy[at];
            copy[at] ^= rnd.random().int(u8) | 1;
            if (decode(gpa, &copy, .{})) |img| img.deinit(gpa) else |_| {}
            copy[at] = was;
        }
        var no_resize: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
            fn f(a: std.mem.Allocator, b: []const u8) !void {
                const img = decode(a, b, .{}) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                img.deinit(a);
            }
        }.f, .{file});
    }
}

/// A box of `kind` around `body`, appended to `out`.
fn putBox(out: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: *const [4]u8, body: []const u8) !void {
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(8 + body.len), .big);
    try out.appendSlice(gpa, &size);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, body);
}

test "heif (#975): boxes: a 64-bit size cut short, a size of 0 the rest; brands only where ftyp lists them" {
    var b: Boxes = .{ .bytes = "\x00\x00\x00\x01meta\x00\x00\x00\x00" };
    try testing.expectError(error.Malformed, b.next());
    b = .{ .bytes = "\x00\x00\x00\x00abcdxyz" };
    const box = (try b.next()).?;
    try testing.expectEqualStrings("abcd", &box.kind);
    try testing.expectEqualStrings("xyz", box.body);
    try testing.expect((try b.next()) == null);
    b = .{ .bytes = "\x00\x00\x00\x01abcd\x00\x00\x00\x00\x00\x00\x00\x11xyzw!" };
    try testing.expectEqualStrings("x", (try b.next()).?.body);
    try testing.expect(!isHeif("\x00\x00\x00\x0cftypmif1\x00\x00\x00\x00"));
    try testing.expect(!isHeif("\x00\x00\x00\x10ftypisommif1"));
    try testing.expect(isHeif("\x00\x00\x00\x14ftypisom\x00\x00\x00\x00avif"));
    // An extent's length 0: the rest.
    try testing.expectEqualStrings("cdef", try slice("abcdef", 1, .{ .offset = 1, .length = 0 }));
    try testing.expectError(error.Malformed, slice("abcdef", 4, .{ .offset = 3, .length = 0 }));
}

test "heif (#975): iinf, iloc and ipma read field by field: versions, widths, repeats" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Parser = .{ .a = a, .bytes = "0123456789", .opts = .{} };
    var body: std.ArrayList(u8) = .empty;
    // iinf v0: an infe v1 (no type: passed over), an infe v3 (a 32-bit id).
    try body.appendSlice(a, "\x00\x00\x00\x00\x00\x02");
    try putBox(&body, a, "infe", "\x01\x00\x00\x00\x00\x07\x00\x00name\x00");
    try putBox(&body, a, "infe", "\x03\x00\x00\x00\x00\x01\x00\x09\x00\x00jpeg\x00");
    try p.iinf(body.items);
    try testing.expectEqual(@as(usize, 1), p.items.items.len);
    try testing.expectEqual(@as(u32, 0x10009), p.items.items[0].id);
    try testing.expectEqualStrings("jpeg", &p.items.items[0].kind);
    // The same id twice.
    body.clearRetainingCapacity();
    try body.appendSlice(a, "\x00\x00\x00\x00\x00\x01");
    try putBox(&body, a, "infe", "\x03\x00\x00\x00\x00\x01\x00\x09\x00\x00jpeg\x00");
    try testing.expectError(error.Malformed, p.iinf(body.items));
    // iloc v0, the index nibble set (reserved there): an extent of 4 at 2.
    const iloc0 = "\x00\x00\x00\x00" ++ "\x44\x0f" ++ "\x00\x01" ++ "\x00\x09" ++ "\x00\x00" ++ "\x00\x01" ++ "\x00\x00\x00\x02\x00\x00\x00\x04";
    p.items.items[0].id = 9;
    try p.ids.put(a, 9, 0);
    try p.iloc(iloc0);
    try testing.expectEqualStrings("2345", try p.dataOf(&p.items.items[0]));
    try testing.expectError(error.Malformed, p.iloc(iloc0)); // located twice
    // Joining extents within the budget.
    p.items.items[0].data = null;
    p.items.items[0].extents = &.{ .{ .offset = 0, .length = 2 }, .{ .offset = 8, .length = 2 } };
    try testing.expectEqualStrings("0189", try p.dataOf(&p.items.items[0]));
    p.items.items[0].data = null;
    p.joined = (p.bytes.len * 4 + (1 << 20)) - 3;
    try testing.expectError(error.TooLarge, p.dataOf(&p.items.items[0]));
    // ipma with 16-bit associations: the top bit essential, a 15-bit index.
    var iprp: std.ArrayList(u8) = .empty;
    try putBox(&iprp, a, "ipco", "\x00\x00\x00\x0cispe\x00\x00\x00\x00");
    try putBox(&iprp, a, "ipma", "\x00\x00\x00\x01" ++ "\x00\x00\x00\x01" ++ "\x00\x09\x01\x80\x01");
    try p.iprp(iprp.items);
    try testing.expectEqual(Assoc{ .index = 1, .essential = true }, p.items.items[0].props.?[0]);
    // An index past the properties.
    p.items.items[0].props = null;
    p.props.clearRetainingCapacity();
    iprp.clearRetainingCapacity();
    try putBox(&iprp, a, "ipco", "\x00\x00\x00\x0cispe\x00\x00\x00\x00");
    try putBox(&iprp, a, "ipma", "\x00\x00\x00\x00" ++ "\x00\x00\x00\x01" ++ "\x00\x09\x01\x02");
    try testing.expectError(error.Malformed, p.iprp(iprp.items));
}

/// `file` copied into `buf` with `value` written big-endian at `offset`
/// past the first `tag`.
fn edited(buf: []u8, file: []const u8, tag: []const u8, offset: usize, comptime T: type, value: T) []u8 {
    const out = buf[0..file.len];
    @memcpy(out, file);
    const i = std.mem.indexOf(u8, out, tag).? + tag.len + offset;
    std.mem.writeInt(T, out[i..][0..@sizeOf(T)], value, .big);
    return out;
}

test "heif (#975): sizes checked before decoding: ispe against the cap and the JPEG, a grid's sides, tiles and count" {
    const gpa = testing.allocator;
    var buf: [8192]u8 = undefined;
    const file = @embedFile("testdata/heif/jpeg.heif");
    // ispe: after the version and flags. 1000 × 24 over a cap of 1000 the
    // JPEG (40 × 24) would fit in.
    try testing.expectError(error.TooLarge, decode(gpa, edited(&buf, file, "ispe", 4, u32, 1000), .{ .max_pixels = 1000 }));
    try testing.expectError(error.Malformed, decode(gpa, edited(&buf, file, "ispe", 4, u32, 41), .{}));
    try testing.expectError(error.Malformed, parse(gpa, edited(&buf, file, "ispe", 4, u32, 0), .{}));
    try testing.expectError(error.Malformed, parse(gpa, edited(&buf, file, "ispe", 8, u32, 0), .{}));
    const grid = @embedFile("testdata/heif/grid.heif");
    // The grid's data in idat: version, flags, rows − 1, columns − 1, w, h.
    try testing.expectError(error.Malformed, decode(gpa, edited(&buf, grid, "idat", 4, u16, 0), .{}));
    {
        // Two rows of one tile, 30 × 30, but four tiles named.
        const f = edited(&buf, grid, "idat", 2, u16, 0x0100);
        std.mem.writeInt(u32, f[std.mem.indexOf(u8, f, "idat").? + 8 ..][0..4], 0x001e001e, .big);
        try testing.expectError(error.Malformed, decode(gpa, f, .{}));
    }
    {
        // One row of four tiles over 60 × 16: the last wholly past the edge.
        const f = edited(&buf, grid, "idat", 2, u16, 0x0003);
        std.mem.writeInt(u32, f[std.mem.indexOf(u8, f, "idat").? + 8 ..][0..4], 0x003c0010, .big);
        const img = try decode(gpa, f, .{});
        defer img.deinit(gpa);
        try testing.expectEqual(@as(u32, 60), img.width);
        try testing.expectEqual(@as(u32, 16), img.height);
    }
    try testing.expectError(error.Malformed, parse(gpa, @embedFile("testdata/heif/mixed.heif"), .{}));
    try testing.expectError(error.Malformed, decode(gpa, @embedFile("testdata/heif/alpha_size.heif"), .{}));
    // A clean aperture a pixel wider than the picture: half a pixel out.
    const wide: Clap = .{ .width = .{ .n = 41, .d = 1 }, .height = .{ .n = 24, .d = 1 }, .x = .{ .n = 0, .d = 1 }, .y = .{ .n = 0, .d = 1 } };
    try testing.expect(cropRect(wide, 40, 24) == null);
}

test "heif (#975 review): ftyp with a 64-bit size; a premultiplied colour mapped through its profile straight" {
    var ext: [32]u8 = undefined;
    @memcpy(ext[0..8], "\x00\x00\x00\x01ftyp");
    std.mem.writeInt(u64, ext[8..16], 32, .big);
    @memcpy(ext[16..32], "mif1\x00\x00\x00\x00heicjpeg");
    try testing.expect(isHeif(&ext));
    std.mem.writeInt(u64, ext[8..16], 33, .big);
    try testing.expect(!isHeif(&ext));
    var buf: [4096]u8 = undefined;
    const t: icc.Transform = .init(try icc.parse(test_icc.adobeRgb(&buf)));
    try testing.expect(!t.identity);
    // Straight (200, 100, 50) at half opacity, premultiplied.
    const straight = [3]u8{ 200, 100, 50 };
    const a: u32 = 128;
    var px = [1]u32{a << 24};
    for (straight, 0..) |v, i| px[0] |= ((@as(u32, v) * a + 127) / 255) << @intCast(16 - 8 * i);
    mapPremultiplied(&t, &px);
    const o = t.map8(straight);
    for (o, 0..) |v, i| {
        const want = (@as(u32, v) * a + 127) / 255;
        const got = (px[0] >> @intCast(16 - 8 * i)) & 0xff;
        try testing.expect(@max(want, got) - @min(want, got) <= 2);
    }
}

test "heif (#975): a premultiplied alpha (prem) held to it; colr's ICC profile given, one that doesn't read left alone" {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("testdata/heif/prem.heif"), .{});
    defer img.deinit(gpa);
    const ref = @embedFile("testdata/heif/prem.rgba");
    var want: [24 * 16]u32 = undefined;
    for (&want, 0..) |*w, i| w.* = @as(u32, ref[i * 4 + 3]) << 24 | @as(u32, ref[i * 4]) << 16 | @as(u32, ref[i * 4 + 1]) << 8 | ref[i * 4 + 2];
    try testing.expect(maxDiff(&want, img.pixels) <= 2);
    var c = try parse(gpa, @embedFile("testdata/heif/colr.heif"), .{});
    defer c.deinit();
    try testing.expectEqualStrings("not an ICC profile", c.profile.?);
    var buf: [8192]u8 = undefined;
    var d = try parse(gpa, retagged(&buf, @embedFile("testdata/heif/colr.heif"), "prof", "rICC"), .{});
    defer d.deinit();
    try testing.expect(d.profile != null);
    var e = try parse(gpa, retagged(&buf, @embedFile("testdata/heif/colr.heif"), "prof", "nclx"), .{});
    defer e.deinit();
    try testing.expect(e.profile == null);
    const shown = try decode(gpa, @embedFile("testdata/heif/colr.heif"), .{});
    defer shown.deinit(gpa);
    try testing.expectEqual(@as(u32, 40), shown.width);
}

test "heif (#975 review): a grid's pixels worked out past u64: tiles of 2^32 − 1 a side under a cap of maxInt refused, not overflowed" {
    const gpa = testing.allocator;
    var buf: [8192]u8 = undefined;
    const src = @embedFile("testdata/heif/huge.heif");
    const f = buf[0..src.len];
    @memcpy(f, src);
    const side = "\x00\x00\x20\x00\x00\x00\x20\x00";
    var at: usize = 0;
    var n: usize = 0;
    while (std.mem.indexOfPos(u8, f, at, side)) |i| : (at = i + side.len) {
        @memcpy(f[i..][0..8], "\xff\xff\xff\xff\xff\xff\xff\xff");
        n += 1;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectError(error.TooLarge, decode(gpa, f, .{ .max_pixels = std.math.maxInt(u64) }));
}

/// Test-only: `name`.avif decoded and compared with ffmpeg's `ref`.rgba
/// (straight; premultiplied here as `decode` gives it), each channel within
/// `tolerance`: the chroma filters' and alpha's rounding.
fn expectAvif(comptime name: []const u8, comptime ref: []const u8, w: u32, h: u32, tolerance: u32) !void {
    const gpa = testing.allocator;
    const img = try decode(gpa, @embedFile("testdata/heif/" ++ name ++ ".avif"), .{});
    defer img.deinit(gpa);
    try testing.expectEqual(w, img.width);
    try testing.expectEqual(h, img.height);
    const want = @embedFile("testdata/heif/" ++ ref ++ ".rgba");
    try testing.expectEqual(@as(usize, w * h * 4), want.len);
    var worst: u32 = 0;
    for (img.pixels, 0..) |px, i| {
        const a: u32 = want[i * 4 + 3];
        for (0..4) |c| {
            const got: i32 = @intCast((px >> @intCast(if (c == 3) 24 else 16 - 8 * c)) & 0xff);
            const v: u32 = if (c == 3) a else (@as(u32, want[i * 4 + c]) * a + 127) / 255;
            worst = @max(worst, @abs(got - @as(i32, @intCast(v))));
        }
    }
    if (worst > tolerance) std.debug.print("{s}: off by {d}; first pixel {x} wanted {any}\n", .{ name, worst, img.pixels[0], want[0..4] });
    try testing.expect(worst <= tolerance);
}

test "heif (#976): AVIF images decode to ffmpeg's within its chroma filter's rounding" {
    try expectAvif("basic", "basic", 80, 56, 2);
    try expectAvif("hbd10", "hbd10", 72, 40, 2);
    try expectAvif("full709", "full709", 48, 32, 2);
    try expectAvif("mono", "mono", 40, 24, 2);
    try expectAvif("alpha_av1", "alpha_av1", 64, 48, 2);
    try expectAvif("grid_av1", "grid_av1", 64, 48, 2);
}

test "heif (#976): an AV1 item of another size than its ispe says, or with no frame, is refused" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/heif/basic.avif");
    var buf: [file.len]u8 = undefined;
    // ispe 80 x 56 said 81 x 56.
    try testing.expectError(error.Malformed, decode(gpa, retagged(&buf, file, "ispe\x00\x00\x00\x00\x00\x00\x00\x50", "ispe\x00\x00\x00\x00\x00\x00\x00\x51"), .{}));
    // The pixel cap holds before the frame's planes are made.
    try testing.expectError(error.TooLarge, decode(gpa, file, .{ .max_pixels = 1000 }));
}
