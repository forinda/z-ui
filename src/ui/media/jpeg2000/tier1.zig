// SPDX-License-Identifier: MIT

//! Tier-1 of JPEG 2000 decoding (T.800 Annex D): a code-block's coded
//! bytes back into its coefficients, bit-plane by bit-plane.
//!
//! Each bit-plane, from the most significant with a one, is coded in up
//! to three passes over the block in stripes of four rows: significance
//! propagation (coefficients not yet significant with a significant
//! neighbour), magnitude refinement (those already significant) and
//! cleanup (the rest, a run of four quiet coefficients in one decision).
//! Decisions go through the MQ coder (`../mq.zig`) in 19 contexts:
//! zero coding by the neighbours' significance and the band's
//! orientation (Table D.1), sign coding by the neighbours' signs (Table
//! D.3), refinement (Table D.4), run-length and uniform.
//!
//! Code-block styles (Table A.19): bypass (raw significance and
//! refinement bits after the tenth pass), reset (contexts back to their
//! first states after each pass), termall (each pass its own segment),
//! vertically causal (a stripe never looks at the next one), predictable
//! termination (nothing to do when decoding) and segmentation symbols
//! (four uniform decisions, 1010, after each cleanup; one that doesn't
//! match drops the block's later passes).
//!
//! Coefficients come out as the middle of the interval their decoded
//! bits leave (r = 1/2, E.1.1.2), doubled so the half is a whole number:
//! `value` gives twice the magnitude's midpoint, signed.
//!
//! Spec: ITU-T T.800 (11/2015) Annex D (D.1-D.7, Tables D.1-D.4, D.9),
//! E.1.1.2 (reconstruction).
//!
//! Untrusted input: the block's size is its code-block's (at most 4096
//! coefficients, checked by codestream.zig); each pass costs the block's
//! area from `work`, `TooLarge` past it; segments past the data read
//! 0xFF, as the spec says (a cut-short block decodes as far as it goes).

const std = @import("std");
const codestream = @import("codestream.zig");
const tier2 = @import("tier2.zig");
const Mq = @import("../mq.zig").Mq;

const Style = codestream.Style;
const Orientation = codestream.Orientation;

/// The most coefficients a code-block has (exponents sum to 12).
pub const max_area = 1 << 12;
/// The most flags: the block and a border, at its longest (1024 x 4).
const max_flags = (1024 + 2) * (4 + 2);

/// What tier-2 gave a code-block.
pub const Input = struct {
    width: u32,
    height: u32,
    orientation: Orientation,
    style: u8,
    /// The band's bit-planes, Mb.
    planes: u8,
    zero_planes: u8,
    segments: []const tier2.Segment,
    data: []const u8,
};

const sig: u8 = 1;
const negative: u8 = 2;
const visited: u8 = 4;
const refined: u8 = 8;

const uniform = 18;
const run_length = 17;

/// A code-block decoder; big (about 22 KiB), so made once and reused.
pub const Decoder = struct {
    w: u32 = 0,
    h: u32 = 0,
    /// Twice each coefficient's magnitude midpoint, row by row.
    mag: [max_area]u32 = undefined,
    /// Each coefficient's state, with a border of one: (y+1)(w+2)+x+1.
    flags: [max_flags]u8 = undefined,
    cx: [19]u8 = undefined,
    causal: bool = false,
    orientation: Orientation = .ll,

    /// Decodes `in`, costing its area for each pass from `work`.
    pub fn decode(d: *Decoder, in: Input, work: *u64) codestream.Error!void {
        if (@as(u64, in.width) * in.height > max_area or in.width > 1024 or in.height > 1024) return error.Malformed;
        d.w = in.width;
        d.h = in.height;
        d.causal = in.style & Style.causal != 0;
        d.orientation = in.orientation;
        @memset(d.mag[0 .. d.w * d.h], 0);
        @memset(d.flags[0 .. (d.w + 2) * (d.h + 2)], 0);
        d.resetContexts();
        if (in.zero_planes >= in.planes) return;
        var plane: i32 = @as(i32, in.planes) - in.zero_planes - 1;
        var pass: u32 = 0;
        var off: usize = 0;
        const area = @as(u64, d.w) * d.h;
        for (in.segments) |seg| {
            const end = @min(in.data.len, off + seg.len);
            const bytes = in.data[@min(off, end)..end];
            off += seg.len;
            const raw = in.style & Style.bypass != 0 and pass >= 10 and pass % 3 != 0;
            var coder: Coder = if (raw) .{ .raw = .{ .data = bytes } } else .{ .mq = .init(bytes) };
            for (0..seg.passes) |_| {
                if (plane < 0) return error.Malformed;
                if (work.* < area) return error.TooLarge;
                work.* -= area;
                const p: u5 = @intCast(plane);
                switch (pass % 3) {
                    1 => d.significance(&coder, p),
                    2 => d.refinement(&coder, p),
                    else => {
                        d.cleanup(&coder, p);
                        for (d.flags[0 .. (d.w + 2) * (d.h + 2)]) |*f| f.* &= ~visited;
                        plane -= 1;
                        if (in.style & Style.segmentation != 0) {
                            var symbol: u4 = 0;
                            for (0..4) |_| symbol = symbol << 1 | coder.decide(&d.cx[uniform]);
                            if (symbol != 0xa) return;
                        }
                    },
                }
                if (in.style & Style.reset != 0) d.resetContexts();
                pass += 1;
            }
        }
    }

    /// Coefficient (x, y): twice its magnitude's midpoint, signed.
    pub fn value(d: *const Decoder, x: u32, y: u32) i64 {
        const m: i64 = d.mag[y * d.w + x];
        return if (d.flagsAt(x, y) & negative != 0) -m else m;
    }

    fn resetContexts(d: *Decoder) void {
        @memset(&d.cx, 0);
        d.cx[0] = 4 << 1;
        d.cx[run_length] = 3 << 1;
        d.cx[uniform] = 46 << 1;
    }

    fn at(d: *const Decoder, x: u32, y: u32) usize {
        return (y + 1) * (d.w + 2) + x + 1;
    }

    fn flagsAt(d: *const Decoder, x: u32, y: u32) u8 {
        return d.flags[d.at(x, y)];
    }

    /// The neighbours of (x, y) as the contexts see them: significance
    /// counts and sign contributions. A stripe's last row doesn't see
    /// the next stripe in vertically causal mode.
    const Around = struct { h: u8, v: u8, d: u8, hs: i8, vs: i8 };

    fn around(d: *const Decoder, x: u32, y: u32) Around {
        const i = d.at(x, y);
        const s = d.w + 2;
        const f = &d.flags;
        const south = !(d.causal and y % 4 == 3);
        const sw = if (south) f[i + s - 1] else 0;
        const so = if (south) f[i + s] else 0;
        const se = if (south) f[i + s + 1] else 0;
        return .{
            .h = (f[i - 1] & sig) + (f[i + 1] & sig),
            .v = (f[i - s] & sig) + (so & sig),
            .d = (f[i - s - 1] & sig) + (f[i - s + 1] & sig) + (sw & sig) + (se & sig),
            .hs = std.math.clamp(contribution(f[i - 1]) + contribution(f[i + 1]), -1, 1),
            .vs = std.math.clamp(contribution(f[i - s]) + contribution(so), -1, 1),
        };
    }

    fn contribution(f: u8) i8 {
        if (f & sig == 0) return 0;
        return if (f & negative != 0) -1 else 1;
    }

    /// Table D.1's zero coding context.
    fn zeroContext(d: *const Decoder, n: Around) usize {
        var h = n.h;
        var v = n.v;
        switch (d.orientation) {
            .hh => {
                const hv = h + v;
                return switch (n.d) {
                    0 => @min(hv, 2),
                    1 => 3 + @as(usize, @min(hv, 2)),
                    2 => if (hv == 0) 6 else 7,
                    else => 8,
                };
            },
            .hl => std.mem.swap(u8, &h, &v),
            .ll, .lh => {},
        }
        if (h == 2) return 8;
        if (h == 1) return if (v > 0) 7 else if (n.d > 0) 6 else 5;
        if (v > 0) return 2 + @as(usize, v);
        return @min(n.d, 2);
    }

    /// Decodes (x, y)'s sign (Table D.3) and makes it significant.
    fn becomeSignificant(d: *Decoder, coder: *Coder, x: u32, y: u32, p: u5, n: Around, raw: bool) void {
        var neg: u1 = undefined;
        if (raw) neg = coder.raw.bit() else {
            const ctx: usize, const flip: u1 = switch (n.hs) {
                1 => .{ @intCast(12 + n.vs), 0 },
                0 => .{ if (n.vs == 0) 9 else 10, @intFromBool(n.vs < 0) },
                else => .{ @intCast(12 - n.vs), 1 },
            };
            neg = coder.decide(&d.cx[ctx]) ^ flip;
        }
        d.flags[d.at(x, y)] |= sig | if (neg == 1) negative else 0;
        d.mag[y * d.w + x] = @as(u32, 3) << p;
    }

    fn significance(d: *Decoder, coder: *Coder, p: u5) void {
        const raw = coder.* == .raw;
        var y0: u32 = 0;
        while (y0 < d.h) : (y0 += 4) for (0..d.w) |xs| {
            const x: u32 = @intCast(xs);
            for (y0..@min(y0 + 4, d.h)) |ys| {
                const y: u32 = @intCast(ys);
                const f = &d.flags[d.at(x, y)];
                if (f.* & sig != 0) continue;
                const n = d.around(x, y);
                if (n.h + n.v + n.d == 0) continue;
                f.* |= visited;
                const bit = if (raw) coder.raw.bit() else coder.decide(&d.cx[d.zeroContext(n)]);
                if (bit == 1) d.becomeSignificant(coder, x, y, p, n, raw);
            }
        };
    }

    fn refinement(d: *Decoder, coder: *Coder, p: u5) void {
        const raw = coder.* == .raw;
        var y0: u32 = 0;
        while (y0 < d.h) : (y0 += 4) for (0..d.w) |xs| {
            const x: u32 = @intCast(xs);
            for (y0..@min(y0 + 4, d.h)) |ys| {
                const y: u32 = @intCast(ys);
                const f = &d.flags[d.at(x, y)];
                if (f.* & (sig | visited) != sig) continue;
                var bit: u1 = undefined;
                if (raw) bit = coder.raw.bit() else {
                    const n = d.around(x, y);
                    const ctx: usize = if (f.* & refined != 0) 16 else if (n.h + n.v + n.d == 0) 14 else 15;
                    bit = coder.decide(&d.cx[ctx]);
                }
                f.* |= refined;
                const m = &d.mag[y * d.w + x];
                if (bit == 1) m.* += @as(u32, 1) << p else m.* -= @as(u32, 1) << p;
            }
        };
    }

    fn cleanup(d: *Decoder, coder: *Coder, p: u5) void {
        var y0: u32 = 0;
        while (y0 < d.h) : (y0 += 4) for (0..d.w) |xs| {
            const x: u32 = @intCast(xs);
            var y = y0;
            const end = @min(y0 + 4, d.h);
            if (end - y0 == 4 and d.quietColumn(x, y0)) {
                if (coder.decide(&d.cx[run_length]) == 0) continue;
                const first = @as(u32, coder.decide(&d.cx[uniform])) << 1 | coder.decide(&d.cx[uniform]);
                y = y0 + first;
                d.becomeSignificant(coder, x, y, p, d.around(x, y), false);
                y += 1;
            }
            while (y < end) : (y += 1) {
                const f = d.flags[d.at(x, y)];
                if (f & (sig | visited) != 0) continue;
                const n = d.around(x, y);
                if (coder.decide(&d.cx[d.zeroContext(n)]) == 1) d.becomeSignificant(coder, x, y, p, n, false);
            }
        };
    }

    /// Whether a stripe's column at (x, y0) can be run-length coded:
    /// nothing in it significant or visited, no significant neighbours.
    fn quietColumn(d: *const Decoder, x: u32, y0: u32) bool {
        for (y0..y0 + 4) |ys| {
            const y: u32 = @intCast(ys);
            if (d.flagsAt(x, y) & (sig | visited) != 0) return false;
            const n = d.around(x, y);
            if (n.h + n.v + n.d != 0) return false;
        }
        return true;
    }
};

/// A segment's decoder: the MQ coder, or raw bits (bypass).
const Coder = union(enum) {
    mq: Mq,
    raw: Raw,

    fn decide(c: *Coder, cx: *u8) u1 {
        return switch (c.*) {
            .mq => |*m| m.bit(cx),
            .raw => |*r| r.bit(),
        };
    }
};

/// Raw bits (D.6): most significant first; after 0xFF a byte of 7.
/// Past the data, ones.
const Raw = struct {
    data: []const u8,
    at: usize = 0,
    byte: u8 = 0,
    left: u4 = 0,

    fn bit(r: *Raw) u1 {
        if (r.left == 0) {
            const was = r.byte;
            r.byte = if (r.at < r.data.len) r.data[r.at] else 0xff;
            r.at += 1;
            r.left = if (was == 0xff) 7 else 8;
        }
        r.left -= 1;
        return @intCast(r.byte >> @intCast(r.left) & 1);
    }
};

const testing = std.testing;
const test_jpeg2000 = @import("test_jpeg2000.zig");

fn decodeCoded(d: *Decoder, coded: test_jpeg2000.Coded, w: u32, h: u32, o: Orientation, style: u8, planes: u8) !void {
    var work: u64 = 1 << 30;
    try d.decode(.{ .width = w, .height = h, .orientation = o, .style = style, .planes = planes, .zero_planes = coded.zero_planes, .segments = coded.segments, .data = coded.data }, &work);
}

fn expectDecodes(d: *Decoder, coded: test_jpeg2000.Coded, w: u32, h: u32, o: Orientation, style: u8, planes: u8) !void {
    try decodeCoded(d, coded, w, h, o, style, planes);
    for (0..h) |y| for (0..w) |x| {
        try testing.expectEqual(coded.want[y * w + x], d.value(@intCast(x), @intCast(y)));
    };
}

test "random blocks of each size and orientation decode exactly through every pass" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    const sizes = [_][2]u32{ .{ 4, 4 }, .{ 32, 8 }, .{ 64, 64 }, .{ 5, 7 }, .{ 1, 9 } };
    for (sizes) |size| for ([_]Orientation{ .ll, .hl, .lh, .hh }) |o| {
        const coefs = try test_jpeg2000.randomCoefficients(testing.allocator, rand, size[0] * size[1], 9);
        defer testing.allocator.free(coefs);
        const coded = try test_jpeg2000.encodeBlock(testing.allocator, coefs, size[0], size[1], 10, o, 0, null);
        defer coded.deinit(testing.allocator);
        try expectDecodes(d, coded, size[0], size[1], o, 0, 10);
        // The last plane's midpoints are the coefficients, doubled.
        for (coefs, 0..) |c, i| {
            const v = d.value(@intCast(i % size[0]), @intCast(i / size[0]));
            try testing.expectEqual(@as(i64, c), @divTrunc(v, 2));
        }
    };
}

test "every code-block style, alone and together, decodes exactly" {
    var prng: std.Random.DefaultPrng = .init(8);
    const rand = prng.random();
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    const styles = [_]u8{ Style.bypass, Style.reset, Style.termall, Style.causal, Style.segmentation, Style.predictable, Style.bypass | Style.termall, 0x3f };
    for (styles) |style| for ([_]Orientation{ .ll, .hh, .hl }) |o| {
        const coefs = try test_jpeg2000.randomCoefficients(testing.allocator, rand, 16 * 12, 11);
        defer testing.allocator.free(coefs);
        const coded = try test_jpeg2000.encodeBlock(testing.allocator, coefs, 16, 12, 12, o, style, null);
        defer coded.deinit(testing.allocator);
        try expectDecodes(d, coded, 16, 12, o, style, 12);
    };
}

test "a block cut after k passes gives the middle of what those passes said" {
    var prng: std.Random.DefaultPrng = .init(9);
    const rand = prng.random();
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    const coefs = try test_jpeg2000.randomCoefficients(testing.allocator, rand, 20 * 9, 8);
    defer testing.allocator.free(coefs);
    for ([_]u8{ 0, Style.bypass, Style.termall | Style.reset }) |style| for (1..23) |k| {
        const coded = try test_jpeg2000.encodeBlock(testing.allocator, coefs, 20, 9, 9, .lh, style, @intCast(k));
        defer coded.deinit(testing.allocator);
        try expectDecodes(d, coded, 20, 9, .lh, style, 9);
    };
}

test "a segmentation symbol that doesn't match drops the block's later passes" {
    var prng: std.Random.DefaultPrng = .init(10);
    const rand = prng.random();
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    const coefs = try test_jpeg2000.randomCoefficients(testing.allocator, rand, 8 * 8, 8);
    defer testing.allocator.free(coefs);
    const style = Style.segmentation | Style.termall;
    var bad = try test_jpeg2000.encodeBlockWith(testing.allocator, coefs, 8, 8, 9, .ll, style, null, 4);
    defer bad.deinit(testing.allocator);
    const upto = try test_jpeg2000.encodeBlock(testing.allocator, coefs, 8, 8, 9, .ll, style, 4);
    defer upto.deinit(testing.allocator);
    try decodeCoded(d, bad, 8, 8, .ll, style, 9);
    for (0..64) |i| try testing.expectEqual(upto.want[i], d.value(@intCast(i % 8), @intCast(i / 8)));
    try testing.expect(!std.mem.eql(i64, upto.want, bad.want));
}

test "each pass costs the block's area; past the work budget it's TooLarge, not run" {
    const d = try testing.allocator.create(Decoder);
    defer testing.allocator.destroy(d);
    const segs = [_]tier2.Segment{.{ .len = 0, .passes = 28 }};
    var work: u64 = 64 * 64 * 27;
    try testing.expectError(error.TooLarge, d.decode(.{ .width = 64, .height = 64, .orientation = .ll, .style = 0, .planes = 10, .zero_planes = 0, .segments = &segs, .data = "" }, &work));
    try testing.expect(work < 64 * 64);
    work = 64 * 64 * 28;
    try d.decode(.{ .width = 64, .height = 64, .orientation = .ll, .style = 0, .planes = 10, .zero_planes = 0, .segments = &segs, .data = "" }, &work);
    try testing.expectEqual(0, work);
}
