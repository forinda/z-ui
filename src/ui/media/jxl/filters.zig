// SPDX-License-Identifier: MIT

//! JPEG XL's restoration filters and colour (ISO/IEC 18181-1 Annex J,
//! Annex L): Gaborish (a 3×3 blur undoing the encoder's sharpening), the
//! edge-preserving filter (its three steps: 12 then 4 neighbours weighted
//! by the cross-shaped differences of their surroundings, then 4 by the
//! pixels alone, each block's sigma from its quantizer and sharpness),
//! every step over the whole frame mirrored at its edges, as libjxl's
//! render pipeline; then XYB to linear RGB through the opsin inverse
//! matrix, and the sRGB transfer.

const std = @import("std");
const frame = @import("frame.zig");

fn mirror(c: i64, n: i64) usize {
    var v = c;
    while (true) {
        if (v < 0) v = -v - 1 else if (v >= n) v = 2 * n - 1 - v else return @intCast(v);
    }
}

/// Gaborish over each plane (`w` × `h`), in place.
pub fn gaborish(arena: std.mem.Allocator, planes: [3][]f32, w: usize, h: usize, gab: frame.Gabor) std.mem.Allocator.Error!void {
    const src = try arena.alloc(f32, w * h);
    for (planes, 0..) |p, c| {
        const w1 = gab.weights[c][0];
        const w2 = gab.weights[c][1];
        const sum = 1 + 4 * w1 + 4 * w2;
        if (!(@abs(sum) > 1e-8) or !std.math.isFinite(sum)) continue;
        const k0 = 1 / sum;
        const k1 = w1 / sum;
        const k2 = w2 / sum;
        @memcpy(src, p);
        const iw: i64 = @intCast(w);
        const ih: i64 = @intCast(h);
        for (0..h) |y| {
            const yi: i64 = @intCast(y);
            const n = mirror(yi - 1, ih) * w;
            const l = y * w;
            const d = mirror(yi + 1, ih) * w;
            for (0..w) |x| {
                const xi: i64 = @intCast(x);
                const xl = mirror(xi - 1, iw);
                const xr = mirror(xi + 1, iw);
                p[l + x] = src[l + x] * k0 +
                    (src[n + x] + src[d + x] + src[l + xl] + src[l + xr]) * k1 +
                    (src[n + xl] + src[n + xr] + src[d + xl] + src[d + xr]) * k2;
            }
        }
    }
}

const Off = [2]i8;
const offsets12 = [12]Off{ .{ -2, 0 }, .{ -1, -1 }, .{ -1, 0 }, .{ -1, 1 }, .{ 0, -2 }, .{ 0, -1 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, -1 }, .{ 1, 0 }, .{ 1, 1 }, .{ 2, 0 } };
const offsets4 = [4]Off{ .{ -1, 0 }, .{ 0, -1 }, .{ 0, 1 }, .{ 1, 0 } };
const plus = [5]Off{ .{ 0, 0 }, .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } };

const k_min_sigma: f32 = -3.90625;

fn epfStep(src: [3][]const f32, dst: [3][]f32, w: usize, h: usize, sigma: []const f32, w8: usize, epf: frame.Epf, offs: []const Off, cross: bool, scale: f32) void {
    const iw: i64 = @intCast(w);
    const ih: i64 = @intCast(h);
    const sm = scale * 1.65;
    const bsm = sm * epf.border_sad_mul;
    for (0..h) |y| {
        const yi: i64 = @intCast(y);
        const row_border = y % 8 == 0 or y % 8 == 7;
        for (0..w) |x| {
            const xi: i64 = @intCast(x);
            const inv = sigma[(y / 8) * w8 + x / 8];
            const at = y * w + x;
            if (inv < k_min_sigma) {
                for (0..3) |c| dst[c][at] = src[c][at];
                continue;
            }
            const border = row_border or x % 8 == 0 or x % 8 == 7;
            const isig = inv * (if (border) bsm else sm);
            var wsum: f32 = 1;
            var acc: [3]f32 = .{ src[0][at], src[1][at], src[2][at] };
            for (offs) |o| {
                var sad: f32 = 0;
                for (0..3) |c| {
                    var d: f32 = 0;
                    if (cross) {
                        for (plus) |p| {
                            const ay = mirror(yi + p[0], ih);
                            const ax = mirror(xi + p[1], iw);
                            const by = mirror(yi + o[0] + p[0], ih);
                            const bx = mirror(xi + o[1] + p[1], iw);
                            d += @abs(src[c][ay * w + ax] - src[c][by * w + bx]);
                        }
                    } else {
                        const by = mirror(yi + o[0], ih);
                        const bx = mirror(xi + o[1], iw);
                        d = @abs(src[c][at] - src[c][by * w + bx]);
                    }
                    sad += d * epf.channel_scale[c];
                }
                const weight = @max(0, 1 + sad * isig);
                wsum += weight;
                const ny = mirror(yi + o[0], ih);
                const nx = mirror(xi + o[1], iw);
                for (0..3) |c| acc[c] += src[c][ny * w + nx] * weight;
            }
            for (0..3) |c| dst[c][at] = acc[c] / wsum;
        }
    }
}

/// The edge-preserving filter's steps `epf.iters` asks for, in place;
/// `sigma` 1/sigma per 8×8 block (`w8` wide), libjxl's.
pub fn edgePreserving(arena: std.mem.Allocator, planes: [3][]f32, w: usize, h: usize, sigma: []const f32, w8: usize, epf: frame.Epf) std.mem.Allocator.Error!void {
    if (epf.iters == 0) return;
    var tmp: [3][]f32 = undefined;
    for (&tmp) |*t| t.* = try arena.alloc(f32, w * h);
    var a = planes;
    var b = tmp;
    if (epf.iters >= 3) {
        epfStep(a, b, w, h, sigma, w8, epf, &offsets12, true, epf.pass0_sigma_scale);
        std.mem.swap([3][]f32, &a, &b);
    }
    epfStep(a, b, w, h, sigma, w8, epf, &offsets4, true, 1);
    std.mem.swap([3][]f32, &a, &b);
    if (epf.iters >= 2) {
        epfStep(a, b, w, h, sigma, w8, epf, &offsets4, false, epf.pass2_sigma_scale);
        std.mem.swap([3][]f32, &a, &b);
    }
    if (a[0].ptr != planes[0].ptr) for (0..3) |c| @memcpy(planes[c], a[c]);
}

/// XYB to sRGB-encoded RGB in place (0..1 nominal), through the opsin
/// inverse matrix, its biases and the intensity target.
pub fn xybToSrgb(planes: [3][]f32, opsin_inv: [3][3]f32, bias: [3]f32, intensity_target: f32) void {
    var cbrt_bias: [3]f32 = undefined;
    for (&cbrt_bias, bias) |*o, b| o.* = std.math.cbrt(b);
    const it = 255.0 / intensity_target;
    for (0..planes[0].len) |i| {
        const xv = planes[0][i];
        const yv = planes[1][i];
        const p = [3]f32{ yv + xv, yv - xv, planes[2][i] };
        var mixed: [3]f32 = undefined;
        for (0..3) |c| {
            const q = p[c] - cbrt_bias[c];
            mixed[c] = (q * q * q + bias[c]) * it;
        }
        for (0..3) |c| {
            const v = mixed[0] * opsin_inv[c][0] + mixed[1] * opsin_inv[c][1] + mixed[2] * opsin_inv[c][2];
            planes[c][i] = if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
        }
    }
}

const testing = std.testing;

test "jxl filters: Gaborish and the EPF keep a flat image flat" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var planes: [3][]f32 = undefined;
    for (&planes, 0..) |*p, c| {
        p.* = try a.alloc(f32, 20 * 12);
        @memset(p.*, @as(f32, @floatFromInt(c + 1)) * 0.1);
    }
    try gaborish(a, planes, 20, 12, .{});
    const sigma = try a.alloc(f32, 3 * 2);
    @memset(sigma, -1);
    try edgePreserving(a, planes, 20, 12, sigma, 3, .{ .iters = 3 });
    for (planes, 0..) |p, c| for (p) |v| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(c + 1)) * 0.1, v, 1e-5);
}

test "jxl filters: XYB of grey is grey" {
    // Y alone with X 0 and B = Y gives equal R, G, B.
    var xs = [_]f32{0};
    var ys = [_]f32{0.5};
    var bs = [_]f32{0.5};
    xybToSrgb(.{ &xs, &ys, &bs }, @import("headers.zig").Metadata.default_opsin_inv, .{ -0.0037930732552754493, -0.0037930732552754493, -0.0037930732552754493 }, 255);
    try testing.expectApproxEqAbs(xs[0], ys[0], 1e-3);
    try testing.expectApproxEqAbs(ys[0], bs[0], 1e-3);
}
