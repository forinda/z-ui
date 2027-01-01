// SPDX-License-Identifier: MIT

//! AV1's film grain synthesis (§7.18.3): grain made by an
//! auto-regressive filter over Gaussian noise, scaled by each sample's
//! intensity through a piecewise linear table and laid over a shown
//! frame's copy in 32-row stripes of 32 × 32 blocks, their seams blended
//! when overlap is asked. The reference frames never carry it.

const std = @import("std");
const t = @import("tables.zig");
const obu = @import("obu.zig");
const filter = @import("filter.zig");

pub const Picture = filter.Picture;

fn round2(x: i32, n: u5) i32 {
    if (n == 0) return x;
    return (x + (@as(i32, 1) << (n - 1))) >> n;
}

const Rng = struct {
    r: u16,
    fn next(g: *Rng, nbits: u5) u32 {
        const r: u32 = g.r;
        const bit = ((r >> 0) ^ (r >> 1) ^ (r >> 3) ^ (r >> 12)) & 1;
        const nr = (r >> 1) | (bit << 15);
        g.r = @intCast(nr);
        return (nr >> @intCast(16 - @as(u32, nbits))) & ((@as(u32, 1) << nbits) - 1);
    }
};

const Grains = struct {
    luma: [73][82]i32,
    cb: [73][82]i32,
    cr: [73][82]i32,
};

/// The generate grain process (§7.18.3.3).
fn generate(g: *const obu.Grain, bd: u5, sx: u1, sy: u1, mono: bool, min: i32, max: i32, out: *Grains) void {
    var rng: Rng = .{ .r = g.seed };
    const shift: u5 = @intCast(12 - @as(i32, bd) + g.grain_scale_shift);
    for (0..73) |y| for (0..82) |x| {
        const v: i32 = if (g.num_y_points > 0) t.Gaussian_Sequence[rng.next(11)] else 0;
        out.luma[y][x] = round2(v, shift);
    };
    const ar_shift: u5 = @as(u5, g.ar_coeff_shift_minus_6) + 6;
    const lag: i32 = g.ar_coeff_lag;
    for (3..73) |y| for (3..82 - 3) |x| {
        var s: i32 = 0;
        var pos: usize = 0;
        var dr: i32 = -lag;
        outer: while (dr <= 0) : (dr += 1) {
            var dc: i32 = -lag;
            while (dc <= lag) : (dc += 1) {
                if (dr == 0 and dc == 0) break :outer;
                const c: i32 = @as(i32, g.ar_coeffs_y_plus_128[pos]) - 128;
                s += out.luma[@intCast(@as(i32, @intCast(y)) + dr)][@intCast(@as(i32, @intCast(x)) + dc)] * c;
                pos += 1;
            }
        }
        out.luma[y][x] = std.math.clamp(out.luma[y][x] + round2(s, ar_shift), min, max);
    };
    if (mono) return;
    const cw: usize = if (sx == 1) 44 else 82;
    const ch: usize = if (sy == 1) 38 else 73;
    rng.r = g.seed ^ 0xb524;
    for (0..ch) |y| for (0..cw) |x| {
        const v: i32 = if (g.num_cb_points > 0 or g.chroma_scaling_from_luma) t.Gaussian_Sequence[rng.next(11)] else 0;
        out.cb[y][x] = round2(v, shift);
    };
    rng.r = g.seed ^ 0x49d8;
    for (0..ch) |y| for (0..cw) |x| {
        const v: i32 = if (g.num_cr_points > 0 or g.chroma_scaling_from_luma) t.Gaussian_Sequence[rng.next(11)] else 0;
        out.cr[y][x] = round2(v, shift);
    };
    for (3..ch) |y| for (3..cw - 3) |x| {
        var s0: i32 = 0;
        var s1: i32 = 0;
        var pos: usize = 0;
        var dr: i32 = -lag;
        outer: while (dr <= 0) : (dr += 1) {
            var dc: i32 = -lag;
            while (dc <= lag) : (dc += 1) {
                const c0: i32 = @as(i32, g.ar_coeffs_cb_plus_128[pos]) - 128;
                const c1: i32 = @as(i32, g.ar_coeffs_cr_plus_128[pos]) - 128;
                if (dr == 0 and dc == 0) {
                    if (g.num_y_points > 0) {
                        var luma: i32 = 0;
                        const lx = ((x - 3) << sx) + 3;
                        const ly = ((y - 3) << sy) + 3;
                        for (0..@as(usize, sy) + 1) |i| for (0..@as(usize, sx) + 1) |j| {
                            luma += out.luma[ly + i][lx + j];
                        };
                        luma = round2(luma, @as(u5, sx) + sy);
                        s0 += luma * c0;
                        s1 += luma * c1;
                    }
                    break :outer;
                }
                const yy: usize = @intCast(@as(i32, @intCast(y)) + dr);
                const xx: usize = @intCast(@as(i32, @intCast(x)) + dc);
                s0 += out.cb[yy][xx] * c0;
                s1 += out.cr[yy][xx] * c1;
                pos += 1;
            }
        }
        out.cb[y][x] = std.math.clamp(out.cb[y][x] + round2(s0, ar_shift), min, max);
        out.cr[y][x] = std.math.clamp(out.cr[y][x] + round2(s1, ar_shift), min, max);
    };
}

/// The scaling lookup initialization process (§7.18.3.4).
fn scalingLut(g: *const obu.Grain, plane: usize, out: *[256]i32) void {
    const from_y = plane == 0 or g.chroma_scaling_from_luma;
    const n: usize = if (from_y) g.num_y_points else if (plane == 1) g.num_cb_points else g.num_cr_points;
    const xs: []const u8 = if (from_y) &g.point_y_value else if (plane == 1) &g.point_cb_value else &g.point_cr_value;
    const ys: []const u8 = if (from_y) &g.point_y_scaling else if (plane == 1) &g.point_cb_scaling else &g.point_cr_scaling;
    if (n == 0) {
        @memset(out, 0);
        return;
    }
    for (0..xs[0]) |x| out[x] = ys[0];
    for (0..n - 1) |i| {
        const dy: i32 = @as(i32, ys[i + 1]) - ys[i];
        const dx: i32 = @as(i32, xs[i + 1]) - xs[i];
        // Points must rise (§6.8.20); ones that don't add nothing.
        if (dx <= 0) continue;
        const delta = dy * @divTrunc(65536 + (dx >> 1), dx);
        for (0..@intCast(dx)) |x| {
            const at = @as(usize, xs[i]) + x;
            if (at < 256) out[at] = ys[i] + ((@as(i32, @intCast(x)) * delta + 32768) >> 16);
        }
    }
    for (xs[n - 1]..256) |x| out[x] = ys[n - 1];
}

fn scaleLut(lut: *const [256]i32, bd: u5, index: i32) i32 {
    const shift: u5 = bd - 8;
    const x: usize = @intCast(std.math.clamp(index >> shift, 0, 255));
    const rem = index - (@as(i32, @intCast(x)) << shift);
    if (bd == 8 or x == 255) return lut[x];
    const start = lut[x];
    const end = lut[x + 1];
    return start + round2((end - start) * rem, shift);
}

/// `pic` with its grain (§7.18.3), a copy of its own.
pub fn apply(gpa: std.mem.Allocator, pic: *const Picture, g: *const obu.Grain) !Picture {
    var out = pic.*;
    out.gpa = gpa;
    out.planes = .{ &.{}, &.{}, &.{} };
    errdefer out.deinit();
    for (0..pic.num_planes) |p| out.planes[p] = try gpa.dupe(u16, pic.planes[p]);
    const bd = pic.bit_depth;
    const sx = pic.sub_x;
    const sy = pic.sub_y;
    const w = pic.width[0];
    const h = pic.height[0];
    const np = pic.num_planes;
    const center: i32 = @as(i32, 128) << (bd - 8);
    const gmin = -center;
    const gmax = (@as(i32, 256) << (bd - 8)) - 1 - center;
    const grains = try gpa.create(Grains);
    defer gpa.destroy(grains);
    generate(g, bd, sx, sy, np == 1, gmin, gmax, grains);
    var luts: [3][256]i32 = undefined;
    for (0..np) |p| scalingLut(g, p, &luts[p]);

    // The noise stripes, then the noise image (§7.18.3.5).
    const stripes = ((h + 1) / 2 + 15) / 16;
    const sw = w + 48;
    const stripe = try gpa.alloc(i32, stripes * 3 * 34 * sw);
    defer gpa.free(stripe);
    @memset(stripe, 0);
    const S = struct {
        fn at(buf: []i32, sw_: usize, n: usize, p: usize, i: usize, x: usize) *i32 {
            return &buf[((n * 3 + p) * 34 + i) * sw_ + x];
        }
    };
    var num: usize = 0;
    var y: usize = 0;
    while (y < (h + 1) / 2) : (y += 16) {
        var rng: Rng = .{ .r = g.seed };
        rng.r ^= @intCast(((num * 37 + 178) & 255) << 8);
        rng.r ^= @intCast((num * 173 + 105) & 255);
        var x: usize = 0;
        while (x < (w + 1) / 2) : (x += 16) {
            const rand = rng.next(8);
            const ox: usize = rand >> 4;
            const oy: usize = rand & 15;
            for (0..np) |p| {
                const psx: u1 = if (p > 0) sx else 0;
                const psy: u1 = if (p > 0) sy else 0;
                const pox = if (psx == 1) 6 + ox else 9 + ox * 2;
                const poy = if (psy == 1) 6 + oy else 9 + oy * 2;
                const src = if (p == 0) &grains.luma else if (p == 1) &grains.cb else &grains.cr;
                for (0..(@as(usize, 34) >> psy)) |i| for (0..(@as(usize, 34) >> psx)) |j| {
                    var v = src[poy + i][pox + j];
                    if (psx == 0) {
                        const cell = S.at(stripe, sw, num, p, i, x * 2 + j);
                        if (j < 2 and g.overlap_flag and x > 0) {
                            const old = cell.*;
                            v = if (j == 0) old * 27 + v * 17 else old * 17 + v * 27;
                            v = std.math.clamp(round2(v, 5), gmin, gmax);
                        }
                        cell.* = v;
                    } else {
                        const cell = S.at(stripe, sw, num, p, i, x + j);
                        if (j == 0 and g.overlap_flag and x > 0) {
                            v = std.math.clamp(round2(cell.* * 23 + v * 22, 5), gmin, gmax);
                        }
                        cell.* = v;
                    }
                };
            }
        }
        num += 1;
    }
    var image: [3][]i32 = .{ &.{}, &.{}, &.{} };
    defer for (image) |im| gpa.free(im);
    for (0..np) |p| {
        const psx: u1 = if (p > 0) sx else 0;
        const psy: u1 = if (p > 0) sy else 0;
        const pw = (w + psx) >> psx;
        const ph = (h + psy) >> psy;
        image[p] = try gpa.alloc(i32, pw * ph);
        for (0..ph) |yy| {
            const n = yy >> @intCast(5 - @as(u3, psy));
            const i = yy - (n << @intCast(5 - @as(u3, psy)));
            for (0..pw) |xx| {
                var v = S.at(stripe, sw, @min(n, stripes - 1), p, i, xx).*;
                if (psy == 0) {
                    if (i < 2 and n > 0 and g.overlap_flag) {
                        const old = S.at(stripe, sw, n - 1, p, i + 32, xx).*;
                        v = if (i == 0) old * 27 + v * 17 else old * 17 + v * 27;
                        v = std.math.clamp(round2(v, 5), gmin, gmax);
                    }
                } else if (i < 1 and n > 0 and g.overlap_flag) {
                    const old = S.at(stripe, sw, n - 1, p, i + 16, xx).*;
                    v = std.math.clamp(round2(old * 23 + v * 22, 5), gmin, gmax);
                }
                image[p][yy * pw + xx] = v;
            }
        }
    }

    // Blended with the picture: chroma first, by the luma before its noise.
    const scale8: u5 = bd - 8;
    var min_v: i32 = 0;
    var max_luma: i32 = (@as(i32, 256) << scale8) - 1;
    var max_chroma = max_luma;
    if (g.clip_to_restricted_range) {
        min_v = @as(i32, 16) << scale8;
        max_luma = @as(i32, 235) << scale8;
        max_chroma = if (pic.matrix == t.MC_IDENTITY) max_luma else @as(i32, 240) << scale8;
    }
    const shift: u5 = @as(u5, g.grain_scaling_minus_8) + 8;
    const pix_max: i32 = (@as(i32, 1) << bd) - 1;
    if (np > 1) {
        const cw = (w + sx) >> sx;
        const chh = (h + sy) >> sy;
        for (0..chh) |yy| for (0..cw) |xx| {
            const lx = xx << sx;
            const ly = @min(yy << sy, h - 1);
            const lnx = @min(lx + 1, w - 1);
            const l0: i32 = pic.at(0, @min(lx, w - 1), ly);
            const avg: i32 = if (sx == 1) round2(l0 + pic.at(0, lnx, ly), 1) else l0;
            inline for (.{ 1, 2 }) |p| {
                const pts = if (p == 1) g.num_cb_points else g.num_cr_points;
                if (pts > 0 or g.chroma_scaling_from_luma) {
                    const orig: i32 = pic.at(p, xx, yy);
                    var merged = avg;
                    if (!g.chroma_scaling_from_luma) {
                        const lm: i32 = @as(i32, if (p == 1) g.cb_luma_mult else g.cr_luma_mult) - 128;
                        const m: i32 = @as(i32, if (p == 1) g.cb_mult else g.cr_mult) - 128;
                        const off: i32 = @as(i32, if (p == 1) g.cb_offset else g.cr_offset) - 256;
                        const combined = avg * lm + orig * m;
                        merged = std.math.clamp((combined >> 6) + (off << scale8), 0, pix_max);
                    }
                    const noise = round2(scaleLut(&luts[p], bd, merged) * image[p][yy * cw + xx], shift);
                    out.planes[p][yy * out.stride[p] + xx] = @intCast(std.math.clamp(orig + noise, min_v, max_chroma));
                }
            }
        };
    }
    if (g.num_y_points > 0) {
        for (0..h) |yy| for (0..w) |xx| {
            const orig: i32 = pic.at(0, xx, yy);
            const noise = round2(scaleLut(&luts[0], bd, orig) * image[0][yy * w + xx], shift);
            out.planes[0][yy * out.stride[0] + xx] = @intCast(std.math.clamp(orig + noise, min_v, max_luma));
        };
    }
    return out;
}

test "the grain's random numbers are §7.18.3.2's LFSR" {
    var r: Rng = .{ .r = 1 };
    // r = 1: bit = 1, r becomes 0x8000; the top 8 bits 0x80.
    try std.testing.expectEqual(@as(u32, 0x80), r.next(8));
}
