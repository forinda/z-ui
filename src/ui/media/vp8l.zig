// SPDX-License-Identifier: MIT

//! WebP lossless (VP8L) decoding: a 'VP8L' chunk's bitstream to ARGB
//! pixels.
//!
//! Spec: RFC 9649 §3, "Specification for WebP Lossless Bitstream".
//! https://www.rfc-editor.org/rfc/rfc9649#section-3
//!
//! A VP8L stream is a header (signature 0x2f, 14-bit width and height
//! less one, an alpha hint, version 0) and an image stream: transforms
//! the encoder applied (predictor, color, subtract green, color indexing
//! with pixel bundling), each read with its data and undone last first,
//! then the pixels: per block a group of five canonical prefix codes
//! (green or length or cache index, red, blue, alpha, distance) picked
//! by an entropy image, literals, LZ77 copies at a distance (the 120
//! nearest as a 2D neighborhood), and a color cache of recent colors.
//! Transform data and entropy images are smaller images coded the same
//! way, without transforms or entropy images of their own.
//!
//! Untrusted input: every read is checked against the data, prefix codes
//! must be complete, copies must stay in the image; a malformed stream
//! is `Malformed`, never a crash. The size is capped before pixels are
//! allocated.
// ponytail: prefix codes are read a bit at a time (no lookup tables);
// libwebp's are ~3× faster on big images.

const std = @import("std");

/// Why a VP8L stream couldn't be decoded.
pub const Error = error{
    /// Not a VP8L stream, or a broken one.
    Malformed,
    /// Bigger than the caller allows.
    TooLarge,
} || std.mem.Allocator.Error;

/// A VP8L header: the image's size and whether it says it has alpha.
pub const Header = struct { width: u32, height: u32, alpha: bool };

/// Reads the 5-byte header of a 'VP8L' chunk.
pub fn header(data: []const u8) Error!Header {
    if (data.len < 5 or data[0] != 0x2f) return error.Malformed;
    const v = std.mem.readInt(u32, data[1..5], .little);
    if (v >> 29 != 0) return error.Malformed;
    return .{ .width = (v & 0x3fff) + 1, .height = (v >> 14 & 0x3fff) + 1, .alpha = v >> 28 & 1 != 0 };
}

/// Decodes a 'VP8L' chunk into straight 0xAARRGGBB pixels, rows top
/// first; the caller frees them.
pub fn decode(gpa: std.mem.Allocator, data: []const u8, max_pixels: u64) Error!struct { Header, []u32 } {
    const h = try header(data);
    if (@as(u64, h.width) * h.height > max_pixels) return error.TooLarge;
    const pixels = try decodeStream(gpa, data[5..], h.width, h.height);
    return .{ h, pixels };
}

/// Decodes an image stream with no header (an 'ALPH' chunk's) of the
/// given size; the caller frees the pixels.
pub fn decodeStream(gpa: std.mem.Allocator, data: []const u8, width: u32, height: u32) Error![]u32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var r: Reader = .{ .data = data };
    var d: Decoder = .{ .a = arena.allocator(), .r = &r };
    return d.image(gpa, width, height);
}

/// Bits read least significant first.
const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn bits(r: *Reader, n: u6) Error!u32 {
        if (n == 0) return 0;
        if (r.pos + n > r.data.len * 8) return error.Malformed;
        var window: u64 = 0;
        const at = r.pos / 8;
        const end = @min(r.data.len, at + 8);
        for (r.data[at..end], 0..) |b, k| window |= @as(u64, b) << @intCast(8 * k);
        const v = window >> @intCast(r.pos % 8);
        r.pos += n;
        return @truncate(v & ((@as(u64, 1) << n) - 1));
    }
};

/// A canonical prefix code (RFC 9649 §3.7.2): codes of each length and
/// the symbols in code order, read a bit at a time, first bit highest.
/// A code of one symbol takes no bits.
const Code = struct {
    counts: [16]u16 = @splat(0),
    symbols: []u16,
    single: ?u16 = null,

    fn build(a: std.mem.Allocator, lengths: []const u8) Error!Code {
        var c: Code = .{ .symbols = &.{} };
        var n: usize = 0;
        var last: u16 = 0;
        for (lengths, 0..) |l, s| if (l != 0) {
            c.counts[l] += 1;
            n += 1;
            last = @intCast(s);
        };
        // None: the completeness check below refuses it.
        if (n == 1) {
            c.single = last;
            return c;
        }
        var left: i32 = 1;
        for (1..16) |len| {
            left = left * 2 - c.counts[len];
            if (left < 0) return error.Malformed;
        }
        if (left != 0) return error.Malformed;
        var offsets: [17]u16 = undefined;
        offsets[1] = 0;
        for (1..16) |len| offsets[len + 1] = offsets[len] + c.counts[len];
        c.symbols = try a.alloc(u16, n);
        for (lengths, 0..) |l, s| if (l != 0) {
            c.symbols[offsets[l]] = @intCast(s);
            offsets[l] += 1;
        };
        return c;
    }

    fn read(c: *const Code, r: *Reader) Error!u16 {
        if (c.single) |s| return s;
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        for (1..16) |len| {
            code |= @intCast(try r.bits(1));
            const count: i32 = c.counts[len];
            if (code - first < count) return c.symbols[@intCast(index + code - first)];
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        return error.Malformed;
    }
};

/// The five codes a block's pixels are read with.
const Group = [5]Code;

const code_length_order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

/// Distance codes 1 to 120: (x, y) offsets of the nearest pixels.
const distance_map = [120][2]i8{
    .{ 0, 1 },  .{ 1, 0 },  .{ 1, 1 },  .{ -1, 1 }, .{ 0, 2 },  .{ 2, 0 },  .{ 1, 2 },
    .{ -1, 2 }, .{ 2, 1 },  .{ -2, 1 }, .{ 2, 2 },  .{ -2, 2 }, .{ 0, 3 },  .{ 3, 0 },
    .{ 1, 3 },  .{ -1, 3 }, .{ 3, 1 },  .{ -3, 1 }, .{ 2, 3 },  .{ -2, 3 }, .{ 3, 2 },
    .{ -3, 2 }, .{ 0, 4 },  .{ 4, 0 },  .{ 1, 4 },  .{ -1, 4 }, .{ 4, 1 },  .{ -4, 1 },
    .{ 3, 3 },  .{ -3, 3 }, .{ 2, 4 },  .{ -2, 4 }, .{ 4, 2 },  .{ -4, 2 }, .{ 0, 5 },
    .{ 3, 4 },  .{ -3, 4 }, .{ 4, 3 },  .{ -4, 3 }, .{ 5, 0 },  .{ 1, 5 },  .{ -1, 5 },
    .{ 5, 1 },  .{ -5, 1 }, .{ 2, 5 },  .{ -2, 5 }, .{ 5, 2 },  .{ -5, 2 }, .{ 4, 4 },
    .{ -4, 4 }, .{ 3, 5 },  .{ -3, 5 }, .{ 5, 3 },  .{ -5, 3 }, .{ 0, 6 },  .{ 6, 0 },
    .{ 1, 6 },  .{ -1, 6 }, .{ 6, 1 },  .{ -6, 1 }, .{ 2, 6 },  .{ -2, 6 }, .{ 6, 2 },
    .{ -6, 2 }, .{ 4, 5 },  .{ -4, 5 }, .{ 5, 4 },  .{ -5, 4 }, .{ 3, 6 },  .{ -3, 6 },
    .{ 6, 3 },  .{ -6, 3 }, .{ 0, 7 },  .{ 7, 0 },  .{ 1, 7 },  .{ -1, 7 }, .{ 5, 5 },
    .{ -5, 5 }, .{ 7, 1 },  .{ -7, 1 }, .{ 4, 6 },  .{ -4, 6 }, .{ 6, 4 },  .{ -6, 4 },
    .{ 2, 7 },  .{ -2, 7 }, .{ 7, 2 },  .{ -7, 2 }, .{ 3, 7 },  .{ -3, 7 }, .{ 7, 3 },
    .{ -7, 3 }, .{ 5, 6 },  .{ -5, 6 }, .{ 6, 5 },  .{ -6, 5 }, .{ 8, 0 },  .{ 4, 7 },
    .{ -4, 7 }, .{ 7, 4 },  .{ -7, 4 }, .{ 8, 1 },  .{ 8, 2 },  .{ 6, 6 },  .{ -6, 6 },
    .{ 8, 3 },  .{ 5, 7 },  .{ -5, 7 }, .{ 7, 5 },  .{ -7, 5 }, .{ 8, 4 },  .{ 6, 7 },
    .{ -6, 7 }, .{ 7, 6 },  .{ -7, 6 }, .{ 8, 5 },  .{ 7, 7 },  .{ -7, 7 }, .{ 8, 6 },
    .{ 8, 7 },
};

const Transform = union(enum) {
    /// Prediction modes per block: width the transform's, bits its block size.
    predictor: Blocks,
    color: Blocks,
    subtract_green,
    /// The table (256 entries, past its size transparent black), the
    /// full width, and how many pixels a packed one holds (as bits).
    indexing: struct { table: *[256]u32, width: u32, bits: u2 },
};

const Blocks = struct { data: []u32, bits: u5, width: u32 };

fn divUp(a: u32, bits: u5) u32 {
    return @intCast((@as(u64, a) + (@as(u64, 1) << bits) - 1) >> bits);
}

const Decoder = struct {
    a: std.mem.Allocator,
    r: *Reader,

    /// The main image: transforms, then its pixels, then the transforms
    /// undone, into memory from `gpa`.
    fn image(d: *Decoder, gpa: std.mem.Allocator, width: u32, height: u32) Error![]u32 {
        var transforms: [4]Transform = undefined;
        var n: usize = 0;
        var seen: u4 = 0;
        var w = width;
        while (try d.r.bits(1) == 1) {
            const kind: u2 = @intCast(try d.r.bits(2));
            const bit = @as(u4, 1) << kind;
            if (seen & bit != 0) return error.Malformed;
            seen |= bit;
            transforms[n] = switch (kind) {
                0, 1 => blk: {
                    const bits: u5 = @intCast(try d.r.bits(3) + 2);
                    const bw = divUp(w, bits);
                    const b: Blocks = .{ .data = try d.sub(bw, divUp(height, bits)), .bits = bits, .width = w };
                    break :blk if (kind == 0) .{ .predictor = b } else .{ .color = b };
                },
                2 => .subtract_green,
                3 => blk: {
                    const size = try d.r.bits(8) + 1;
                    const colors = try d.sub(size, 1);
                    const table = try d.a.create([256]u32);
                    @memset(table, 0);
                    for (colors, 0..) |c, i| table[i] = if (i == 0) c else addPixels(c, table[i - 1]);
                    const bits: u2 = if (size <= 2) 3 else if (size <= 4) 2 else if (size <= 16) 1 else 0;
                    const t: Transform = .{ .indexing = .{ .table = table, .width = w, .bits = bits } };
                    w = divUp(w, bits);
                    break :blk t;
                },
            };
            n += 1;
        }
        const coded = try d.pixels(w, height, true);
        // Undone last first; color indexing widens the image back.
        var cur = coded;
        var i = n;
        while (i > 0) {
            i -= 1;
            switch (transforms[i]) {
                .predictor => |b| predict(cur, b),
                .color => |b| uncolor(cur, b),
                .subtract_green => for (cur) |*p| {
                    const g = p.* >> 8 & 0xff;
                    p.* = (p.* & 0xff00ff00) | ((p.* >> 16 & 0xff) + g & 0xff) << 16 | ((p.* & 0xff) + g & 0xff);
                },
                .indexing => |t| cur = try unindex(d.a, cur, t, height),
            }
        }
        const out = try gpa.alloc(u32, cur.len);
        @memcpy(out, cur);
        return out;
    }

    /// A subimage: transform data, an entropy image or a color table.
    fn sub(d: *Decoder, w: u32, h: u32) Error![]u32 {
        return d.pixels(w, h, false);
    }

    /// Color cache, prefix codes (an entropy image's groups for the main
    /// image), then the pixels.
    fn pixels(d: *Decoder, w: u32, h: u32, main: bool) Error![]u32 {
        var cache_bits: u5 = 0;
        if (try d.r.bits(1) == 1) {
            cache_bits = @intCast(try d.r.bits(4));
            if (cache_bits < 1 or cache_bits > 11) return error.Malformed;
        }
        var entropy: ?Blocks = null;
        var groups_n: usize = 1;
        if (main and try d.r.bits(1) == 1) {
            const bits: u5 = @intCast(try d.r.bits(3) + 2);
            const ew = divUp(w, bits);
            const data = try d.sub(ew, divUp(h, bits));
            for (data) |p| groups_n = @max(groups_n, (p >> 8 & 0xffff) + 1);
            entropy = .{ .data = data, .bits = bits, .width = ew };
        }
        const cache_size: u32 = if (cache_bits == 0) 0 else @as(u32, 1) << cache_bits;
        const alphabets = [5]u32{ 256 + 24 + cache_size, 256, 256, 256, 40 };
        const groups = try d.a.alloc(Group, groups_n);
        for (groups) |*g| for (g, alphabets) |*c, size| {
            c.* = try d.code(size);
        };

        const out = try d.a.alloc(u32, @as(usize, w) * h);
        const cache = try d.a.alloc(u32, cache_size);
        @memset(cache, 0);
        var i: usize = 0;
        var cached: usize = 0;
        while (i < out.len) {
            const x = i % w;
            const y = i / w;
            const g = if (entropy) |e|
                &groups[e.data[(y >> e.bits) * e.width + (x >> e.bits)] >> 8 & 0xffff]
            else
                &groups[0];
            const s = try g[0].read(d.r);
            if (s < 256) {
                const red = try g[1].read(d.r);
                const blue = try g[2].read(d.r);
                const alpha = try g[3].read(d.r);
                out[i] = @as(u32, alpha) << 24 | @as(u32, red) << 16 | @as(u32, s) << 8 | blue;
                i += 1;
            } else if (s < 256 + 24) {
                const len = try d.prefixed(s - 256);
                const dc = try d.prefixed(try g[4].read(d.r));
                const dist: usize = if (dc > 120) dc - 120 else blk: {
                    const m = distance_map[dc - 1];
                    const v = @as(i64, m[0]) + @as(i64, m[1]) * w;
                    break :blk @intCast(@max(1, v));
                };
                if (dist > i or len > out.len - i) return error.Malformed;
                for (0..len) |k| out[i + k] = out[i + k - dist];
                i += len;
            } else {
                out[i] = cache[s - 280];
                i += 1;
            }
            if (cache_bits != 0) {
                while (cached < i) : (cached += 1) {
                    cache[(0x1e35a7bd *% out[cached]) >> @intCast(32 - @as(u6, cache_bits))] = out[cached];
                }
            }
        }
        return out;
    }

    /// A length or distance from its prefix code and extra bits.
    fn prefixed(d: *Decoder, p: u32) Error!u32 {
        // Symbols are below 24 (lengths) and 40 (distances).
        if (p < 4) return p + 1;
        const extra: u5 = @intCast((p - 2) >> 1);
        const offset = (2 + (p & 1)) << extra;
        return offset + try d.r.bits(extra) + 1;
    }

    /// One prefix code over `alphabet` symbols (RFC 9649 §3.7.2.1).
    fn code(d: *Decoder, alphabet: u32) Error!Code {
        var lengths: [256 + 24 + 2048]u8 = undefined;
        const ls = lengths[0..alphabet];
        @memset(ls, 0);
        if (try d.r.bits(1) == 1) {
            const two = try d.r.bits(1) == 1;
            const first = try d.r.bits(if (try d.r.bits(1) == 1) 8 else 1);
            if (first >= alphabet) return error.Malformed;
            ls[first] = 1;
            if (two) {
                const second = try d.r.bits(8);
                if (second >= alphabet) return error.Malformed;
                ls[second] = 1;
            }
            return Code.build(d.a, ls);
        }
        var cl: [19]u8 = @splat(0);
        const count = try d.r.bits(4) + 4;
        for (code_length_order[0..count]) |k| cl[k] = @intCast(try d.r.bits(3));
        const clc = try Code.build(d.a, &cl);
        var max = alphabet;
        if (try d.r.bits(1) == 1) {
            const nbits: u6 = @intCast(2 + 2 * try d.r.bits(3));
            max = 2 + try d.r.bits(nbits);
            if (max > alphabet) return error.Malformed;
        }
        var prev: u8 = 8;
        var s: usize = 0;
        while (s < alphabet) {
            if (max == 0) break;
            max -= 1;
            const c = try clc.read(d.r);
            if (c < 16) {
                ls[s] = @intCast(c);
                s += 1;
                if (c != 0) prev = @intCast(c);
                continue;
            }
            const value: u8 = if (c == 16) prev else 0;
            const reps: usize = switch (c) {
                16 => 3 + try d.r.bits(2),
                17 => 3 + try d.r.bits(3),
                else => 11 + try d.r.bits(7),
            };
            if (reps > alphabet - s) return error.Malformed;
            @memset(ls[s..][0..reps], value);
            s += reps;
        }
        return Code.build(d.a, ls);
    }
};

/// Each channel added, modulo 256.
fn addPixels(a: u32, b: u32) u32 {
    const ag = (a & 0xff00ff00) +% (b & 0xff00ff00);
    const rb = (a & 0x00ff00ff) +% (b & 0x00ff00ff);
    return (ag & 0xff00ff00) | (rb & 0x00ff00ff);
}

fn average2(a: u32, b: u32) u32 {
    return (((a ^ b) & 0xfefefefe) >> 1) + (a & b);
}

fn channel(p: u32, k: u5) i32 {
    return @intCast(p >> k & 0xff);
}

fn select(l: u32, t: u32, tl: u32) u32 {
    var pl: i32 = 0;
    var pt: i32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |k| {
        const p = channel(l, k) + channel(t, k) - channel(tl, k);
        pl += @intCast(@abs(p - channel(l, k)));
        pt += @intCast(@abs(p - channel(t, k)));
    }
    return if (pl < pt) l else t;
}

fn clamped(v: i32) u32 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn addSubtractFull(a: u32, b: u32, c: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |k| out |= clamped(channel(a, k) + channel(b, k) - channel(c, k)) << k;
    return out;
}

fn addSubtractHalf(a: u32, b: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |k| {
        const x = channel(a, k);
        out |= clamped(x + @divTrunc(x - channel(b, k), 2)) << k;
    }
    return out;
}

/// The predictor transform undone in place (RFC 9649 §3.5.1).
fn predict(px: []u32, b: Blocks) void {
    const w = b.width;
    for (0..px.len / w) |y| for (0..w) |x| {
        const i = y * w + x;
        const pred: u32 = if (y == 0)
            (if (x == 0) 0xff000000 else px[i - 1])
        else if (x == 0)
            px[i - w]
        else blk: {
            const l = px[i - 1];
            const t = px[i - w];
            const tl = px[i - w - 1];
            // The rightmost pixel's top right is this row's first.
            const tr = px[i - w + 1];
            const mode = b.data[(y >> b.bits) * divUp(w, b.bits) + (x >> b.bits)] >> 8 & 0xf;
            break :blk switch (mode) {
                1 => l,
                2 => t,
                3 => tr,
                4 => tl,
                5 => average2(average2(l, tr), t),
                6 => average2(l, tl),
                7 => average2(l, t),
                8 => average2(tl, t),
                9 => average2(t, tr),
                10 => average2(average2(l, tl), average2(t, tr)),
                11 => select(l, t, tl),
                12 => addSubtractFull(l, t, tl),
                13 => addSubtractHalf(average2(l, t), tl),
                // 0, and 14 and 15 as libwebp reads them.
                else => 0xff000000,
            };
        };
        px[i] = addPixels(px[i], pred);
    };
}

fn delta(t: u32, c: u32) i32 {
    const ts: i8 = @bitCast(@as(u8, @truncate(t)));
    const cs: i8 = @bitCast(@as(u8, @truncate(c)));
    return (@as(i32, ts) * cs) >> 5;
}

/// The color transform undone in place (RFC 9649 §3.5.2).
fn uncolor(px: []u32, b: Blocks) void {
    const w = b.width;
    for (px, 0..) |*p, i| {
        const x = i % w;
        const y = i / w;
        const e = b.data[(y >> b.bits) * divUp(w, b.bits) + (x >> b.bits)];
        const g = p.* >> 8 & 0xff;
        const red: u32 = @as(u32, @bitCast(@as(i32, @intCast(p.* >> 16 & 0xff)) + delta(e, g))) & 0xff;
        const blue = @as(u32, @bitCast(@as(i32, @intCast(p.* & 0xff)) + delta(e >> 8, g) + delta(e >> 16, red))) & 0xff;
        p.* = (p.* & 0xff00ff00) | red << 16 | blue;
    }
}

/// Indices through the color table, unbundled to the full width.
fn unindex(a: std.mem.Allocator, px: []const u32, t: anytype, height: u32) Error![]u32 {
    const pw = divUp(t.width, t.bits);
    const out = try a.alloc(u32, @as(usize, t.width) * height);
    const per: u5 = @as(u5, 1) << t.bits;
    const bpp: u5 = @intCast(8 / @as(u32, per));
    const mask: u32 = (@as(u32, 1) << bpp) - 1;
    for (0..height) |y| for (0..t.width) |x| {
        const g = px[y * pw + (x >> t.bits)] >> 8 & 0xff;
        const idx = g >> @intCast(bpp * (x & (per - 1))) & mask;
        out[y * t.width + x] = t.table[idx];
    };
    return out;
}

const testing = std.testing;

test "the header: size, alpha hint, signature and version" {
    // 3 × 2, alpha: (2) | (1 << 14) | (1 << 28).
    const h = try header("\x2f\x02\x40\x00\x10");
    try testing.expectEqual(Header{ .width = 3, .height = 2, .alpha = true }, h);
    try testing.expectError(error.Malformed, header("\x2e\x02\x40\x00\x10"));
    try testing.expectError(error.Malformed, header("\x2f\x02\x40\x00\x30"));
    try testing.expectError(error.Malformed, header("\x2f\x02"));
}

test "prefix codes: complete only, one symbol takes no bits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, Code.build(a, &.{ 1, 2, 0 }));
    try testing.expectError(error.Malformed, Code.build(a, &.{ 1, 1, 1 }));
    try testing.expectError(error.Malformed, Code.build(a, &.{ 0, 0 }));
    const one = try Code.build(a, &.{ 0, 0, 3 });
    var r: Reader = .{ .data = "" };
    try testing.expectEqual(2, try one.read(&r));
    // 0: "0", 1: "10", 2: "11"; bits come lowest first: 1, 1, then 0.
    const three = try Code.build(a, &.{ 1, 2, 2 });
    var r2: Reader = .{ .data = "\x03" };
    try testing.expectEqual(2, try three.read(&r2));
    try testing.expectEqual(0, try three.read(&r2));
}

/// Bits written lowest first, as `Reader` reads them.
const BitWriter = struct {
    out: std.ArrayList(u8) = .empty,
    n: usize = 0,

    fn put(w: *BitWriter, gpa: std.mem.Allocator, v: u32, bits: u6) !void {
        for (0..bits) |i| {
            if (w.n % 8 == 0) try w.out.append(gpa, 0);
            if (v >> @intCast(i) & 1 != 0) w.out.items[w.n / 8] |= @as(u8, 1) << @intCast(w.n % 8);
            w.n += 1;
        }
    }

    /// A simple prefix code of one 8-bit symbol: it takes no bits.
    fn simple(w: *BitWriter, gpa: std.mem.Allocator, symbol: u32) !void {
        try w.put(gpa, 1, 1);
        try w.put(gpa, 0, 1);
        try w.put(gpa, 1, 1);
        try w.put(gpa, symbol, 8);
    }

    /// The five codes of one group, each a single symbol: every pixel
    /// that color.
    fn color(w: *BitWriter, gpa: std.mem.Allocator, a: u8, r: u8, g: u8, b: u8) !void {
        for ([_]u8{ g, r, b, a, 0 }) |s| try w.simple(gpa, s);
    }
};

test "reading past the end is malformed" {
    var r: Reader = .{ .data = "\x01" };
    try testing.expectEqual(1, try r.bits(8));
    try testing.expectError(error.Malformed, r.bits(1));
}

test "built streams: subtract green, a transform twice, color cache sizes, symbols past the alphabet" {
    const gpa = testing.allocator;
    {
        var w: BitWriter = .{};
        defer w.out.deinit(gpa);
        try w.put(gpa, 1, 1);
        try w.put(gpa, 2, 2); // subtract green
        try w.put(gpa, 0, 1);
        try w.put(gpa, 0, 2); // no cache, no meta codes
        try w.color(gpa, 255, 5, 10, 7);
        const px = try decodeStream(gpa, w.out.items, 1, 1);
        defer gpa.free(px);
        try testing.expectEqual(0xff0f0a11, px[0]);
    }
    {
        var w: BitWriter = .{};
        defer w.out.deinit(gpa);
        for (0..2) |_| {
            try w.put(gpa, 1, 1);
            try w.put(gpa, 2, 2);
        }
        try w.put(gpa, 0, 1);
        try w.put(gpa, 0, 2);
        try w.color(gpa, 255, 5, 10, 7);
        try testing.expectError(error.Malformed, decodeStream(gpa, w.out.items, 1, 1));
    }
    for ([_]u32{ 0, 12 }) |bits| {
        var w: BitWriter = .{};
        defer w.out.deinit(gpa);
        try w.put(gpa, 0, 1);
        try w.put(gpa, 1, 1);
        try w.put(gpa, bits, 4);
        try w.put(gpa, 0, 1);
        try w.color(gpa, 255, 5, 10, 7);
        try testing.expectError(error.Malformed, decodeStream(gpa, w.out.items, 1, 1));
    }
    {
        // A distance code's one symbol, 40, past its 40-symbol alphabet.
        var w: BitWriter = .{};
        defer w.out.deinit(gpa);
        try w.put(gpa, 0, 3); // no transform, cache or meta codes
        for ([_]u8{ 1, 2, 3, 4 }) |s| try w.simple(gpa, s);
        try w.simple(gpa, 40);
        try testing.expectError(error.Malformed, decodeStream(gpa, w.out.items, 1, 1));
    }
}

/// A normal code making every one of 256 symbols 8 bits long through
/// code-length code 16 alone, which repeats the length before it: 8
/// before any.
fn eightBits(w: *BitWriter, gpa: std.mem.Allocator, max: ?u32) !void {
    try w.put(gpa, 0, 1); // normal
    try w.put(gpa, 9 - 4, 4); // code lengths for 17, 18, 0, 1, 2, 3, 4, 5, 16
    for ([_]u32{ 0, 0, 0, 1, 0, 0, 0, 0, 1 }) |l| try w.put(gpa, l, 3);
    if (max) |m| {
        try w.put(gpa, 1, 1);
        try w.put(gpa, 3, 3); // 8 bits
        try w.put(gpa, m - 2, 8);
    } else try w.put(gpa, 0, 1);
    // Symbol 1 is "0", 16 is "1": 42 runs of 6, one of 4.
    for (0..43) |i| {
        try w.put(gpa, 1, 1);
        try w.put(gpa, if (i < 42) 3 else 1, 2);
    }
}

test "a normal code: lengths repeated from the initial 8, and a max symbol past the alphabet" {
    const gpa = testing.allocator;
    var w: BitWriter = .{};
    defer w.out.deinit(gpa);
    try w.put(gpa, 0, 3); // no transform, cache or meta codes
    try w.simple(gpa, 10); // green
    try eightBits(&w, gpa, null); // red
    for ([_]u8{ 7, 255, 0 }) |s| try w.simple(gpa, s);
    // Red 0xa5 in 8 bits, read code bit by code bit: highest first.
    for (0..8) |i| try w.put(gpa, @as(u32, 0xa5) >> @intCast(7 - i) & 1, 1);
    const px = try decodeStream(gpa, w.out.items, 1, 1);
    defer gpa.free(px);
    try testing.expectEqual(0xffa50a07, px[0]);

    var bad: BitWriter = .{};
    defer bad.out.deinit(gpa);
    try bad.put(gpa, 0, 3);
    try bad.simple(gpa, 10);
    try eightBits(&bad, gpa, 257);
    for ([_]u8{ 7, 255, 0 }) |sym| try bad.simple(gpa, sym);
    for (0..8) |i| try bad.put(gpa, @as(u32, 0xa5) >> @intCast(7 - i) & 1, 1);
    try testing.expectError(error.Malformed, decodeStream(gpa, bad.out.items, 1, 1));
}

test "meta prefix codes: a group index past 255" {
    const gpa = testing.allocator;
    var w: BitWriter = .{};
    defer w.out.deinit(gpa);
    try w.put(gpa, 0, 1); // no transforms
    try w.put(gpa, 0, 1); // no cache
    try w.put(gpa, 1, 1); // meta codes
    try w.put(gpa, 0, 3); // in 4 × 4 blocks: one
    // The entropy image: one pixel naming group 256 (red 1, green 0).
    try w.put(gpa, 0, 1);
    try w.color(gpa, 0, 1, 0, 0);
    for (0..257) |g| try w.color(gpa, 255, 0, if (g == 256) 99 else 0, 0);
    const px = try decodeStream(gpa, w.out.items, 1, 1);
    defer gpa.free(px);
    try testing.expectEqual(0xff006300, px[0]);
}

test "color indexing with 16 colors: two pixels bundled in each" {
    const gpa = testing.allocator;
    var w: BitWriter = .{};
    defer w.out.deinit(gpa);
    try w.put(gpa, 1, 1);
    try w.put(gpa, 3, 2);
    try w.put(gpa, 15, 8); // 16 colors
    // The table, delta coded: each one more alpha and green than the last.
    try w.put(gpa, 0, 1);
    try w.color(gpa, 1, 0, 1, 0);
    try w.put(gpa, 0, 1); // no more transforms
    try w.put(gpa, 0, 2);
    // Indexes 2 then 5 in one green byte, the first in its low bits.
    try w.color(gpa, 255, 0, 0x52, 0);
    const px = try decodeStream(gpa, w.out.items, 2, 1);
    defer gpa.free(px);
    try testing.expectEqualSlices(u32, &.{ 0x03000300, 0x06000600 }, px);
}
