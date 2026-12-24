// SPDX-License-Identifier: MIT

//! #793: an X11 window's popups on windows of their own: menus,
//! dropdowns and tooltips past the window's edge, as Wayland's
//! xdg_popups (`WindowFrame.Popup`). X has no positioner: zui places
//! each one itself, next to its anchor on the monitor the anchor is on
//! (RandR's CRTCs, else the screen), with the same rule a popup follows
//! inside a window (`WindowFrame.placeAligned`: flipped, slid, shrunk).
//!
//! Each is an override-redirect child of the root (X protocol §
//! CreateWindow: the window manager neither frames nor moves it), at
//! depth 32 on the screen's ARGB visual so its margin (a shadow) is
//! see-through under a compositing manager, with save-under, and
//! typed for the compositor (EWMH § _NET_WM_WINDOW_TYPE: POPUP_MENU for
//! a grabbing one, TOOLTIP for the rest;
//! https://specifications.freedesktop.org/wm-spec/latest/) and tied to
//! its window (ICCCM § 4.1.2.6 WM_TRANSIENT_FOR:
//! https://x.org/releases/X11R7.6/doc/xorg-docs/specs/ICCCM/icccm.html).
//! `Window.zig` makes, moves, draws and destroys them and grabs the
//! pointer and keyboard for menus; this file holds what builds
//! everywhere: the state, the CreateWindow request, the placing.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const WindowFrame = @import("../frame.zig");

/// The widest margin around a popup's box, in pixels (a shadow's).
pub const max_margin = 256;

/// A popup the window has open.
pub const Popup = struct {
    /// What the app asked for last (`syncPopups`).
    ask: WindowFrame.Popup,
    /// Its window's XID.
    xid: u32,
    /// Where it is: its box on the root, and the margin round it.
    placed: Placed,
    /// MapWindow sent (at its first `presentPopup`).
    mapped: bool = false,
    /// Its place told to the app (`popupPlaces`) since it last moved: a
    /// frame built for it draws where it is.
    reported: bool = false,
    /// Ended by someone else (destroyed, unmapped, its window unmapped):
    /// `Place.done`.
    done: bool = false,
    /// Its XID is gone (another client destroyed it): nothing more sent
    /// about it.
    destroyed: bool = false,
    /// Its pixels (`frame`), their size, and whether a frame is in them.
    pixels: []u32 = &.{},
    pixels_width: i32 = 0,
    pixels_height: i32 = 0,
    drawn: bool = false,
    /// The next present must send it whole (new pixels, strips that
    /// didn't fit).
    stale: bool = true,
    /// The cursor set on its window (0: none yet).
    cursor: u32 = 0,
    /// The sequence number of its last ConfigureWindow: a
    /// ConfigureNotify before it answers an older move.
    configure_seq: u64 = 0,
};

/// Where a popup goes on the root: its box (x, y, width, height, as the
/// app sees it) and the margin drawn round it.
pub const Placed = struct {
    box: [4]i32,
    margin: i32,

    /// Its window on the root: the box grown by the margin.
    pub fn window(p: Placed) [4]i32 {
        return .{ p.box[0] - p.margin, p.box[1] - p.margin, p.box[2] + 2 * p.margin, p.box[3] + 2 * p.margin };
    }
};

/// The monitor holding the point `x`, `y` on the root (`monitors`:
/// RandR's lit CRTCs, x, y, width, height), else the screen's whole
/// (`screen`: width, height): where a popup anchored there is kept.
pub fn monitorOf(monitors: []const [4]i32, x: f32, y: f32, screen: [2]i32) [4]i32 {
    for (monitors) |m| {
        const fx: f32 = @floatFromInt(m[0]);
        const fy: f32 = @floatFromInt(m[1]);
        if (x >= fx and y >= fy and x < fx + @as(f32, @floatFromInt(m[2])) and y < fy + @as(f32, @floatFromInt(m[3]))) return m;
    }
    return .{ 0, 0, screen[0], screen[1] };
}

/// Where popup `a` goes: its anchor moved by `origin` (the window's
/// place on the root) onto the root, placed on the monitor its anchor's
/// middle is on (`monitorOf`) by `WindowFrame.placeAligned`; whole
/// pixels, positions within X's 16 bits, sides 1 to `max_side` less the
/// margin. NaN and nonsense end up inside, never a panic.
pub fn place(a: WindowFrame.Popup, origin: [2]i32, monitors: []const [4]i32, screen: [2]i32) Placed {
    const ox: f32 = @floatFromInt(origin[0]);
    const oy: f32 = @floatFromInt(origin[1]);
    const anchor: WindowFrame.Rect = .{ .x = a.anchor.x + ox, .y = a.anchor.y + oy, .w = a.anchor.w, .h = a.anchor.h };
    const m = monitorOf(monitors, anchor.x + anchor.w / 2, anchor.y + anchor.h / 2, screen);
    const bounds: WindowFrame.Rect = .{ .x = @floatFromInt(m[0]), .y = @floatFromInt(m[1]), .w = @floatFromInt(m[2]), .h = @floatFromInt(m[3]) };
    const r = WindowFrame.placeAligned(anchor, a.width, a.height, bounds, a.side, a.gap, a.end);
    const margin = whole(a.margin, 0, max_margin);
    const most = WindowFrame.max_side - 2 * margin;
    // Its edges rounded, not its corner and size apart: rounding both
    // up could take the far edge past the monitor's.
    const x = whole(r.x, -32768 + margin, 32767 - margin);
    const y = whole(r.y, -32768 + margin, 32767 - margin);
    return .{ .box = .{
        x,
        y,
        std.math.clamp(whole(r.x + r.w, -32768, 32767) - x, 1, most),
        std.math.clamp(whole(r.y + r.h, -32768, 32767) - y, 1, most),
    }, .margin = margin };
}

/// `v` rounded to a whole number within `lo`..`hi` (NaN: `lo`).
fn whole(v: f32, lo: i32, hi: i32) i32 {
    if (!(v == v)) return lo;
    return @intFromFloat(std.math.clamp(@round(v), @as(f32, @floatFromInt(lo)), @as(f32, @floatFromInt(hi))));
}

/// The event masks a popup's window selects: exposures and its
/// structure (another client destroying, unmapping or moving it), and
/// without XI2 the core pointer's events (`core_pointer`).
pub const ExposureMask = 1 << 15;
pub const StructureNotifyMask = 1 << 17;

/// CreateWindow for a popup `xid` at `at` (x, y, width, height) on
/// `root`: depth 32 on `visual` with `colormap` (a window of another
/// depth than its parent needs both, and a border pixel), no
/// background (nothing cleared before a frame), no border, NorthWest
/// bit gravity, override-redirect (no window manager frame), save-under,
/// `mask`'s events.
pub fn createWindow(buf: *[64]u8, xid: u32, root: u32, at: [4]i32, visual: u32, colormap: u32, mask: u32) []const u8 {
    var w = wire.Writer.begin(buf, 1, 32); // CreateWindow, depth 32
    w.card32(xid);
    w.card32(root);
    w.int16(@intCast(std.math.clamp(at[0], -32768, 32767)));
    w.int16(@intCast(std.math.clamp(at[1], -32768, 32767)));
    w.card16(@intCast(std.math.clamp(at[2], 1, 65535)));
    w.card16(@intCast(std.math.clamp(at[3], 1, 65535)));
    w.card16(0); // border width
    w.card16(1); // InputOutput
    w.card32(visual);
    w.values(&.{
        .{ 0x1, 0 }, // background-pixmap None
        .{ 0x8, 0 }, // border-pixel
        .{ 0x10, 1 }, // bit-gravity NorthWest
        .{ 0x200, 1 }, // override-redirect
        .{ 0x400, 1 }, // save-under
        .{ 0x800, mask },
        .{ 0x2000, colormap },
    }, false);
    return w.finish(64 / 4) catch unreachable;
}

/// ConfigureWindow moving and sizing `xid` to `at`.
pub fn configureWindow(buf: *[28]u8, xid: u32, at: [4]i32) []const u8 {
    var w = wire.Writer.begin(buf, 12, 0); // ConfigureWindow
    w.card32(xid);
    w.card16(0xf); // x, y, width, height
    w.skip(2);
    w.card32(@bitCast(std.math.clamp(at[0], -32768, 32767)));
    w.card32(@bitCast(std.math.clamp(at[1], -32768, 32767)));
    w.card32(@intCast(std.math.clamp(at[2], 1, 65535)));
    w.card32(@intCast(std.math.clamp(at[3], 1, 65535)));
    return w.finish(7) catch unreachable;
}

const testing = std.testing;

fn ask(x: f32, y: f32, w: f32, h: f32, side: WindowFrame.Side) WindowFrame.Popup {
    return .{ .key = 1, .anchor = .{ .x = x, .y = y, .w = 30, .h = 10 }, .width = w, .height = h, .side = side };
}

test "#793: a popup goes next to its anchor on the root, kept on the anchor's monitor: flipped, slid, shrunk; the margin round it" {
    const screen: [2]i32 = .{ 3000, 1200 };
    const two = [_][4]i32{ .{ 0, 0, 1920, 1080 }, .{ 1920, 0, 1080, 1200 } };
    // Below, at the anchor's start, the window 100, 50 on the root.
    var a = ask(10, 20, 200, 100, .below);
    a.gap = 2;
    a.margin = 25;
    const p = place(a, .{ 100, 50 }, &two, screen);
    try testing.expectEqual([4]i32{ 110, 82, 200, 100 }, p.box);
    try testing.expectEqual([4]i32{ 85, 57, 250, 150 }, p.window());
    // Near the first monitor's bottom: above.
    try testing.expectEqual([4]i32{ 110, 960, 200, 100 }, place(ask(10, 1010, 200, 100, .below), .{ 100, 50 }, &two, screen).box);
    // Near its right edge: slid back onto it, not onto the next.
    try testing.expectEqual([4]i32{ 1720, 80, 200, 100 }, place(ask(1800, 20, 200, 100, .below), .{ 100, 50 }, &two, screen).box);
    // On the second monitor: kept on it, flipped left of a right anchor.
    try testing.expectEqual([4]i32{ 2700, 70, 200, 100 }, place(ask(2900, 20, 200, 100, .right), .{ 0, 50 }, &two, screen).box);
    // Taller than either side's room: shrunk to the roomier side.
    try testing.expectEqual([4]i32{ 10, 510, 200, 570 }, place(ask(10, 500, 200, 2000, .below), .{ 0, 0 }, &two, screen).box);
    // Without RandR (no monitors), or off every monitor: the screen.
    try testing.expectEqual([4]i32{ 2800, 30, 200, 100 }, place(ask(2900, 20, 200, 100, .below), .{ 0, 0 }, &.{}, screen).box);
    try testing.expectEqual([4]i32{ 2800, 30, 200, 100 }, place(ask(-20, 20, 200, 100, .below), .{ 5000, 0 }, &two, screen).box);
    // Its end lined up with the anchor's (right to left).
    var e = ask(300, 20, 200, 100, .below);
    e.end = true;
    try testing.expectEqual([4]i32{ 130, 30, 200, 100 }, place(e, .{ 0, 0 }, &two, screen).box);
}

test "#793: review of #938: rounded to whole pixels, a popup stays on its monitor" {
    const screen: [2]i32 = .{ 3000, 1200 };
    const two = [_][4]i32{ .{ 0, 0, 1920, 1080 }, .{ 1920, 0, 1080, 1200 } };
    for ([_]f32{ 200.5, 200.4, 199.5, 0.5 }) |w| {
        const p = place(ask(2900, 20, w, 100.5, .below), .{ 0, 0 }, &two, screen);
        try testing.expect(p.box[0] >= 1920 and p.box[0] + p.box[2] <= 3000);
        try testing.expect(p.box[1] + p.box[3] <= 1200 and p.box[2] >= 1);
    }
}

test "#793: placing nonsense: NaN, huge and negative sizes, margins and anchors stay within X's numbers" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]f32{ nan, inf, -inf, -5, 0, 1e30 }) |v| {
        var a: WindowFrame.Popup = .{ .key = 1, .anchor = .{ .x = v, .y = v, .w = v, .h = v }, .width = v, .height = v, .gap = v, .margin = v };
        for ([_][2]i32{ .{ 0, 0 }, .{ 32767, -32768 } }) |o| {
            const p = place(a, o, &.{.{ 0, 0, 1920, 1080 }}, .{ 1920, 1080 });
            try testing.expect(p.margin >= 0 and p.margin <= max_margin);
            try testing.expect(p.box[2] >= 1 and p.box[2] + 2 * p.margin <= WindowFrame.max_side);
            try testing.expect(p.box[3] >= 1 and p.box[3] + 2 * p.margin <= WindowFrame.max_side);
            const w = p.window();
            try testing.expect(w[0] >= -32768 and w[0] <= 32767 and w[1] >= -32768 and w[1] <= 32767);
        }
        a.side = .left;
        _ = place(a, .{ 0, 0 }, &.{}, .{ 0, 0 });
    }
}

test "#793: a popup's CreateWindow: depth 32, its visual and colormap, override-redirect and save-under, no background" {
    var buf: [64]u8 = undefined;
    const r = createWindow(&buf, 0x400010, 0x100, .{ -5, 7, 250, 150 }, 0x60, 0x400011, ExposureMask | StructureNotifyMask);
    try testing.expectEqual(1, r[0]);
    try testing.expectEqual(32, r[1]);
    try testing.expectEqual(r.len / 4, std.mem.readInt(u16, r[2..4], .little));
    try testing.expectEqual(0x400010, std.mem.readInt(u32, r[4..8], .little));
    try testing.expectEqual(0x100, std.mem.readInt(u32, r[8..12], .little));
    try testing.expectEqual(-5, std.mem.readInt(i16, r[12..14], .little));
    try testing.expectEqual(250, std.mem.readInt(u16, r[16..18], .little));
    try testing.expectEqual(0x60, std.mem.readInt(u32, r[24..28], .little));
    try testing.expectEqual(0x2e19, std.mem.readInt(u32, r[28..32], .little));
    // The values in their bits' order.
    var vals: [7]u32 = undefined;
    for (&vals, 0..) |*v, i| v.* = std.mem.readInt(u32, r[32 + 4 * i ..][0..4], .little);
    try testing.expectEqual([7]u32{ 0, 0, 1, 1, 1, ExposureMask | StructureNotifyMask, 0x400011 }, vals);
    var b28: [28]u8 = undefined;
    const c = configureWindow(&b28, 0x400010, .{ -40000, 3, 0, 70000 });
    try testing.expectEqual(7, std.mem.readInt(u16, c[2..4], .little));
    try testing.expectEqual(-32768, std.mem.readInt(i32, c[12..16], .little));
    try testing.expectEqual(1, std.mem.readInt(u32, c[20..24], .little));
    try testing.expectEqual(65535, std.mem.readInt(u32, c[24..28], .little));
}
