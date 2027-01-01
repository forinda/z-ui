// SPDX-License-Identifier: MIT

//! BZZ, DjVu's general-purpose compression (DjVu3 Specification, Appendix
//! 4): blocks of a Burrows-Wheeler transform whose move-to-front positions
//! are coded by the Z′-Coder with 262 contexts kept across blocks, the
//! front of the list kept in order of estimated frequency; a block of size
//! 0 ends the stream. The specification's pseudo-code has two slips, read
//! here as they must be: the first context is min(previous position, 2),
//! and a frequency moved down the list is `freq[k] := freq[k − 1]`.
//!
//! Untrusted input: a block's size and the whole output held to `max`
//! bytes, the end-of-block marker exactly once (else `Malformed`).

const std = @import("std");
const zp = @import("zp.zig");

pub const Error = error{ Malformed, TooLarge, OutOfMemory };

/// The bytes a BZZ stream decodes to, at most `max`. The caller frees them.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, max: usize) Error![]u8 {
    var d = zp.Decoder.init(bytes);
    var ctx: [262]u8 = @splat(0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    var posn: std.ArrayList(u32) = .empty;
    defer posn.deinit(gpa);
    while (true) {
        const size = raw(&d, 24);
        if (size == 0) break;
        if (d.exhausted()) return error.Malformed;
        // Its bytes less the marker, onto what came before.
        if (size - 1 > max - out.items.len) return error.TooLarge;
        try block.resize(gpa, size);
        try posn.resize(gpa, size);
        const marker = try decodeBlock(&d, &ctx, block.items);
        try unsort(block.items, posn.items, marker, &out, gpa);
    }
    return out.toOwnedSlice(gpa);
}

fn raw(d: *zp.Decoder, b: u5) u32 {
    var n: u32 = 1;
    const top = @as(u32, 1) << b;
    while (n < top) n = (n << 1) | d.passThrough();
    return n - top;
}

fn bin(d: *zp.Decoder, ctx: []u8, b: u4) u32 {
    var n: u32 = 1;
    const top = @as(u32, 1) << b;
    while (n < top) n = (n << 1) | d.decode(&ctx[n - 1]);
    return n - top;
}

/// One block's move-to-front positions decoded into the transformed bytes (`data.len` symbols, the
/// end-of-block marker among them as a 0); the marker's place.
fn decodeBlock(d: *zp.Decoder, ctx: *[262]u8, data: []u8) Error!usize {
    var fshift: u5 = 0;
    if (d.passThrough() == 1) fshift = if (d.passThrough() == 1) 2 else 1;
    var mtf: [256]u8 = undefined;
    for (&mtf, 0..) |*m, i| m.* = @intCast(i);
    var freq: [4]u32 = @splat(0);
    var fadd: u32 = 4;
    var mtfno: u32 = 3;
    var marker: ?usize = null;
    for (data, 0..) |*out, i| {
        const c: usize = if (mtfno < 2) mtfno else 2;
        if (d.decode(&ctx[c]) == 1) {
            mtfno = 0;
        } else if (d.decode(&ctx[c + 3]) == 1) {
            mtfno = 1;
        } else blk: {
            // Positions 2^k to 2^(k+1) − 1, k = 1..7: a flag at 2^(k+1) + 2, then k bits.
            var k: u4 = 1;
            var base: usize = 6;
            while (k <= 7) : (k += 1) {
                if (d.decode(&ctx[base]) == 1) {
                    mtfno = (@as(u32, 1) << k) + bin(d, ctx[base + 1 ..], k);
                    break :blk;
                }
                base += @as(usize, 1) << k;
            }
            mtfno = 256;
        }
        if (mtfno == 256) {
            if (marker != null) return error.Malformed;
            marker = i;
            out.* = 0;
            continue;
        }
        out.* = mtf[mtfno];
        fadd += fadd >> fshift;
        if (fadd > 0x1000_0000) {
            fadd >>= 24;
            for (&freq) |*f| f.* >>= 24;
        }
        const fc = if (mtfno < 4) fadd +% freq[mtfno] else fadd;
        var k = mtfno;
        while (k > 3) : (k -= 1) mtf[k] = mtf[k - 1];
        while (k > 0 and fc >= freq[k - 1]) : (k -= 1) {
            mtf[k] = mtf[k - 1];
            freq[k] = freq[k - 1];
        }
        mtf[k] = out.*;
        freq[k] = fc;
    }
    const m = marker orelse return error.Malformed;
    if (m == 0) return error.Malformed;
    return m;
}

/// The inverse transform of `data` (its marker at `marker`) onto `out`: its bytes less the marker.
fn unsort(data: []u8, posn: []u32, marker: usize, out: *std.ArrayList(u8), gpa: std.mem.Allocator) Error!void {
    var count: [256]u32 = @splat(0);
    for (data, 0..) |c, i| {
        if (i == marker) {
            posn[i] = 0;
        } else {
            posn[i] = count[c];
            count[c] += 1;
        }
    }
    var last: u32 = 1;
    for (&count) |*c| {
        const k = c.*;
        c.* = last;
        last += k;
    }
    if (last != data.len) return error.Malformed;
    const start = out.items.len;
    try out.resize(gpa, start + data.len - 1);
    const dst = out.items[start..];
    var k: usize = 0;
    var i = data.len - 1;
    while (i > 0) {
        i -= 1;
        const c = data[k];
        dst[i] = c;
        k = count[c] + posn[k];
        if (k >= data.len) return error.Malformed;
    }
    if (k != marker) return error.Malformed;
}

test "bzz (#980): DjVuLibre's bzz -e of a text decodes to it; an empty stream to nothing" {
    const gpa = std.testing.allocator;
    const got = try decode(gpa, @embedFile("../testdata/djvu/zones.bzz"), 1 << 20);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(@embedFile("../testdata/djvu/zones.sexp"), got);
    const none = try decode(gpa, "", 16);
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "bzz: more than the cap is TooLarge; every prefix and flipped bytes never panic; out of memory leaks nothing" {
    const gpa = std.testing.allocator;
    const data = @embedFile("../testdata/djvu/zones.bzz");
    try std.testing.expectError(error.TooLarge, decode(gpa, data, 100));
    for (0..data.len) |n| if (decode(gpa, data[0..n], 1 << 20)) |b| gpa.free(b) else |_| {};
    var buf: [data.len]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(1);
    for (0..300) |_| {
        buf = data.*;
        buf[prng.random().uintLessThan(usize, buf.len)] ^= prng.random().int(u8) | 1;
        if (decode(gpa, &buf, 1 << 20)) |b| gpa.free(b) else |_| {}
    }
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, d: []const u8) !void {
            a.free(try decode(a, d, 1 << 20));
        }
    }.run, .{data});
}

test "bzz: 6000 bytes of xorshift over a small alphabet: every MTF rank and frequency path, as bzz -e coded them" {
    const gpa = std.testing.allocator;
    var want: [6000]u8 = undefined;
    var x: u32 = 0x2545F491;
    for (&want, 0..) |*b, i| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        b.* = @intCast(97 + if (i % 3 != 0) x % 23 else x % 7);
    }
    const got = try decode(gpa, @embedFile("../testdata/djvu/xorshift.bzz"), 1 << 20);
    defer gpa.free(got);
    try std.testing.expectEqualSlices(u8, &want, got);
}
