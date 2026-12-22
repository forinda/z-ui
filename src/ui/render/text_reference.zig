// SPDX-License-Identifier: MIT

//! Test-only: zui's text next to FreeType's. The reference renders in
//! `testdata/text_reference/` are Inter Regular drawn by FreeType 2.14
//! (through Pillow, its default hinting) as grayscale coverage, blended
//! in sRGB code values as cairo does on Linux (`SOURCE.txt` says how to
//! make them again). zui draws the same string, size and colors; the two
//! are compared by their ink: how far, on average, each pixel is from
//! the background toward the text color, in sRGB luma (what eyes judge
//! a stem's weight by). Pixel positions differ (hinting, kerning); ink
//! doesn't care where it is.
//!
//! FreeType: https://freetype.org/freetype2/docs/text-rendering-general.html

const std = @import("std");
const Color = @import("color.zig").Color;
const png = @import("../media/png.zig");
const t_ui = @import("../widgets/test_ui.zig");
const widgets = @import("../widgets/widgets.zig");

const testing = std.testing;

/// The text the references were drawn with: round, straight and
/// diagonal strokes, ascenders, descenders and digits.
pub const text = "Hamburgefonstiv quick brown fox 0123";

const Scheme = struct { name: []const u8, fg: Color, bg: Color };
/// The colors compared: dark text on light and light text on dark
/// (Catppuccin Latte's and Mocha's text on their base).
pub const schemes = [_]Scheme{
    .{ .name = "light", .fg = .hex(0x4c4f69), .bg = .hex(0xeff1f5) },
    .{ .name = "dark", .fg = .hex(0xcdd6f4), .bg = .hex(0x1e1e2e) },
};
/// The text sizes the references hold, in pixels.
pub const sizes = [_]u32{ 11, 13, 16 };

const refs = [sizes.len][2][]const u8{
    .{ @embedFile("testdata/text_reference/inter_11_light.png"), @embedFile("testdata/text_reference/inter_11_dark.png") },
    .{ @embedFile("testdata/text_reference/inter_13_light.png"), @embedFile("testdata/text_reference/inter_13_dark.png") },
    .{ @embedFile("testdata/text_reference/inter_16_light.png"), @embedFile("testdata/text_reference/inter_16_dark.png") },
};

fn luma(r: u8, g: u8, b: u8) f64 {
    return 0.2126 * @as(f64, @floatFromInt(r)) + 0.7152 * @as(f64, @floatFromInt(g)) + 0.0722 * @as(f64, @floatFromInt(b));
}

/// Total ink: each pixel's share of the way from `bg` to `fg` in luma.
fn ink(pixels: []const u32, fg: Color, bg: Color) f64 {
    const y_bg = luma(bg.r, bg.g, bg.b);
    const span = luma(fg.r, fg.g, fg.b) - y_bg;
    var sum: f64 = 0;
    for (pixels) |p| sum += (luma(@truncate(p >> 16), @truncate(p >> 8), @truncate(p)) - y_bg) / span;
    return sum;
}

/// zui's ink over the reference's for one size and scheme.
pub fn ratio(t: *t_ui.TestUi, px: u32, s: Scheme) !f64 {
    const bytes = refs[
        for (sizes, 0..) |z, i| {
            if (z == px) break i;
        } else unreachable
    ][if (std.mem.eql(u8, s.name, "light")) 0 else 1];
    const ref = try png.decode(testing.allocator, bytes, .{});
    defer testing.allocator.free(ref.pixels);
    const w: f32 = @floatFromInt(ref.width);
    const h: f32 = @floatFromInt(ref.height);
    var f = try t.frame(w, h, 1);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = w, .h = h }, .color = s.bg } });
    try widgets.label(&f, .{ .x = 4, .y = 0, .w = w - 4, .h = h }, text, .{ .size = @floatFromInt(px), .color = s.fg });
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    return ink(b.pixels, s.fg, s.bg) / ink(ref.pixels, s.fg, s.bg);
}

/// How far zui's ink may be from FreeType's: hinting snaps Inter's
/// x-height to a whole pixel at a size (13 px down, 11 and 16 px up), in
/// both engines but not by the same rule, so sizes differ by up to 10%.
pub const tolerance = 0.12;

test "#697: text weighs within a set tolerance of FreeType's at 11, 13 and 16 px, dark on light and light on dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for (sizes) |px| {
        var r: [schemes.len]f64 = undefined;
        for (schemes, &r) |s, *out| {
            out.* = try ratio(&t, px, s);
            if (@abs(out.* - 1) > tolerance) {
                std.debug.print("{d} px {s}: {d:.3} of FreeType's ink\n", .{ px, s.name, out.* });
                return error.TestUnexpectedResult;
            }
        }
        // And the same weight either way round (TextContrast's job).
        try testing.expect(@abs(r[0] / r[1] - 1) < 0.03);
    }
}
