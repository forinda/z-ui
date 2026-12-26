// SPDX-License-Identifier: MIT

//! High dynamic range to display (#972, #971, #970): one fixed operator
//! the HDR decoders share, so a Radiance file, an OpenEXR and a BC6H
//! texture of the same scene look alike.
//!
//! Linear light (1.0 a diffuse white, values past it brighter) through
//! Krzysztof Narkowicz's fit of the ACES filmic curve
//! (https://knarkowicz.wordpress.com/2016/01/06/aces-filmic-tone-mapping-curve/),
//! exposure 0 (no scaling), each channel on its own, then sRGB's
//! transfer function. Not a number is 0; infinity is white.
//!
//! ponytail: one curve, no exposure control or display HDR; the linear
//! values the decoders give (`decodeLinear`) are the way to either.

const std = @import("std");
const color = @import("../render/color.zig");

/// Narkowicz's ACES fit: 0 at 0, nearing 1 as `x` grows.
pub fn filmic(x: f32) f32 {
    if (!(x > 0)) return 0; // negative, zero, NaN
    if (std.math.isInf(x)) return 1;
    const y = (x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14);
    return std.math.clamp(y, 0, 1);
}

/// A channel in linear light to an 8-bit sRGB value, through `filmic`.
pub fn channel(x: f32) u8 {
    const lin: color.Linear = @intFromFloat(@round(filmic(x) * @as(f32, color.linear_max)));
    return color.encode(lin);
}

/// A pixel in linear light, alpha 0..1 (clamped; NaN 0), to a
/// premultiplied 0xAARRGGBB one.
pub fn pixel(r: f32, g: f32, b: f32, a: f32) u32 {
    const alpha: f32 = if (a >= 1) 1 else if (a > 0) a else 0;
    const a8: u32 = @intFromFloat(@round(alpha * 255));
    const pm = struct {
        fn of(v: u8, a_: u32) u32 {
            return (@as(u32, v) * a_ + 127) / 255;
        }
    }.of;
    return a8 << 24 | pm(channel(r), a8) << 16 | pm(channel(g), a8) << 8 | pm(channel(b), a8);
}

const testing = std.testing;

test "tonemap: 0 is black, a bright value nears white, NaN black, infinity white, and the curve rises" {
    try testing.expectEqual(@as(u8, 0), channel(0));
    try testing.expectEqual(@as(u8, 0), channel(-3));
    try testing.expectEqual(@as(u8, 0), channel(std.math.nan(f32)));
    try testing.expectEqual(@as(u8, 255), channel(std.math.inf(f32)));
    try testing.expect(channel(100) >= 254);
    var last: u8 = 0;
    var x: f32 = 0;
    while (x < 16) : (x += 0.01) {
        const v = channel(x);
        try testing.expect(v >= last);
        last = v;
    }
    // Mid grey (0.18) lands near the middle of the range, as filmic curves place it.
    try testing.expect(channel(0.18) > 90 and channel(0.18) < 150);
    try testing.expectEqual(@as(u32, 0xff000000), pixel(0, 0, 0, 1));
    try testing.expectEqual(@as(u32, 0), pixel(5, 5, 5, 0));
    try testing.expectEqual(@as(u32, 0), pixel(5, 5, 5, std.math.nan(f32)));
}
