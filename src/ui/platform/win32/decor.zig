// SPDX-License-Identifier: MIT

//! The window's frame on Windows when the app draws its own title bar
//! (#228), the parts that build everywhere: which hit-test code a
//! resize from some edges is (`WM_NCLBUTTONDOWN` with `HTLEFT`... starts
//! Windows' own size loop, so Snap and the keyboard work as for any
//! window), what the window menu offers in a state, and the hit test
//! that makes the app's maximize button Windows' (`HTMAXBUTTON`: Snap
//! Layouts on Windows 11 show when the pointer rests on it).
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-nchittest
//! https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/apply-snap-layout-menu

const std = @import("std");
const frame = @import("../frame.zig");

/// `WM_NCHITTEST`'s answers used here.
pub const ht = struct {
    pub const client = 1;
    pub const caption = 2;
    pub const maxbutton = 9;
    pub const left = 10;
    pub const right = 11;
    pub const top = 12;
    pub const topleft = 13;
    pub const topright = 14;
    pub const bottom = 15;
    pub const bottomleft = 16;
    pub const bottomright = 17;
};

/// The hit-test code of a resize from `edges` (one side, or a corner's
/// two); null for none or sides that face each other.
pub fn hitOfEdges(edges: frame.Edges) ?u32 {
    const e = edges;
    if ((e.top and e.bottom) or (e.left and e.right)) return null;
    if (e.top) return if (e.left) ht.topleft else if (e.right) ht.topright else ht.top;
    if (e.bottom) return if (e.left) ht.bottomleft else if (e.right) ht.bottomright else ht.bottom;
    if (e.left) return ht.left;
    if (e.right) return ht.right;
    return null;
}

/// A rectangle in the window's pixels (the client area's, which is the
/// whole window with no system frame).
pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// `WM_NCHITTEST` of a point in the window's pixels while the app draws
/// its frame: its maximize button's (`max_button`), else the client
/// area's (zui's own title bar and borders ask Windows to move and
/// resize as they're pressed).
pub fn hitTest(x: i32, y: i32, max_button: ?Rect) u32 {
    if (max_button) |b| if (x >= b.x and y >= b.y and x - b.x < b.w and y - b.y < b.h) return ht.maxbutton;
    return ht.client;
}

/// Which of the window menu's items are on in a state, as Windows' own
/// menu has them: restore only maximized or fullscreen, move, size and
/// maximize only floating.
pub const MenuStates = struct { restore: bool, move: bool, size: bool, minimize: bool, maximize: bool };

/// The window menu's items in `state`, for what the window `can` do.
pub fn menuStates(state: frame.State, can: frame.Capabilities) MenuStates {
    const floating = !state.maximized and !state.fullscreen;
    return .{ .restore = !floating, .move = floating, .size = floating, .minimize = can.minimize, .maximize = floating and can.maximize };
}

const testing = std.testing;

test "#228: a resize from some edges is Windows' hit-test code for them" {
    try testing.expectEqual(@as(?u32, ht.left), hitOfEdges(.{ .left = true }));
    try testing.expectEqual(@as(?u32, ht.right), hitOfEdges(.{ .right = true }));
    try testing.expectEqual(@as(?u32, ht.top), hitOfEdges(.{ .top = true }));
    try testing.expectEqual(@as(?u32, ht.bottom), hitOfEdges(.{ .bottom = true }));
    try testing.expectEqual(@as(?u32, ht.topleft), hitOfEdges(.{ .top = true, .left = true }));
    try testing.expectEqual(@as(?u32, ht.topright), hitOfEdges(.{ .top = true, .right = true }));
    try testing.expectEqual(@as(?u32, ht.bottomleft), hitOfEdges(.{ .bottom = true, .left = true }));
    try testing.expectEqual(@as(?u32, ht.bottomright), hitOfEdges(.{ .bottom = true, .right = true }));
    try testing.expectEqual(@as(?u32, null), hitOfEdges(.none));
    try testing.expectEqual(@as(?u32, null), hitOfEdges(.{ .left = true, .right = true }));
    try testing.expectEqual(@as(?u32, null), hitOfEdges(.{ .top = true, .bottom = true, .left = true }));
}

test "#228: the app's maximize button is Windows' (Snap Layouts), the rest the client area" {
    const b: Rect = .{ .x = 100, .y = 4, .w = 24, .h = 24 };
    try testing.expectEqual(@as(u32, ht.maxbutton), hitTest(100, 4, b));
    try testing.expectEqual(@as(u32, ht.maxbutton), hitTest(123, 27, b));
    try testing.expectEqual(@as(u32, ht.client), hitTest(124, 27, b)); // past its right edge
    try testing.expectEqual(@as(u32, ht.client), hitTest(99, 10, b));
    try testing.expectEqual(@as(u32, ht.client), hitTest(110, 10, null));
    try testing.expectEqual(@as(u32, ht.client), hitTest(110, 10, .{ .x = 100, .y = 4, .w = 0, .h = 24 }));
}

test "#228: the window menu as Windows' own, by state" {
    const all: frame.Capabilities = .{};
    const floating = menuStates(.{}, all);
    try testing.expectEqual(MenuStates{ .restore = false, .move = true, .size = true, .minimize = true, .maximize = true }, floating);
    const maxed = menuStates(.{ .maximized = true }, all);
    try testing.expectEqual(MenuStates{ .restore = true, .move = false, .size = false, .minimize = true, .maximize = false }, maxed);
    const full = menuStates(.{ .fullscreen = true }, all);
    try testing.expectEqual(MenuStates{ .restore = true, .move = false, .size = false, .minimize = true, .maximize = false }, full);
    const fixed = menuStates(.{}, .{ .maximize = false, .minimize = false });
    try testing.expect(!fixed.maximize and !fixed.minimize and fixed.move);
}
