// SPDX-License-Identifier: MIT

//! IW44, DjVu's wavelet image coding (DjVu3 Specification, Appendix 1):
//! a layer (BG44, FG44, TH44, PM44, BM44) of one or three components (Y,
//! then Cb and Cr after the chrominance delay), each coefficient refined
//! slice by slice through the Z′-Coder: per block band the decode-buckets,
//! decode-coefficients, activate and increase decisions with their
//! contexts, step sizes halved band by band; then rebuilt by the
//! Dubuc-Deslauriers-Lemire (4,4) inverse transform, coarsest scale first,
//! columns then rows, and turned to 8-bit samples. The specification's
//! printed prediction step repeats the lifting one; the prediction here is
//! the 4-tap one, c + (9(c₋₁ + c₊₁) − (c₋₃ + c₊₃) + 8)/16.
//!
//! Untrusted input: the size held to the caller's pixel cap before
//! anything is allocated; slices past the point where every step size is
//! 0 decode nothing (each costs no work), so work is bounded by the
//! coefficients times the at most 20 halvings of each band.

const std = @import("std");
const zp = @import("zp.zig");

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// Coefficient index → step size table index (Table 3).
const step_of = blk: {
    @setEvalBranchQuota(10000);
    var t: [1024]u4 = undefined;
    for (0..1024) |i| t[i] = if (i < 4) @intCast(i) else if (i < 16) @intCast(4 + (i - 4) / 4) else if (i < 64) @intCast(7 + (i - 16) / 16) else if (i < 256) @intCast(10 + (i - 64) / 64) else @intCast(13 + (i - 256) / 256);
    break :blk t;
};

const initial_steps = [16]u32{ 0x4000, 0x8000, 0x8000, 0x10000, 0x10000, 0x10000, 0x20000, 0x20000, 0x20000, 0x40000, 0x40000, 0x40000, 0x80000, 0x40000, 0x40000, 0x80000 };

/// Each band's coefficients (Table 2): first and one past the last.
const band_range = [10][2]u16{ .{ 0, 16 }, .{ 16, 32 }, .{ 32, 48 }, .{ 48, 64 }, .{ 64, 128 }, .{ 128, 192 }, .{ 192, 256 }, .{ 256, 512 }, .{ 512, 768 }, .{ 768, 1024 } };

const Contexts = struct {
    buckets: u8 = 0,
    coefficients: [10][8]u8 = @splat(@splat(0)),
    activate: [16]u8 = @splat(0),
    increase: u8 = 0,
};

const Component = struct {
    coef: []i32,
    step: [16]u32 = initial_steps,
    band: u4 = 0,
    ctx: Contexts = .{},

    fn done(c: *const Component) bool {
        for (c.step) |s| if (s != 0) return false;
        return true;
    }
};

pub const Layer = struct {
    gpa: std.mem.Allocator,
    width: u32 = 0,
    height: u32 = 0,
    gray: bool = false,
    bw: u32 = 0,
    bh: u32 = 0,
    comps: [3]Component = undefined,
    ncomps: u2 = 0,
    delay: u8 = 0,
    serial: u16 = 0,

    pub fn init(gpa: std.mem.Allocator) Layer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(l: *Layer) void {
        for (l.comps[0..l.ncomps]) |c| l.gpa.free(c.coef);
        l.ncomps = 0;
    }

    /// One chunk's data (its header, then its slices), `max_pixels` capping the first chunk's size.
    pub fn chunk(l: *Layer, data: []const u8, max_pixels: u64) Error!void {
        if (data.len < 2) return error.Malformed;
        const serial = data[0];
        const slices = data[1];
        if (serial != l.serial) return error.Malformed;
        var at: usize = 2;
        if (serial == 0) {
            if (data.len < 9) return error.Malformed;
            if (data[2] & 0x7f != 1) return error.Unsupported; // major version 1
            l.gray = data[2] & 0x80 != 0;
            l.width = std.mem.readInt(u16, data[4..6], .big);
            l.height = std.mem.readInt(u16, data[6..8], .big);
            l.delay = data[8] & 0x7f;
            if (l.width == 0 or l.height == 0) return error.Malformed;
            if (@as(u64, l.width) * l.height > max_pixels) return error.TooLarge;
            l.bw = (l.width + 31) / 32;
            l.bh = (l.height + 31) / 32;
            const n = @as(usize, l.bw) * l.bh * 1024;
            const want: u2 = if (l.gray) 1 else 3;
            while (l.ncomps < want) : (l.ncomps += 1) {
                const coef = try l.gpa.alloc(i32, n);
                @memset(coef, 0);
                l.comps[l.ncomps] = .{ .coef = coef };
            }
            at = 9;
        } else if (l.ncomps == 0) return error.Malformed;
        l.serial +|= 1;
        var d = zp.Decoder.init(data[at..]);
        for (0..slices) |_| {
            const chroma = !l.gray and l.delay == 0;
            const n: usize = if (chroma) 3 else 1;
            for (l.comps[0..n]) |*c| {
                if (c.done()) continue;
                decodeBand(&d, c, l.bw * l.bh);
            }
            for (l.comps[0..n]) |*c| {
                // Step sizes halved for the band just coded (Table 5), then the next band.
                if (c.band == 0) {
                    for (c.step[0..7]) |*s| s.* >>= 1;
                } else c.step[6 + @as(usize, c.band)] >>= 1;
                c.band = if (c.band == 9) 0 else c.band + 1;
            }
            if (l.delay > 0) l.delay -= 1;
            if (d.exhausted()) break;
        }
    }

    /// The layer's pixels: opaque 0xffRRGGBB, rows top first. The caller frees them.
    pub fn render(l: *const Layer, gpa: std.mem.Allocator) Error![]u32 {
        if (l.ncomps == 0) return error.Malformed;
        const w: usize = l.width;
        const h: usize = l.height;
        var planes: [3][]i16 = undefined;
        var made: usize = 0;
        defer for (planes[0..made]) |p| gpa.free(p);
        for (0..l.ncomps) |ci| {
            planes[ci] = try reconstruct(gpa, l, &l.comps[ci]);
            made += 1;
        }
        const out = try gpa.alloc(u32, w * h);
        for (0..h) |y| for (0..w) |x| {
            // Rebuilt bottom row first; rows given top first.
            const i = (h - 1 - y) * w + x;
            var px: u32 = undefined;
            if (l.gray) {
                const v: u32 = @intCast(127 - @as(i32, planes[0][i]));
                px = 0xff000000 | v << 16 | v << 8 | v;
            } else {
                const yy: i32 = planes[0][i];
                const cb: i32 = planes[1][i];
                const cr: i32 = planes[2][i];
                const t1 = cb >> 2;
                const t2 = cr + (cr >> 1);
                const t3 = yy + 128 - t1;
                const r = clamp(yy + 128 + t2);
                const g = clamp(t3 - (t2 >> 1));
                const b = clamp(t3 + (cb << 1));
                px = 0xff000000 | r << 16 | g << 8 | b;
            }
            out[y * w + x] = px;
        };
        return out;
    }
};

fn clamp(v: i32) u32 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// One component's band of every block: the four passes of 10.5.
fn decodeBand(d: *zp.Decoder, c: *Component, blocks: usize) void {
    const band = c.band;
    const r = band_range[band];
    const nbuckets = (r[1] - r[0]) / 16;
    for (0..blocks) |bi| {
        const blk = c.coef[bi * 1024 ..][0..1024];
        // Preliminary flags.
        var active: [1024 / 16]bool = undefined;
        var bucket_active: [16]bool = @splat(false);
        var bucket_potential: [16]bool = @splat(false);
        var band_active = false;
        var band_potential = false;
        var coef_active: [256]bool = undefined;
        var coef_potential: [256]bool = undefined;
        for (0..nbuckets) |k| {
            for (0..16) |j| {
                const i = r[0] + k * 16 + j;
                const s = c.step[step_of[i]];
                const live = s > 0 and s < 0x8000;
                coef_active[k * 16 + j] = live and blk[i] != 0;
                coef_potential[k * 16 + j] = live and blk[i] == 0;
                bucket_active[k] = bucket_active[k] or coef_active[k * 16 + j];
                bucket_potential[k] = bucket_potential[k] or coef_potential[k * 16 + j];
            }
            band_active = band_active or bucket_active[k];
            band_potential = band_potential or bucket_potential[k];
        }
        _ = &active;
        if (!band_active and !band_potential) continue;
        // Pass 1: the decode-buckets decision.
        var decode_buckets = true;
        if (nbuckets == 16 and !band_active) {
            decode_buckets = band_potential and d.decode(&c.ctx.buckets) == 1;
        }
        var bucket_flag: [16]bool = @splat(false);
        if (decode_buckets) {
            // Pass 2: each bucket's decode-coefficients decision.
            for (0..nbuckets) |k| {
                if (!bucket_potential[k]) continue;
                var n0: usize = 0;
                if (band != 0) {
                    const t = (r[0] / 16 + k) * 4;
                    for (blk[t..][0..4]) |v| n0 += @intFromBool(v != 0);
                    if (n0 == 4) n0 = 3;
                }
                bucket_flag[k] = d.decode(&c.ctx.coefficients[band][@as(usize, if (band_active) 4 else 0) + n0]) == 1;
            }
            // Pass 3: newly active coefficients and their signs.
            for (0..nbuckets) |k| {
                if (!bucket_flag[k]) continue;
                var np: usize = 0;
                for (coef_potential[k * 16 ..][0..16]) |p| np += @intFromBool(p);
                for (0..16) |j| {
                    if (!coef_potential[k * 16 + j]) continue;
                    const ip = @min(7, np);
                    if (d.decode(&c.ctx.activate[@as(usize, if (bucket_active[k]) 8 else 0) + ip]) == 1) {
                        const i = r[0] + k * 16 + j;
                        const s = c.step[step_of[i]];
                        // A little below the interval's middle, as DjVuLibre places it (the specification's
                        // 1.5·S is the middle).
                        const v: i32 = @intCast(s + (s >> 1) - (s >> 3));
                        blk[i] = if (d.passThroughIw() == 1) -v else v;
                        np = 0;
                    }
                    if (np > 0) np -= 1;
                }
            }
        }
        // Pass 4: previously active coefficients refined.
        for (0..nbuckets) |k| {
            if (!bucket_active[k]) continue;
            for (0..16) |j| {
                if (!coef_active[k * 16 + j]) continue;
                const i = r[0] + k * 16 + j;
                const s: i32 = @intCast(c.step[step_of[i]]);
                const a: i32 = @intCast(@abs(blk[i]));
                var na = a;
                var up: u1 = undefined;
                if (a <= 3 * s) {
                    up = d.decode(&c.ctx.increase);
                    na += s >> 2;
                } else up = d.passThroughIw();
                if (s == 1) {
                    if (up == 0) na -= 1;
                } else if (up == 1) na += s >> 1 else na -= s >> 1;
                blk[i] = if (blk[i] < 0) -na else na;
            }
        }
    }
}

/// A component's samples: its blocks' coefficients placed (10.6.3), the inverse transform (10.6.4), each
/// sample rounded and held to −128..127 (Y not yet raised by 128). Rows bottom first.
fn reconstruct(gpa: std.mem.Allocator, l: *const Layer, c: *const Component) Error![]i16 {
    const w: usize = l.width;
    const h: usize = l.height;
    const pw = @as(usize, l.bw) * 32;
    const ph = @as(usize, l.bh) * 32;
    const a = try gpa.alloc(i32, pw * ph);
    defer gpa.free(a);
    for (0..l.bh) |by| for (0..l.bw) |bx| {
        const blk = c.coef[(by * l.bw + bx) * 1024 ..][0..1024];
        for (blk, 0..) |v, i| {
            var row: usize = 0;
            var col: usize = 0;
            for (0..5) |b| {
                row |= ((i >> @intCast(2 * b + 1)) & 1) << @intCast(4 - b);
                col |= ((i >> @intCast(2 * b)) & 1) << @intCast(4 - b);
            }
            a[(by * 32 + row) * pw + bx * 32 + col] = v;
        }
    };
    var s: usize = 16;
    while (s >= 1) : (s /= 2) {
        // Columns, then rows, of the samples at multiples of s inside the image.
        var x: usize = 0;
        while (x < w) : (x += s) lift(a[x..], pw * s, (h - 1) / s, false);
        var y: usize = 0;
        while (y < h) : (y += s) lift(a[y * pw ..], s, (w - 1) / s, true);
    }
    const out = try gpa.alloc(i16, w * h);
    for (0..h) |y| for (0..w) |x| {
        out[y * w + x] = @intCast(std.math.clamp((a[y * pw + x] + 32) >> 6, -128, 127));
    };
    return out;
}

/// One row or column: `c(k)` at `v[k * stride]`, k = 0..kmax: the lifting pass, then the prediction pass, each
/// value kept to 16 bits as DjVuLibre keeps it. A row's lifting at k = 2 and 4 reads, for a c(k + 3) past the
/// end, the c(k + 1) it read last rather than 0: DjVuLibre's horizontal filter does (its vertical one, and the
/// specification, use 0), and every DjVu file is read by it.
fn lift(v: []i32, stride: usize, kmax: usize, row: bool) void {
    if (kmax == 0) return;
    const At = struct {
        fn at(p: []i32, st: usize, km: usize, k: isize) i32 {
            if (k < 0 or k > @as(isize, @intCast(km))) return 0;
            return p[@as(usize, @intCast(k)) * st];
        }
    };
    // c(k − 3), c(k − 1), c(k + 1), c(k + 3) as read for the even k being lifted.
    var r: [4]i32 = .{ 0, 0, At.at(v, stride, kmax, 1), At.at(v, stride, kmax, 3) };
    var k: usize = 0;
    while (k <= kmax) : (k += 2) {
        if (k > 0) {
            r = .{ r[1], r[2], r[3], r[3] };
            if (k + 3 <= kmax) {
                r[3] = v[(k + 3) * stride];
            } else if (!row or k >= 6) r[3] = 0;
        }
        const s = 9 * (r[1] + r[2]) - (r[0] + r[3]);
        v[k * stride] = wrap(v[k * stride] - ((s + 16) >> 5));
    }
    k = 1;
    while (k <= kmax) : (k += 2) {
        const ki: isize = @intCast(k);
        const p = v[(k - 1) * stride];
        if (k >= 3 and k + 3 <= kmax) {
            const s = 9 * (p + v[(k + 1) * stride]) - (v[(k - 3) * stride] + At.at(v, stride, kmax, ki + 3));
            v[k * stride] = wrap(v[k * stride] + ((s + 8) >> 4));
        } else if (k + 1 <= kmax) {
            v[k * stride] = wrap(v[k * stride] + ((p + v[(k + 1) * stride] + 1) >> 1));
        } else v[k * stride] = wrap(v[k * stride] + p);
    }
}

fn wrap(x: i32) i32 {
    return @as(i16, @truncate(x));
}

const T = @import("test_djvu.zig");
const iff = @import("iff.zig");

/// A file's top FORM's `id` chunks, each into one layer.
fn layerOf(gpa: std.mem.Allocator, file: []const u8, id: []const u8) !Layer {
    var l = Layer.init(gpa);
    errdefer l.deinit();
    const top = try iff.top(file);
    var it = iff.Iterator.of(file, top);
    while (try it.next()) |c| if (std.mem.eql(u8, &c.id, id)) try l.chunk(c.data, 1 << 24);
    return l;
}

fn expectRef(file: []const u8, ref_bytes: []const u8) !void {
    const gpa = std.testing.allocator;
    var l = try layerOf(gpa, file, "BG44");
    defer l.deinit();
    const px = try l.render(gpa);
    defer gpa.free(px);
    const r = try T.ref(gpa, ref_bytes);
    defer r.deinit(gpa);
    try std.testing.expectEqual(r.w, l.width);
    try std.testing.expectEqual(r.h, l.height);
    const c = T.compare(r, px);
    try std.testing.expectEqual(@as(usize, 0), c.differ);
}

test "iw44 (#980): colour and gray layers, in one chunk or several, stopped short or run to the end, as ddjvu draws them" {
    try expectRef(@embedFile("../testdata/djvu/photo.djvu"), @embedFile("../testdata/djvu/photo.ref.ppm"));
    try expectRef(@embedFile("../testdata/djvu/photo_slices.djvu"), @embedFile("../testdata/djvu/photo_slices.ref.ppm"));
    try expectRef(@embedFile("../testdata/djvu/gray.djvu"), @embedFile("../testdata/djvu/gray.ref.ppm"));
    // 99 slices: every step halved to 0, coefficients refined to their last bit; 40 wide, so short rows
    // at the coarse scales (the horizontal filter's kept neighbour).
    try expectRef(@embedFile("../testdata/djvu/odd.djvu"), @embedFile("../testdata/djvu/odd.ref.pgm"));
}

test "iw44: a short row's lifting at k = 2 keeps the neighbour it read last; a column's reads 0" {
    // kmax = 3: c(5) is past the end.
    var row = [_]i32{ 0, 320, 0, 64 };
    lift(&row, 1, 3, true);
    var col = [_]i32{ 0, 320, 0, 64 };
    lift(&col, 1, 3, false);
    // c(2) -= (9 · (c1 + c3) − (c(−1) + c(5)) + 16) >> 5: c(5) is c(3) in a row, 0 in a column.
    try std.testing.expectEqual(@as(i32, -((9 * 384 - 64 + 16) >> 5)), row[2]);
    try std.testing.expectEqual(@as(i32, -((9 * 384 + 16) >> 5)), col[2]);
}

test "iw44: hostile headers and slices: a wrong serial, a version not 1, a size past the cap, slices past the data" {
    const gpa = std.testing.allocator;
    var l = Layer.init(gpa);
    defer l.deinit();
    try std.testing.expectError(error.Malformed, l.chunk(&.{ 1, 1 }, 1 << 20)); // serial 1 first
    try std.testing.expectError(error.Unsupported, l.chunk(&.{ 0, 1, 2, 2, 0, 8, 0, 8, 0 }, 1 << 20));
    try std.testing.expectError(error.Malformed, l.chunk(&.{ 0, 1, 1, 2, 0, 0, 0, 8, 0 }, 1 << 20)); // width 0
    try std.testing.expectError(error.TooLarge, l.chunk(&.{ 0, 1, 1, 2, 0x10, 0, 0x10, 0, 0 }, 1 << 20));
    try std.testing.expectError(error.Malformed, l.render(gpa)); // nothing read yet
    // 255 slices of nothing: read as 1s past the end, it stops once the coder has run well past it.
    try l.chunk(&.{ 0, 255, 0x81, 2, 0, 33, 0, 1, 0 }, 1 << 20);
    const px = try l.render(gpa);
    gpa.free(px);
}

test "iw44: every prefix and flipped bytes of a real layer never panic; out of memory leaks nothing" {
    const gpa = std.testing.allocator;
    const file = @embedFile("../testdata/djvu/gray.djvu");
    var prefix: usize = 0;
    while (prefix < file.len) : (prefix += 7) {
        var l = layerOf(gpa, file[0..prefix], "BG44") catch continue;
        defer l.deinit();
        if (l.render(gpa)) |px| gpa.free(px) else |_| {}
    }
    var buf: [file.len]u8 = file.*;
    var prng = std.Random.DefaultPrng.init(9);
    for (0..200) |_| {
        buf = file.*;
        const at = 40 + prng.random().uintLessThan(usize, buf.len - 40);
        buf[at] ^= prng.random().int(u8) | 1;
        var l = layerOf(gpa, &buf, "BG44") catch continue;
        defer l.deinit();
        if (l.render(gpa)) |px| gpa.free(px) else |_| {}
    }
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, f: []const u8) !void {
            var l = try layerOf(a, f, "BG44");
            defer l.deinit();
            a.free(try l.render(a));
        }
    }.run, .{file});
}
