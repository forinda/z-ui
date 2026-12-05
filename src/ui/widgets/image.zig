// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Image: pixels scaled into a rectangle, as CSS's `object-fit` does:
//! `contain` shows all of it, centered, `cover` fills the rectangle and
//! crops what's over, `fill` stretches it.
//!
//!     try zui.widgets.image(f, rect, .{ .pixels = px, .width = 64, .height = 64 }, .{ .label = "Logo" });
//!
//! The pixels are premultiplied ARGB (`render/Bitmap.zig`'s layout) and
//! borrowed: they must outlive the frame's rendering.
//!
//! Spec: https://www.w3.org/TR/css-images-3/#the-object-fit
// ponytail: no decoders yet: the app brings pixels. PNG, JPEG and GIF
// come with E18 (#234, #235, #236).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;

/// Premultiplied ARGB pixels, `width` × `height`, row after row.
pub const Pixels = struct { pixels: []const u32, width: usize, height: usize };

/// How the image is sized into its rectangle.
pub const Fit = enum { contain, cover, fill };

/// How an image is drawn.
pub const Options = struct {
    fit: Fit = .contain,
    filter: DrawList.Filter = .linear,
    /// What it shows, for the semantic tree; empty for decoration.
    label: []const u8 = "",
};

/// Draws `px` into `rect` (pixels). An image with no pixels, or fewer
/// than its size says, draws nothing.
pub fn image(f: *Ui.Frame, rect: Rect, px: Pixels, opts: Options) error{OutOfMemory}!void {
    if (opts.label.len > 0) try f.describe(.{ .role = .image, .label = opts.label, .bounds = rect });
    if (px.width == 0 or px.height == 0 or px.pixels.len / px.width < px.height) return;
    const iw: f32 = @floatFromInt(px.width);
    const ih: f32 = @floatFromInt(px.height);
    const to = switch (opts.fit) {
        .fill => rect,
        .contain, .cover => fit: {
            const sx = rect.w / iw;
            const sy = rect.h / ih;
            const s = if (opts.fit == .contain) @min(sx, sy) else @max(sx, sy);
            break :fit Rect{ .x = rect.x + (rect.w - iw * s) / 2, .y = rect.y + (rect.h - ih * s) / 2, .w = iw * s, .h = ih * s };
        },
    };
    const cmd: DrawList.Command = .{ .image = .{ .rect = to, .width = px.width, .height = px.height, .pixels = px.pixels, .filter = opts.filter } };
    if (opts.fit == .cover) {
        try f.add(.{ .push_clip = rect });
        try f.add(cmd);
        try f.add(.pop_clip);
    } else try f.add(cmd);
}

const testing = std.testing;

test "contain fits the whole image, centered; fill stretches it; cover fills and clips" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const px: [8]u32 = @splat(0xffffffff);
    const img: Pixels = .{ .pixels = &px, .width = 4, .height = 2 };
    const rect: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    var f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 10, .w = 40, .h = 20 }, f.list.commands.items[0].image.rect);
    f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .fit = .fill });
    try testing.expectEqual(rect, f.list.commands.items[0].image.rect);
    f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .fit = .cover });
    const c = f.list.commands.items;
    try testing.expectEqual(rect, c[0].push_clip);
    try testing.expectEqual(Rect{ .x = -20, .y = 0, .w = 80, .h = 40 }, c[1].image.rect);
    try testing.expect(c[2] == .pop_clip);
}

test "an image says what it shows when it has a label; an empty one draws nothing" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const px: [1]u32 = .{0xffffffff};
    var f = try ui.begin(100, 100, 1);
    try image(&f, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .pixels = &px, .width = 1, .height = 1 }, .{ .label = "Logo" });
    try testing.expectEqual(.image, f.semantics.nodes.items[0].role);
    try testing.expectEqualStrings("Logo", f.semantics.nodes.items[0].label);
    f = try ui.begin(100, 100, 1);
    try image(&f, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .pixels = &.{}, .width = 0, .height = 0 }, .{});
    try testing.expectEqual(0, f.list.commands.items.len);
    try testing.expectEqual(0, f.semantics.nodes.items.len);
}
