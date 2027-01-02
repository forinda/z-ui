// SPDX-License-Identifier: MIT

//! Colors and the sRGB transfer function.
//!
//! Colors are given in sRGB, the encoding screens and color pickers use,
//! with straight (not premultiplied) alpha. Blending happens in linear
//! light: sRGB values are decoded to linear intensity, mixed, and encoded
//! again. Mixing encoded values directly makes edges and text look too
//! dark (50% white over black would come out at 128 instead of 188).
//!
//! Spec: IEC 61966-2-1 (sRGB), https://en.wikipedia.org/wiki/SRGB#Transfer_function_(%22gamma%22)

const std = @import("std");

/// A color in sRGB with straight (not premultiplied) alpha.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// Fully transparent.
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    /// Opaque color from 0xRRGGBB, the way CSS and themes write it.
    pub fn hex(rgb: u24) Color {
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
    }

    /// Color with alpha from 0xRRGGBBAA.
    pub fn hexa(rgba: u32) Color {
        return .{ .r = @truncate(rgba >> 24), .g = @truncate(rgba >> 16), .b = @truncate(rgba >> 8), .a = @truncate(rgba) };
    }

    /// `a` to `b` by `t` (0..1, clamped), mixed in linear light as the
    /// renderer blends: a fade from one to the other looks even. Its
    /// ends are `a` and `b` exactly.
    pub fn mix(a: Color, b: Color, t: f32) Color {
        if (!(t > 0)) return a; // NaN too
        if (t >= 1) return b;
        const ch = struct {
            fn light(x: u8, y: u8, k: f32) u8 {
                const lx: f32 = @floatFromInt(decode(x));
                const ly: f32 = @floatFromInt(decode(y));
                return encode(@intFromFloat(@round(lx + (ly - lx) * k)));
            }
            fn straight(x: u8, y: u8, k: f32) u8 {
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                return @intFromFloat(@round(fx + (fy - fx) * k));
            }
        };
        return .{ .r = ch.light(a.r, b.r, t), .g = ch.light(a.g, b.g, t), .b = ch.light(a.b, b.b, t), .a = ch.straight(a.a, b.a, t) };
    }

    /// `c` in hue, saturation and value (`Hsv`), of its sRGB values as
    /// color pickers give them; alpha left out. A gray has hue 0, black
    /// saturation 0 too.
    pub fn toHsv(c: Color) Hsv {
        const r: f32 = @floatFromInt(c.r);
        const g: f32 = @floatFromInt(c.g);
        const b: f32 = @floatFromInt(c.b);
        const hi = @max(r, g, b);
        const d = hi - @min(r, g, b);
        if (hi == 0) return .{};
        if (d == 0) return .{ .v = hi / 255 };
        const h6 = if (hi == r) @mod((g - b) / d, 6) else if (hi == g) (b - r) / d + 2 else (r - g) / d + 4;
        return .{ .h = h6 * 60, .s = d / hi, .v = hi / 255 };
    }

    /// The color `hsv` names, with alpha `a`; hue wraps (360 is 0, -1
    /// is 359), saturation and value are clamped to 0..1, NaN is 0.
    pub fn fromHsv(hsv: Hsv, a: u8) Color {
        const unit = struct {
            fn f(x: f32) f32 {
                return if (x > 0) @min(x, 1) else 0; // NaN is 0
            }
        }.f;
        const h = if (std.math.isFinite(hsv.h)) @mod(hsv.h, 360) / 60 else 0;
        const s = unit(hsv.s);
        const v = unit(hsv.v) * 255;
        // Each channel: v less the part of v*s its distance from the
        // hue's sector leaves (the "alternative" formula).
        const ch = struct {
            fn f(n: f32, hh: f32, ss: f32, vv: f32) u8 {
                const k = @mod(n + hh, 6);
                return @intFromFloat(@round(vv - vv * ss * @max(0, @min(k, 4 - k, 1))));
            }
        }.f;
        return .{ .r = ch(5, h, s, v), .g = ch(3, h, s, v), .b = ch(1, h, s, v), .a = a };
    }

    /// #1150: `c` in OKLab (Björn Ottosson's), alpha left out.
    pub fn toOklab(c: Color) Oklab {
        return Oklab.ofLinear(lin(c.r), lin(c.g), lin(c.b));
    }

    /// #1150: `c` in OKLCH: lightness, chroma, hue (degrees).
    pub fn toOklch(c: Color) Oklch {
        return c.toOklab().lch();
    }

    /// #1150: the sRGB color of `lab`, alpha `a`; outside sRGB's gamut
    /// its chroma is cut until it fits (CSS Color 4's gamut mapping, by
    /// bisection, hue and lightness kept).
    pub fn fromOklab(lab: Oklab, a: u8) Color {
        return fromOklch(lab.lch(), a);
    }

    /// #1150: `fromOklab` of OKLCH's lightness, chroma and hue.
    pub fn fromOklch(lch_: Oklch, a: u8) Color {
        var l = lch_;
        if (!std.math.isFinite(l.l) or !std.math.isFinite(l.c) or !std.math.isFinite(l.h)) return .{ .r = 0, .g = 0, .b = 0, .a = a };
        l.l = std.math.clamp(l.l, 0, 1);
        l.c = @max(0, l.c);
        if (l.l >= 1) return .{ .r = 255, .g = 255, .b = 255, .a = a };
        if (l.l <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = a };
        if (l.lab().inGamut()) return l.lab().srgb(a);
        var lo: f32 = 0;
        var hi: f32 = l.c;
        for (0..24) |_| {
            const mid = (lo + hi) / 2;
            if ((Oklch{ .l = l.l, .c = mid, .h = l.h }).lab().inGamut()) lo = mid else hi = mid;
        }
        return (Oklch{ .l = l.l, .c = lo, .h = l.h }).lab().srgb(a);
    }

    /// #1150: `a` to `b` by `t` (0..1, clamped) in OKLab: no grey dead
    /// zone between hues, lightness even. Alpha straight.
    pub fn mixOklab(a: Color, b: Color, t: f32) Color {
        if (!(t > 0)) return a;
        if (t >= 1) return b;
        const x = a.toOklab();
        const y = b.toOklab();
        const alpha = @as(f32, @floatFromInt(a.a)) + (@as(f32, @floatFromInt(b.a)) - @as(f32, @floatFromInt(a.a))) * t;
        return fromOklab(.{ .l = x.l + (y.l - x.l) * t, .a = x.a + (y.a - x.a) * t, .b = x.b + (y.b - x.b) * t }, @intFromFloat(@round(alpha)));
    }

    /// #1150: `c` with its OKLCH lightness moved by `dl` (−1..1): a
    /// shade (hover, pressed, elevation) of the same hue and chroma,
    /// gamut mapped.
    pub fn lightened(c: Color, dl: f32) Color {
        var l = c.toOklch();
        l.l += if (std.math.isFinite(dl)) dl else 0;
        return fromOklch(l, c.a);
    }

    /// `c` with its alpha times `t` (0..1, clamped): fading in or out.
    pub fn fade(c: Color, t: f32) Color {
        const k = if (t > 0) @min(t, 1) else 0; // NaN is 0
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * k)) };
    }
};

fn lin(v: u8) f32 {
    const x = @as(f32, @floatFromInt(v)) / 255;
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
}

fn gam(x: f32) f32 {
    const v = std.math.clamp(x, 0, 1);
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

/// #1150: OKLab (https://bottosson.github.io/posts/oklab/): lightness
/// 0..1, a green to red, b blue to yellow.
pub const Oklab = struct {
    l: f32,
    a: f32,
    b: f32,

    /// Of linear sRGB.
    pub fn ofLinear(r: f32, g: f32, b: f32) Oklab {
        const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
        const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
        const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
        return .{
            .l = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            .a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            .b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
        };
    }

    /// As linear sRGB, unclamped.
    pub fn linear(o: Oklab) [3]f32 {
        const l_ = o.l + 0.3963377774 * o.a + 0.2158037573 * o.b;
        const m_ = o.l - 0.1055613458 * o.a - 0.0638541728 * o.b;
        const s_ = o.l - 0.0894841775 * o.a - 1.2914855480 * o.b;
        const l = l_ * l_ * l_;
        const m = m_ * m_ * m_;
        const s = s_ * s_ * s_;
        return .{
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        };
    }

    /// Whether it's inside sRGB (to a hair past its edges).
    pub fn inGamut(o: Oklab) bool {
        for (o.linear()) |v| if (v < -1e-4 or v > 1 + 1e-4) return false;
        return true;
    }

    /// As sRGB, clamped.
    pub fn srgb(o: Oklab, a: u8) Color {
        const v = o.linear();
        const e = struct {
            fn f(x: f32) u8 {
                return @intFromFloat(@round(gam(x) * 255));
            }
        }.f;
        return .{ .r = e(v[0]), .g = e(v[1]), .b = e(v[2]), .a = a };
    }

    /// As OKLCH: chroma the length of (a, b), hue its angle in degrees
    /// (0 for a gray).
    pub fn lch(o: Oklab) Oklch {
        const c = @sqrt(o.a * o.a + o.b * o.b);
        var h = std.math.radiansToDegrees(std.math.atan2(o.b, o.a));
        if (h < 0) h += 360;
        return .{ .l = o.l, .c = c, .h = if (c < 1e-6) 0 else h };
    }
};

/// #1150: OKLCH: OKLab's lightness, chroma (0 up, about 0.4 at most in
/// sRGB) and hue in degrees.
pub const Oklch = struct {
    l: f32,
    c: f32,
    h: f32,

    /// As OKLab: (a, b) the chroma along the hue.
    pub fn lab(o: Oklch) Oklab {
        const r = std.math.degreesToRadians(o.h);
        return .{ .l = o.l, .a = o.c * @cos(r), .b = o.c * @sin(r) };
    }
};

test "OKLab: reference values (Ottosson's, CSS Color 4's), round trips, gamut mapping" {
    const near = struct {
        fn f(want: f32, got: f32) !void {
            try std.testing.expectApproxEqAbs(want, got, 2e-3);
        }
    }.f;
    const red = Color.hex(0xff0000).toOklab();
    try near(0.62796, red.l);
    try near(0.22486, red.a);
    try near(0.12585, red.b);
    const blue = Color.hex(0x0000ff).toOklab();
    try near(0.45201, blue.l);
    try near(-0.03246, blue.a);
    try near(-0.31153, blue.b);
    const rl = Color.hex(0xff0000).toOklch();
    try near(0.25768, rl.c);
    try near(29.2339, rl.h);
    try near(1, Color.hex(0xffffff).toOklab().l);
    // Round trips every 17th level.
    var v: u16 = 0;
    while (v <= 255) : (v += 17) {
        const c: Color = .{ .r = @intCast(v), .g = @intCast(255 - v), .b = @intCast(v / 2) };
        const back = Color.fromOklab(c.toOklab(), 255);
        try std.testing.expect(@abs(@as(i16, back.r) - c.r) <= 1 and @abs(@as(i16, back.g) - c.g) <= 1 and @abs(@as(i16, back.b) - c.b) <= 1);
    }
    // Past sRGB: chroma cut, in gamut, the hue kept.
    const loud = Color.fromOklch(.{ .l = 0.7, .c = 0.5, .h = 150 }, 255);
    try std.testing.expect(loud.toOklab().inGamut());
    try std.testing.expectApproxEqAbs(@as(f32, 150), loud.toOklch().h, 2);
    // Hostile values.
    _ = Color.fromOklch(.{ .l = std.math.nan(f32), .c = 1, .h = 0 }, 255);
    try std.testing.expectEqual(Color.hex(0xffffff), Color.fromOklch(.{ .l = 2, .c = 0.3, .h = 0 }, 255));
    // Mixed in OKLab: blue to yellow doesn't pass through grey.
    const mid = Color.mixOklab(Color.hex(0x0000ff), Color.hex(0xffff00), 0.5).toOklch();
    try std.testing.expect(mid.c > 0.02 or mid.l > 0.6);
    // Lighter by a step, the hue kept.
    const accent = Color.hex(0x3584e4);
    const hover = accent.lightened(0.05);
    try std.testing.expect(hover.toOklch().l > accent.toOklch().l);
    try std.testing.expectApproxEqAbs(accent.toOklch().h, hover.toOklch().h, 2);
}

/// A color as hue (degrees, 0 up to 360), saturation and value (0..1):
/// the HSV model color pickers use, over sRGB's encoded values.
///
/// Spec: https://en.wikipedia.org/wiki/HSL_and_HSV#Formal_derivation
pub const Hsv = struct { h: f32 = 0, s: f32 = 0, v: f32 = 0 };

/// Linear light is stored as 0..linear_max (16 bits). Eight bits are not
/// enough: dark sRGB values are closer together than 1/255 in linear.
pub const Linear = u16;
/// The largest linear value (1.0).
pub const linear_max: Linear = std.math.maxInt(Linear);

/// sRGB-encoded 0..255 to linear light.
pub fn decode(v: u8) Linear {
    return decode_table[v];
}

/// Linear light to sRGB-encoded 0..255 (nearest).
pub fn encode(l: Linear) u8 {
    return encode_table[l >> encode_shift];
}

// ponytail: 4096-entry encode table indexed by the top 12 bits. Exact for
// every 8-bit round trip (tested); switch to a full 64K table if gradients
// in very dark tones ever band.
const encode_shift = 4;

const decode_table: [256]Linear = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [256]Linear = undefined;
    for (&t, 0..) |*e, i| {
        const v = @as(f64, @floatFromInt(i)) / 255.0;
        const l = if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
        e.* = @intFromFloat(@round(l * linear_max));
    }
    break :blk t;
};

const encode_table: [1 << (16 - encode_shift)]u8 = blk: {
    @setEvalBranchQuota(20_000_000);
    var t: [1 << (16 - encode_shift)]u8 = undefined;
    for (&t, 0..) |*e, i| {
        // Middle of the range of linear values that share this index.
        const l = (@as(f64, @floatFromInt(i)) + 0.5) * (1 << encode_shift) / linear_max;
        const v = if (l <= 0.0031308) l * 12.92 else 1.055 * std.math.pow(f64, l, 1.0 / 2.4) - 0.055;
        e.* = @intFromFloat(@round(@min(v, 1.0) * 255.0));
    }
    break :blk t;
};

test "hex parses 0xRRGGBB as opaque and 0xRRGGBBAA with alpha" {
    try std.testing.expectEqual(Color{ .r = 0x1e, .g = 0x2f, .b = 0x3a, .a = 255 }, Color.hex(0x1e2f3a));
    try std.testing.expectEqual(Color{ .r = 0x1e, .g = 0x2f, .b = 0x3a, .a = 0x80 }, Color.hexa(0x1e2f3a80));
}

test "sRGB decode and encode round trip every value" {
    for (0..256) |i| {
        const v: u8 = @intCast(i);
        try std.testing.expectEqual(v, encode(decode(v)));
    }
}

test "mix: in linear light, exact at the ends; fade scales alpha" {
    const black: Color = .hex(0x000000);
    const white: Color = .hex(0xffffff);
    // Half way in light is sRGB 188, not 128.
    try std.testing.expectEqual(Color.hex(0xbcbcbc), black.mix(white, 0.5));
    try std.testing.expectEqual(black, black.mix(white, 0));
    try std.testing.expectEqual(white, black.mix(white, 1));
    try std.testing.expectEqual(white, black.mix(white, 7)); // clamped
    try std.testing.expectEqual(black, black.mix(white, std.math.nan(f32)));
    // Alpha mixes straight.
    try std.testing.expectEqual(128, Color.hexa(0xffffff00).mix(white, 0.5).a);
    try std.testing.expectEqual(Color.hexa(0x12345680), Color.hex(0x123456).fade(0.5));
    try std.testing.expectEqual(0, white.fade(-1).a);
    try std.testing.expectEqual(255, white.fade(2).a);
}

test "transfer function anchors" {
    try std.testing.expectEqual(0, decode(0));
    try std.testing.expectEqual(linear_max, decode(255));
    try std.testing.expectEqual(14146, decode(128)); // sRGB 128 is 21.6% linear light
}

test "#430: HSV: primaries, grays and black, and back to the same color" {
    const cases = [_]struct { Color, Hsv }{
        .{ .hex(0xff0000), .{ .h = 0, .s = 1, .v = 1 } },
        .{ .hex(0x00ff00), .{ .h = 120, .s = 1, .v = 1 } },
        .{ .hex(0x0000ff), .{ .h = 240, .s = 1, .v = 1 } },
        .{ .hex(0xffff00), .{ .h = 60, .s = 1, .v = 1 } },
        .{ .hex(0xff00ff), .{ .h = 300, .s = 1, .v = 1 } },
        .{ .hex(0x808080), .{ .h = 0, .s = 0, .v = 128.0 / 255.0 } },
        .{ .hex(0x000000), .{ .h = 0, .s = 0, .v = 0 } },
        .{ .hex(0x804020), .{ .h = 20, .s = 0.75, .v = 128.0 / 255.0 } },
    };
    for (cases) |c| {
        const got = c[0].toHsv();
        try std.testing.expectApproxEqAbs(c[1].h, got.h, 0.01);
        try std.testing.expectApproxEqAbs(c[1].s, got.s, 0.001);
        try std.testing.expectApproxEqAbs(c[1].v, got.v, 0.001);
        try std.testing.expectEqual(c[0], Color.fromHsv(got, 255));
    }
    // Every 8-bit color comes back as itself (a coarse sweep).
    var r: u16 = 0;
    while (r < 256) : (r += 17) {
        var g: u16 = 0;
        while (g < 256) : (g += 15) {
            var b: u16 = 0;
            while (b < 256) : (b += 51) {
                const c: Color = .{ .r = @intCast(r), .g = @intCast(g), .b = @intCast(b), .a = 7 };
                try std.testing.expectEqual(c, Color.fromHsv(c.toHsv(), 7));
            }
        }
    }
}

test "#430: fromHsv wraps the hue and clamps the rest; NaN is 0" {
    try std.testing.expectEqual(Color.hex(0xff0000), Color.fromHsv(.{ .h = 360, .s = 1, .v = 1 }, 255));
    try std.testing.expectEqual(Color.hex(0xff0000), Color.fromHsv(.{ .h = 720, .s = 1, .v = 1 }, 255));
    try std.testing.expectEqual(Color.fromHsv(.{ .h = 359, .s = 1, .v = 1 }, 255), Color.fromHsv(.{ .h = -1, .s = 1, .v = 1 }, 255));
    try std.testing.expectEqual(Color.hex(0xffffff), Color.fromHsv(.{ .h = 10, .s = -3, .v = 9 }, 255));
    const nan = std.math.nan(f32);
    try std.testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0, .a = 9 }, Color.fromHsv(.{ .h = nan, .s = nan, .v = nan }, 9));
    try std.testing.expectEqual(Color.hex(0xff0000), Color.fromHsv(.{ .h = std.math.inf(f32), .s = 1, .v = 1 }, 255));
}
