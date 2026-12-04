// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The window's frame: who draws the title bar and borders, what state
//! the window is in (maximized, tiled, fullscreen), which controls the
//! system supports, and what the app asks of it (move, resize, minimize,
//! maximize, the window menu, close). Every backend has these; on Wayland
//! they map onto xdg-shell's xdg_toplevel and xdg-decoration:
//! https://wayland.app/protocols/xdg-shell#xdg_toplevel
//! https://wayland.app/protocols/xdg-decoration-unstable-v1

const Event = @import("event.zig").Event;

/// Who draws the title bar and the window's borders.
pub const Decorations = enum {
    /// The app does (client-side decorations): zui's title bar, or the
    /// app's own. GNOME, and any compositor without xdg-decoration.
    client,
    /// The system does (server-side decorations): KDE, Sway, wlroots.
    server,
};

/// Sides of the window, as xdg_toplevel's resize_edge bits: a resize from
/// a corner has two (`top` and `left` is the top left corner).
pub const Edges = packed struct(u4) {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,

    /// No side.
    pub const none: Edges = .{};

    /// Whether any side is set.
    pub fn any(e: Edges) bool {
        return @as(u4, @bitCast(e)) != 0;
    }
};

/// What the system says about the window: each change comes with a
/// configure (Wayland) and a new frame.
pub const State = struct {
    maximized: bool = false,
    fullscreen: bool = false,
    /// Sides touching another window or the screen's edge (tiling): no
    /// rounded corners, shadow or resize edge there.
    tiled: Edges = .none,
};

/// Which window controls the system supports (xdg_toplevel
/// wm_capabilities). A control it doesn't support is hidden. All are
/// supported until the system says otherwise.
pub const Capabilities = struct {
    window_menu: bool = true,
    maximize: bool = true,
    fullscreen: bool = true,
    minimize: bool = true,
};

/// What the app asks of the window, from its title bar and borders.
pub const Request = union(enum) {
    /// Let the system move the window with the pointer: sent while the
    /// button that pressed the title bar is held.
    move,
    /// Let the system resize the window from these edges, the same way.
    resize: Edges,
    /// Hide the window. Wayland never says whether it is minimized.
    minimize,
    maximize,
    unmaximize,
    /// Open the system's window menu at this point (pixels).
    window_menu: Event.Point,
    /// Close, as the system's close button does: the app gets a `close`
    /// event.
    close,
};

test "edges have xdg_toplevel's resize_edge values" {
    const std = @import("std");
    try std.testing.expectEqual(1, @as(u4, @bitCast(Edges{ .top = true })));
    try std.testing.expectEqual(2, @as(u4, @bitCast(Edges{ .bottom = true })));
    try std.testing.expectEqual(4, @as(u4, @bitCast(Edges{ .left = true })));
    try std.testing.expectEqual(10, @as(u4, @bitCast(Edges{ .bottom = true, .right = true })));
    try std.testing.expect(!Edges.none.any());
}
