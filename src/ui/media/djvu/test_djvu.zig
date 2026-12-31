// SPDX-License-Identifier: MIT

//! Test-only: a Z′-Coder encoder that writes what `zp.Decoder` reads (the
//! interval [A, 0x10000) kept exactly as a big integer, the code value its
//! top less one, padded with the 1s the decoder reads past the end), and a
//! JB2 writer on it: the records `jb2.zig` reads, for shared dictionaries,
//! comments, resets and hostile streams no DjVuLibre tool makes.

const std = @import("std");
const zp = @import("zp.zig");
const tab = @import("zp_table.zig");

pub const Encoder = struct {
    gpa: std.mem.Allocator,
    a: u32 = 0,
    lo: std.math.big.int.Managed,
    /// Bits the code value has: 16 and one each renormalization.
    bits: usize = 16,

    pub fn init(gpa: std.mem.Allocator) !Encoder {
        return .{ .gpa = gpa, .lo = try .initSet(gpa, 0) };
    }

    pub fn deinit(e: *Encoder) void {
        e.lo.deinit();
    }

    fn renorm(e: *Encoder) !void {
        while (e.a >= 0x8000) {
            e.a = (e.a + e.a - 0x10000) & 0xffff;
            try e.lo.shiftLeft(&e.lo, 1);
            e.bits += 1;
        }
    }

    fn split(e: *Encoder, z: u32, upper: bool) !void {
        if (upper) {
            try e.lo.addScalar(&e.lo, z - e.a);
            e.a = z;
        } else e.a = (e.a + 0x10000 - z) & 0xffff;
        try e.renorm();
    }

    /// `b` with context `k`, as `zp.Decoder.decode` reads it.
    pub fn encode(e: *Encoder, k: *u8, b: u1) !void {
        const s = tab.table[k.*];
        var z = e.a + s.delta;
        const dd = 0x6000 + ((z + e.a) >> 2);
        if (z > dd) z = dd;
        const mps: u1 = @intCast(k.* & 1);
        if (b == mps) {
            if (z >= 0x8000 and e.a >= s.theta) k.* = s.up;
            try e.split(z, true);
        } else {
            k.* = s.down;
            try e.split(z, false);
        }
    }

    pub fn passThrough(e: *Encoder, b: u1) !void {
        try e.split(0x8000 + (e.a >> 1), b == 0);
    }

    pub fn passThroughIw(e: *Encoder, b: u1) !void {
        try e.split(0x8000 + ((e.a + e.a + e.a) >> 3), b == 0);
    }

    /// The code: the interval's top less one, its bits most significant first, padded with 1s.
    pub fn finish(e: *Encoder) ![]u8 {
        var v = try e.lo.clone();
        defer v.deinit();
        try v.addScalar(&v, 0x10000 - e.a - 1);
        const n = (e.bits + 7) / 8;
        const out = try e.gpa.alloc(u8, n);
        @memset(out, 0xff);
        // Bit i of the code (0 the first) is bit (bits − 1 − i) of v.
        for (0..e.bits) |i| {
            const pos = e.bits - 1 - i;
            const limb = pos / @bitSizeOf(std.math.big.Limb);
            const bit: u1 = if (limb < v.len()) @intCast((v.limbs[limb] >> @intCast(pos % @bitSizeOf(std.math.big.Limb))) & 1) else 0;
            if (bit == 0) out[i / 8] &= ~(@as(u8, 0x80) >> @intCast(i % 8));
        }
        return out;
    }
};

test "the encoder writes what the decoder reads: contexts and both pass-through modes" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var bits: [4000]u1 = undefined;
    var kinds: [4000]u2 = undefined;
    for (&bits, &kinds) |*b, *k| {
        k.* = r.int(u2);
        b.* = if (k.* == 0) @intFromBool(r.uintLessThan(u8, 10) == 0) else r.int(u1);
    }
    var e = try Encoder.init(gpa);
    defer e.deinit();
    var ctx: [4]u8 = @splat(0);
    for (bits, kinds) |b, k| switch (k) {
        0, 1 => try e.encode(&ctx[k], b),
        2 => try e.passThrough(b),
        3 => try e.passThroughIw(b),
    };
    const code = try e.finish();
    defer gpa.free(code);
    var d = zp.Decoder.init(code);
    var dctx: [4]u8 = @splat(0);
    for (bits, kinds) |b, k| {
        const got = switch (k) {
            0, 1 => d.decode(&dctx[k]),
            2 => d.passThrough(),
            3 => d.passThroughIw(),
        };
        try std.testing.expectEqual(b, got);
    }
}

/// A bitmap to write: rows top first, a byte a pixel.
pub const Shape = struct { w: u32, h: u32, px: []const u8 };

/// JB2 records, written as `jb2.zig` reads them.
pub const Jb2 = struct {
    e: Encoder,
    /// The integer trees' states by kind and path: what the decoder makes as it goes.
    trees: std.AutoHashMap(u64, u8),
    direct: [1024]u8 = @splat(0),
    flag: u8 = 0,
    offset_type: u8 = 0,

    pub const Kind = enum(u8) { record, image_size, match, width, height, width_diff, height_diff, column, row, same_column, same_row, new_column, new_row, comment_length, comment_byte, dict_size };

    pub fn init(gpa: std.mem.Allocator) !Jb2 {
        return .{ .e = try .init(gpa), .trees = .init(gpa) };
    }

    pub fn deinit(j: *Jb2) void {
        j.e.deinit();
        j.trees.deinit();
    }

    /// `v` in `low..high`, through the kind's tree: each node by its path from the root.
    pub fn num(j: *Jb2, kind: Kind, low_in: i32, high_in: i32, v_in: i32) !void {
        var low = low_in;
        var high = high_in;
        var v = v_in;
        var cutoff: i32 = 0;
        var phase: u2 = 1;
        var range: i32 = -1;
        var path: u64 = 1;
        while (range != 1) {
            const decision: u1 = @intFromBool(v >= cutoff);
            if (low < cutoff and high >= cutoff) {
                const g = try j.trees.getOrPut(@as(u64, @backingInt(kind)) << 56 | path);
                if (!g.found_existing) g.value_ptr.* = 0;
                try j.e.encode(g.value_ptr, decision);
            }
            path = path << 1 | decision;
            switch (phase) {
                1 => {
                    if (decision == 0) {
                        const t = -low - 1;
                        low = -high - 1;
                        high = t;
                        v = -v - 1;
                    }
                    phase = 2;
                    cutoff = 1;
                },
                2 => if (decision == 0) {
                    phase = 3;
                    range = @divTrunc(cutoff + 1, 2);
                    if (range == 1) cutoff = 0 else cutoff -= @divTrunc(range, 2);
                } else {
                    cutoff = 2 * cutoff + 1;
                },
                3 => {
                    range = @divTrunc(range, 2);
                    if (range != 1) {
                        if (decision == 0) cutoff -= @divTrunc(range, 2) else cutoff += @divTrunc(range, 2);
                    } else if (decision == 0) cutoff -= 1;
                },
                0 => unreachable,
            }
        }
    }

    pub fn start(j: *Jb2, w: i32, h: i32) !void {
        try j.num(.record, 0, 11, 0);
        try j.num(.image_size, 0, 262142, w);
        try j.num(.image_size, 0, 262142, h);
        try j.e.encode(&j.flag, 0);
    }

    pub fn record(j: *Jb2, t: i32) !void {
        try j.num(.record, 0, 11, t);
    }

    /// A shape's size and pixels, coded directly.
    pub fn shape(j: *Jb2, s: Shape) !void {
        try j.num(.width, 0, 262142, @intCast(s.w));
        try j.num(.height, 0, 262142, @intCast(s.h));
        const at = struct {
            fn at(sh: Shape, x: i64, y: i64) u32 {
                if (x < 0 or y < 0 or x >= sh.w or y >= sh.h) return 0;
                return sh.px[@as(usize, @intCast(y)) * sh.w + @as(usize, @intCast(x))];
            }
        }.at;
        for (0..s.h) |yu| for (0..s.w) |xu| {
            const x: i64 = @intCast(xu);
            const y: i64 = @intCast(yu);
            var cx: u32 = 0;
            const pts = [_][2]i64{ .{ -1, -2 }, .{ 0, -2 }, .{ 1, -2 }, .{ -2, -1 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ 2, -1 }, .{ -2, 0 }, .{ -1, 0 } };
            for (pts) |p| cx = cx << 1 | at(s, x + p[0], y + p[1]);
            try j.e.encode(&j.direct[cx], @intCast(s.px[yu * s.w + xu]));
        };
    }

    /// A placement on a new line: `dx` from the first symbol's left, `dy` from its bottom (rows up) to the top.
    pub fn newLine(j: *Jb2, dx: i32, dy: i32) !void {
        try j.e.encode(&j.offset_type, 1);
        try j.num(.new_column, -262143, 262142, dx);
        try j.num(.new_row, -262143, 262142, dy);
    }

    pub fn sameLine(j: *Jb2, dx: i32, dy: i32) !void {
        try j.e.encode(&j.offset_type, 0);
        try j.num(.same_column, -262143, 262142, dx);
        try j.num(.same_row, -262143, 262142, dy);
    }

    pub fn finish(j: *Jb2) ![]u8 {
        return j.e.finish();
    }
};

/// A ddjvu reference: P4 (bilevel), P5 (gray) or P6 (colour), as opaque 0xffRRGGBB pixels, rows top first.
pub const Ref = struct {
    w: u32,
    h: u32,
    px: []u32,

    pub fn deinit(r: Ref, gpa: std.mem.Allocator) void {
        gpa.free(r.px);
    }
};

pub fn ref(gpa: std.mem.Allocator, b: []const u8) !Ref {
    var it = std.mem.tokenizeAny(u8, b, " \n");
    const magic = it.next().?;
    const w = try std.fmt.parseInt(u32, it.next().?, 10);
    const h = try std.fmt.parseInt(u32, it.next().?, 10);
    if (!std.mem.eql(u8, magic, "P4")) _ = it.next(); // maxval
    const body = b[it.index + 1 ..];
    const px = try gpa.alloc(u32, @as(usize, w) * h);
    for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        px[i] = if (std.mem.eql(u8, magic, "P4")) blk: {
            const stride = (w + 7) / 8;
            const black = (body[y * stride + x / 8] >> @intCast(7 - x % 8)) & 1;
            break :blk if (black == 1) 0xff000000 else 0xffffffff;
        } else if (std.mem.eql(u8, magic, "P5")) 0xff000000 | @as(u32, body[i]) * 0x010101 else 0xff000000 | @as(u32, body[i * 3]) << 16 | @as(u32, body[i * 3 + 1]) << 8 | body[i * 3 + 2];
    };
    return .{ .w = w, .h = h, .px = px };
}

/// The largest difference of any channel between `px` and the reference's, and how many pixels differ.
pub fn compare(r: Ref, px: []const u32) struct { worst: u32, differ: usize } {
    var worst: u32 = 0;
    var differ: usize = 0;
    for (r.px, px) |a, b| {
        var any = false;
        inline for (.{ 16, 8, 0 }) |sh| {
            const d: u32 = @abs(@as(i32, @intCast((a >> sh) & 255)) - @as(i32, @intCast((b >> sh) & 255)));
            worst = @max(worst, d);
            any = any or d != 0;
        }
        differ += @intFromBool(any);
    }
    return .{ .worst = worst, .differ = differ };
}
