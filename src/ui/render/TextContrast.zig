// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Contrast and gamma for glyph coverage, so text weighs the same dark on
//! light as light on dark.
//!
//! The renderer blends in linear light, which is right for shapes but not
//! for text: a pixel half covered by a dark glyph on a light background
//! comes out light (thin, grey text), and half covered by a light glyph
//! on a dark one comes out bright (heavy text). Eyes judge stems by how
//! light they look, which is closer to sRGB-encoded values than to linear
//! light.
//!
//! Like Skia's preblend tables (`SkMaskGamma`), coverage goes through a
//! 256-entry table picked by the text color's luminance. Each table is
//! built for that luminance over its perceptual opposite (the background
//! is unknown when a table is built; text is usually far from it):
//!
//! 1. contrast thickens partial coverage, `a + k·a·(1 - a)`, with `k`
//!    scaled by the background's linear luminance, so dark text gets it
//!    and white text none (Skia's `apply_contrast`);
//! 2. the result is mixed in a space `gamma` times flatter than linear
//!    light (`L^(1/gamma)`), closer to how light pixels look;
//! 3. the coverage that the renderer's linear blend needs to land on that
//!    mix is stored.
//!
//! Coverage 0 and 255 stay put; only the edges of stems move. Shapes,
//! paths and images never go through these tables.
//!
//! References: Skia's src/core/SkMaskGamma.cpp
//! (https://skia.googlesource.com/skia/+/main/src/core/SkMaskGamma.cpp),
//! DirectWrite's enhanced contrast and gamma
//! (https://learn.microsoft.com/windows/win32/api/dwrite/nf-dwrite-idwritefactory-createcustomrenderingparams).

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;

const TextContrast = @This();

/// Tables by text luminance: index 0 for black text, the last for white.
tables: [buckets][256]u8,

/// How many text luminances get a table of their own.
// ponytail: 8 luminance buckets, as Skia's 3 luminance bits; more if
// text colors between two buckets show a step in weight.
pub const buckets = 8;

/// What the tables are built from. Both at 0 leave coverage as it is.
pub const Settings = struct {
    /// How much partial coverage is thickened for dark text, 0..1 (past
    /// 1 coverage would stop growing with the glyph's ink). 0 is none.
    /// 1 is DirectWrite's grayscale enhanced contrast; Skia uses 0.2.
    contrast: f32 = 1,
    /// The exponent of the space coverage is mixed in, relative to linear
    /// light: 1 (or 0) is linear light (none), about 2.2 is sRGB-encoded
    /// values. Values below 1 count as 1. 1.8 is DirectWrite's default.
    /// The defaults bring Inter at 11–14 px within 3% of the same ink
    /// dark on light as light on dark (the light theme at 60–65% of the
    /// dark theme's ink without them).
    gamma: f32 = 1.8,
};

/// The tables for the default `Settings`, built at compile time.
pub const default: TextContrast = init(.{});

/// Coverage as it is: plain linear-light blending.
pub const off: TextContrast = init(.{ .contrast = 0, .gamma = 0 });

/// Builds the tables for `s`. Takes a few microseconds; build once when
/// the settings change, not per frame.
pub fn init(s: Settings) TextContrast {
    // Room for the default and `off` to be built at compile time.
    @setEvalBranchQuota(10_000_000);
    var t: TextContrast = undefined;
    const contrast: f64 = std.math.clamp(s.contrast, 0, 1);
    const gamma: f64 = if (s.gamma > 1) @min(s.gamma, 8) else 1;
    for (&t.tables, 0..) |*entries, bucket| {
        // Text luminance, sRGB-encoded, and its perceptual opposite.
        const src = @as(f64, @floatFromInt(bucket)) / (buckets - 1);
        const dst = 1 - src;
        const lin_src = toLinear(src);
        const lin_dst = toLinear(dst);
        const k = contrast * lin_dst;
        for (entries, 0..) |*e, i| {
            const raw = @as(f64, @floatFromInt(i)) / 255;
            const a = raw + k * raw * (1 - raw);
            const out = if (@abs(lin_src - lin_dst) < 1.0 / 256.0)
                a // text on its own color: nothing to correct against
            else blk: {
                const mixed = std.math.pow(f64, a * std.math.pow(f64, lin_src, 1 / gamma) + (1 - a) * std.math.pow(f64, lin_dst, 1 / gamma), gamma);
                break :blk (mixed - lin_dst) / (lin_src - lin_dst);
            };
            e.* = @intFromFloat(@round(std.math.clamp(out, 0, 1) * 255));
        }
    }
    return t;
}

/// The table for glyphs in `c`: by its luminance, nearest bucket.
pub fn table(t: *const TextContrast, c: Color) *const [256]u8 {
    // Rec. 709 luminance in linear light (weights sum to 65536), then
    // encoded, so buckets are spread as evenly as eyes see them.
    const y = (@as(u32, color.decode(c.r)) * 13933 + @as(u32, color.decode(c.g)) * 46871 + @as(u32, color.decode(c.b)) * 4732) >> 16;
    const v: u32 = color.encode(@intCast(y));
    return &t.tables[(v * (buckets - 1) + 127) / 255];
}

fn toLinear(v: f64) f64 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

const testing = std.testing;

test "off leaves coverage as it is" {
    for (off.tables) |t| for (t, 0..) |e, i| try testing.expectEqual(i, e);
}

test "every table keeps 0 and 255, and never goes down" {
    for ([_]TextContrast{ default, init(.{ .contrast = 1, .gamma = 2.4 }), init(.{ .contrast = 0, .gamma = 1.4 }), init(.{ .contrast = 0.3, .gamma = 0 }) }) |tc| {
        for (tc.tables) |t| {
            try testing.expectEqual(0, t[0]);
            try testing.expectEqual(255, t[255]);
            for (t[0..255], t[1..]) |a, b| try testing.expect(a <= b);
        }
    }
}

test "dark text is thickened, white text thinned" {
    const black = default.table(.hex(0x000000));
    const white = default.table(.hex(0xffffff));
    try testing.expectEqual(&default.tables[0], black);
    try testing.expectEqual(&default.tables[buckets - 1], white);
    try testing.expect(black[128] > 128);
    try testing.expect(white[128] < 128);
}
