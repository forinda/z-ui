// SPDX-License-Identifier: MIT

//! The window's frame: who draws the title bar and borders, what state
//! the window is in (maximized, tiled, fullscreen), which controls the
//! system supports, and what the app asks of it (move, resize, minimize,
//! maximize, fullscreen, the window menu, close, size limits). Every backend has these; on Wayland
//! they map onto xdg-shell's xdg_toplevel and xdg-decoration:
//! https://wayland.app/protocols/xdg-shell#xdg_toplevel
//! https://wayland.app/protocols/xdg-decoration-unstable-v1
//!
//! Popups on surfaces of their own (`Popup`, `Place`): menus, dropdowns
//! and tooltips placed by the system next to an anchor, past the
//! window's edge if need be (xdg_popup with an xdg_positioner):
//! https://wayland.app/protocols/xdg-shell#xdg_popup

const std = @import("std");
const Event = @import("event.zig").Event;
/// A rectangle in pixels (the draw list's).
pub const Rect = @import("../render/DrawList.zig").Rect;

/// Which side of its anchor a popup goes.
pub const Side = enum { below, above, right, left };

/// A popup the window shows on a surface of its own, placed by the
/// system (`syncPopups` of a window that has them): everything in the
/// window's pixels.
pub const Popup = struct {
    /// Which popup: the same from frame to frame while it is open; not 0.
    key: u64,
    /// The popup it opens from (a submenu's menu), by key; 0 for the
    /// window itself.
    parent: u64 = 0,
    /// What it goes next to (a button, a menu's row).
    anchor: Rect,
    /// The size it asks for (its box); the system may give less.
    width: f32,
    height: f32,
    /// The side of `anchor` it goes, aligned with the anchor's start;
    /// flipped to the other side, slid along or shrunk where it wouldn't
    /// fit on the screen.
    side: Side = .below,
    /// Space between it and `anchor`.
    gap: f32 = 0,
    /// Aligned with the anchor's end instead (its right edge, below or
    /// above it; its bottom, beside it): a right-to-left UI's popups.
    end: bool = false,
    /// Takes the pointer and keyboard while open (a menu): a press
    /// outside the app closes it (`Place.done`). A tooltip takes none.
    grab: bool = false,
    /// Room drawn around the box on every side (a shadow), outside where
    /// it is placed.
    margin: f32 = 0,
};

/// Where the system put a popup (`Popup`): its box in the window's
/// pixels (outside the window, maybe), or `done` once the system
/// closed it (a press outside the app while it had the grab).
pub const Place = struct {
    key: u64,
    /// Null until the system placed it.
    box: ?Rect = null,
    done: bool = false,
};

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
    /// Fill the screen the window is on, with no title bar or borders;
    /// `State.fullscreen` says when the system did.
    fullscreen,
    unfullscreen,
    /// Open the system's window menu at this point (pixels).
    window_menu: Event.Point,
    /// Close, as the system's close button does: the app gets a `close`
    /// event.
    close,
};

/// Largest window side, in logical pixels (as Wayland buffers allow).
pub const max_side = 16383;

/// The smallest and largest size the app allows, in logical pixels; 0
/// is no limit (xdg_toplevel's set_min_size and set_max_size). The
/// system keeps the window within them when the user resizes it; a min
/// equal to the max on a side makes that side fixed.
pub const Limits = struct {
    min_width: i32 = 0,
    min_height: i32 = 0,
    max_width: i32 = 0,
    max_height: i32 = 0,

    /// The limits made valid, as xdg-shell requires: negatives are 0,
    /// sides over `max_side` cut to it, a max below its min raised to it.
    pub fn sane(l: Limits) Limits {
        const min_w = side(l.min_width);
        const min_h = side(l.min_height);
        const max_w = side(l.max_width);
        const max_h = side(l.max_height);
        return .{
            .min_width = min_w,
            .min_height = min_h,
            .max_width = if (max_w != 0) @max(max_w, min_w) else 0,
            .max_height = if (max_h != 0) @max(max_h, min_h) else 0,
        };
    }

    fn side(n: i32) i32 {
        return @min(@max(n, 0), max_side);
    }

    /// `width` × `height` within the limits.
    pub fn clamp(l: Limits, width: i32, height: i32) [2]i32 {
        return .{ within(width, l.min_width, l.max_width), within(height, l.min_height, l.max_height) };
    }

    fn within(n: i32, min: i32, max: i32) i32 {
        const at_least = @max(n, min);
        return if (max != 0) @min(at_least, max) else at_least;
    }

    /// Whether the width can't change (min and max equal).
    pub fn fixedWidth(l: Limits) bool {
        return l.max_width != 0 and l.max_width == l.min_width;
    }

    /// Whether the height can't change (min and max equal).
    pub fn fixedHeight(l: Limits) bool {
        return l.max_height != 0 and l.max_height == l.min_height;
    }
};

/// Which stack a layer surface goes in (wlr-layer-shell's `layer`),
/// bottom to top.
pub const LayerKind = enum(u32) { background = 0, bottom = 1, top = 2, overlay = 3 };

/// Whether a layer surface takes the keyboard
/// (`keyboard_interactivity`): never, all of it while shown (a
/// launcher), or when clicked like a window (v4).
pub const KeyboardInteractivity = enum(u32) { none = 0, exclusive = 1, on_demand = 2 };

/// Distance from each anchored edge, in logical px.
pub const Margins = struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 };

/// A layer-shell surface (#807: `Ui.openLayer`): a panel, dock,
/// launcher or on-screen display, stuck to edges of an output.
pub const Layer = struct {
    /// Its name for screen readers; layer surfaces have no title bar.
    title: []const u8 = "",
    layer: LayerKind = .top,
    /// The edges it sticks to (their bits are layer-shell's anchor bits).
    anchor: Edges = .none,
    /// In logical px; 0 stretches it between the two anchors across
    /// that axis, which must both be set.
    width: i32 = 0,
    height: i32 = 0,
    /// Room kept for it on its anchored edge (a panel's height); 0: none,
    /// -1: put over everything, others' zones too.
    exclusive_zone: i32 = 0,
    margin: Margins = .{},
    keyboard: KeyboardInteractivity = .none,
    /// The output's connector name ("DP-1"); null, or one not found:
    /// the compositor's choice.
    output: ?[]const u8 = null,
    /// What it is ("panel", "osd"), for the compositor's rules; cut at
    /// `max_namespace` bytes on a character.
    namespace: []const u8 = "",

    pub const max_namespace = 64;
    pub const max_output = 64;

    /// `InvalidLayer`: a side of 0 without both its anchors, a negative
    /// one or one past `max_side`, a zone below -1 (the compositor would
    /// end the connection).
    pub fn check(l: Layer) error{InvalidLayer}!void {
        if (l.width < 0 or l.height < 0 or l.width > max_side or l.height > max_side) return error.InvalidLayer;
        if (l.exclusive_zone < -1) return error.InvalidLayer;
        if (l.width == 0 and !(l.anchor.left and l.anchor.right)) return error.InvalidLayer;
        if (l.height == 0 and !(l.anchor.top and l.anchor.bottom)) return error.InvalidLayer;
    }
};

/// Where a session lock is (#808, ext-session-lock-v1): none, asked,
/// or held (the compositor shows only the app's lock surfaces).
pub const LockState = enum { none, locking, locked };

comptime {
    // Edges are layer-shell's anchor bits as they stand.
    std.debug.assert(@as(u4, @bitCast(Edges{ .top = true })) == 1);
    std.debug.assert(@as(u4, @bitCast(Edges{ .bottom = true })) == 2);
    std.debug.assert(@as(u4, @bitCast(Edges{ .left = true })) == 4);
    std.debug.assert(@as(u4, @bitCast(Edges{ .right = true })) == 8);
}

test "#807: a layer's size needs its anchors across a side of 0, and no side is negative" {
    try Layer.check(.{ .width = 300, .height = 40 });
    try Layer.check(.{ .anchor = .{ .left = true, .right = true, .top = true }, .height = 32 });
    try Layer.check(.{ .anchor = .{ .left = true, .right = true, .top = true, .bottom = true } });
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .anchor = .{ .left = true }, .height = 32 }));
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .width = 300, .anchor = .{ .top = true } }));
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .width = -1, .height = 4 }));
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .width = 4, .height = -4 }));
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .width = 4, .height = 4, .exclusive_zone = -2 }));
    try Layer.check(.{ .width = 4, .height = 4, .exclusive_zone = -1 });
    try std.testing.expectError(error.InvalidLayer, Layer.check(.{ .width = max_side + 1, .height = 4 }));
}

test "limits are made valid, and sizes kept within them" {
    const l = (Limits{ .min_width = -5, .min_height = 200, .max_width = 1 << 20, .max_height = 100 }).sane();
    try std.testing.expectEqual(Limits{ .min_width = 0, .min_height = 200, .max_width = max_side, .max_height = 200 }, l);
    try std.testing.expect(l.fixedHeight());
    try std.testing.expect(!l.fixedWidth());
    try std.testing.expect(!(Limits{}).fixedWidth()); // 0 and 0: no limit, not fixed
    try std.testing.expectEqual([2]i32{ 50, 200 }, l.clamp(50, 10));
    const m: Limits = .{ .min_width = 300, .max_width = 600 };
    try std.testing.expectEqual([2]i32{ 300, 10 }, m.clamp(100, 10));
    try std.testing.expectEqual([2]i32{ 600, 9000 }, m.clamp(900, 9000));
}

test "edges have xdg_toplevel's resize_edge values" {
    try std.testing.expectEqual(1, @as(u4, @bitCast(Edges{ .top = true })));
    try std.testing.expectEqual(2, @as(u4, @bitCast(Edges{ .bottom = true })));
    try std.testing.expectEqual(4, @as(u4, @bitCast(Edges{ .left = true })));
    try std.testing.expectEqual(10, @as(u4, @bitCast(Edges{ .bottom = true, .right = true })));
    try std.testing.expect(!Edges.none.any());
}

/// Another client's window, as the compositor lists it
/// (ext-foreign-toplevel-list-v1, or wlr-foreign-toplevel-management-
/// unstable-v1 where offered): what a dock or a task bar shows. The
/// app's own windows are listed too (no protocol ties a listed window
/// to ours: filter by the app id).
pub const ForeignWindow = struct {
    /// zui's number for it, never reused while the app runs (the
    /// compositor's object ids are).
    pub const Id = enum(u32) { _ };
    /// What wlr-foreign-toplevel-management says; all false from
    /// ext-foreign-toplevel-list.
    pub const Flags = packed struct(u4) { activated: bool = false, maximized: bool = false, minimized: bool = false, fullscreen: bool = false };
    id: Id,
    /// UTF-8, at most `max_title` bytes (cut at a character); "" when the
    /// compositor sent none, or text that isn't UTF-8.
    title: []const u8 = "",
    /// UTF-8, at most `max_app_id` bytes; "" likewise.
    app_id: []const u8 = "",
    state: Flags = .{},

    pub const max_title = 256;
    pub const max_app_id = 128;
    /// The most windows listed; more are let go, logged once.
    pub const max_listed = 256;
};
