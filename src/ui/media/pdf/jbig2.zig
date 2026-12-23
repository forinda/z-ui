// SPDX-License-Identifier: MIT

//! JBIG2 images (PDF's JBIG2Decode): bilevel scans as ITU-T T.88
//! segments, the embedded stream organisation PDF uses (no file header;
//! a segment's header, then its data), with the `JBIG2Globals` stream's
//! segments read first.
//!
//! A page is drawn from regions combined into it (OR, AND, XOR, XNOR or
//! REPLACE). This file decodes generic regions, the region a scanner's
//! encoder writes for a whole page or a stripe: either arithmetic coded
//! (the MQ coder, Annex E, each pixel in a context of the pixels above
//! and to its left, templates 0 to 3 with their adaptive pixels, and
//! typical prediction copying a row like the one above) or MMR coded
//! (T.6, `ccitt.zig`).
//!
//! Spec: ITU-T T.88 (06/2015) 6.2 (generic region decoding), 7
//! (segments), Annex E (the arithmetic decoder); ISO 32000-1 (PDF 1.7)
//! 7.4.7.
//!
//! Untrusted input: the page and every region are charged to the
//! caller's budget before they're allocated, and all regions' pixels
//! together are held to a few pages' worth; every length and offset is
//! checked, and malformed segments are `Malformed`.
//! ponytail: symbol dictionaries, text regions, halftone and pattern
//! regions, refinement and the extended templates are `Unsupported`
//! (the image isn't drawn); encoders that use them are symbol-coding
//! ones (jbig2enc's `-s`). Each pixel's context is read pixel by pixel;
//! a rolling context per row (pdf.js's, jbig2dec's) is the upgrade if
//! big scans show in profiles.

const std = @import("std");
const ccitt = @import("ccitt.zig");

/// Why an image couldn't be decoded.
pub const Error = error{
    /// Segments that make no sense.
    Malformed,
    /// Segments of a kind not decoded here.
    Unsupported,
    /// More memory or work than the budget.
    TooLarge,
} || std.mem.Allocator.Error;

/// The most pixels a page or region side may have.
pub const max_side = 1 << 20;

/// The most generic regions an image may have.
pub const max_regions = 1024;

/// The most bytes an image's `JBIG2Globals` stream may decode to: only
/// its page information is drawn from (dictionaries are skipped).
pub const max_globals = 1 << 16;

/// Decodes the segments of `globals` then `data` into `height` rows of
/// `width` pixels, each row `(width + 7) / 8` bytes, most significant
/// bit first, 0 black (PDF's sense; JBIG2's 1 is black). Pixels outside
/// the page are white. Allocates with `a` (an arena: what it leaves
/// besides the result is the arena's) and charges what it allocates to
/// `budget` (bytes).
pub fn decode(a: std.mem.Allocator, globals: []const u8, data: []const u8, width: u32, height: u32, budget: *usize) Error![]u8 {
    if (width > max_side or height > max_side) return error.TooLarge;
    var d: Decoder = .{ .a = a, .budget = budget, .width = width, .height = height };
    try d.segments(globals);
    if (!d.ended) try d.segments(data);
    const stride = (@as(usize, width) + 7) / 8;
    const bytes = std.math.mul(usize, stride, height) catch return error.TooLarge;
    try d.charge(bytes);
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

const Decoder = struct {
    a: std.mem.Allocator,
    budget: *usize,
    /// The image's own size (its dictionary's, not the stream's): no
    /// page is larger.
    width: u32,
    height: u32,
    /// Region pixels decoded and contexts cleared, all regions
    /// together: past a few images' worth, `TooLarge` (a stream of
    /// many small or huge regions).
    work: u64 = 0,
    regions: u32 = 0,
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

    fn charge(d: *Decoder, bytes: usize) Error!void {
        if (bytes > d.budget.*) return error.TooLarge;
        d.budget.* -= bytes;
    }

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
            try d.segment(h.kind, body, h.length == 0xffffffff);
        }
    }

    fn segment(d: *Decoder, kind: u8, body: []const u8, unknown: bool) Error!void {
        switch (kind) {
            48 => try d.pageInfo(body),
            38, 39 => try d.genericRegion(body, unknown),
            50 => if (d.striped) {
                // End of stripe: the page is at least that tall.
                var r: Reader = .{ .bytes = body };
                try d.grow(try r.int(u32) +| 1);
            },
            49, 51 => d.ended = true,
            // Dictionaries and tables (only text, halftone and coded
            // regions use them), profiles, extensions and intermediate
            // regions (only refinement uses them): nothing to draw.
            0, 16, 36, 52, 53, 62 => {},
            4, 6, 7, 20, 22, 23, 40, 42, 43 => return error.Unsupported,
            else => return error.Malformed,
        }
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
            try d.charge(bytes);
            const data = try d.a.alloc(u8, bytes);
            @memcpy(data[0..page.data.len], page.data);
            @memset(data[page.data.len..], if (d.default_pixel == 1) 0xff else 0);
            page.data = data;
        }
        page.h = rows;
    }

    /// `unknown`: the segment's length wasn't given, so its data ends
    /// with a marker and the rows it has.
    fn genericRegion(d: *Decoder, body: []const u8, unknown: bool) Error!void {
        if (d.page == null) return error.Malformed;
        var r: Reader = .{ .bytes = body };
        const w = try r.int(u32);
        var h = try r.int(u32);
        const x = try r.int(u32);
        const y = try r.int(u32);
        const op = try r.int(u8) & 7;
        const flags = try r.int(u8);
        const mmr = flags & 1 != 0;
        const template: u2 = @intCast(flags >> 1 & 3);
        const tpgdon = flags & 8 != 0;
        if (flags & 16 != 0) return error.Unsupported; // extended template
        var at: [4][2]i8 = undefined;
        if (!mmr) for (0..if (template == 0) 4 else 1) |i| {
            at[i] = .{ @bitCast(try r.int(u8)), @bitCast(try r.int(u8)) };
        };
        var coded = body[r.at..];
        if (unknown) {
            if (coded.len < 6) return error.Malformed;
            h = std.mem.readInt(u32, coded[coded.len - 4 ..][0..4], .big);
            coded = coded[0 .. coded.len - 6];
        }
        if (w == 0 or h == 0) return;
        if (w > max_side or h > max_side) return error.TooLarge;
        d.regions += 1;
        if (d.regions > max_regions) return error.TooLarge;
        d.work += @as(u64, w) * h + if (mmr) 0 else contexts[template];
        if (d.work > @max(@as(u64, d.width) * d.height, 1 << 20) * 4) return error.TooLarge;
        const stride = (@as(usize, w) + 7) / 8;
        const bytes = std.math.mul(usize, stride, h) catch return error.TooLarge;
        var region: Bitmap = .{ .w = w, .h = h, .stride = stride, .data = &.{} };
        if (mmr) {
            region.data = try ccitt.decode(d.a, coded, .{ .k = -1, .columns = w, .black_is_1 = true }, w, h, d.budget);
        } else {
            try d.charge(bytes);
            region.data = try d.a.alloc(u8, bytes);
            @memset(region.data, 0);
            try d.charge(contexts[template]);
            const cx = try d.a.alloc(u8, contexts[template]);
            @memset(cx, 0);
            decodeGeneric(&region, coded, cx, template, tpgdon, at);
        }
        if (d.striped) try d.grow(@intCast(@min(@as(u64, y) + h, max_side + 1)));
        combine(d.page.?, region, x, y, if (d.op_overridden) op else d.page_op);
    }
};

const Header = struct { kind: u8, length: u32 };

/// A segment header (7.2): its number, flags, the segments it refers
/// to (skipped), its page and its data's length.
fn header(r: *Reader) Error!Header {
    const number = try r.int(u32);
    const flags = try r.int(u8);
    const refs = try r.int(u8);
    var count: u64 = refs >> 5;
    if (count == 7) {
        r.at -= 1;
        count = try r.int(u32) & 0x1fffffff;
        _ = try r.take(std.math.cast(usize, (count + 8) / 8) orelse return error.Malformed);
    } else if (count > 4) return error.Malformed;
    const size: u64 = if (number <= 256) 1 else if (number <= 65536) 2 else 4;
    _ = try r.take(std.math.cast(usize, count * size) orelse return error.Malformed);
    _ = try r.take(if (flags & 64 != 0) 4 else 1); // page association
    return .{ .kind = flags & 63, .length = try r.int(u32) };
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

/// Puts `region` on `page` at (x, y) with operator `op` (0 OR, 1 AND,
/// 2 XOR, 3 XNOR, 4 REPLACE), clipped to the page.
fn combine(page: Bitmap, region: Bitmap, x: u32, y: u32, op: u8) void {
    var p = page;
    if (x >= page.w or y >= page.h) return;
    const w = @min(region.w, page.w - x);
    const h = @min(region.h, page.h - y);
    for (0..h) |ry| for (0..w) |rx| {
        const s = region.get(@intCast(rx), @intCast(ry));
        const px = x + rx;
        const py = y + ry;
        const t = page.get(@intCast(px), @intCast(py));
        p.set(px, py, switch (op) {
            0 => s | t,
            1 => s & t,
            2 => s ^ t,
            3 => ~(s ^ t),
            else => s,
        });
    };
}

/// Each template's typical prediction context (6.2.5.7, "SLTP").
const sltp_context = [4]u16{ 0x9b25, 0x0795, 0x00e5, 0x0195 };

/// The context of pixel (x, y) of `b` in `template` (6.2.5.3): its
/// neighbours above and to its left, the adaptive pixels `at` at their
/// fixed bits (as T.88's figures number them).
fn context(b: *const Bitmap, x: i64, y: i64, template: u2, at: [4][2]i8) u16 {
    const N = struct { i8, i8 };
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
const contexts = [4]u32{ 1 << 16, 1 << 13, 1 << 10, 1 << 10 };

/// Generic region decoding with the arithmetic coder (6.2.5.7).
/// `cx`: the template's contexts, zeroed. Rows after the data ran out
/// (the coder would read 0xFF forever) aren't decoded.
fn decodeGeneric(b: *Bitmap, data: []const u8, cx: []u8, template: u2, tpgdon: bool, at: [4][2]i8) void {
    var mq: Mq = .init(data);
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
            const c = context(b, @intCast(x), @intCast(y), template, at);
            if (mq.bit(&cx[c]) == 1) b.set(x, y, 1);
        }
    }
}

/// The MQ coder's probability states (T.88 Table E.1): Qe, the next
/// state after an MPS and an LPS, and whether an LPS swaps the MPS.
pub const states = [47]struct { u16, u8, u8, u1 }{
    .{ 0x5601, 1, 1, 1 },   .{ 0x3401, 2, 6, 0 },   .{ 0x1801, 3, 9, 0 },   .{ 0x0ac1, 4, 12, 0 },
    .{ 0x0521, 5, 29, 0 },  .{ 0x0221, 38, 33, 0 }, .{ 0x5601, 7, 6, 1 },   .{ 0x5401, 8, 14, 0 },
    .{ 0x4801, 9, 14, 0 },  .{ 0x3801, 10, 14, 0 }, .{ 0x3001, 11, 17, 0 }, .{ 0x2401, 12, 18, 0 },
    .{ 0x1c01, 13, 20, 0 }, .{ 0x1601, 29, 21, 0 }, .{ 0x5601, 15, 14, 1 }, .{ 0x5401, 16, 14, 0 },
    .{ 0x5101, 17, 15, 0 }, .{ 0x4801, 18, 16, 0 }, .{ 0x3801, 19, 17, 0 }, .{ 0x3401, 20, 18, 0 },
    .{ 0x3001, 21, 19, 0 }, .{ 0x2801, 22, 19, 0 }, .{ 0x2401, 23, 20, 0 }, .{ 0x2201, 24, 21, 0 },
    .{ 0x1c01, 25, 22, 0 }, .{ 0x1801, 26, 23, 0 }, .{ 0x1601, 27, 24, 0 }, .{ 0x1401, 28, 25, 0 },
    .{ 0x1201, 29, 26, 0 }, .{ 0x1101, 30, 27, 0 }, .{ 0x0ac1, 31, 28, 0 }, .{ 0x09c1, 32, 29, 0 },
    .{ 0x08a1, 33, 30, 0 }, .{ 0x0521, 34, 31, 0 }, .{ 0x0441, 35, 32, 0 }, .{ 0x02a1, 36, 33, 0 },
    .{ 0x0221, 37, 34, 0 }, .{ 0x0141, 38, 35, 0 }, .{ 0x0111, 39, 36, 0 }, .{ 0x0085, 40, 37, 0 },
    .{ 0x0049, 41, 38, 0 }, .{ 0x0025, 42, 39, 0 }, .{ 0x0015, 43, 40, 0 }, .{ 0x0009, 44, 41, 0 },
    .{ 0x0005, 45, 42, 0 }, .{ 0x0001, 45, 43, 0 }, .{ 0x5601, 46, 46, 0 },
};

/// The MQ arithmetic decoder (Annex E.3), with C split into its high
/// and low halves. Past the data it reads 0xFF, as at a marker.
pub const Mq = struct {
    data: []const u8,
    bp: usize = 0,
    chigh: u32,
    clow: u32 = 0,
    a: u32 = 0x8000,
    ct: u32 = 0,
    /// Bytes fed from past the data's end (or its end marker).
    past: u32 = 0,

    /// How many bytes past the end a stream's last decisions may need:
    /// past them, the data has run out.
    const max_past = 8;

    /// INITDEC.
    pub fn init(data: []const u8) Mq {
        var m: Mq = .{ .data = data, .chigh = byteAt(data, 0) };
        m.byteIn();
        m.chigh = (m.chigh << 7 & 0xffff) | (m.clow >> 9 & 0x7f);
        m.clow = m.clow << 7 & 0xffff;
        m.ct -= 7;
        return m;
    }

    /// Whether more bytes were fed from past the data's end than its
    /// last decisions need.
    pub fn ranOut(m: *const Mq) bool {
        return m.past > max_past;
    }

    fn byteAt(data: []const u8, i: usize) u32 {
        return if (i < data.len) data[i] else 0xff;
    }

    fn byteIn(m: *Mq) void {
        if (byteAt(m.data, m.bp) == 0xff) {
            if (byteAt(m.data, m.bp + 1) > 0x8f) {
                m.past +|= 1;
                m.clow += 0xff00;
                m.ct = 8;
            } else {
                m.bp += 1;
                m.clow += byteAt(m.data, m.bp) << 9;
                m.ct = 7;
            }
        } else {
            m.bp += 1;
            m.clow += byteAt(m.data, m.bp) << 8;
            m.ct = 8;
        }
        if (m.clow > 0xffff) {
            m.chigh += m.clow >> 16;
            m.clow &= 0xffff;
        }
    }

    /// DECODE: a bit in context `cx` (its state index times 2, plus its
    /// MPS), which it updates.
    pub fn bit(m: *Mq, cx: *u8) u1 {
        var index = cx.* >> 1;
        var mps: u1 = @intCast(cx.* & 1);
        const s = states[@min(index, states.len - 1)];
        const qe: u32 = s[0];
        var d: u1 = undefined;
        var a = m.a - qe;
        if (m.chigh < qe) {
            // The LPS interval, exchanged when it's the larger.
            if (a < qe) {
                d = mps;
                index = s[1];
            } else {
                d = mps ^ 1;
                if (s[3] == 1) mps = d;
                index = s[2];
            }
            a = qe;
        } else {
            m.chigh -= qe;
            if (a & 0x8000 != 0) {
                m.a = a;
                return mps;
            }
            if (a < qe) {
                d = mps ^ 1;
                if (s[3] == 1) mps = d;
                index = s[2];
            } else {
                d = mps;
                index = s[1];
            }
        }
        // RENORMD.
        while (true) {
            if (m.ct == 0) m.byteIn();
            a <<= 1;
            m.chigh = (m.chigh << 1 & 0xffff) | (m.clow >> 15 & 1);
            m.clow = m.clow << 1 & 0xffff;
            m.ct -= 1;
            if (a & 0x8000 != 0) break;
        }
        m.a = a;
        cx.* = index << 1 | @as(u8, mps);
        return d;
    }
};

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Malformed;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
};

const testing = std.testing;
const test_jbig2 = @import("test_jbig2.zig");

test "the MQ coder's test sequence (T.88 H.2) encodes and decodes as the spec lists it" {
    const input = [_]u8{ 0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xc0, 0x03, 0x52, 0x87, 0x2a, 0xaa, 0xaa, 0xaa, 0xaa, 0x82, 0xc0, 0x20, 0x00, 0xfc, 0xd7, 0x9e, 0xf6, 0xbf, 0x7f, 0xed, 0x90, 0x4f, 0x46, 0xa3, 0xbf };
    const coded = [_]u8{ 0x84, 0xc7, 0x3b, 0xfc, 0xe1, 0xa1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0d, 0xbb, 0x86, 0xf4, 0x31, 0x7f, 0xff, 0x88, 0xff, 0x37, 0x47, 0x1a, 0xdb, 0x6a, 0xdf, 0xff, 0xac };
    var e: test_jbig2.MqEncoder = try .init(testing.allocator);
    var cx: u8 = 0;
    for (0..input.len * 8) |i| try e.bit(&cx, @intCast(input[i / 8] >> @intCast(7 - i % 8) & 1));
    const got = try e.finish();
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, &coded, got);
    var m: Mq = .init(&coded);
    var dx: u8 = 0;
    var out: [input.len]u8 = @splat(0);
    for (0..input.len * 8) |i| out[i / 8] |= @as(u8, m.bit(&dx)) << @intCast(7 - i % 8);
    try testing.expectEqualSlices(u8, &input, &out);
}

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
    const at = [4][2]i8{ .{ 5, -1 }, .{ -6, -2 }, .{ 3, -3 }, .{ -8, 0 } };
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

test "symbol coding and refinement are Unsupported; nonsense is Malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u8{ 4, 6, 7, 20, 22, 23, 40, 42, 43 }) |kind| {
        var s: test_jbig2.Stream = .{ .gpa = a };
        try s.page(8, 8, 0);
        try s.segment(kind, "whatever", null);
        try testing.expectError(error.Unsupported, decodeTest(a, "", s.out.items, 8, 8));
    }
    var s: test_jbig2.Stream = .{ .gpa = a };
    try s.page(8, 8, 0);
    // A symbol dictionary on its own draws nothing and is fine.
    try s.segment(0, "symbols", null);
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0xff))), try decodeTest(a, "", s.out.items, 8, 8));
    // A region before its page; an extended template.
    var early: test_jbig2.Stream = .{ .gpa = a };
    try early.region(.{ .rows = &.{"#"} });
    try testing.expectError(error.Malformed, decodeTest(a, "", early.out.items, 1, 1));
    var ext: test_jbig2.Stream = .{ .gpa = a };
    try ext.page(8, 8, 0);
    try ext.region(.{ .rows = &.{"#"}, .mmr = true });
    ext.out.items[11 + 19 + 11 + 17] |= 16; // the region's flags
    try testing.expectError(error.Unsupported, decodeTest(a, "", ext.out.items, 8, 8));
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
