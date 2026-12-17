// SPDX-License-Identifier: MIT

//! Blend modes: how a group's colors mix with what's beneath them
//! (PDF's `BM`, CSS's `mix-blend-mode`).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 11.3.5 Blend mode (the separable and
//! non-separable functions); Compositing and Blending Level 1,
//! https://www.w3.org/TR/compositing-1/ (the same functions).
//!
//! Colors are straight (not premultiplied) sRGB values from 0 to 1, as
//! PDF blends device colors; `mix` gives the source color to put over
//! the backdrop: (1 − αb)·Cs + αb·B(Cb, Cs).

const std = @import("std");
const DrawList = @import("DrawList.zig");
const testing = std.testing;

const Blend = DrawList.Blend;
const Rgb = [3]f32;

/// The color to composite in place of `cs` over a backdrop `cb` of
/// alpha `ab`.
pub fn mix(mode: Blend, cb: Rgb, ab: f32, cs: Rgb) Rgb {
    const b = of(mode, cb, cs);
    var out: Rgb = undefined;
    for (&out, cs, b) |*o, s, x| o.* = std.math.clamp((1 - ab) * s + ab * x, 0, 1);
    return out;
}

/// B(Cb, Cs).
pub fn of(mode: Blend, cb: Rgb, cs: Rgb) Rgb {
    switch (mode) {
        .hue => return setLum(setSat(cs, sat(cb)), lum(cb)),
        .saturation => return setLum(setSat(cb, sat(cs)), lum(cb)),
        .color => return setLum(cs, lum(cb)),
        .luminosity => return setLum(cb, lum(cs)),
        else => {},
    }
    var out: Rgb = undefined;
    for (&out, cb, cs) |*o, b, s| o.* = separable(mode, b, s);
    return out;
}

fn separable(mode: Blend, b: f32, s: f32) f32 {
    return switch (mode) {
        .normal, .hue, .saturation, .color, .luminosity => s,
        .multiply => b * s,
        .screen => b + s - b * s,
        .overlay => separable(.hard_light, s, b),
        .darken => @min(b, s),
        .lighten => @max(b, s),
        .color_dodge => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
        .color_burn => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
        .hard_light => if (s <= 0.5) b * 2 * s else separable(.screen, b, 2 * s - 1),
        .soft_light => if (s <= 0.5)
            b - (1 - 2 * s) * b * (1 - b)
        else blk: {
            const d = if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b);
            break :blk b + (2 * s - 1) * (d - b);
        },
        .difference => @abs(b - s),
        .exclusion => b + s - 2 * b * s,
    };
}

fn lum(c: Rgb) f32 {
    return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
}

fn clipColor(c: Rgb) Rgb {
    const l = lum(c);
    const n = @min(c[0], @min(c[1], c[2]));
    const x = @max(c[0], @max(c[1], c[2]));
    var out = c;
    if (n < 0 and l - n > 0) for (&out) |*o| {
        o.* = l + (o.* - l) * l / (l - n);
    };
    if (x > 1 and x - l > 0) for (&out) |*o| {
        o.* = l + (o.* - l) * (1 - l) / (x - l);
    };
    return out;
}

fn setLum(c: Rgb, l: f32) Rgb {
    const d = l - lum(c);
    return clipColor(.{ c[0] + d, c[1] + d, c[2] + d });
}

fn sat(c: Rgb) f32 {
    return @max(c[0], @max(c[1], c[2])) - @min(c[0], @min(c[1], c[2]));
}

fn setSat(c: Rgb, s: f32) Rgb {
    // The largest, middle and smallest components, by index.
    var i: [3]usize = .{ 0, 1, 2 };
    if (c[i[0]] < c[i[1]]) std.mem.swap(usize, &i[0], &i[1]);
    if (c[i[1]] < c[i[2]]) std.mem.swap(usize, &i[1], &i[2]);
    if (c[i[0]] < c[i[1]]) std.mem.swap(usize, &i[0], &i[1]);
    var out: Rgb = .{ 0, 0, 0 };
    const range = c[i[0]] - c[i[2]];
    if (range > 0) {
        out[i[1]] = (c[i[1]] - c[i[2]]) * s / range;
        out[i[0]] = s;
    }
    return out;
}

fn expectRgb(want: Rgb, got: Rgb) !void {
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-5);
}

test "separable modes on a few values, as the spec's formulas give" {
    const b: Rgb = .{ 0.2, 0.5, 0.9 };
    const s: Rgb = .{ 0.6, 0.5, 0.1 };
    try expectRgb(.{ 0.12, 0.25, 0.09 }, of(.multiply, b, s));
    try expectRgb(.{ 0.68, 0.75, 0.91 }, of(.screen, b, s));
    try expectRgb(.{ 0.2, 0.5, 0.1 }, of(.darken, b, s));
    try expectRgb(.{ 0.6, 0.5, 0.9 }, of(.lighten, b, s));
    try expectRgb(.{ 0.4, 0, 0.8 }, of(.difference, b, s));
    try expectRgb(.{ 0.56, 0.5, 0.82 }, of(.exclusion, b, s));
    // Overlay is hard light with the two swapped.
    try expectRgb(.{ 0.24, 0.5, 0.82 }, of(.overlay, b, s));
    try expectRgb(.{ 0.36, 0.5, 0.18 }, of(.hard_light, b, s));
    try expectRgb(.{ 0.5, 1, 1 }, of(.color_dodge, b, s));
    try expectRgb(.{ 0, 0, 0 }, of(.color_burn, b, s));
    // A black backdrop stays black under dodge, even a white source; a
    // white one stays white under burn, even a black source.
    try testing.expectEqual(@as(f32, 0), separable(.color_dodge, 0, 1));
    try testing.expectEqual(@as(f32, 1), separable(.color_burn, 1, 0));
    // Soft light: a dark backdrop takes the cubic, a light one the root.
    try testing.expectApproxEqAbs(@as(f32, 0.2 + 0.2 * (((16 * 0.2 - 12) * 0.2 + 4) * 0.2 - 0.2)), separable(.soft_light, 0.2, 0.6), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.9 - 0.8 * 0.9 * 0.1), separable(.soft_light, 0.9, 0.1), 1e-6);
    try expectRgb(s, of(.normal, b, s));
}

test "non-separable modes keep the luminosity, hue or saturation the spec says" {
    const b: Rgb = .{ 0.8, 0.2, 0.2 };
    const s: Rgb = .{ 0.1, 0.3, 0.9 };
    const c = of(.color, b, s);
    try testing.expectApproxEqAbs(lum(b), lum(c), 1e-5);
    const l = of(.luminosity, b, s);
    try testing.expectApproxEqAbs(lum(s), l[0] * 0.3 + l[1] * 0.59 + l[2] * 0.11, 1e-5);
    const h = of(.hue, b, s);
    try testing.expectApproxEqAbs(lum(b), lum(h), 1e-5);
    // Hue takes the source's: blue stays the largest.
    try testing.expect(h[2] > h[0] and h[2] > h[1]);
    // Exact values from the spec's SetLum, SetSat and ClipColor.
    try expectRgb(.{ 0.2255, 0.3755, 0.8255 }, h);
    try expectRgb(.{ 0.94, 0.14, 0.14 }, of(.saturation, b, s));
    try expectRgb(.{ 0.174, 0.374, 0.974 }, c);
    try expectRgb(.{ 0.726, 0.126, 0.126 }, l);
    // Past 0 or 1, ClipColor pulls the color in toward its luminosity.
    try expectRgb(.{ 1.0 / 6.0, 0, 0 }, setLum(.{ 1, 0.1, 0.1 }, 0.05));
    try expectRgb(.{ 0.9438202, 0.9438202, 1 }, setLum(.{ 0.1, 0.1, 1 }, 0.95));
    const st = of(.saturation, .{ 0.5, 0.5, 0.5 }, s);
    // A gray backdrop has no hue to keep: still gray.
    try expectRgb(.{ 0.5, 0.5, 0.5 }, st);
}

test "a transparent backdrop takes the source as it is" {
    try expectRgb(.{ 0.6, 0.5, 0.1 }, mix(.multiply, .{ 0.2, 0.5, 0.9 }, 0, .{ 0.6, 0.5, 0.1 }));
    try expectRgb(.{ 0.12, 0.25, 0.09 }, mix(.multiply, .{ 0.2, 0.5, 0.9 }, 1, .{ 0.6, 0.5, 0.1 }));
}
