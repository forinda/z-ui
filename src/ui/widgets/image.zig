// SPDX-License-Identifier: MIT

//! Image: pixels scaled into a rectangle, as CSS's `object-fit` does:
//! `contain` shows all of it, centered, `cover` fills the rectangle and
//! crops what's over, `fill` stretches it.
//!
//!     try zui.widgets.image(f, rect, .{ .pixels = px, .width = 64, .height = 64 }, .{ .label = "Logo" });
//!
//! The pixels are premultiplied ARGB (`render/Bitmap.zig`'s layout) and
//! borrowed: they must outlive the frame's rendering.
//!
//! `animation` plays an animated image (a GIF's `media.Animation`): the
//! frame its clock says, and a frame asked for when the next one is due
//! (`Frame.redrawIn`), so an idle window wakes only for it.
//!
//! Spec: https://www.w3.org/TR/css-images-3/#the-object-fit

const std = @import("std");
const path = @import("../render/path.zig");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Store = @import("../core/store.zig").Store;
const common = @import("common.zig");
/// An animated image's frames and timing (`zui.media.Animation`).
pub const Animation = @import("../media/animation.zig").Animation;

/// Premultiplied ARGB pixels, `width` × `height`, row after row.
pub const Pixels = struct { pixels: []const u32, width: usize, height: usize };

/// How the image is sized into its rectangle.
pub const Fit = enum { contain, cover, fill };

/// How an image is drawn.
pub const Options = struct {
    fit: Fit = .contain,
    filter: DrawList.Filter = .linear,
    /// #1157: corners rounded by this (logical px; half the side a
    /// circle: an avatar): the picture clipped to them.
    radius: f32 = 0,
    /// What it shows, for the semantic tree; empty for decoration.
    label: []const u8 = "",
    /// Tells apart animations built by the same call (in a loop).
    key: u64 = 0,
};

/// Plays `anim` in `rect`: from when it was first built, each frame for
/// its delay, looping as it says. Built every frame while shown; one not
/// built for a frame starts over when it's back. It keeps playing under
/// reduced motion (`Frame.reduceMotion`), as GNOME's apps keep GIFs
/// playing: what it shows is the app's content, not zui's motion. An app
/// that wants a still then draws `anim.frames[0]` with `image`.
pub fn animation(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, anim: *const Animation, opts: Options) (error{OutOfMemory} || Store.Error)!void {
    const st = try f.state(struct { start: ?i64 = null, last: i64 = 0 }, f.id(src, opts.key));
    // A clock that went back since the last frame (a test's, a system
    // clock set) starts over.
    if (st.start == null or f.time_ms < st.last) st.start = f.time_ms;
    st.last = f.time_ms;
    const shown = anim.at(@intCast(f.time_ms - st.start.?));
    // Off screen, no frames for it (#882); its clock goes on.
    if (shown.next_ms) |left| if (common.visible(f, rect) != null) f.redrawIn(left);
    if (anim.frames.len == 0) return image(f, rect, .{ .pixels = &.{}, .width = 0, .height = 0 }, opts);
    try image(f, rect, .{ .pixels = anim.frames[shown.index].pixels, .width = anim.width, .height = anim.height }, opts);
}

/// Draws `px` into `rect` (pixels). An image with no pixels, or fewer
/// than its size says, draws nothing.
/// Where something `iw` × `ih` goes in `rect` by `fit`: centered.
pub fn fitted(rect: Rect, iw: f32, ih: f32, fit: Fit) Rect {
    if (fit == .fill or iw <= 0 or ih <= 0) return rect;
    const sx = rect.w / iw;
    const sy = rect.h / ih;
    const s = if (fit == .contain) @min(sx, sy) else @max(sx, sy);
    return .{ .x = rect.x + (rect.w - iw * s) / 2, .y = rect.y + (rect.h - ih * s) / 2, .w = iw * s, .h = ih * s };
}

pub fn image(f: *Ui.Frame, rect: Rect, px: Pixels, opts: Options) error{OutOfMemory}!void {
    if (opts.label.len > 0) try f.describe(.{ .role = .image, .label = opts.label, .bounds = rect });
    if (px.width == 0 or px.height == 0 or px.pixels.len / px.width < px.height) return;
    const to = fitted(rect, @floatFromInt(px.width), @floatFromInt(px.height), opts.fit);
    const cmd: DrawList.Command = .{ .image = .{ .bounds = to, .pixel_width = px.width, .pixel_height = px.height, .pixels = px.pixels, .filter = opts.filter } };
    const r = if (opts.radius > 0 and std.math.isFinite(opts.radius)) @min(opts.radius * f.scale, @min(rect.w, rect.h) / 2) else 0;
    if (r > 0) {
        // Clipped to the rounded box (the cover's overflow with it).
        const buf = try f.arena.create([18]path.Segment);
        const clip: path.Path = .{ .segments = path.roundedRect(buf, rect, .all(r)), .paint = .{ .solid = .hex(0xffffff) } };
        try f.draw(.{ .push_group = .{ .bounds = rect, .clip = clip } });
        try f.draw(cmd);
        try f.draw(.pop_group);
        return;
    }
    if (opts.fit == .cover) {
        try f.draw(.{ .push_clip = rect });
        try f.draw(cmd);
        try f.draw(.pop_clip);
    } else try f.draw(cmd);
}

const testing = std.testing;

test "#1157: a rounded picture is clipped to its rounded box; a radius past half the side a circle" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const px: [8]u32 = @splat(0xffffffff);
    const img: Pixels = .{ .pixels = &px, .width = 4, .height = 2 };
    const rect: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    var f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .fit = .cover, .radius = 100 });
    const c = f.list.commands.items;
    try testing.expectEqual(rect, c[0].push_group.bounds);
    try testing.expect(c[0].push_group.clip != null);
    try testing.expect(c[1] == .image);
    try testing.expect(c[2] == .pop_group);
    f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .radius = std.math.nan(f32) });
    try testing.expect(f.list.commands.items[0] == .image);
}

test "contain fits the whole image, centered; fill stretches it; cover fills and clips" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const px: [8]u32 = @splat(0xffffffff);
    const img: Pixels = .{ .pixels = &px, .width = 4, .height = 2 };
    const rect: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    var f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 10, .w = 40, .h = 20 }, f.list.commands.items[0].image.bounds);
    f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .fit = .fill });
    try testing.expectEqual(rect, f.list.commands.items[0].image.bounds);
    f = try ui.begin(100, 100, 1);
    try image(&f, rect, img, .{ .fit = .cover });
    const c = f.list.commands.items;
    try testing.expectEqual(rect, c[0].push_clip);
    try testing.expectEqual(Rect{ .x = -20, .y = 0, .w = 80, .h = 40 }, c[1].image.bounds);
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

test "an animation shows the frame its time says and asks for a frame when the next is due" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var a0: [1]u32 = .{0xffff0000};
    var a1: [1]u32 = .{0xff00ff00};
    var frames = [_]@import("../media/animation.zig").Frame{ .{ .pixels = &a0, .delay_ms = 100 }, .{ .pixels = &a1, .delay_ms = 300 } };
    const anim: Animation = .{ .width = 1, .height = 1, .frames = &frames, .plays = 1 };
    const At = struct {
        /// Builds a frame at `ms` with `n` animations (keys 0…), one call
        /// site; the pixels the first shows.
        fn build(u: *Ui, a: *const Animation, ms: i64, n: usize, redraw: *?u32) !*const u32 {
            u.clock_ms = ms;
            var f = try u.begin(100, 100, 1);
            for (0..n) |k| try animation(&f, @src(), .{ .x = 0, .y = 0, .w = 10, .h = 10 }, a, .{ .key = k });
            redraw.* = f.redraw_in;
            return &f.list.commands.items[0].image.pixels[0];
        }
    };
    var redraw: ?u32 = null;
    // It starts when first built.
    try testing.expectEqual(&a0[0], try At.build(&ui, &anim, 5000, 1, &redraw));
    try testing.expectEqual(100, redraw.?);
    try testing.expectEqual(&a1[0], try At.build(&ui, &anim, 5150, 1, &redraw));
    try testing.expectEqual(null, redraw); // played once: it stays
    // A second by key starts at its own time.
    try testing.expectEqual(&a1[0], try At.build(&ui, &anim, 5200, 2, &redraw));
    try testing.expectEqual(100, redraw.?); // the new one's first frame
}

test "#882: an animation off screen asks for no frames, and goes on from its time when it's back" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var a0: [1]u32 = .{0xffff0000};
    var a1: [1]u32 = .{0xff00ff00};
    var frames = [_]@import("../media/animation.zig").Frame{ .{ .pixels = &a0, .delay_ms = 100 }, .{ .pixels = &a1, .delay_ms = 100 } };
    const anim: Animation = .{ .width = 1, .height = 1, .frames = &frames, .plays = 1 };
    for ([_]struct { Rect, ?u32 }{
        .{ .{ .x = 0, .y = 0, .w = 10, .h = 10 }, 100 },
        .{ .{ .x = 500, .y = 0, .w = 10, .h = 10 }, null }, // past the window
        .{ .{ .x = 0, .y = -20, .w = 10, .h = 10 }, null },
    }) |c| {
        var f = try ui.begin(100, 100, 1);
        try animation(&f, @src(), c[0], &anim, .{});
        try testing.expectEqual(c[1], f.redraw_in);
    }
}

test "#882 review: an animation on screen asks for its frame whatever the node built before it" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var a0: [1]u32 = .{0xffff0000};
    var a1: [1]u32 = .{0xff00ff00};
    var frames = [_]@import("../media/animation.zig").Frame{ .{ .pixels = &a0, .delay_ms = 100 }, .{ .pixels = &a1, .delay_ms = 100 } };
    const anim: Animation = .{ .width = 1, .height = 1, .frames = &frames, .plays = 1 };
    var f = try ui.begin(100, 100, 1);
    // A labelled picture scrolled out of view, then the animation in it.
    try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 100, .h = 100 } });
    try image(&f, .{ .x = 0, .y = 500, .w = 10, .h = 10 }, .{ .pixels = &a0, .width = 1, .height = 1 }, .{ .label = "Gone" });
    try f.draw(.pop_clip);
    try testing.expect(f.semantics.nodes.items[f.semantics.nodes.items.len - 1].state.clipped);
    try animation(&f, @src(), .{ .x = 0, .y = 0, .w = 10, .h = 10 }, &anim, .{});
    try testing.expectEqual(100, f.redraw_in);
}

test "review of #369: a clock that goes back, past or not past the start, starts the animation over" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var a0: [1]u32 = .{0xffff0000};
    var a1: [1]u32 = .{0xff00ff00};
    var frames = [_]@import("../media/animation.zig").Frame{ .{ .pixels = &a0, .delay_ms = 100 }, .{ .pixels = &a1, .delay_ms = 300 } };
    const anim: Animation = .{ .width = 1, .height = 1, .frames = &frames, .plays = 1 };
    const At = struct {
        fn build(u: *Ui, a: *const Animation, ms: i64) !*const u32 {
            u.clock_ms = ms;
            var f = try u.begin(100, 100, 1);
            try animation(&f, @src(), .{ .x = 0, .y = 0, .w = 10, .h = 10 }, a, .{});
            return &f.list.commands.items[0].image.pixels[0];
        }
    };
    try testing.expectEqual(&a0[0], try At.build(&ui, &anim, 5000));
    try testing.expectEqual(&a1[0], try At.build(&ui, &anim, 5150));
    try testing.expectEqual(&a0[0], try At.build(&ui, &anim, 5100)); // back 50 ms: over
    try testing.expectEqual(&a0[0], try At.build(&ui, &anim, 5150)); // 50 ms in
}
