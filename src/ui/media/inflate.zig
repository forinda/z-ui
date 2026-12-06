// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Inflate: DEFLATE and zlib streams decompressed.
//!
//! Spec: DEFLATE, RFC 1951, https://www.rfc-editor.org/rfc/rfc1951;
//! zlib, RFC 1950, https://www.rfc-editor.org/rfc/rfc1950

const std = @import("std");

/// Why a stream couldn't be inflated.
pub const Error = error{
    /// The stream ends before its last block does.
    Truncated,
    /// Not a valid stream: a bad header, code, length or distance, or a
    /// check that doesn't match.
    Malformed,
    /// A preset dictionary (zlib's FDICT): not used by PNG or PDF.
    Unsupported,
    /// More output than the caller's limit: a decompression bomb, or just
    /// too big.
    TooLarge,
} || std.mem.Allocator.Error;

/// Decompresses a raw DEFLATE stream into at most `limit` bytes; the
/// caller owns the result.
pub fn inflate(gpa: std.mem.Allocator, data: []const u8, limit: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in: Bits = .{ .data = data };
    try run(gpa, &in, &out, limit);
    return out.toOwnedSlice(gpa);
}

/// Decompresses a zlib stream (header, DEFLATE data, Adler-32 of the
/// output) into at most `limit` bytes; the caller owns the result.
pub fn zlib(gpa: std.mem.Allocator, data: []const u8, limit: usize) Error![]u8 {
    if (data.len < 2) return error.Truncated;
    const cmf = data[0];
    const flg = data[1];
    // Method 8 (deflate), a window of at most 32 KiB, the header check.
    if (cmf & 0x0f != 8 or cmf >> 4 > 7 or (@as(u16, cmf) << 8 | flg) % 31 != 0) return error.Malformed;
    if (flg & 0x20 != 0) return error.Unsupported;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in: Bits = .{ .data = data, .pos = 2 };
    try run(gpa, &in, &out, limit);
    // The check, big-endian, after the last block's byte.
    const at = in.bytePos();
    if (data.len < at + 4) return error.Truncated;
    if (std.mem.readInt(u32, data[at..][0..4], .big) != adler32(out.items)) return error.Malformed;
    return out.toOwnedSlice(gpa);
}

/// Adler-32 (RFC 1950 §9), sums kept small every 5552 bytes.
fn adler32(bytes: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, 5552);
        for (rest[0..n]) |c| {
            a += c;
            b += a;
        }
        a %= 65521;
        b %= 65521;
        rest = rest[n..];
    }
    return b << 16 | a;
}

/// Bits read least significant first, as DEFLATE packs them. Reading
/// past the end gives zeros, counted, so peeking near the end is fine
/// and consuming them is `error.Truncated`.
const Bits = struct {
    data: []const u8,
    pos: usize = 0,
    buf: u64 = 0,
    count: u6 = 0,
    /// Zero bytes put in past the end.
    padded: u32 = 0,

    /// At least `n` (≤ 32) bits in `buf`.
    fn fill(b: *Bits, n: u6) void {
        while (b.count < n) {
            const byte: u64 = if (b.pos < b.data.len) b.data[b.pos] else blk: {
                b.padded += 1;
                break :blk 0;
            };
            b.pos += 1;
            b.buf |= byte << b.count;
            b.count += 8;
        }
    }

    fn peek(b: *Bits, n: u6) u32 {
        b.fill(n);
        return @truncate(b.buf & ((@as(u64, 1) << n) - 1));
    }

    fn drop(b: *Bits, n: u6) Error!void {
        b.buf >>= n;
        b.count -= n;
        // Bits past the end were used.
        if (@as(u64, b.padded) * 8 > b.count) return error.Truncated;
    }

    fn take(b: *Bits, n: u6) Error!u32 {
        if (n == 0) return 0;
        const v = b.peek(n);
        try b.drop(n);
        return v;
    }

    /// Skips to the next byte boundary.
    fn align8(b: *Bits) void {
        const r: u6 = b.count % 8;
        b.buf >>= r;
        b.count -= r;
    }

    /// The input byte after the bits used so far.
    fn bytePos(b: *const Bits) usize {
        return b.pos - b.count / 8;
    }
};

/// The longest code, and how many bits the fast table looks up at once.
const max_bits = 15;
const fast_bits = 9;

/// A canonical Huffman code (RFC 1951 §3.2.2): how many codes of each
/// length and the symbols in code order, for codes longer than
/// `fast_bits`; shorter ones from a table indexed by the next bits.
const Huffman = struct {
    counts: [max_bits + 1]u16 = @splat(0),
    /// How many symbols have a code: none, and no symbol can be read.
    total: u16 = 0,
    symbols: [288]u16 = undefined,
    /// symbol << 4 | length, or 0: longer than `fast_bits`, or no code.
    fast: [1 << fast_bits]u16 = @splat(0),

    /// Builds the code from each symbol's length (0: unused). An
    /// incomplete code is accepted (one distance code is common); the
    /// missing codes are errors when read. Too many codes of a length
    /// is not a code at all.
    fn init(h: *Huffman, lengths: []const u8) Error!void {
        h.* = .{};
        for (lengths) |l| h.counts[l] += 1;
        h.counts[0] = 0;
        for (h.counts) |c| h.total += c;
        var left: i32 = 1;
        for (1..max_bits + 1) |len| {
            left <<= 1;
            left -= h.counts[len];
            if (left < 0) return error.Malformed;
        }
        var offsets: [max_bits + 2]u16 = undefined;
        offsets[1] = 0;
        for (1..max_bits + 1) |len| offsets[len + 1] = offsets[len] + h.counts[len];
        // Codes in order: by length, then symbol; the first code of each
        // length follows the last of the one before, doubled.
        var next_code: [max_bits + 1]u16 = @splat(0);
        var code: u16 = 0;
        for (1..max_bits + 1) |len| {
            if (len > 1) code = (code + h.counts[len - 1]) << 1;
            next_code[len] = code;
        }
        for (lengths, 0..) |l, sym| {
            if (l == 0) continue;
            h.symbols[offsets[l]] = @intCast(sym);
            offsets[l] += 1;
            const c = next_code[l];
            next_code[l] += 1;
            if (l > fast_bits) continue;
            // Stored bit-reversed: the stream gives a code's first bit
            // first, as the lowest of the bits peeked.
            const rev: u16 = @truncate(@bitReverse(c) >> @intCast(16 - @as(u5, @intCast(l))));
            var k: u16 = rev;
            while (k < 1 << fast_bits) : (k += @as(u16, 1) << @intCast(l)) h.fast[k] = @as(u16, @intCast(sym)) << 4 | l;
        }
    }

    /// The next symbol.
    fn decode(h: *const Huffman, in: *Bits) Error!u16 {
        if (h.total == 0) return error.Malformed;
        const e = h.fast[in.peek(fast_bits)];
        if (e != 0) {
            try in.drop(@intCast(e & 15));
            return e >> 4;
        }
        // Bit by bit (RFC 1951's canonical order, as zlib's puff reads).
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        for (1..max_bits + 1) |len| {
            code |= @intCast(try in.take(1));
            const count: i32 = h.counts[len];
            if (code - first < count) return h.symbols[@intCast(index + code - first)];
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        return error.Malformed;
    }
};

const length_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const length_extra = [29]u4{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const dist_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const dist_extra = [30]u4{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
/// The order code length code lengths come in (RFC 1951 §3.2.7).
const clen_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/// The fixed block's codes (RFC 1951 §3.2.6), built once at compile
/// time: rebuilt per block, a stream of empty fixed blocks (10 bits
/// each) would cost far more to read than its size.
const fixed_codes = blk: {
    @setEvalBranchQuota(100_000);
    var lengths: [288 + 30]u8 = undefined;
    @memset(lengths[0..144], 8);
    @memset(lengths[144..256], 9);
    @memset(lengths[256..280], 7);
    @memset(lengths[280..288], 8);
    @memset(lengths[288..], 5);
    var l: Huffman = undefined;
    var d: Huffman = undefined;
    l.init(lengths[0..288]) catch unreachable;
    d.init(lengths[288..]) catch unreachable;
    const done_lit = l;
    const done_dist = d;
    break :blk struct {
        const lit = done_lit;
        const dist = done_dist;
    };
};

/// Inflates blocks until the last one.
fn run(gpa: std.mem.Allocator, in: *Bits, out: *std.ArrayList(u8), limit: usize) Error!void {
    var lit: Huffman = undefined;
    var dist: Huffman = undefined;
    while (true) {
        const last = try in.take(1) == 1;
        switch (try in.take(2)) {
            0 => try stored(gpa, in, out, limit),
            1 => try codes(gpa, in, out, limit, &fixed_codes.lit, &fixed_codes.dist),
            2 => {
                try dynamic(in, &lit, &dist);
                try codes(gpa, in, out, limit, &lit, &dist);
            },
            else => return error.Malformed,
        }
        if (last) return;
    }
}

fn stored(gpa: std.mem.Allocator, in: *Bits, out: *std.ArrayList(u8), limit: usize) Error!void {
    in.align8();
    const len = try in.take(16);
    const nlen = try in.take(16);
    if (len != ~nlen & 0xffff) return error.Malformed;
    // What's left in the bit buffer is whole bytes: drop it and copy.
    const at = in.bytePos();
    in.buf = 0;
    in.count = 0;
    in.pos = at;
    if (in.data.len - @min(at, in.data.len) < len) return error.Truncated;
    if (out.items.len + len > limit) return error.TooLarge;
    try out.appendSlice(gpa, in.data[at..][0..len]);
    in.pos += len;
}

/// Reads a dynamic block's two codes (RFC 1951 §3.2.7).
fn dynamic(in: *Bits, lit: *Huffman, dist: *Huffman) Error!void {
    const nlen = try in.take(5) + 257;
    const ndist = try in.take(5) + 1;
    const ncode = try in.take(4) + 4;
    if (nlen > 286 or ndist > 30) return error.Malformed;
    var clens: [19]u8 = @splat(0);
    for (clen_order[0..ncode]) |k| clens[k] = @intCast(try in.take(3));
    var clen: Huffman = undefined;
    try clen.init(&clens);
    var lengths: [286 + 30]u8 = @splat(0);
    var n: usize = 0;
    while (n < nlen + ndist) {
        const sym = try clen.decode(in);
        if (sym < 16) {
            lengths[n] = @intCast(sym);
            n += 1;
            continue;
        }
        const value: u8, const times: u32 = switch (sym) {
            16 => .{ if (n == 0) return error.Malformed else lengths[n - 1], 3 + try in.take(2) },
            17 => .{ 0, 3 + try in.take(3) },
            18 => .{ 0, 11 + try in.take(7) },
            else => return error.Malformed,
        };
        if (n + times > nlen + ndist) return error.Malformed;
        @memset(lengths[n..][0..times], value);
        n += times;
    }
    // Without an end-of-block code the block can't end.
    if (lengths[256] == 0) return error.Malformed;
    try lit.init(lengths[0..nlen]);
    try dist.init(lengths[nlen..][0..ndist]);
}

/// Literals and matches until the end-of-block code.
fn codes(gpa: std.mem.Allocator, in: *Bits, out: *std.ArrayList(u8), limit: usize, lit: *const Huffman, dist: *const Huffman) Error!void {
    while (true) {
        const sym = try lit.decode(in);
        if (sym < 256) {
            if (out.items.len >= limit) return error.TooLarge;
            try out.append(gpa, @intCast(sym));
            continue;
        }
        if (sym == 256) return;
        const k = sym - 257;
        if (k >= length_base.len) return error.Malformed;
        const len = length_base[k] + try in.take(length_extra[k]);
        const d = try dist.decode(in);
        if (d >= dist_base.len) return error.Malformed;
        const back = dist_base[d] + try in.take(dist_extra[d]);
        if (back > out.items.len) return error.Malformed;
        if (out.items.len + len > limit) return error.TooLarge;
        // Byte by byte: a match may overlap what it writes (a run).
        try out.ensureUnusedCapacity(gpa, len);
        const from = out.items.len - back;
        for (0..len) |i| out.appendAssumeCapacity(out.items[from + i]);
    }
}

const testing = std.testing;
const flate = std.compress.flate;

/// `data` compressed by the standard library's deflate (tests only).
fn compress(data: []const u8, container: flate.Container, opts: flate.Compress.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer out.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var c = try flate.Compress.init(&out.writer, &window, container, opts);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

/// Text with repeats near and far, and bytes of every value.
fn sample(buf: []u8) []u8 {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var n: usize = 0;
    const words = [_][]const u8{ "the ", "quick ", "brown ", "fox ", "jumps ", "over ", "lazy ", "dog\n" };
    while (n + 16 < buf.len) {
        if (r.uintLessThan(u8, 8) == 0) {
            buf[n] = r.int(u8);
            n += 1;
        } else {
            const w = words[r.uintLessThan(usize, words.len)];
            @memcpy(buf[n..][0..w.len], w);
            n += w.len;
        }
    }
    return buf[0..n];
}

test "round trips: zlib and raw streams from every compression level" {
    var buf: [100_000]u8 = undefined;
    const text = sample(&buf);
    const levels = [_]flate.Compress.Options{ .level_1, .level_4, .level_6, .level_9 };
    for (levels) |opts| {
        const z = try compress(text, .zlib, opts);
        defer testing.allocator.free(z);
        const out = try zlib(testing.allocator, z, text.len);
        defer testing.allocator.free(out);
        try testing.expectEqualSlices(u8, text, out);
        const raw = try compress(text, .raw, opts);
        defer testing.allocator.free(raw);
        const out2 = try inflate(testing.allocator, raw, text.len);
        defer testing.allocator.free(out2);
        try testing.expectEqualSlices(u8, text, out2);
    }
}

test "stored, fixed and dynamic blocks, hand made" {
    // Stored: BFINAL=1 BTYPE=00, LEN=5, NLEN=~5, "hello".
    const block = [_]u8{ 0x01, 0x05, 0x00, 0xfa, 0xff, 'h', 'e', 'l', 'l', 'o' };
    const a = try inflate(testing.allocator, &block, 100);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("hello", a);
    // Fixed Huffman: zlib.compress(b"abcabcabcabc") from Python's zlib
    // (one fixed block with a match), and an empty stream.
    const fixed = [_]u8{ 0x78, 0x9c, 0x4b, 0x4c, 0x4a, 0x4e, 0x84, 0x21, 0x00, 0x1d, 0xe0, 0x04, 0x99 };
    const b = try zlib(testing.allocator, &fixed, 100);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("abcabcabcabc", b);
    const empty = [_]u8{ 0x78, 0x9c, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01 };
    const c = try zlib(testing.allocator, &empty, 100);
    defer testing.allocator.free(c);
    try testing.expectEqual(0, c.len);
}

test "a stream that inflates past the limit is an error, not memory gone" {
    const zeros = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(zeros);
    @memset(zeros, 0);
    const z = try compress(zeros, .zlib, .level_9);
    defer testing.allocator.free(z);
    try testing.expect(z.len < 2000);
    try testing.expectError(error.TooLarge, zlib(testing.allocator, z, 4096));
    const out = try zlib(testing.allocator, z, 1 << 20); // exactly fits
    testing.allocator.free(out);
}

test "malformed: bad headers, checks, lengths, distances and codes" {
    const al = testing.allocator;
    // zlib: not deflate, a header that fails its check, a dictionary.
    try testing.expectError(error.Malformed, zlib(al, &.{ 0x79, 0x9c, 0x03, 0x00 }, 10));
    try testing.expectError(error.Malformed, zlib(al, &.{ 0x78, 0x9d, 0x03, 0x00 }, 10));
    try testing.expectError(error.Unsupported, zlib(al, &.{ 0x78, 0xbb, 0, 0, 0, 0, 0x03, 0x00 }, 10));
    // Adler-32 off by one.
    try testing.expectError(error.Malformed, zlib(al, &.{ 0x78, 0x9c, 0x03, 0x00, 0x00, 0x00, 0x00, 0x02 }, 10));
    // Stored: NLEN not LEN's complement.
    try testing.expectError(error.Malformed, inflate(al, &.{ 0x01, 0x05, 0x00, 0xfb, 0xff, 'h', 'e', 'l', 'l', 'o' }, 10));
    // Block type 3.
    try testing.expectError(error.Malformed, inflate(al, &.{0x07}, 10));
    // Fixed block whose first symbol is a match: the distance reaches
    // before the start. Bits: BFINAL 1, BTYPE 01, then length code 257
    // (0000001), distance code 0 (00000).
    try testing.expectError(error.Malformed, inflate(al, &.{ 0x03, 0x02, 0x00 }, 10));
    // Dynamic block whose code length codes are all zero.
    try testing.expectError(error.Malformed, inflate(al, &.{ 0x05, 0x00, 0x00, 0x00, 0x00 }, 10));
    // Nothing at all.
    try testing.expectError(error.Truncated, inflate(al, &.{}, 10));
    try testing.expectError(error.Truncated, zlib(al, &.{0x78}, 10));
}

test "every prefix of a stream is an error, never a crash; so is every bit flipped" {
    var buf: [3000]u8 = undefined;
    const text = sample(&buf);
    const z = try compress(text, .zlib, .level_6);
    defer testing.allocator.free(z);
    for (0..z.len) |n| {
        if (zlib(testing.allocator, z[0..n], text.len)) |out| {
            testing.allocator.free(out);
            return error.TestUnexpectedResult;
        } else |e| try testing.expect(e == error.Truncated or e == error.Malformed);
    }
    const copy = try testing.allocator.dupe(u8, z);
    defer testing.allocator.free(copy);
    for (0..z.len * 8) |bit| {
        copy[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        if (zlib(testing.allocator, copy, 2 * text.len)) |out| testing.allocator.free(out) else |_| {}
        copy[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    }
}

test "fuzz: any bytes inflate or fail, within the limit" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) anyerror!void {
            var in: [4096]u8 = undefined;
            const n = smith.slice(&in);
            if (inflate(testing.allocator, in[0..n], 1 << 16)) |out| {
                defer testing.allocator.free(out);
                try testing.expect(out.len <= 1 << 16);
            } else |_| {}
            if (zlib(testing.allocator, in[0..n], 1 << 16)) |out| testing.allocator.free(out) else |_| {}
        }
    }.one, .{ .corpus = &.{ &.{ 0x01, 0x05, 0x00, 0xfa, 0xff, 'h', 'e', 'l', 'l', 'o' }, &.{ 0x78, 0x9c, 0x4b, 0x4c, 0x4a, 0x4e, 0x84, 0x21, 0x00, 0x1d, 0xe0, 0x04, 0x99 } } });
}

test "mutated streams, many times over: an error or bytes, never a crash" {
    var buf: [2000]u8 = undefined;
    const text = sample(&buf);
    const seeds = [_][]u8{
        try compress(text, .zlib, .level_1),
        try compress(text, .zlib, .level_9),
        try compress(text[0..40], .zlib, .level_6), // a fixed block
    };
    defer for (seeds) |z| testing.allocator.free(z);
    var prng: std.Random.DefaultPrng = .init(233);
    const r = prng.random();
    var work: [4096]u8 = undefined;
    for (0..3000) |_| {
        const seed = seeds[r.uintLessThan(usize, seeds.len)];
        var n = seed.len;
        @memcpy(work[0..n], seed);
        for (0..1 + r.uintLessThan(usize, 4)) |_| switch (r.uintLessThan(u8, 4)) {
            0 => work[r.uintLessThan(usize, n)] = r.int(u8),
            1 => n = r.uintLessThan(usize, n) + 1,
            2 => if (n < work.len) {
                const at = r.uintLessThan(usize, n);
                std.mem.copyBackwards(u8, work[at + 1 .. n + 1], work[at..n]);
                work[at] = r.int(u8);
                n += 1;
            },
            else => work[r.uintLessThan(usize, n)] ^= @as(u8, 1) << r.int(u3),
        };
        if (zlib(testing.allocator, work[0..n], 1 << 15)) |out| testing.allocator.free(out) else |_| {}
        if (n >= 2) if (inflate(testing.allocator, work[2..n], 1 << 15)) |out| testing.allocator.free(out) else |_| {};
    }
}

test "many empty fixed blocks cost little: the fixed codes aren't rebuilt per block" {
    // 100,000 empty fixed blocks (3 header bits and the 7-bit end code
    // each: 10 bits), then a final one. Slow, it was a CPU bomb.
    const blocks = 100_000;
    const bytes = try testing.allocator.alloc(u8, (blocks + 1) * 10 / 8 + 2);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    for (0..blocks + 1) |k| {
        // BFINAL on the last; BTYPE 01 is bit 1 set; then 0000000.
        const bit = k * 10;
        if (k == blocks) bytes[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
        bytes[(bit + 1) / 8] |= @as(u8, 1) << @intCast((bit + 1) % 8);
    }
    const start = nowNs();
    const out = try inflate(testing.allocator, bytes, 10);
    defer testing.allocator.free(out);
    try testing.expectEqual(0, out.len);
    try testing.expect(nowNs() - start < 500 * std.time.ns_per_ms);
}

/// A monotonic clock in nanoseconds (tests only; Linux).
fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}
