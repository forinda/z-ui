// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A CPU pixel buffer the software renderer draws into.
//!
//! Layout matches what Wayland (ARGB8888), Win32 DIBs and CoreGraphics
//! take directly: one u32 per pixel, 0xAARRGGBB, rows `stride` pixels
//! apart, color premultiplied by alpha (stored value = sRGB value × alpha).
//! A window frame's pixels wrap into a Bitmap without copying.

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

/// Draws a width × height coverage mask (a glyph) in color `c` with its
/// top-left at (x, y). Parts outside the bitmap are clipped.
pub fn blendMask(b: *Bitmap, x: i32, y: i32, width: usize, height: usize, mask: []const u8, c: Color) void {
    for (0..height) |my| {
        for (0..width) |mx| {
            const cov = mask[my * width + mx];
            if (cov != 0) b.blend(x + @as(i32, @intCast(mx)), y + @as(i32, @intCast(my)), c, cov);
        }
    }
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
