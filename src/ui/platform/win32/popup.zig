// SPDX-License-Identifier: MIT

//! Popups on windows of their own on Windows (#1056), the part that
//! builds everywhere: where a popup goes on the screen. Its anchor, in
//! the window's pixels, is moved by the window's client origin onto the
//! screen and the popup placed next to it there by `frame.placeAligned`
//! (flipped, slid, shrunk) within the work area of the monitor the
//! anchor's middle is on, in whole pixels; its window is that box with
//! its margin (a shadow) around it. The window (`Window.zig`) makes the
//! popups' windows: layered (`UpdateLayeredWindow`, premultiplied
//! ARGB, so the shadow is see-through), owned by it, never activated.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/winmsg/window-features#layered-windows

const std = @import("std");
const frame = @import("../frame.zig");

/// The most popups a window has on windows of their own (a menu, its
/// submenu, a tooltip...); more stay unasked (logged).
pub const max_popups = 8;
/// The largest popup side and margin, in pixels: past them cut.
pub const max_side = 16384;
pub const max_margin = 256;

/// A rect in whole pixels.
pub const Box = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    /// The box grown by `m` on every side.
    pub fn grown(b: Box, m: i32) Box {
        return .{ .x = b.x - m, .y = b.y - m, .w = b.w + 2 * m, .h = b.h + 2 * m };
    }
};

/// Where a popup went: its box on the screen and the margin around it.
pub const Placed = struct {
    box: Box,
    margin: i32,

    /// The popup's window: the box and its margin.
    pub fn window(p: Placed) Box {
        return p.box.grown(p.margin);
    }
};

/// The screen point of a window pixel: `origin` is the window's client
/// area's top left on the screen.
pub fn onScreen(origin: [2]i32, x: f32, y: f32) [2]f32 {
    return .{ @as(f32, @floatFromInt(origin[0])) + finite(x), @as(f32, @floatFromInt(origin[1])) + finite(y) };
}

/// Places `ask` on the screen: next to its anchor (moved by `origin`
/// onto the screen) within `work`, the work area of the monitor its
/// anchor is on.
pub fn place(ask: frame.Popup, origin: [2]i32, work: Box) Placed {
    const at = onScreen(origin, ask.anchor.x, ask.anchor.y);
    const anchor: frame.Rect = .{ .x = at[0], .y = at[1], .w = @max(0, finite(ask.anchor.w)), .h = @max(0, finite(ask.anchor.h)) };
    const bounds: frame.Rect = .{ .x = @floatFromInt(work.x), .y = @floatFromInt(work.y), .w = @floatFromInt(@max(work.w, 1)), .h = @floatFromInt(@max(work.h, 1)) };
    const side_max: f32 = @floatFromInt(max_side);
    const r = frame.placeAligned(anchor, std.math.clamp(finite(ask.width), 1, side_max), std.math.clamp(finite(ask.height), 1, side_max), bounds, ask.side, finite(ask.gap), ask.end);
    // Whole pixels, then held to the work area again: rounding a side
    // up may pass its edge (review of #1056).
    const bw: i32 = @intFromFloat(std.math.clamp(@ceil(r.w), 1, @min(side_max, @as(f32, @floatFromInt(@max(work.w, 1))))));
    const bh: i32 = @intFromFloat(std.math.clamp(@ceil(r.h), 1, @min(side_max, @as(f32, @floatFromInt(@max(work.h, 1))))));
    const bx: i32 = std.math.clamp(@as(i32, @intFromFloat(@floor(r.x))), work.x, work.x + @max(work.w, 1) - bw);
    const by: i32 = std.math.clamp(@as(i32, @intFromFloat(@floor(r.y))), work.y, work.y + @max(work.h, 1) - bh);
    return .{
        .box = .{ .x = bx, .y = by, .w = bw, .h = bh },
        .margin = @intFromFloat(std.math.clamp(@ceil(finite(ask.margin)), 0, max_margin)),
    };
}

fn finite(v: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, -1e7, 1e7) else 0;
}

const testing = std.testing;

const screen: Box = .{ .x = 0, .y = 0, .w = 1920, .h = 1040 };

test "#1056: a popup goes below its anchor on the screen, by the window's place there" {
    const p = place(.{ .key = 1, .anchor = .{ .x = 10, .y = 20, .w = 80, .h = 24 }, .width = 200, .height = 300, .margin = 12 }, .{ 100, 50 }, screen);
    try testing.expectEqual(Box{ .x = 110, .y = 94, .w = 200, .h = 300 }, p.box);
    try testing.expectEqual(Box{ .x = 98, .y = 82, .w = 224, .h = 324 }, p.window());
}

test "#1056: near the screen's bottom it flips above; past the right edge it slides in" {
    // The window low on the screen: its menu goes above the anchor.
    const up = place(.{ .key = 1, .anchor = .{ .x = 10, .y = 20, .w = 80, .h = 24 }, .width = 200, .height = 300 }, .{ 0, 900 }, screen);
    try testing.expectEqual(@as(i32, 920 - 300), up.box.y);
    // A wide popup at the right edge: kept on the monitor.
    const r = place(.{ .key = 1, .anchor = .{ .x = 1800, .y = 0, .w = 50, .h = 20 }, .width = 300, .height = 100 }, .{ 0, 0 }, screen);
    try testing.expectEqual(@as(i32, 1920 - 300), r.box.x);
    // Beside a submenu's row, aligned with its end in a right-to-left frame.
    const s = place(.{ .key = 2, .parent = 1, .anchor = .{ .x = 400, .y = 100, .w = 200, .h = 30 }, .width = 150, .height = 60, .side = .left, .end = true }, .{ 0, 0 }, screen);
    try testing.expectEqual(Box{ .x = 250, .y = 70, .w = 150, .h = 60 }, s.box);
}

test "#1056: a hostile ask places a sane box" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]frame.Popup{
        .{ .key = 1, .anchor = .{ .x = nan, .y = inf, .w = -5, .h = nan }, .width = nan, .height = inf, .margin = nan, .gap = inf },
        .{ .key = 1, .anchor = .{ .x = 1e30, .y = -1e30, .w = 1e30, .h = 1 }, .width = 1e30, .height = -1, .margin = 1e9 },
    }) |ask| {
        const p = place(ask, .{ 0, 0 }, screen);
        try testing.expect(p.box.w >= 1 and p.box.w <= max_side and p.box.h >= 1 and p.box.h <= max_side);
        try testing.expect(p.margin >= 0 and p.margin <= max_margin);
        try testing.expect(p.box.x >= screen.x and p.box.y >= screen.y);
    }
}

test "#1056 review: a fractional size rounded up stays on the monitor" {
    const p = place(.{ .key = 1, .anchor = .{ .x = 1900, .y = 20, .w = 10, .h = 10 }, .width = 100.00001, .height = 100.00001 }, .{ 0, 0 }, screen);
    try testing.expect(p.box.x + p.box.w <= screen.x + screen.w);
    try testing.expect(p.box.y + p.box.h <= screen.y + screen.h);
    const tiny: Box = .{ .x = 10, .y = 10, .w = 50, .h = 50 };
    const q = place(.{ .key = 1, .anchor = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .width = 80.5, .height = 80.5 }, .{ 0, 0 }, tiny);
    try testing.expect(q.box.x >= tiny.x and q.box.x + q.box.w <= tiny.x + tiny.w and q.box.y + q.box.h <= tiny.y + tiny.h);
}
