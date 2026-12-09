// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A CPU pixel buffer the software renderer draws into.
//!
//! Layout matches what Wayland (ARGB8888), Win32 DIBs and CoreGraphics
//! take directly: one u32 per pixel, 0xAARRGGBB, rows `stride` pixels
//! apart, color premultiplied by alpha (stored value = sRGB value × alpha).
//! A window frame's pixels wrap into a Bitmap without copying.
//!
//! Blending runs of pixels (`blendRow`: glyph masks, rasterized shapes,
//! translucent fills) goes 8 pixels at a time in `@Vector`s, with the
//! same integer arithmetic as one at a time, so the same pixels.

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;

const Bitmap = @This();

pixels: []u32,
width: i32,
height: i32,
/// Distance between rows, in pixels (>= width).
stride: usize,

/// Premultiplied ARGB8888 for an sRGB color.
pub fn pack(c: Color) u32 {
    return @as(u32, c.a) << 24 | @as(u32, mul(c.r, c.a)) << 16 | @as(u32, mul(c.g, c.a)) << 8 | mul(c.b, c.a);
}

/// Fills every pixel with `c` (no blending).
pub fn clear(b: *Bitmap, c: Color) void {
    const p = pack(c);
    for (0..@intCast(b.height)) |y| {
        const row = b.pixels[y * b.stride ..][0..@intCast(b.width)];
        @memset(row, p);
    }
}

/// The pixel at (`x`, `y`), which must be inside the bitmap.
pub fn get(b: *const Bitmap, x: i32, y: i32) u32 {
    return b.pixels[@as(usize, @intCast(y)) * b.stride + @as(usize, @intCast(x))];
}

/// Draws `c` over the pixel at (x, y) with `coverage` (0..255: how much of
/// the pixel the shape covers, from the rasterizer). Mixes in linear
/// light. Pixels outside the bitmap are ignored.
pub fn blend(b: *Bitmap, x: i32, y: i32, c: Color, coverage: u8) void {
    if (x < 0 or y < 0 or x >= b.width or y >= b.height) return;
    const p = &b.pixels[@as(usize, @intCast(y)) * b.stride + @as(usize, @intCast(x))];
    p.* = over(p.*, c, mul(c.a, coverage));
}

/// The part of the bitmap inside [x0, x1) × [y0, y1), clamped to its
/// bounds, as a bitmap sharing the same memory. Drawing into the view
/// cannot touch pixels outside it, which is how clipping works.
pub fn view(b: Bitmap, x0: i32, y0: i32, x1: i32, y1: i32) Bitmap {
    const cx0 = std.math.clamp(x0, 0, b.width);
    const cy0 = std.math.clamp(y0, 0, b.height);
    const cx1 = std.math.clamp(x1, cx0, b.width);
    const cy1 = std.math.clamp(y1, cy0, b.height);
    if (cx1 == cx0 or cy1 == cy0) return .{ .pixels = b.pixels[0..0], .width = 0, .height = 0, .stride = b.stride };
    const start = @as(usize, @intCast(cy0)) * b.stride + @as(usize, @intCast(cx0));
    return .{ .pixels = b.pixels[start..], .width = cx1 - cx0, .height = cy1 - cy0, .stride = b.stride };
}

/// Mixes the pixel at (x, y) back toward `before` (premultiplied, what
/// it held before something was drawn over it), keeping `coverage`
/// (0..255) of what was drawn: a soft clip's edge, as if it had been
/// drawn through that coverage. Mixes in linear light, weighted by
/// alpha. Pixels outside the bitmap are ignored.
pub fn mixBack(b: *Bitmap, x: i32, y: i32, before: u32, coverage: u8) void {
    if (coverage == 255 or x < 0 or y < 0 or x >= b.width or y >= b.height) return;
    const p = &b.pixels[@as(usize, @intCast(y)) * b.stride + @as(usize, @intCast(x))];
    if (coverage == 0) {
        p.* = before;
        return;
    }
    const now = p.*;
    if (now >> 24 == 255 and before >> 24 == 255) {
        // Both opaque, the common case: a plain mix in linear light.
        const k: u32 = coverage;
        p.* = 0xff000000 |
            @as(u32, mix(@truncate(now >> 16), @truncate(before >> 16), k, 255 - k)) << 16 |
            @as(u32, mix(@truncate(now >> 8), @truncate(before >> 8), k, 255 - k)) << 8 |
            mix(@truncate(now), @truncate(before), k, 255 - k);
        return;
    }
    const na: u64 = now >> 24;
    const ba: u64 = before >> 24;
    const nw = na * coverage; // each one's weight, alpha times its share
    const bw = ba * (255 - coverage);
    const oa = (nw + bw + 127) / 255;
    if (oa == 0) {
        p.* = 0;
        return;
    }
    var out: u32 = @intCast(oa << 24);
    inline for (.{ 16, 8, 0 }) |shift| {
        const l = (@as(u64, color.decode(straight(now, shift))) * nw + @as(u64, color.decode(straight(before, shift))) * bw + (nw + bw) / 2) / (nw + bw);
        out |= @as(u32, mul(color.encode(@intCast(l)), @intCast(oa))) << shift;
    }
    p.* = out;
}

/// One channel of a premultiplied pixel, un-premultiplied (0 when clear).
fn straight(px: u32, shift: comptime_int) u8 {
    const a: u32 = px >> 24;
    if (a == 0) return 0;
    return @intCast(@min(255, (((px >> shift) & 0xff) * 255 + a / 2) / a));
}

/// Source-over of one premultiplied ARGB pixel (an image's) at (x, y).
pub fn blendPremultiplied(b: *Bitmap, x: i32, y: i32, src: u32) void {
    const a: u8 = @intCast(src >> 24);
    if (a == 0 or x < 0 or y < 0 or x >= b.width or y >= b.height) return;
    if (a == 255) {
        b.pixels[@as(usize, @intCast(y)) * b.stride + @as(usize, @intCast(x))] = src;
        return;
    }
    // ponytail: un-premultiplies to reuse blend (loses a little precision
    // at low alpha); blend premultiplied directly if images need it.
    const un = struct {
        fn f(v: u32, alpha: u8) u8 {
            return @intCast(@min(255, ((v & 0xff) * 255 + alpha / 2) / alpha));
        }
    }.f;
    b.blend(x, y, .{ .r = un(src >> 16, a), .g = un(src >> 8, a), .b = un(src, a), .a = a }, 255);
}

/// Fills [x0, x1) × [y0, y1), clipped to the bitmap. Opaque colors are
/// stored directly, row by row; translucent ones are blended.
pub fn fillRect(b: *Bitmap, x0: i32, y0: i32, x1: i32, y1: i32, c: Color) void {
    const cx0: usize = @intCast(std.math.clamp(x0, 0, b.width));
    const cy0: usize = @intCast(std.math.clamp(y0, 0, b.height));
    const cx1: usize = @intCast(std.math.clamp(x1, @as(i32, @intCast(cx0)), b.width));
    const cy1: usize = @intCast(std.math.clamp(y1, @as(i32, @intCast(cy0)), b.height));
    if (c.a == 255) {
        const v = pack(c);
        for (cy0..cy1) |y| @memset(b.pixels[y * b.stride + cx0 .. y * b.stride + cx1], v);
        return;
    }
    for (cy0..cy1) |y| blendRow(b.pixels[y * b.stride + cx0 .. y * b.stride + cx1], null, c, null);
}

/// Draws a width × height coverage mask (a glyph) in color `c` with its
/// top-left at (x, y). Parts outside the bitmap are clipped.
pub fn blendMask(b: *Bitmap, x: i32, y: i32, width: usize, height: usize, mask: []const u8, c: Color) void {
    b.blendMaskRamp(x, y, width, height, mask, c, null);
}

/// `blendMask` with each coverage first looked up in `ramp` (a
/// `TextContrast` table; `null` uses it as it is): how glyphs are drawn.
pub fn blendMaskRamp(b: *Bitmap, x: i32, y: i32, width: usize, height: usize, mask: []const u8, c: Color, ramp_in: ?*const [256]u8) void {
    // Zero coverage paints nothing, whatever the ramp says (the built-in
    // ones say 0: no copy).
    var zeroed: [256]u8 = undefined;
    const ramp = if (ramp_in) |t| if (t[0] == 0) t else blk: {
        zeroed = t.*;
        zeroed[0] = 0;
        break :blk &zeroed;
    } else null;
    // The mask's rows and columns inside the bitmap, found once.
    const w: i64 = @intCast(width);
    const h: i64 = @intCast(height);
    const mx0: usize = @intCast(std.math.clamp(-@as(i64, x), 0, w));
    const my0: usize = @intCast(std.math.clamp(-@as(i64, y), 0, h));
    const mx1: usize = @intCast(std.math.clamp(@as(i64, b.width) - x, @as(i64, @intCast(mx0)), w));
    const my1: usize = @intCast(std.math.clamp(@as(i64, b.height) - y, @as(i64, @intCast(my0)), h));
    if (mx1 == mx0) return;
    for (my0..my1) |my| {
        const row = b.pixels[@as(usize, @intCast(y + @as(i32, @intCast(my)))) * b.stride + @as(usize, @intCast(x + @as(i32, @intCast(mx0)))) ..][0 .. mx1 - mx0];
        blendRow(row, mask[my * width + mx0 .. my * width + mx1], c, ramp);
    }
}

/// Draws `c` over each pixel of `row` with that pixel's coverage in
/// `cov` (looked up in `ramp` first when given; null `cov`: all
/// covered): what `blend` does to each, several pixels at a time.
/// `cov` is as long as `row`.
pub fn blendRow(row: []u32, cov: ?[]const u8, c: Color, ramp: ?*const [256]u8) void {
    var i: usize = 0;
    while (i + lanes <= row.len) : (i += lanes) {
        var a: Lanes = @splat(255);
        if (cov) |cv| inline for (0..lanes) |k| {
            a[k] = if (ramp) |t| t[cv[i + k]] else cv[i + k];
        };
        // a × c.a / 255, rounded, as `mul`.
        const t = a * @as(Lanes, @splat(c.a)) + @as(Lanes, @splat(128));
        overLanes(row[i..][0..lanes], c, (t + (t >> @splat(8))) >> @splat(8));
    }
    for (row[i..], i..) |*p, k| {
        const cv: u8 = if (cov) |cv| if (ramp) |t| t[cv[k]] else cv[k] else 255;
        p.* = over(p.*, c, mul(c.a, cv));
    }
}

/// Pixels `blendRow` works on at once.
const lanes = 8;
const Lanes = @Vector(lanes, u32);

/// `over` for `lanes` pixels, each with its own alpha. The common cases
/// (nothing drawn, all drawn, an opaque pixel under it) in vectors;
/// lanes over translucent pixels one at a time, as `over` does them.
fn overLanes(px: *[lanes]u32, c: Color, alpha: Lanes) void {
    const zero: Lanes = @splat(0);
    const full: Lanes = @splat(255);
    const none = alpha == zero;
    if (@reduce(.And, none)) return;
    const solid = pack(.{ .r = c.r, .g = c.g, .b = c.b });
    const all = alpha == full;
    if (@reduce(.And, all)) {
        px.* = @splat(solid);
        return;
    }
    const d: Lanes = px.*;
    const opaque_under = d >> @splat(24) == full;
    // Lanes the vector mix below is right for: an opaque pixel under it,
    // or an alpha it doesn't use.
    const mixed = @intFromBool(opaque_under) | @intFromBool(none) | @intFromBool(all);
    if (@reduce(.And, mixed == @as(@Vector(lanes, u1), @splat(1)))) {
        const inv = full - alpha;
        var out: Lanes = @splat(0xff000000);
        inline for (.{ 16, 8, 0 }, .{ c.r, c.g, c.b }) |shift, sc| {
            const ch = d >> @splat(shift) & full;
            var dl: Lanes = undefined;
            inline for (0..lanes) |k| dl[k] = color.decode(@intCast(ch[k]));
            const l = (@as(Lanes, @splat(color.decode(sc))) * alpha + dl * inv + @as(Lanes, @splat(127))) / full;
            var e: Lanes = undefined;
            inline for (0..lanes) |k| e[k] = color.encode(@intCast(l[k]));
            out |= e << @splat(shift);
        }
        px.* = @select(u32, none, d, @select(u32, all, @as(Lanes, @splat(solid)), out));
        return;
    }
    inline for (0..lanes) |k| px[k] = over(px[k], c, @intCast(alpha[k]));
}

/// Source-over: `c` with effective alpha `alpha` on top of premultiplied `dst`.
fn over(dst: u32, c: Color, alpha: u8) u32 {
    if (alpha == 0) return dst;
    if (alpha == 255) return pack(.{ .r = c.r, .g = c.g, .b = c.b });

    const da: u32 = dst >> 24;
    const sa: u32 = alpha;
    const inv: u32 = 255 - sa;
    if (da == 255) {
        // Common case: opaque background, nothing to un-premultiply.
        return 0xff000000 |
            @as(u32, mix(c.r, @truncate(dst >> 16), sa, inv)) << 16 |
            @as(u32, mix(c.g, @truncate(dst >> 8), sa, inv)) << 8 |
            mix(c.b, @truncate(dst), sa, inv);
    }

    // General case: out_a = sa + da(1 - sa); straight color is the
    // alpha-weighted average of both in linear light.
    const oa = sa + (da * inv + 127) / 255;
    if (oa == 0) return 0;
    const dw = (da * inv + 127) / 255; // destination's weight
    var out: u32 = oa << 24;
    inline for (.{ 16, 8, 0 }, .{ c.r, c.g, c.b }) |shift, sc| {
        const dp: u32 = (dst >> shift) & 0xff;
        const ds: u8 = if (da == 0) 0 else @intCast(@min(255, (dp * 255 + da / 2) / da)); // un-premultiply
        const l = (@as(u32, color.decode(sc)) * sa + @as(u32, color.decode(ds)) * dw + oa / 2) / oa;
        out |= @as(u32, mul(color.encode(@intCast(l)), @intCast(oa))) << shift;
    }
    return out;
}

/// Weighted mix of two sRGB channel values in linear light.
fn mix(s: u8, d: u8, sa: u32, inv: u32) u8 {
    const l = (@as(u32, color.decode(s)) * sa + @as(u32, color.decode(d)) * inv + 127) / 255;
    return color.encode(@intCast(l));
}

/// a × b / 255, rounded.
fn mul(a: u8, b: u8) u8 {
    const t = @as(u32, a) * b + 128;
    return @intCast((t + (t >> 8)) >> 8);
}

test "clear stores premultiplied pixels" {
    var px: [4]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = 2, .height = 2, .stride = 2 };
    b.clear(Color.hex(0x112233));
    try std.testing.expectEqual(0xff112233, b.get(1, 1));
    b.clear(Color.hexa(0xff000080)); // half-transparent red
    try std.testing.expectEqual(0x80800000, b.get(0, 0));
}

test "opaque source with full coverage replaces the pixel" {
    var px = [_]u32{0xff000000};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(0, 0, Color.hex(0xabcdef), 255);
    try std.testing.expectEqual(0xffabcdef, b.get(0, 0));
}

test "half coverage mixes in linear light" {
    var px = [_]u32{0xff000000};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(0, 0, Color.hex(0xffffff), 128); // ~50% white over black
    try std.testing.expectEqual(0xffbcbcbc, b.get(0, 0)); // 188, not 128
}

test "zero coverage and transparent colors leave the pixel alone" {
    var px = [_]u32{0xff102030};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(0, 0, Color.hex(0xffffff), 0);
    b.blend(0, 0, Color.hexa(0xffffff00), 255);
    try std.testing.expectEqual(0xff102030, b.get(0, 0));
}

test "zero coverage is no paint, whatever a ramp makes of it" {
    var px: [9]u32 = @splat(0xff000000);
    var b: Bitmap = .{ .pixels = &px, .width = 9, .height = 1, .stride = 9 };
    const full: [256]u8 = @splat(255);
    // Nine pixels: eight at once, then one alone.
    b.blendMaskRamp(0, 0, 9, 1, &@as([9]u8, @splat(0)), .{ .r = 255, .g = 0, .b = 0, .a = 255 }, &full);
    for (px) |p| try std.testing.expectEqual(0xff000000, p);
    // A covered pixel still goes through the ramp.
    b.blendMaskRamp(0, 0, 1, 1, &.{1}, .{ .r = 255, .g = 0, .b = 0, .a = 255 }, &full);
    try std.testing.expectEqual(0xffff0000, px[0]);
}

test "blending onto transparent keeps the source's alpha" {
    var px = [_]u32{0};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(0, 0, Color.hexa(0xff0000ff), 128);
    try std.testing.expectEqual(0x80800000, b.get(0, 0));
}

test "alpha and coverage combine" {
    var px = [_]u32{0xff000000};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(0, 0, Color.hexa(0xffffff80), 255); // 50% alpha, full coverage
    try std.testing.expectEqual(0xffbcbcbc, b.get(0, 0));
}

test "out of bounds blends are ignored" {
    var px = [_]u32{0xff000000};
    var b: Bitmap = .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 };
    b.blend(-1, 0, Color.hex(0xffffff), 255);
    b.blend(0, 1, Color.hex(0xffffff), 255);
    try std.testing.expectEqual(0xff000000, b.get(0, 0));
}

test "blendMask draws a coverage mask in a color" {
    var px = [_]u32{ 0xff000000, 0xff000000, 0xff000000 };
    var b: Bitmap = .{ .pixels = &px, .width = 3, .height = 1, .stride = 3 };
    b.blendMask(1, 0, 2, 1, &.{ 255, 128 }, Color.hex(0xffffff));
    try std.testing.expectEqualSlices(u32, &.{ 0xff000000, 0xffffffff, 0xffbcbcbc }, &px);
    b.blendMask(2, 0, 2, 1, &.{ 0, 255 }, Color.hex(0xff0000)); // clipped on the right
    try std.testing.expectEqual(0xffbcbcbc, px[2]);
}

test "blendRow draws as blend does pixel by pixel, over any pixel, at any coverage" {
    var prng: std.Random.DefaultPrng = .init(462);
    const rand = prng.random();
    var cov: [1027]u8 = undefined;
    var ramp: [256]u8 = undefined;
    for (&ramp, 0..) |*e, i| e.* = @intCast(255 - (255 - i) * (255 - i) / 255);
    var row: [cov.len]u32 = undefined;
    var want: [cov.len]u32 = undefined;
    for (0..200) |round| {
        // Runs of the same coverage and pixel too, as shapes have.
        for (&cov, &row, 0..) |*cv, *p, i| {
            cv.* = if (i % 64 < 20) 255 else if (i % 64 < 30) 0 else rand.int(u8);
            const a = if (round % 3 == 0) 255 else rand.int(u8);
            const px = rand.int(u32);
            p.* = if (i % 64 > 50) 0xff336699 else @as(u32, a) << 24 | channelsUnder(px, a);
        }
        const c: Color = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8), .a = if (round % 2 == 0) 255 else rand.int(u8) };
        const use_ramp = round % 4 == 1;
        const all = round % 5 == 4;
        var b: Bitmap = .{ .pixels = &want, .width = cov.len, .height = 1, .stride = cov.len };
        want = row;
        for (0..cov.len) |x| b.blend(@intCast(x), 0, c, if (all) 255 else if (use_ramp) ramp[cov[x]] else cov[x]);
        blendRow(&row, if (all) null else &cov, c, if (use_ramp) &ramp else null);
        try std.testing.expectEqualSlices(u32, &want, &row);
    }
}

test "blendRow over opaque pixels: every coverage over every channel value, as blend" {
    var cov: [256]u8 = undefined;
    for (&cov, 0..) |*cv, i| cv.* = @intCast(i);
    for ([_]Color{ .hex(0xffffff), .hex(0x000000), .hexa(0x3584e480), .hexa(0xe01b24c0) }) |c| {
        for (0..256) |v| {
            const px: u32 = 0xff000000 | @as(u32, @intCast(v)) * 0x010101 ^ 0x00ff00;
            var row: [256]u32 = @splat(px);
            var want: [256]u32 = @splat(px);
            var b: Bitmap = .{ .pixels = &want, .width = 256, .height = 1, .stride = 256 };
            for (0..256) |x| b.blend(@intCast(x), 0, c, cov[x]);
            blendRow(&row, &cov, c, null);
            try std.testing.expectEqualSlices(u32, &want, &row);
        }
    }
}

/// Test helper: random channels premultiplied by `a` (never above it).
fn channelsUnder(px: u32, a: u8) u32 {
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |shift| out |= @as(u32, mul(@truncate(px >> shift), a)) << shift;
    return out;
}

test "fillRect clips and matches blend" {
    var px: [12]u32 = @splat(0xff000000);
    var b: Bitmap = .{ .pixels = &px, .width = 4, .height = 3, .stride = 4 };
    b.fillRect(-1, 1, 2, 9, Color.hex(0xffffff)); // opaque: plain stores
    b.fillRect(3, 0, 9, 1, Color.hexa(0xffffff80)); // translucent: blended
    try std.testing.expectEqualSlices(u32, &.{
        0xff000000, 0xff000000, 0xff000000, 0xffbcbcbc,
        0xffffffff, 0xffffffff, 0xff000000, 0xff000000,
        0xffffffff, 0xffffffff, 0xff000000, 0xff000000,
    }, &px);
}

test "mixBack keeps a coverage of what was drawn, as blending it at that coverage would" {
    var px = [_]u32{ 0xffffffff, 0xffffffff, 0x80800000, 0xff123456 };
    var b: Bitmap = .{ .pixels = &px, .width = 4, .height = 1, .stride = 4 };
    b.mixBack(0, 0, 0xff000000, 128); // white drawn over black, half kept
    try std.testing.expectEqual(0xffbcbcbc, b.get(0, 0));
    b.mixBack(1, 0, 0, 128); // over a clear pixel: half as opaque
    try std.testing.expectEqual(0x80808080, b.get(1, 0));
    b.mixBack(2, 0, 0, 0); // none kept: what was there
    try std.testing.expectEqual(0, b.get(2, 0));
    b.mixBack(3, 0, 0xff000000, 255); // all kept
    try std.testing.expectEqual(0xff123456, b.get(3, 0));
    b.mixBack(9, 0, 0, 0); // outside: ignored
}
