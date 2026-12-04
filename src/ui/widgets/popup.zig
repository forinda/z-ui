// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Popup: a floating surface next to an anchor, over everything else
//! (a layer, `Frame.pushLayer`), for menus, dropdowns and pickers.
//!
//!     if (try zui.widgets.button(f, @src(), at, "Sort", .{})) open = !open;
//!     if (try zui.widgets.beginPopup(f, @src(), &open, at, 160, 90, .{})) |inner| {
//!         // widgets in `inner`
//!         try zui.widgets.endPopup(f);
//!     }
//!
//! It closes (sets `open` to false) on Escape, or on a press outside it
//! and its anchor: a press on the anchor is the anchor widget's (a menu
//! button toggling it). Presses, scrolls and focus over it don't reach
//! what is beneath. `place` puts it on the side asked, flipped to the
//! other when that has more room, slid and shrunk to stay in the window.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/menu-button/ (Escape,
//! dismissal)
// ponytail: focus doesn't move into the popup or back to the anchor when
// it closes; menus (#60) do that for their items.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Role = @import("../core/semantics.zig").Role;

/// Which side of its anchor a popup goes.
pub const Side = enum { below, above, right, left };

/// A `w` × `h` rect on `side` of `anchor`, `gap` away, aligned with the
/// anchor's start (left, or top for `right`/`left`). When it doesn't fit
/// in `bounds` there and the opposite side has more room, it goes there;
/// then it slides along, and shrinks, to stay inside `bounds`.
pub fn place(anchor: Rect, w: f32, h: f32, bounds: Rect, side: Side, gap: f32) Rect {
    const g = if (std.math.isFinite(gap)) gap else 0;
    const width = within(w, 0, bounds.w);
    const height = within(h, 0, bounds.h);
    const right = bounds.x + bounds.w;
    const bottom = bounds.y + bounds.h;
    var out: Rect = .{ .x = anchor.x, .y = anchor.y, .w = width, .h = height };
    switch (side) {
        .below, .above => {
            const room_below = bottom - (anchor.y + anchor.h + g);
            const room_above = anchor.y - g - bounds.y;
            const fits = if (side == .below) room_below >= height else room_above >= height;
            const below = if (fits) side == .below else if (side == .below) !(room_above > room_below) else room_below > room_above;
            out.y = if (below) anchor.y + anchor.h + g else anchor.y - g - height;
        },
        .right, .left => {
            const room_right = right - (anchor.x + anchor.w + g);
            const room_left = anchor.x - g - bounds.x;
            const fits = if (side == .right) room_right >= width else room_left >= width;
            const to_right = if (fits) side == .right else if (side == .right) !(room_left > room_right) else room_right > room_left;
            out.x = if (to_right) anchor.x + anchor.w + g else anchor.x - g - width;
        },
    }
    out.x = within(out.x, bounds.x, right - width);
    out.y = within(out.y, bounds.y, bottom - height);
    return out;
}

/// `v` within `lo`..`hi` (`lo` when the range is empty or `v` is NaN).
fn within(v: f32, lo: f32, hi: f32) f32 {
    if (!(v >= lo)) return lo; // NaN too
    return if (v > hi) @max(lo, hi) else v;
}

pub const Options = struct {
    /// Tells apart popups built by the same call (in a loop).
    key: u64 = 0,
    side: Side = .below,
    /// What it is for the semantic tree (a menu, a listbox: #60).
    role: Role = .group,
    label: []const u8 = "",
};

/// Where the popup was last frame, to tell presses in it from presses
/// outside.
const State = struct { rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };

/// While `open`, starts a popup `w` × `h` (pixels) next to `anchor`
/// (`place`, in the window) and returns the rect inside its padding for
/// its content; end it with `endPopup`. Null, drawing nothing, when it
/// is closed or closes this frame (Escape, a press outside).
pub fn beginPopup(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, anchor: Rect, w: f32, h: f32, opts: Options) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)!?Rect {
    if (!open.*) return null;
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    for (f.events) |e| switch (e) {
        .key => |k| if (k.pressed and k.key == .escape) {
            open.* = false;
        },
        .pointer_button => |b| if (b.pressed and !contains(st.rect, b.x, b.y) and !contains(anchor, b.x, b.y)) {
            open.* = false;
        },
        else => {},
    };
    if (!open.*) return null;

    const screen: Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    const rect = place(anchor, w, h, screen, opts.side, @round(f.theme.spacing.xs * f.scale));
    st.rect = rect;
    try f.pushLayer(.popup);
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    try f.add(.{ .shadow = .{ .rect = rect, .color = .hexa(0x00000060), .blur = 12 * f.scale, .radius = .all(radius) } });
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface, .radius = .all(radius) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    // Takes nothing itself, but nothing passes through it.
    _ = try f.interact(id, rect, .{ .block = true });
    try f.beginNode(.{ .id = id, .role = opts.role, .label = opts.label, .bounds = rect });
    const pad = @round(f.theme.spacing.sm * f.scale);
    return .{ .x = rect.x + pad, .y = rect.y + pad, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.h - 2 * pad) };
}

/// Ends the popup `beginPopup` started.
pub fn endPopup(f: *Ui.Frame) error{OutOfMemory}!void {
    f.endNode();
    try f.popLayer();
}

fn contains(area: Rect, x: f32, y: f32) bool {
    return x >= area.x and x < area.x + area.w and y >= area.y and y < area.y + area.h;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const window: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };

fn r(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

test "place: on the side asked, at the anchor's start, a gap away" {
    const a = r(20, 10, 30, 10);
    try testing.expectEqual(r(20, 22, 50, 40), place(a, 50, 40, window, .below, 2));
    try testing.expectEqual(r(20, 30, 50, 40), place(r(20, 70, 30, 10), 50, 40, window, .above, 0));
    try testing.expectEqual(r(52, 10, 50, 40), place(a, 50, 40, window, .right, 2));
    try testing.expectEqual(r(10, 10, 10, 40), place(r(20, 10, 30, 10), 10, 40, window, .left, 0));
}

test "place: flips to the other side when it doesn't fit and that side has more room" {
    // Near the bottom: above instead.
    try testing.expectEqual(r(20, 30, 50, 40), place(r(20, 70, 30, 10), 50, 40, window, .below, 0));
    // Near the right edge: to the left.
    try testing.expectEqual(r(110, 10, 50, 20), place(r(160, 10, 30, 10), 50, 20, window, .right, 0));
    // Neither side fits: the roomier one (the one asked, on a tie),
    // pushed inside the bounds.
    try testing.expectEqual(r(20, 10, 50, 90), place(r(20, 45, 30, 10), 50, 90, window, .below, 0));
    try testing.expectEqual(r(20, 0, 50, 90), place(r(20, 60, 30, 10), 50, 90, window, .below, 0));
}

test "place: slides along to stay inside, shrinks to fit, and survives NaN" {
    try testing.expectEqual(r(150, 22, 50, 40), place(r(180, 10, 20, 10), 50, 40, window, .below, 2));
    try testing.expectEqual(r(0, 22, 200, 40), place(r(20, 10, 30, 10), 500, 40, window, .below, 2));
    const nan = std.math.nan(f32);
    _ = place(r(nan, nan, nan, nan), nan, nan, window, .below, nan);
}

/// A test frame with a button-like anchor, a widget beneath the popup's
/// place, and the popup.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    open: bool = false,
    under_clicked: bool = false,
    inner: ?Rect = null,
    f: Ui.Frame = undefined,

    const anchor = r(10, 10, 40, 20);
    const under = r(10, 40, 100, 40); // beneath where the popup opens

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(200, 100, 1);
        const f = &s.f;
        s.inner = try beginPopup(f, @src(), &s.open, anchor, 80, 50, .{ .label = "Menu" });
        if (s.inner) |_| {
            try f.add(.{ .rect = .{ .rect = r(0, 0, 1, 1), .color = .hex(0x123456) } });
            try endPopup(f);
        }
        s.under_clicked = (try f.interact(f.id(@src(), 0), under, .{ .click = true })).clicked;
        try f.add(.{ .rect = .{ .rect = under, .color = .hex(0x654321) } });
        try f.end();
    }

    fn click(s: *Scene, x: f32, y: f32) !void {
        t_ui.click(&s.t.ui, x, y);
        try s.frame();
    }
};

test "a popup that isn't open draws nothing" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try testing.expect(s.inner == null);
    try testing.expectEqual(1, s.f.list.commands.items.len);
}

test "an open popup is drawn over what's built after it, below its anchor, and takes clicks first" {
    var s: Scene = .{ .open = true };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    const in = s.inner.?;
    try testing.expect(in.y > Scene.anchor.y + Scene.anchor.h);
    const c = s.f.list.commands.items;
    try testing.expectEqual(@import("../render/color.zig").Color.hex(0x654321), c[0].rect.color); // the base first
    try testing.expectEqual(@import("../render/color.zig").Color.hex(0x123456), c[c.len - 1].rect.color);
    // A click inside it stays inside: the popup stays, what's beneath gets nothing.
    try s.click(in.x + 5, in.y + 5);
    try testing.expect(s.open and !s.under_clicked);
    const n = s.f.semantics.nodes.items[0];
    try testing.expectEqual(.group, n.role);
    try testing.expectEqualStrings("Menu", n.label);
}

test "a click outside the popup closes it; one on its anchor doesn't" {
    var s: Scene = .{ .open = true };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    try s.click(20, 15); // the anchor: its widget decides
    try testing.expect(s.open);
    try s.click(190, 90);
    try testing.expect(!s.open and s.inner == null);
}

test "Escape closes the popup" {
    var s: Scene = .{ .open = true };
    try s.t.init();
    defer s.t.deinit();
    try s.frame();
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(!s.open and s.inner == null);
}
