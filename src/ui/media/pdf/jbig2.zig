// SPDX-License-Identifier: MIT

//! JBIG2 images (PDF's JBIG2Decode): bilevel scans as ITU-T T.88
//! segments, the embedded stream organisation PDF uses (no file header;
//! a segment's header, then its data), with the `JBIG2Globals` stream's
//! segments read first.
//!
//! A page is drawn from regions combined into it (OR, AND, XOR, XNOR or
//! REPLACE). Segments may refer to earlier ones by number, the globals'
//! too: what they give (symbols, patterns, tables, intermediate regions)
//! is kept here until the image is done.
//!
//! - Generic regions (6.2): arithmetic coded (the MQ coder, Annex E,
//!   `media/mq.zig`: each pixel in a context of the pixels above and to
//!   its left, templates 0 to 3 with their adaptive pixels, and typical
//!   prediction copying a row like the one above) or MMR coded (T.6,
//!   `ccitt.zig`); immediate or intermediate (kept for a refinement).
//! - Refinement regions (6.3, 7.4.7): a region coded against a reference,
//!   an intermediate region or the page under it (`jbig2_text.zig`).
//! - Symbol dictionaries and text regions (6.4, 6.5, 7.4.2, 7.4.3):
//!   symbols coded once, then placed in strips (`jbig2_text.zig`), with
//!   the arithmetic integer coders (Annex A) or Huffman tables (Annex B,
//!   standard or from table segments, `jbig2_huffman.zig`).
//! - Pattern dictionaries and halftone regions (6.6, 6.7, 7.4.4, 7.4.5):
//!   a grid of gray values, each a pattern (`jbig2_halftone.zig`).
//!
//! Spec: ITU-T T.88 (06/2015) 6 (decoding procedures), 7 (segments),
//! Annexes A, B, C and E; ISO 32000-1 (PDF 1.7) 7.4.7.
//!
//! Untrusted input: every bitmap (page, region, symbol, pattern, plane)
//! is charged to the caller's budget before it's allocated, and the work
//! of every region, symbol, placement and pattern drawn is held to a few
//! pages' worth (`Ctx.spend`); symbols, referred-to segments and kept
//! results are capped by named constants, patterns by `max_side`; every length
//! and offset is checked, and malformed segments are `Malformed`.
//! Dictionaries and tables that run out are `Malformed` (the image isn't
//! drawn); text and halftone regions keep what they placed.
//! ponytail: the extended templates of generic regions (EXTTEMPLATE),
//! symbol dictionaries reusing an earlier one's coding contexts and
//! refinement regions' typical prediction (TPGRON) are `Unsupported`;
//! encoders rarely write them. Globals are decoded again
//! for each image that names them (a cache by object in `File` if shared
//! dictionaries show in profiles). Each pixel's context is read pixel by
//! pixel; a rolling context per row (pdf.js's, jbig2dec's) is the
//! upgrade if big scans show in profiles.

const std = @import("std");
const ccitt = @import("ccitt.zig");
const Mq = @import("../mq.zig").Mq;
const huffman = @import("jbig2_huffman.zig");
const text = @import("jbig2_text.zig");
const halftone = @import("jbig2_halftone.zig");

test {
    _ = huffman;
    _ = text;
    _ = halftone;
}

/// Why an image couldn't be decoded.
pub const Error = error{
    /// Segments that make no sense.
    Malformed,
    /// Segments of a kind not decoded here.
    Unsupported,
    /// More memory or work than the budget.
    TooLarge,
} || std.mem.Allocator.Error;

/// The most pixels a page, region, symbol or pattern side may have.
pub const max_side = 1 << 20;

/// The most region and dictionary segments an image may have.
pub const max_regions = 1024;

/// The most bytes an image's `JBIG2Globals` stream may decode to (its
/// symbol dictionaries are what's big).
pub const max_globals = 1 << 20;

/// The most results (dictionaries, tables, intermediate regions) kept
/// for later segments.
pub const max_saved = max_regions;

/// The most segments a segment may refer to.
pub const max_refs = 64;

/// The most symbols a dictionary or text region may have.
pub const max_symbols = 1 << 16;

/// Decodes the segments of `globals` then `data` into `height` rows of
/// `width` pixels, each row `(width + 7) / 8` bytes, most significant
/// bit first, 0 black (PDF's sense; JBIG2's 1 is black). Pixels outside
/// the page are white. Allocates with `a` (an arena: what it leaves
/// besides the result is the arena's) and charges what it allocates to
/// `budget` (bytes).
pub fn decode(a: std.mem.Allocator, globals: []const u8, data: []const u8, width: u32, height: u32, budget: *usize) Error![]u8 {
    if (width > max_side or height > max_side) return error.TooLarge;
    var d: Decoder = .{
        .ctx = .{ .a = a, .budget = budget, .max_work = @max(@as(u64, width) * height, 1 << 20) * 4 },
        .width = width,
        .height = height,
    };
    try d.segments(globals);
    if (!d.ended) try d.segments(data);
    const stride = (@as(usize, width) + 7) / 8;
    const bytes = std.math.mul(usize, stride, height) catch return error.TooLarge;
    try d.ctx.charge(bytes);
    const out = try a.alloc(u8, bytes);
    @memset(out, 0xff);
    const page = d.page orelse return out;
    for (0..@min(height, page.h)) |y| for (0..@min(width, page.w)) |x| {
        if (page.get(@intCast(x), @intCast(y)) == 1) out[y * stride + x / 8] &= ~(@as(u8, 0x80) >> @intCast(x % 8));
    };
    return out;
}

/// A bilevel bitmap, 1 black, rows `stride` bytes apart.
pub const Bitmap = struct {
    w: u32,
    h: u32,
    stride: usize,
    data: []u8,

    /// The pixel at (x, y); 0 outside.
    pub fn get(b: *const Bitmap, x: i64, y: i64) u1 {
        if (x < 0 or y < 0 or x >= b.w or y >= b.h) return 0;
        const i = @as(usize, @intCast(y)) * b.stride + @as(usize, @intCast(x)) / 8;
        return @intCast(b.data[i] >> @intCast(7 - @as(u64, @intCast(x)) % 8) & 1);
    }

    /// Sets the pixel at (x, y), which is inside.
    pub fn set(b: *Bitmap, x: usize, y: usize, v: u1) void {
        const bit = @as(u8, 0x80) >> @intCast(x % 8);
        if (v == 1) b.data[y * b.stride + x / 8] |= bit else b.data[y * b.stride + x / 8] &= ~bit;
    }
};

/// What decoding draws on: memory charged to the caller's budget before
/// it's allocated, and work held to a cap.
pub const Ctx = struct {
    a: std.mem.Allocator,
    budget: *usize,
    /// Pixels decoded, placed and drawn, contexts cleared, symbols and
    /// strips read: past `max_work`, `TooLarge` (a stream of many small
    /// or huge regions, or a symbol placed a million times).
    work: u64 = 0,
    max_work: u64,

    pub fn charge(c: *Ctx, bytes: u64) Error!void {
        if (bytes > c.budget.*) return error.TooLarge;
        c.budget.* -= @intCast(bytes);
    }

    pub fn spend(c: *Ctx, units: u64) Error!void {
        c.work +|= units;
        if (c.work > c.max_work) return error.TooLarge;
    }

    /// `n` zeroed bytes, charged.
    pub fn zeroed(c: *Ctx, n: u64) Error![]u8 {
        try c.charge(n);
        const b = try c.a.alloc(u8, @intCast(n));
        @memset(b, 0);
        return b;
    }

    /// `n` items, charged.
    pub fn alloc(c: *Ctx, T: type, n: u64) Error![]T {
        try c.charge(std.math.mul(u64, n, @sizeOf(T)) catch return error.TooLarge);
        return c.a.alloc(T, @intCast(n));
    }

    /// A white `w` × `h` bitmap, charged; sides past `max_side`
    /// `TooLarge`, under 0 `Malformed`.
    pub fn bitmap(c: *Ctx, w: i64, h: i64) Error!Bitmap {
        if (w < 0 or h < 0) return error.Malformed;
        if (w > max_side or h > max_side) return error.TooLarge;
        const stride: usize = @intCast(@divFloor(w + 7, 8));
        return .{ .w = @intCast(w), .h = @intCast(h), .stride = stride, .data = try c.zeroed(stride * @as(u64, @intCast(h))) };
    }
};

/// A region segment's information field (7.4.1).
pub const Info = struct { w: u32, h: u32, x: u32, y: u32, op: u8 };

/// What a segment leaves for later ones.
const Saved = struct {
    number: u32,
    what: union(enum) {
        symbols: []const Bitmap,
        patterns: []const Bitmap,
        table: huffman.Table,
        region: Bitmap,
    },
};

const Decoder = struct {
    ctx: Ctx,
    /// The image's own size (its dictionary's, not the stream's): no
    /// page is larger.
    width: u32,
    height: u32,
    regions: u32 = 0,
    saved: std.ArrayList(Saved) = .empty,
    page: ?Bitmap = null,
    /// The page's height wasn't given: it grows with its regions and
    /// stripes.
    striped: bool = false,
    default_pixel: u1 = 0,
    /// The page's combination operator, and whether regions' own
    /// override it (7.4.8.5, flags bits 3-4 and 6).
    page_op: u8 = 0,
    op_overridden: bool = false,
    ended: bool = false,

    fn segments(d: *Decoder, bytes: []const u8) Error!void {
        var r: Reader = .{ .bytes = bytes };
        while (r.at < bytes.len and !d.ended) {
            const h = try header(&r);
            var len = h.length;
            if (len == 0xffffffff) {
                // An immediate generic region whose length the encoder
                // didn't know (7.2.7): it runs to its end marker and a
                // row count.
                if (h.kind != 38 and h.kind != 39) return error.Malformed;
                len = try unknownLength(bytes[r.at..]);
            }
            const body = try r.take(len);
            try d.segment(h, body, h.length == 0xffffffff);
        }
    }

    fn segment(d: *Decoder, h: Header, body: []const u8, unknown: bool) Error!void {
        switch (h.kind) {
            48 => try d.pageInfo(body),
            36, 38, 39 => try d.genericRegion(h, body, unknown),
            40, 42, 43 => try d.refinementRegion(h, body),
            0 => try d.symbolDictionary(h, body),
            4, 6, 7 => try d.textRegion(h, body),
            16 => try d.patternDictionary(h, body),
            20, 22, 23 => try d.halftoneRegion(h, body),
            53 => try d.keep(h.number, .{ .table = try huffman.parse(d.ctx.a, body, d.ctx.budget) }),
            50 => if (d.striped) {
                // End of stripe: the page is at least that tall.
                var r: Reader = .{ .bytes = body };
                try d.grow(try r.int(u32) +| 1);
            },
            49, 51 => d.ended = true,
            // Profiles and extensions: nothing to draw.
            52, 62 => {},
            else => return error.Malformed,
        }
    }

    fn keep(d: *Decoder, number: u32, what: @FieldType(Saved, "what")) Error!void {
        if (d.saved.items.len == max_saved) return error.TooLarge;
        try d.ctx.charge(@sizeOf(Saved));
        try d.saved.append(d.ctx.a, .{ .number = number, .what = what });
    }

    /// What segment `number` left; null when none did.
    fn find(d: *const Decoder, number: u32) ?*const Saved {
        var i = d.saved.items.len;
        while (i > 0) {
            i -= 1;
            if (d.saved.items[i].number == number) return &d.saved.items[i];
        }
        return null;
    }

    /// One more region or dictionary segment.
    fn count(d: *Decoder) Error!void {
        d.regions += 1;
        if (d.regions > max_regions) return error.TooLarge;
    }

    /// The symbols of the dictionaries `h` refers to, in order, and its
    /// tables; anything else it refers to `Malformed`.
    fn inputs(d: *Decoder, h: Header, tables: *[max_refs]*const huffman.Table) Error!struct { []const Bitmap, []const *const huffman.Table } {
        var n: u64 = 0;
        var t: usize = 0;
        for (h.refs[0..h.nrefs]) |ref| switch ((d.find(ref) orelse return error.Malformed).what) {
            .symbols => |s| n += s.len,
            .table => |*tb| {
                tables[t] = tb;
                t += 1;
            },
            else => return error.Malformed,
        };
        if (n > max_symbols) return error.TooLarge;
        const all = try d.ctx.alloc(Bitmap, n);
        var at: usize = 0;
        for (h.refs[0..h.nrefs]) |ref| switch (d.find(ref).?.what) {
            .symbols => |s| {
                @memcpy(all[at..][0..s.len], s);
                at += s.len;
            },
            else => {},
        };
        return .{ all, tables[0..t] };
    }

    fn symbolDictionary(d: *Decoder, h: Header, body: []const u8) Error!void {
        try d.count();
        var tables: [max_refs]*const huffman.Table = undefined;
        const in = try d.inputs(h, &tables);
        try d.keep(h.number, .{ .symbols = try text.dictionary(&d.ctx, body, in[0], in[1]) });
    }

    fn textRegion(d: *Decoder, h: Header, body: []const u8) Error!void {
        try d.count();
        var r: Reader = .{ .bytes = body };
        const info = try regionInfo(&r);
        var tables: [max_refs]*const huffman.Table = undefined;
        const in = try d.inputs(h, &tables);
        const b = try text.region(&d.ctx, body[r.at..], info, in[0], in[1]);
        try d.place(h, b, info);
    }

    fn patternDictionary(d: *Decoder, h: Header, body: []const u8) Error!void {
        try d.count();
        try d.keep(h.number, .{ .patterns = try halftone.dictionary(&d.ctx, body) });
    }

    fn halftoneRegion(d: *Decoder, h: Header, body: []const u8) Error!void {
        try d.count();
        var r: Reader = .{ .bytes = body };
        const info = try regionInfo(&r);
        if (h.nrefs == 0) return error.Malformed;
        const patterns = switch ((d.find(h.refs[0]) orelse return error.Malformed).what) {
            .patterns => |p| p,
            else => return error.Malformed,
        };
        try d.place(h, try halftone.region(&d.ctx, body[r.at..], info, patterns), info);
    }

    /// Puts a region's bitmap on the page, or keeps an intermediate one
    /// (types 4, 20, 36, 40) for a refinement.
    fn place(d: *Decoder, h: Header, b: Bitmap, info: Info) Error!void {
        if (h.kind % 4 == 0) return d.keep(h.number, .{ .region = b });
        if (d.page == null) return error.Malformed;
        if (d.striped) try d.grow(@intCast(@min(@as(u64, info.y) + b.h, max_side + 1)));
        // 7.4.8.5: regions take the page's operator unless it lets them
        // override it; an immediate refinement of the page (no
        // references) replaces what it refined either way.
        const refines_page = (h.kind == 42 or h.kind == 43) and h.nrefs == 0;
        combine(d.page.?, b, info.x, info.y, if (d.op_overridden or refines_page) info.op else d.page_op);
    }

    fn pageInfo(d: *Decoder, body: []const u8) Error!void {
        // One page an image: a second ends it.
        if (d.page != null) {
            d.ended = true;
            return;
        }
        var r: Reader = .{ .bytes = body };
        const w = try r.int(u32);
        const h = try r.int(u32);
        _ = try r.take(8); // resolution
        const flags = try r.int(u8);
        if (w > d.width or (h > d.height and h != 0xffffffff)) return error.TooLarge;
        d.default_pixel = @intCast(flags >> 2 & 1);
        d.page_op = flags >> 3 & 3;
        d.op_overridden = flags & 0x40 != 0;
        d.striped = h == 0xffffffff;
        const stride = (@as(usize, w) + 7) / 8;
        d.page = .{ .w = w, .h = 0, .stride = stride, .data = &.{} };
        try d.grow(if (d.striped) 0 else h);
    }

    /// Makes the page at least `h` rows tall, new rows the default pixel.
    fn grow(d: *Decoder, h: u32) Error!void {
        const page = if (d.page) |*pg| pg else return error.Malformed;
        // A striped page grows no taller than the image: rows below it
        // aren't drawn.
        const rows = @min(h, d.height);
        if (rows <= page.h) return;
        const have = if (page.stride == 0) rows else page.data.len / page.stride;
        if (rows > have) {
            // Room for twice the rows (up to the image's), so stripe
            // after stripe costs about the page, not its square.
            const room = @min(@max(rows, 2 * page.h), d.height);
            const bytes = std.math.mul(usize, page.stride, room) catch return error.TooLarge;
            try d.ctx.charge(bytes);
            const data = try d.ctx.a.alloc(u8, bytes);
            @memcpy(data[0..page.data.len], page.data);
            @memset(data[page.data.len..], if (d.default_pixel == 1) 0xff else 0);
            page.data = data;
        }
        page.h = rows;
    }

    /// `unknown`: the segment's length wasn't given, so its data ends
    /// with a marker and the rows it has.
    fn genericRegion(d: *Decoder, h: Header, body: []const u8, unknown: bool) Error!void {
        if (d.page == null) return error.Malformed;
        var r: Reader = .{ .bytes = body };
        var info = try regionInfo(&r);
        const flags = try r.int(u8);
        const mmr = flags & 1 != 0;
        const template: u2 = @intCast(flags >> 1 & 3);
        const tpgdon = flags & 8 != 0;
        if (flags & 16 != 0) return error.Unsupported; // extended template
        var at: [4][2]i32 = undefined;
        if (!mmr) for (0..if (template == 0) 4 else 1) |i| {
            at[i] = .{ try r.int(i8), try r.int(i8) };
        };
        var coded = body[r.at..];
        if (unknown) {
            if (coded.len < 6) return error.Malformed;
            info.h = std.mem.readInt(u32, coded[coded.len - 4 ..][0..4], .big);
            coded = coded[0 .. coded.len - 6];
        }
        if (info.w == 0 or info.h == 0) return;
        if (info.w > max_side or info.h > max_side) return error.TooLarge;
        try d.count();
        try d.ctx.spend(@as(u64, info.w) * info.h + if (mmr) 0 else contexts[template]);
        const region = if (mmr)
            try mmrBitmap(&d.ctx, coded, info.w, info.h)
        else blk: {
            var b = try d.ctx.bitmap(info.w, info.h);
            const cx = try d.ctx.zeroed(contexts[template]);
            var mq: Mq = .init(coded);
            decodeGeneric(&b, &mq, cx, template, tpgdon, at, null);
            break :blk b;
        };
        try d.place(h, region, info);
    }

    /// A refinement region (7.4.7): coded against the intermediate region
    /// it refers to, else the page under it.
    fn refinementRegion(d: *Decoder, h: Header, body: []const u8) Error!void {
        if (d.page == null) return error.Malformed;
        try d.count();
        var r: Reader = .{ .bytes = body };
        const info = try regionInfo(&r);
        const flags = try r.int(u8);
        const template: u1 = @intCast(flags & 1);
        // ponytail: TPGRON (6.3.5.6: an SLTP context per template, a
        // 3 x 3 reference test a row) refused: no encoder here writes
        // data coded with it, so nothing would check a reading of it;
        // `text.refineContext` follows jbig2dec's order, the reference
        // for whoever adds it.
        if (flags & 2 != 0) return error.Unsupported;
        var at: [2][2]i32 = .{ .{ -1, -1 }, .{ -1, -1 } };
        if (template == 0) for (&at) |*p| {
            p.* = .{ try r.int(i8), try r.int(i8) };
        };
        const reference = if (h.nrefs > 0) switch ((d.find(h.refs[0]) orelse return error.Malformed).what) {
            .region => |b| b,
            else => return error.Malformed,
        } else blk: {
            // The page's pixels where the region goes.
            if (d.striped) try d.grow(@intCast(@min(@as(u64, info.y) + info.h, max_side + 1)));
            var b = try d.ctx.bitmap(info.w, info.h);
            try d.ctx.spend(@as(u64, info.w) * info.h);
            for (0..b.h) |y| for (0..b.w) |x| {
                if (d.page.?.get(@as(i64, info.x) + @as(i64, @intCast(x)), @as(i64, info.y) + @as(i64, @intCast(y))) == 1) b.set(x, y, 1);
            };
            break :blk b;
        };
        const cx = try d.ctx.zeroed(text.refine_contexts[template]);
        try d.ctx.spend(cx.len);
        var mq: Mq = .init(body[r.at..]);
        const b = try text.refine(&d.ctx, &mq, cx, .{
            .w = info.w,
            .h = info.h,
            .template = template,
            .reference = &reference,
            .at = at,
        });
        try d.place(h, b, info);
    }
};

/// A region segment's information field (7.4.1).
pub fn regionInfo(r: *Reader) Error!Info {
    return .{ .w = try r.int(u32), .h = try r.int(u32), .x = try r.int(u32), .y = try r.int(u32), .op = try r.int(u8) & 7 };
}

/// An MMR-coded bitmap (T.6, 6.2.6), the byte after its data and
/// whether every row was in it (`ccitt.Decoded.complete`).
pub fn mmrBitmapEnd(ctx: *Ctx, coded: []const u8, w: u32, h: u32) Error!struct { Bitmap, usize, bool } {
    if (w == 0 or h == 0) return .{ try ctx.bitmap(w, h), 0, true };
    if (w > max_side or h > max_side) return error.TooLarge;
    const got = ccitt.decodeEnd(ctx.a, coded, .{ .k = -1, .columns = w, .black_is_1 = true }, w, h, ctx.budget) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.TooLarge,
        error.Malformed => return error.Malformed,
    };
    return .{ .{ .w = w, .h = h, .stride = (@as(usize, w) + 7) / 8, .data = got.data }, got.end, got.complete };
}

fn mmrBitmap(ctx: *Ctx, coded: []const u8, w: u32, h: u32) Error!Bitmap {
    return (try mmrBitmapEnd(ctx, coded, w, h))[0];
}

const Header = struct {
    number: u32,
    kind: u8,
    length: u32,
    refs: [max_refs]u32 = undefined,
    nrefs: u8 = 0,
};

/// A segment header (7.2): its number, flags, the segments it refers to
/// (each earlier, else `Malformed`), its page and its data's length.
fn header(r: *Reader) Error!Header {
    var h: Header = .{ .number = try r.int(u32), .kind = undefined, .length = undefined };
    const flags = try r.int(u8);
    const refs = try r.int(u8);
    var n: u64 = refs >> 5;
    if (n == 7) {
        r.at -= 1;
        n = try r.int(u32) & 0x1fffffff;
        if (n > max_refs) return error.TooLarge;
        _ = try r.take(@intCast((n + 8) / 8)); // retention bits
    } else if (n > 4) return error.Malformed;
    h.nrefs = @intCast(n);
    for (h.refs[0..h.nrefs]) |*ref| {
        ref.* = if (h.number <= 256) try r.int(u8) else if (h.number <= 65536) try r.int(u16) else try r.int(u32);
        if (ref.* >= h.number) return error.Malformed;
    }
    _ = try r.take(if (flags & 64 != 0) 4 else 1); // page association
    h.kind = flags & 63;
    h.length = try r.int(u32);
    return h;
}

/// The length of an immediate generic region of unknown length: its
/// header, then data up to its end marker (00 00 for MMR, FF AC for
/// arithmetic) and a 4-byte row count.
fn unknownLength(rest: []const u8) Error!u32 {
    if (rest.len < 18) return error.Malformed;
    const mmr = rest[17] & 1 != 0;
    const start: usize = 18 + if (mmr) 0 else @as(usize, if (rest[17] >> 1 & 3 == 0) 8 else 2);
    const marker: []const u8 = if (mmr) "\x00\x00" else "\xff\xac";
    if (start > rest.len) return error.Malformed;
    const at = std.mem.indexOfPos(u8, rest, start, marker) orelse return error.Malformed;
    const end = at + 2 + 4;
    if (end > rest.len) return error.Malformed;
    return std.math.cast(u32, end) orelse error.Malformed;
}

/// Puts `region` on `page` with its corner at (x, y) and operator `op`
/// (0 OR, 1 AND, 2 XOR, 3 XNOR, 4 REPLACE), clipped to the page.
pub fn combine(page: Bitmap, region: Bitmap, x: i64, y: i64, op: u8) void {
    var p = page;
    const x0 = @max(x, 0);
    const y0 = @max(y, 0);
    const x1 = @min(x +| region.w, page.w);
    const y1 = @min(y +| region.h, page.h);
    if (x0 >= x1 or y0 >= y1) return;
    var py = y0;
    while (py < y1) : (py += 1) {
        var px = x0;
        while (px < x1) : (px += 1) {
            const s = region.get(px - x, py - y);
            const t = page.get(px, py);
            p.set(@intCast(px), @intCast(py), switch (op) {
                0 => s | t,
                1 => s & t,
                2 => s ^ t,
                3 => ~(s ^ t),
                else => s,
            });
        }
    }
}

/// Each template's typical prediction context (6.2.5.7, "SLTP").
const sltp_context = [4]u16{ 0x9b25, 0x0795, 0x00e5, 0x0195 };

/// The context of pixel (x, y) of `b` in `template` (6.2.5.3): its
/// neighbours above and to its left, the adaptive pixels `at` at their
/// fixed bits (as T.88's figures number them).
fn context(b: *const Bitmap, x: i64, y: i64, template: u2, at: [4][2]i32) u16 {
    const N = struct { i32, i32 };
    // Each template's pixels, most significant bit first; null stands
    // for the next adaptive pixel.
    const t0 = [_]?N{ null, .{ -1, -2 }, .{ 0, -2 }, .{ 1, -2 }, null, null, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ 2, -1 }, null, .{ -4, 0 }, .{ -3, 0 }, .{ -2, 0 }, .{ -1, 0 } };
    const t1 = [_]?N{ .{ -1, -2 }, .{ 0, -2 }, .{ 1, -2 }, .{ 2, -2 }, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ 2, -1 }, null, .{ -3, 0 }, .{ -2, 0 }, .{ -1, 0 } };
    const t2 = [_]?N{ .{ -1, -2 }, .{ 0, -2 }, .{ 1, -2 }, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, null, .{ -2, 0 }, .{ -1, 0 } };
    const t3 = [_]?N{ .{ -3, -1 }, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, null, .{ -4, 0 }, .{ -3, 0 }, .{ -2, 0 }, .{ -1, 0 } };
    // Template 0's adaptive pixels from the top bit down: A4, A3, A2, A1.
    const order = [4]usize{ 3, 2, 1, 0 };
    const pixels: []const ?N = switch (template) {
        0 => &t0,
        1 => &t1,
        2 => &t2,
        3 => &t3,
    };
    var cx: u16 = 0;
    var k: usize = 0;
    for (pixels) |p| {
        const off: N = p orelse blk: {
            const i = if (template == 0) order[k] else 0;
            k += 1;
            break :blk .{ at[i][0], at[i][1] };
        };
        cx = cx << 1 | b.get(x + off[0], y + off[1]);
    }
    return cx;
}

/// How many contexts each template's pixels make (16, 13, 10, 10 bits).
pub const contexts = [4]u32{ 1 << 16, 1 << 13, 1 << 10, 1 << 10 };

/// Generic region decoding with the arithmetic coder (6.2.5.7) from
/// `mq`, which a dictionary's symbols or a halftone's planes share.
/// `cx`: the template's contexts. Pixels `skip` marks are left white
/// (USESKIP); rows after the data ran out (the coder would read 0xFF
/// forever) aren't decoded.
pub fn decodeGeneric(b: *Bitmap, mq: *Mq, cx: []u8, template: u2, tpgdon: bool, at: [4][2]i32, skip: ?*const Bitmap) void {
    var ltp: u1 = 0;
    for (0..b.h) |y| {
        if (mq.ranOut()) return;
        if (tpgdon) {
            ltp ^= mq.bit(&cx[sltp_context[template]]);
            if (ltp == 1) {
                if (y > 0) @memcpy(b.data[y * b.stride ..][0..b.stride], b.data[(y - 1) * b.stride ..][0..b.stride]);
                continue;
            }
        }
        for (0..b.w) |x| {
            if (skip) |s| if (s.get(@intCast(x), @intCast(y)) == 1) continue;
            const c = context(b, @intCast(x), @intCast(y), template, at);
            if (mq.bit(&cx[c]) == 1) b.set(x, y, 1);
        }
    }
}

pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Malformed;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    pub fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
};

const testing = std.testing;
const test_jbig2 = @import("test_jbig2.zig");

/// Rows of '#' and '.' with blobs, lines and noise.
fn scan(a: std.mem.Allocator, r: std.Random, w: usize, h: usize) ![][]u8 {
    const rows = try a.alloc([]u8, h);
    for (rows, 0..) |*row, y| {
        row.* = try a.alloc(u8, w);
        for (row.*, 0..) |*c, x| {
            const blob = (x / 7 + y / 5) % 3 == 0;
            c.* = if (blob != (r.uintLessThan(u8, 20) == 0)) '#' else '.';
        }
        // Some rows repeat the one above: typical prediction's case.
        if (y % 4 == 3) @memcpy(row.*, rows[y - 1]);
    }
    return rows;
}

/// `rows` in PDF's bits (0 black) at `width` × `height`, the page's
/// other pixels `fill`.
fn expected(a: std.mem.Allocator, rows: []const []const u8, width: usize, height: usize, fill: u1) ![]u8 {
    const stride = (width + 7) / 8;
    const out = try a.alloc(u8, stride * height);
    @memset(out, if (fill == 1) 0 else 0xff);
    for (0..height) |y| for (0..width) |x| {
        const black = if (y < rows.len and x < rows[y].len) rows[y][x] == '#' else fill == 1;
        const bit = @as(u8, 0x80) >> @intCast(x % 8);
        if (black) out[y * stride + x / 8] &= ~bit else out[y * stride + x / 8] |= bit;
    };
    return out;
}

fn decodeTest(a: std.mem.Allocator, globals: []const u8, data: []const u8, w: u32, h: u32) Error![]u8 {
    var budget: usize = 1 << 26;
    return decode(a, globals, data, w, h, &budget);
}

test "generic regions round-trip: every template, adaptive pixels, typical prediction, MMR, unknown lengths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7991);
    const r = prng.random();
    const rows = try scan(a, r, 37, 23);
    const want = try expected(a, rows, 37, 23, 0);
    const cases = [_]test_jbig2.Region{
        .{ .rows = rows },
        .{ .rows = rows, .tpgdon = true },
        .{ .rows = rows, .template = 1 },
        .{ .rows = rows, .template = 2, .tpgdon = true },
        .{ .rows = rows, .template = 3 },
        .{ .rows = rows, .at = .{ .{ -1, -1 }, .{ -5, -2 }, .{ 4, -3 }, .{ -7, 0 } } },
        .{ .rows = rows, .template = 3, .at = .{ .{ -6, -1 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } }, .tpgdon = true },
        .{ .rows = rows, .mmr = true },
        .{ .rows = rows, .unknown_length = true },
        .{ .rows = rows, .mmr = true, .unknown_length = true },
        // Typical prediction's context is a pixel context too: adaptive
        // pixels at their own bits matter here.
        .{ .rows = rows, .tpgdon = true, .at = .{ .{ -1, -1 }, .{ -5, -2 }, .{ 4, -3 }, .{ -7, 0 } } },
    };
    for (cases) |c| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(37, 23, 0);
        try s.region(c);
        try s.segment(49, "", null);
        try testing.expectEqualSlices(u8, want, try decodeTest(a, "", s.out.items, 37, 23));
    }
    // A second row like the first, a blank one, a fourth like it: each
    // predicted.
    const top = [_][]const u8{ "#.##.#", "#.##.#", "......", "......" };
    for ([_]u2{ 0, 3 }) |template| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(6, 4, 0);
        try s.region(.{ .rows = &top, .template = template, .tpgdon = true });
        try testing.expectEqualSlices(u8, try expected(a, &top, 6, 4, 0), try decodeTest(a, "", s.out.items, 6, 4));
    }
}

test "each template's adaptive pixels sit at T.88's bits, wherever they're moved" {
    var data: [8 * 2]u8 = undefined;
    var b: Bitmap = .{ .w = 16, .h = 8, .stride = 2, .data = &data };
    const at = [4][2]i32{ .{ 5, -1 }, .{ -6, -2 }, .{ 3, -3 }, .{ -8, 0 } };
    // Template 0: A1 to A4 at bits 4, 10, 11, 15; the others: A1 at 3,
    // 2 and 4 (Figures 3 to 6).
    const bits = [_]struct { u2, usize, u4 }{ .{ 0, 0, 4 }, .{ 0, 1, 10 }, .{ 0, 2, 11 }, .{ 0, 3, 15 }, .{ 1, 0, 3 }, .{ 2, 0, 2 }, .{ 3, 0, 4 } };
    for (bits) |t| {
        @memset(&data, 0);
        b.set(@intCast(9 + @as(i64, at[t[1]][0])), @intCast(4 + @as(i64, at[t[1]][1])), 1);
        try testing.expectEqual(@as(u16, 1) << t[2], context(&b, 9, 4, t[0], at));
    }
    // And a fixed pixel or two: (x - 1, y) is bit 0, (x - 1, y - 2)
    // template 0's bit 14.
    @memset(&data, 0);
    b.set(8, 4, 1);
    b.set(8, 2, 1);
    try testing.expectEqual(0x4001, context(&b, 9, 4, 0, at));
}

test "regions combine onto the page, clipped, over its default pixel; the page in the globals; a striped page" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_][]const u8{ "##..##..", "##..##..", "........", "####...." };
    const over = [_][]const u8{ "#.#.", ".##." };
    // Each operator, `over` at (3, 1) and at (6, 3), past the page's
    // corner, against the same done by hand on rows of text.
    for (0..5) |op| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 4, 0);
        try s.region(.{ .rows = &base });
        try s.region(.{ .rows = &over, .x = 3, .y = 1, .op = @intCast(op) });
        try s.region(.{ .rows = &over, .x = 6, .y = 3, .op = @intCast(op) });
        var model: [4][8]u8 = undefined;
        for (&model, base) |*m, b| m.* = b[0..8].*;
        for ([_][2]usize{ .{ 3, 1 }, .{ 6, 3 } }) |at| for (over, 0..) |row, dy| for (row, 0..) |c, dx| {
            const x = at[0] + dx;
            const y = at[1] + dy;
            if (x >= 8 or y >= 4) continue;
            const src = c == '#';
            const dst = model[y][x] == '#';
            const v = switch (op) {
                0 => src or dst,
                1 => src and dst,
                2 => src != dst,
                3 => src == dst,
                else => src,
            };
            model[y][x] = if (v) '#' else '.';
        };
        try testing.expectEqualSlices(u8, try expected(a, &.{ &model[0], &model[1], &model[2], &model[3] }, 8, 4, 0), try decodeTest(a, "", s.out.items, 8, 4));
    }
    // A page of default black, its information in the globals; the
    // image wider than the page.
    var g: test_jbig2.Stream = .{ .gpa = a };
    try g.page(4, 2, 1);
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.region(.{ .rows = &.{".."}, .x = 1, .op = 4 });
    try testing.expectEqualSlices(u8, &.{ 0x6f, 0x0f }, try decodeTest(a, g.out.items, s.out.items, 6, 2));
    // A striped page: as tall as its stripes say.
    var st: test_jbig2.Stream = .{ .gpa = a };
    try st.page(4, 0xffffffff, 0);
    try st.region(.{ .rows = &.{ "#..#", ".##." } });
    try st.endOfStripe(1);
    try st.region(.{ .rows = &.{"####"}, .y = 2 });
    try st.endOfStripe(3);
    try testing.expectEqualSlices(u8, &.{ 0x6f, 0x9f, 0x0f, 0xff, 0xff }, try decodeTest(a, "", st.out.items, 4, 5));
    // A striped page of default black: its stripes' rows black, the
    // image's past them white.
    var sb: test_jbig2.Stream = .{ .gpa = a };
    try sb.page(4, 0xffffffff, 1);
    try sb.region(.{ .rows = &.{".##."}, .op = 4 });
    try sb.endOfStripe(2);
    try testing.expectEqualSlices(u8, &.{ 0x9f, 0x0f, 0x0f, 0xff }, try decodeTest(a, "", sb.out.items, 4, 4));
}

test "#920 review: without the page's override, regions combine by the page's own operator" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Default black, XOR, not overridden: a black region asking OR goes white.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.pageWith(8, 1, 0x04 | 2 << 3);
    try s.region(.{ .rows = &.{"####...."}, .op = 0 });
    try testing.expectEqualSlices(u8, &.{0xf0}, try decodeTest(a, "", s.out.items, 8, 1));
    // Overridden: the region's OR.
    var o: test_jbig2.Stream = .{ .gpa = a };
    try o.pageWith(8, 1, 0x04 | 2 << 3 | 0x40);
    try o.region(.{ .rows = &.{"####...."}, .op = 0 });
    try testing.expectEqualSlices(u8, &.{0x00}, try decodeTest(a, "", o.out.items, 8, 1));
}

test "#911: nonsense is Malformed: short segments, references to later or missing segments or the wrong kind; extended templates Unsupported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u8{ 0, 4, 6, 7, 16, 20, 22, 23, 40, 42, 43, 53 }) |kind| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.segment(kind, "\x00\x00\x01", null);
        try testing.expectError(error.Malformed, decodeTest(a, "", s.out.items, 8, 8));
    }
    // A segment of an unknown kind.
    var unknown: test_jbig2.Stream = .{ .gpa = a };
    try unknown.page(8, 8, 0);
    try unknown.segment(9, "", null);
    try testing.expectError(error.Malformed, decodeTest(a, "", unknown.out.items, 8, 8));
    // A region before its page; an extended template.
    var early: test_jbig2.Stream = .{ .gpa = a };
    try early.region(.{ .rows = &.{"#"} });
    try testing.expectError(error.Malformed, decodeTest(a, "", early.out.items, 1, 1));
    var ext: test_jbig2.Stream = .{ .gpa = a };
    try ext.page(8, 8, 0);
    try ext.region(.{ .rows = &.{"#"}, .mmr = true });
    ext.out.items[11 + 19 + 11 + 17] |= 16; // the region's flags
    try testing.expectError(error.Unsupported, decodeTest(a, "", ext.out.items, 8, 8));
    // A refinement of itself, of a later segment, of one that left
    // nothing (the page), of a dictionary.
    const ref: test_jbig2.Refinement = .{ .rows = &.{"#"}, .reference = try test_jbig2.bitmapOf(a, &.{"#"}) };
    for ([_]u32{ 1, 9, 0 }) |to| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.refinement(ref, &.{to});
        try testing.expectError(error.Malformed, decodeTest(a, "", s.out.items, 8, 8));
    }
    var dict: test_jbig2.Stream = .{ .gpa = a };
    try dict.page(8, 8, 0);
    try dict.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
    try dict.refinement(ref, &.{1});
    try testing.expectError(error.Malformed, decodeTest(a, "", dict.out.items, 8, 8));
    // A halftone over symbols, a text region over patterns.
    var ht: test_jbig2.Stream = .{ .gpa = a };
    try ht.page(8, 8, 0);
    try ht.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
    try ht.halftone(.{ .w = 8, .h = 8, .gw = 1, .gh = 1, .gray = &.{&.{0}}, .patterns = 1, .pw = 1, .ph = 1 }, &.{1});
    try testing.expectError(error.Malformed, decodeTest(a, "", ht.out.items, 8, 8));
    var tp: test_jbig2.Stream = .{ .gpa = a };
    try tp.page(8, 8, 0);
    try tp.patternDictionary(.{ .w = 1, .h = 1, .patterns = &.{&.{"#"}} });
    try tp.textRegion(.{ .w = 8, .h = 8, .strips = &.{}, .symbols = &.{} }, &.{1});
    try testing.expectError(error.Malformed, decodeTest(a, "", tp.out.items, 8, 8));
    // A segment of the page's stream referring to its own number, which
    // a globals segment has.
    var gd: test_jbig2.Stream = .{ .gpa = a, .number = 1 };
    try gd.dictionary(.{ .classes = &.{.{ .height = 1, .symbols = &.{.{ .rows = &.{"#"} }} }} }, &.{});
    var own: test_jbig2.Stream = .{ .gpa = a };
    try own.page(8, 8, 0);
    try own.textRegion(.{ .w = 8, .h = 8, .strips = &.{.{ .t = 0, .items = &.{.{ .id = 0, .s = 0 }} }}, .symbols = &.{try test_jbig2.bitmapOf(a, &.{"#"})} }, &.{1});
    try testing.expectError(error.Malformed, decodeTest(a, gd.out.items, own.out.items, 8, 8));
    // A halftone referring to nothing.
    var none: test_jbig2.Stream = .{ .gpa = a };
    try none.page(8, 8, 0);
    try none.halftone(.{ .w = 8, .h = 8, .gw = 1, .gh = 1, .gray = &.{&.{0}}, .patterns = 1, .pw = 1, .ph = 1 }, &.{});
    try testing.expectError(error.Malformed, decodeTest(a, "", none.out.items, 8, 8));
}

test "budgets: the page and regions are charged before they're allocated, and regions' work is bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(1000, 1000, 0);
    var budget: usize = 1000;
    try testing.expectError(error.TooLarge, decode(a, "", s.out.items, 10, 10, &budget));
    try testing.expectEqual(1000, budget);
    // A 1×1 page with a region of 2^20 × 2^20 pixels: refused before
    // its pixels are allocated.
    var big: test_jbig2.Stream = .{ .gpa = a };
    try big.page(1, 1, 0);
    var info: [18]u8 = @splat(0);
    std.mem.writeInt(u32, info[0..4], 1 << 20, .big);
    std.mem.writeInt(u32, info[4..8], 1 << 20, .big);
    info[17] = 1; // MMR
    try big.segment(38, &info, null);
    budget = 1 << 30;
    try testing.expectError(error.TooLarge, decode(a, "", big.out.items, 1, 1, &budget));
    try testing.expect(budget > (1 << 30) - (1 << 16));
    // A small page under five regions of 2^20 pixels each: past four
    // pages' worth (at least 2^20 pixels a page), the work stops.
    var many: test_jbig2.Stream = .{ .gpa = a };
    try many.page(10, 10, 0);
    std.mem.writeInt(u32, info[0..4], 1024, .big);
    std.mem.writeInt(u32, info[4..8], 1024, .big);
    for (0..4) |_| try many.segment(38, &info, null);
    budget = 1 << 30;
    _ = try decode(a, "", many.out.items, 10, 10, &budget);
    try many.segment(38, &info, null);
    try testing.expectError(error.TooLarge, decode(a, "", many.out.items, 10, 10, &budget));
}

test "the image's own size bounds the page: a larger page refused, a striped one grown no taller, work by the image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A page wider or taller than the image: refused, nothing charged.
    for ([_][2]u32{ .{ 11, 10 }, .{ 10, 11 } }) |size| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(size[0], size[1], 0);
        var budget: usize = 1 << 30;
        try testing.expectError(error.TooLarge, decode(a, "", s.out.items, 10, 10, &budget));
        try testing.expectEqual(1 << 30, budget);
    }
    // A striped page whose stripe ends far below the image: grown only
    // to the image's height (8 × 4: 4 rows of a byte, then the output).
    var tall: test_jbig2.Stream = .{ .gpa = a };
    try tall.page(8, 0xffffffff, 0);
    try tall.endOfStripe(max_side - 2);
    var budget: usize = 1 << 30;
    _ = try decode(a, "", tall.out.items, 8, 4, &budget);
    try testing.expectEqual((1 << 30) - 4 - 4, budget);
}

test "each region's fixed cost counts as work; regions an image are bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 1 × 1 arithmetic regions of template 0 cost their 2^16 contexts
    // each: 63 fit the work of a small image (4 × 2^20), 64 don't.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(1, 1, 0);
    for (0..63) |_| try s.region(.{ .rows = &.{"#"} });
    var budget: usize = 1 << 30;
    _ = try decode(a, "", s.out.items, 1, 1, &budget);
    try s.region(.{ .rows = &.{"#"} });
    try testing.expectError(error.TooLarge, decode(a, "", s.out.items, 1, 1, &budget));
    // Template 2's contexts are 2^10: 64 of them fit.
    var t: test_jbig2.Stream = .{ .gpa = a };
    try t.page(1, 1, 0);
    for (0..64) |_| try t.region(.{ .rows = &.{"#"}, .template = 2 });
    _ = try decode(a, "", t.out.items, 1, 1, &budget);
    // MMR regions cost their pixels only, but past `max_regions` they
    // stop.
    var m: test_jbig2.Stream = .{ .gpa = a };
    try m.page(1, 1, 0);
    for (0..max_regions) |_| try m.region(.{ .rows = &.{"#"}, .mmr = true });
    _ = try decode(a, "", m.out.items, 1, 1, &budget);
    try m.region(.{ .rows = &.{"#"}, .mmr = true });
    try testing.expectError(error.TooLarge, decode(a, "", m.out.items, 1, 1, &budget));
}

test "#911 review: a refinement region's contexts count as work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 600 refinements of template 0: 600 × 2^13 contexts, past 4 × 2^20.
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(1, 1, 0);
    const white = try test_jbig2.bitmapOf(a, &.{"."});
    for (0..600) |_| try s.refinement(.{ .rows = &.{"#"}, .reference = white }, &.{});
    var budget: usize = 1 << 30;
    try testing.expectError(error.TooLarge, decode(a, "", s.out.items, 1, 1, &budget));
}

test "a striped page grows by doubling: stripes cost about the page, not its square" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 0xffffffff, 0);
    for (0..128) |i| try s.endOfStripe(@intCast(i * 8 + 7));
    var budget: usize = 1 << 30;
    _ = try decode(a, "", s.out.items, 8, 1024, &budget);
    // The output's 1024 bytes and pages of 8, 16 ... 1024 rows.
    try testing.expect((1 << 30) - budget <= 3 * 1024);
}

test "a region's contexts are charged, as big as its template makes; one whose data ran out stops" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { u2, usize }{ .{ 0, 1 << 16 }, .{ 1, 1 << 13 }, .{ 2, 1 << 10 }, .{ 3, 1 << 10 } }) |case| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(1, 1, 0);
        try s.region(.{ .rows = &.{"#"}, .template = case[0] });
        var budget: usize = 1 << 30;
        _ = try decode(a, "", s.out.items, 1, 1, &budget);
        // The page's byte, the region's, its contexts, the output's.
        try testing.expectEqual((1 << 30) - 3 - case[1], budget);
    }
    // A black region cut to a few bytes: rows past them aren't decoded
    // (the coder would read 0xFF forever), so stay white.
    const line: [64]u8 = @splat('#');
    const black = try a.alloc([]const u8, 64);
    @memset(black, &line);
    var full: test_jbig2.Stream = .{ .gpa = a };
    try full.page(64, 64, 0);
    try full.region(.{ .rows = black });
    var cut: test_jbig2.Stream = .{ .gpa = a };
    try cut.page(64, 64, 0);
    // The region's header and adaptive pixels (26 bytes) after the
    // page's segment and its own header, then 4 bytes of its data.
    const body = 11 + 19 + 11;
    try cut.segment(38, full.out.items[body .. body + 26 + 4], null);
    const got = try decodeTest(a, "", cut.out.items, 64, 64);
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0xff))), got[63 * 8 ..][0..8]);
}

test "every prefix and byte flips: an error or an image, never a crash; out of memory leaks nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7992);
    const r = prng.random();
    const rows = try scan(a, r, 19, 9);
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(19, 0xffffffff, 0);
    try s.region(.{ .rows = rows, .tpgdon = true });
    try s.region(.{ .rows = rows, .mmr = true, .x = 3, .y = 2, .op = 2 });
    try s.region(.{ .rows = rows[0..3], .template = 2, .unknown_length = true });
    try s.endOfStripe(12);
    try s.segment(49, "", null);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    for (0..s.out.items.len) |n| {
        _ = scratch.reset(.retain_capacity);
        _ = decodeTest(scratch.allocator(), "", s.out.items[0..n], 19, 12) catch {};
    }
    const flipped = try a.dupe(u8, s.out.items);
    for (0..flipped.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        _ = scratch.reset(.retain_capacity);
        flipped[i] ^= x;
        _ = decodeTest(scratch.allocator(), "", flipped, 19, 12) catch {};
        flipped[i] ^= x;
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, data: []const u8) !void {
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            _ = try decodeTest(ar.allocator(), "", data, 19, 12);
        }
    }.run, .{s.out.items});
}
