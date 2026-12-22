// SPDX-License-Identifier: MIT

//! Popup: a floating surface next to an anchor, over everything else
//! (a layer, `Frame.pushLayer`), for menus, dropdowns and pickers.
//!
//!     if (try zui.widgets.button(f, @src(), at, "Sort", .{})) open = !open;
//!     if (try zui.widgets.beginPopup(f, @src(), &open, at, 160, 90, .{})) |pop| {
//!         const inner = pop.rect;
//!         // widgets in `inner`
//!         try pop.end();
//!     }
//!
//! It closes (sets `open` to false) on Escape, or on a press outside it
//! and its anchor: a press on the anchor is the anchor widget's (a menu
//! button toggling it). Presses, scrolls and focus over it don't reach
//! what is beneath. `place` puts it on the side asked, flipped to the
//! other when that has more room, slid and shrunk to stay in the window.
//!
//! Where the window has popups of its own (Wayland: xdg_popup,
//! `Frame.popup_native`), it goes on a surface of its own: the system
//! places it next to the anchor (flipped, slid or shrunk the same way,
//! but against the screen, so it may pass the window's edge), it grabs
//! the pointer and keyboard, and a press outside the app closes it
//! (`Frame.popupPlace` says `done`). Its widgets, input and semantic
//! nodes stay the window's, in the window's pixels. Elsewhere (the
//! headless window, a compositor without them) it is a layer in the
//! window, as above.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/menu-button/ (Escape,
//! dismissal); https://wayland.app/protocols/xdg-shell#xdg_popup
// ponytail: focus doesn't move into the popup or back to the anchor when
// it closes; menus (#60) do that for their items.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Role = @import("../core/semantics.zig").Role;
const common = @import("common.zig");
const platform_frame = @import("../platform/frame.zig");

/// Which side of its anchor a popup goes.
pub const Side = platform_frame.Side;

/// A `w` × `h` rect on `side` of `anchor`, `gap` away, aligned with the
/// anchor's start (left, or top for `right`/`left`). When it doesn't fit
/// in `bounds` there and the opposite side has more room, it goes there;
/// fitting on neither, it shrinks to the room on the side it goes, so it
/// never covers its anchor (a menu taller than that scrolls, as GTK's
/// popovers do); then it slides along, and shrinks, to stay inside
/// `bounds`.
pub fn place(anchor: Rect, w: f32, h: f32, bounds: Rect, side: Side, gap: f32) Rect {
    return placeAligned(anchor, w, h, bounds, side, gap, false);
}

/// `place`, aligned with the anchor's end (its right edge) below or
/// above it when `end`: a right-to-left frame's popups.
pub fn placeAligned(anchor: Rect, w: f32, h: f32, bounds: Rect, side: Side, gap: f32, end: bool) Rect {
    const g = if (std.math.isFinite(gap)) gap else 0;
    var width = within(w, 0, bounds.w);
    var height = within(h, 0, bounds.h);
    const right = bounds.x + bounds.w;
    const bottom = bounds.y + bounds.h;
    var out: Rect = .{ .x = anchor.x, .y = anchor.y, .w = width, .h = height };
    switch (side) {
        .below, .above => {
            const room_below = bottom - (anchor.y + anchor.h + g);
            const room_above = anchor.y - g - bounds.y;
            const fits = if (side == .below) room_below >= height else room_above >= height;
            const below = if (fits) side == .below else if (side == .below) !(room_above > room_below) else room_below > room_above;
            const room = if (below) room_below else room_above;
            if (room > 0) height = @min(height, room);
            out.y = if (below) anchor.y + anchor.h + g else anchor.y - g - height;
        },
        .right, .left => {
            const room_right = right - (anchor.x + anchor.w + g);
            const room_left = anchor.x - g - bounds.x;
            const fits = if (side == .right) room_right >= width else room_left >= width;
            const to_right = if (fits) side == .right else if (side == .right) !(room_left > room_right) else room_right > room_left;
            const room = if (to_right) room_right else room_left;
            if (room > 0) width = @min(width, room);
            out.x = if (to_right) anchor.x + anchor.w + g else anchor.x - g - width;
        },
    }
    if (end and (side == .below or side == .above)) out.x = anchor.x + anchor.w - width;
    out.w = width;
    out.h = height;
    out.x = within(out.x, bounds.x, right - width);
    out.y = within(out.y, bounds.y, bottom - height);
    return out;
}

/// `v` within `lo`..`hi` (`lo` when the range is empty or `v` is NaN).
fn within(v: f32, lo: f32, hi: f32) f32 {
    if (!(v >= lo)) return lo; // NaN too
    return if (v > hi) @max(lo, hi) else v;
}

/// How a popup is built.
pub const Options = struct {
    /// Tells apart popups built by the same call (in a loop).
    key: u64 = 0,
    side: Side = .below,
    /// What it is for the semantic tree (a menu, a listbox).
    role: Role = .group,
    label: []const u8 = "",
    /// Its value in the semantic tree (a menu's highlighted item).
    value: []const u8 = "",
};

/// Where the popup and the popups open inside it (submenus) were last
/// frame, to tell presses in them from presses outside.
const State = struct {
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// Popups opened inside this one last frame, and this frame so far.
    nested: [max_nested]Rect = undefined,
    nested_len: u8 = 0,
    nested_next: [max_nested]Rect = undefined,
    nested_next_len: u8 = 0,
    /// Drawn in a group while it fades in: `PopupView.end` ends it.
    fading: bool = false,

    // ponytail: popups nested deeper than this inside one count as
    // outside it (a press there closes it); raise it if menus go deeper.
    const max_nested = 8;
};

/// While `open`, starts a popup `w` × `h` (pixels) next to `anchor`
/// (`place`, in the window; or where the system put it, on a surface
/// of its own) and returns the rect inside its padding for
/// its content in a `PopupView`; end it with its `end`. Null, drawing
/// nothing, when it is closed or closes this frame (Escape, a press
/// outside).
pub fn beginPopup(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, anchor: Rect, w: f32, h: f32, opts: Options) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)!?PopupView {
    if (!open.*) return null;
    const id = f.id(src, opts.key);
    const key = @backingInt(id);
    const st = try f.state(State, id);
    // On a surface of its own, the system closed it: a press outside
    // the app while it had the grab, as a press outside it.
    if (f.popupPlace(key)) |p| if (p.done) {
        open.* = false;
        return null;
    };
    st.nested = st.nested_next;
    st.nested_len = st.nested_next_len;
    st.nested_next_len = 0;
    for (f.events) |e| switch (e) {
        // The innermost popup takes Escape: a menu with a submenu open
        // stays.
        .key => |k| if (k.pressed and k.sym == .escape and st.nested_len == 0 and !f.escape_taken) {
            open.* = false;
            f.escape_taken = true;
        },
        .pointer_button => |b| if (b.pressed and !inside(st, anchor, b.x, b.y)) {
            open.* = false;
        },
        else => {},
    };
    if (!open.*) return null;

    const screen: Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    const gap = @round(f.theme.spacing.xs * f.scale);
    // On a surface of its own the system places it, past the window's
    // edge if need be; until it has, where it would go in the window.
    // Right to left: after the anchor is its left, and lined up with its
    // right edge.
    const rtl = f.direction == .rtl;
    const side: Side = if (!rtl) opts.side else switch (opts.side) {
        .right => .left,
        .left => .right,
        else => opts.side,
    };
    const end = rtl and (side == .below or side == .above);
    var rect = placeAligned(anchor, w, h, screen, side, gap, end);
    if (f.popupPlace(key)) |p| if (p.box) |b| {
        rect = b;
    };
    st.rect = rect;
    for (f.popups.items) |p| {
        const outer: *State = @ptrCast(@alignCast(p));
        if (outer.nested_next_len < State.max_nested) {
            outer.nested_next[outer.nested_next_len] = rect;
            outer.nested_next_len += 1;
        }
    }
    try f.popups.append(f.arena, st);
    const blur = 16 * f.scale;
    // A menu takes the pointer and keys while open (a grab); its shadow
    // is drawn on its surface around it.
    _ = try f.pushPopup(.popup, .{ .key = key, .anchor = anchor, .width = w, .height = h, .side = side, .gap = gap, .end = end, .grab = true, .margin = @ceil(1.5 * blur + 1) });
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    // It fades in, shadow and all (`common.appear`); it takes input as
    // soon as it's there, seen or not.
    st.fading = (try common.beginFade(f, common.grow(rect, 1.5 * blur + 1), try common.appear(f, .of(id, @src(), 0)))).began;
    // A soft shadow and a quiet edge a step off the surface, as GTK's
    // and Chromium's popovers; high contrast keeps the strong border.
    try f.draw(.{ .shadow = .{ .bounds = rect, .color = .hexa(0x00000040), .blur = blur, .radius = .all(radius) } });
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface, .radius = .all(radius) } });
    const edge = if (f.theme.level == .aaa) c.border else c.control_hover;
    try f.draw(.{ .border = .{ .bounds = rect, .color = edge, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    // Takes nothing itself, but nothing passes through it.
    _ = try f.interact(id, rect, .{ .block = true });
    try f.beginNode(.{ .id = id, .role = opts.role, .label = opts.label, .value = opts.value, .bounds = rect });
    const pad = @round(f.theme.spacing.sm * f.scale);
    return .{ .f = f, .rect = .{ .x = rect.x + pad, .y = rect.y + pad, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.h - 2 * pad) } };
}

/// A popup `beginPopup` started.
pub const PopupView = struct {
    f: *Ui.Frame,
    /// The room for its content, inside its padding (pixels).
    rect: Rect,

    /// Ends the popup.
    pub fn end(p: PopupView) error{OutOfMemory}!void {
        return endPopup(p.f);
    }
};

fn endPopup(f: *Ui.Frame) error{OutOfMemory}!void {
    const st: *State = @ptrCast(@alignCast(f.popups.pop().?)); // an end without beginPopup
    f.endNode();
    try (common.Fade{ .f = f, .began = st.fading }).end();
    try f.popLayer();
}

/// Whether `x`, `y` is in the popup, a popup open inside it, or its
/// anchor (last frame's places).
fn inside(st: *const State, anchor: Rect, x: f32, y: f32) bool {
    if (contains(st.rect, x, y) or contains(anchor, x, y)) return true;
    for (st.nested[0..st.nested_len]) |n| if (contains(n, x, y)) return true;
    return false;
}

fn contains(area: Rect, x: f32, y: f32) bool {
    return x >= area.x and x < area.x + area.w and y >= area.y and y < area.y + area.h;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Theme = @import("../core/theme.zig").Theme;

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
    // shrunk to its room (#432: never over the anchor).
    try testing.expectEqual(r(20, 55, 50, 45), place(r(20, 45, 30, 10), 50, 90, window, .below, 0));
    try testing.expectEqual(r(20, 0, 50, 60), place(r(20, 60, 30, 10), 50, 90, window, .below, 0));
    try testing.expectEqual(r(180, 10, 20, 40), place(r(20, 10, 160, 10), 50, 40, window, .right, 0));
    // No room either side (an anchor filling the window): inside it.
    try testing.expectEqual(r(0, 0, 50, 100), place(window, 50, 300, window, .below, 0));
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
    /// The window shows popups on surfaces of their own, placed here.
    native: ?[]const platform_frame.Place = null,

    const anchor = r(10, 10, 40, 20);
    const under = r(10, 40, 100, 40); // beneath where the popup opens

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(200, 100, 1);
        const f = &s.f;
        if (s.native) |places| {
            f.popup_native = true;
            f.popup_places = places;
        }
        const pop = try beginPopup(f, @src(), &s.open, anchor, 80, 50, .{ .label = "Menu" });
        s.inner = if (pop) |p| p.rect else null;
        if (pop) |p| {
            try f.draw(.{ .rect = .{ .bounds = r(0, 0, 1, 1), .color = .hex(0x123456) } });
            try p.end();
        }
        s.under_clicked = (try f.interact(f.id(@src(), 0), under, .{ .click = true })).clicked;
        try f.draw(.{ .rect = .{ .bounds = under, .color = .hex(0x654321) } });
        try f.end();
    }

    fn click(s: *Scene, x: f32, y: f32) !void {
        t_ui.click(&s.t.ui, x, y);
        try s.frame();
    }
};

/// The opacity of the first group in `f`'s list, or null: none.
fn groupOpacity(f: *const Ui.Frame) ?u8 {
    return if (t_ui.first(f, .push_group)) |g| g.opacity else null;
}

test "#413: a popup fades in over GNOME's 200 ms, taking clicks all the while; then no group and no frames" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.open = true;
    try s.frame();
    // Its first frame: there, unseen. Its shadow is inside the group.
    try testing.expectEqual(0, groupOpacity(&s.f).?);
    const g = t_ui.first(&s.f, .push_group).?;
    const shadow = t_ui.first(&s.f, .shadow).?;
    try testing.expect(g.bounds.x <= shadow.bounds.x - shadow.blur and g.bounds.y <= shadow.bounds.y - shadow.blur);
    try testing.expect(g.bounds.x + g.bounds.w >= shadow.bounds.x + shadow.bounds.w + shadow.blur);
    try testing.expect(s.f.redraw);
    s.t.ui.clock_ms = 100;
    try s.frame();
    const half = @import("../core/animate.zig").transition.tween.ease.at(0.5);
    try testing.expectEqual(@as(u8, @intFromFloat(@round(255 * half))), groupOpacity(&s.f).?);
    // Half seen, it blocks what's beneath as a shown one does.
    try s.click(20, 45);
    try testing.expect(!s.under_clicked);
    s.open = true;
    s.t.ui.clock_ms = 1000;
    try s.frame();
    try s.frame();
    s.t.ui.clock_ms = 1200;
    try s.frame();
    try testing.expectEqual(null, groupOpacity(&s.f));
    try testing.expect(!s.f.redraw);
}

test "#413: out of memory building or drawing a popup as it fades in comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const px = try gpa.alloc(u32, 200 * 100);
            defer gpa.free(px);
            var b: @import("../render/Bitmap.zig") = .{ .pixels = px, .width = 200, .height = 100, .stride = 200 };
            var open = true;
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 60); // each frame mid-fade: through a group
                var f = try ui.begin(200, 100, 1);
                if (try beginPopup(&f, @src(), &open, r(10, 10, 40, 20), 80, 50, .{})) |pop| try pop.end();
                try f.end();
                try ui.render(&f, &b);
            }
        }
    }.run, .{});
}

test "#413: under reduced motion a popup is there at once" {
    var s: Scene = .{};
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    s.open = true;
    try s.frame();
    try testing.expectEqual(null, groupOpacity(&s.f));
    try testing.expect(!s.f.redraw);
}

test "#392: with popups of the window's own: one is asked for next to its anchor, grabbing, its shadow as its margin; drawn where the system put it, past the window's edge; closed when the system closes it" {
    var s: Scene = .{ .open = true, .native = &.{} };
    try s.t.init();
    defer s.t.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    try testing.expectEqual(1, s.f.popup_asks.items.len);
    const ask = s.f.popup_asks.items[0];
    try testing.expect(ask.key != 0 and ask.grab);
    try testing.expectEqual(Scene.anchor, ask.anchor);
    try testing.expectEqual(80, ask.width);
    try testing.expectEqual(50, ask.height);
    try testing.expectEqual(Side.below, ask.side);
    try testing.expectEqual(@round(s.f.theme.spacing.xs), ask.gap);
    const shadow = t_ui.firstIn(s.f.native_layers.items[0].list.commands.items, .shadow).?;
    try testing.expect(ask.margin >= 1.5 * shadow.blur);
    // Its layer is its own: the window draws only what is under it.
    try testing.expectEqual(1, s.f.list.commands.items.len);
    try testing.expectEqual(1, s.f.native_layers.items.len);
    // Placed by the system, half past the window's bottom edge.
    const box = r(150, 80, 80, 50);
    s.native = &.{.{ .key = ask.key, .box = box }};
    try s.frame();
    const pad = @round(s.f.theme.spacing.sm);
    try testing.expectEqual(r(150 + pad, 80 + pad, 80 - 2 * pad, 50 - 2 * pad), s.inner.?);
    try testing.expectEqual(box, t_ui.firstIn(s.f.native_layers.items[0].list.commands.items, .rect).?.bounds);
    // A press in it there is its own.
    try s.click(160, 95);
    try testing.expect(s.open);
    // The system closed it (a press outside the app): it closes.
    s.native = &.{.{ .key = ask.key, .box = box, .done = true }};
    try s.frame();
    try testing.expect(!s.open);
    try testing.expectEqual(null, s.inner);
    try testing.expectEqual(0, s.f.popup_asks.items.len);
}

test "#440: right to left, a popup lines up with its anchor's right edge and opens to the left for .right" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.direction = .rtl;
    t.ui.reduced_motion = true;
    const anchor = r(100, 10, 40, 20);
    var open = true;
    var f = try t.frame(300, 200, 1);
    const below_pop = (try beginPopup(&f, @src(), &open, anchor, 80, 50, .{})).?;
    try below_pop.end();
    const below = below_pop.rect;
    var sub_open = true;
    const beside_pop = (try beginPopup(&f, @src(), &sub_open, anchor, 50, 30, .{ .side = .right })).?;
    try beside_pop.end();
    const beside = beside_pop.rect;
    try f.end();
    // Its box (less the padding inside) ends where the anchor does.
    try testing.expect(below.y > anchor.y + anchor.h);
    try testing.expectApproxEqAbs(anchor.x + anchor.w, below.x + below.w, 16);
    try testing.expect(below.x + below.w <= anchor.x + anchor.w);
    try testing.expect(below.x < anchor.x); // wider than it: out to the left
    try testing.expect(beside.x + beside.w <= anchor.x);
    // On surfaces of their own: the same asks, end aligned and mirrored.
    f = try t.frame(300, 200, 1);
    f.popup_native = true;
    if (try beginPopup(&f, @src(), &open, anchor, 80, 50, .{})) |pop| try pop.end();
    if (try beginPopup(&f, @src(), &sub_open, anchor, 50, 30, .{ .side = .right })) |pop| try pop.end();
    try testing.expect(f.popup_asks.items[0].end);
    try testing.expectEqual(Side.below, f.popup_asks.items[0].side);
    try testing.expectEqual(Side.left, f.popup_asks.items[1].side);
    try f.end();
}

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
    s.t.ui.clock_ms += 200; // faded in (#413)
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

/// A menu with a submenu open beside it, an item in the submenu.
const Nested = struct {
    t: t_ui.TestUi = undefined,
    open: bool = true,
    sub: bool = true,
    item: Rect = undefined,
    item_clicked: bool = false,

    fn frame(n: *Nested) !void {
        var f = try n.t.frame(300, 200, 1);
        n.item_clicked = false;
        if (try beginPopup(&f, @src(), &n.open, r(10, 10, 40, 20), 80, 60, .{})) |pop| {
            const in = pop.rect;
            const row = r(in.x, in.y, in.w, 20);
            if (try beginPopup(&f, @src(), &n.sub, row, 80, 60, .{ .side = .right })) |sub| {
                const sub_in = sub.rect;
                n.item = r(sub_in.x, sub_in.y, sub_in.w, 20);
                n.item_clicked = (try f.interact(f.id(@src(), 0), n.item, .{ .click = true })).clicked;
                try pop.end();
            }
            try pop.end();
        }
        try f.end();
    }
};

test "a press in a submenu is inside its menu too: both stay open and the item gets it" {
    var n: Nested = .{};
    try n.t.init();
    defer n.t.deinit();
    try n.frame();
    try n.frame();
    t_ui.click(&n.t.ui, n.item.x + 5, n.item.y + 5);
    try n.frame();
    try testing.expect(n.open and n.sub and n.item_clicked);
}

test "Escape closes the innermost popup only" {
    var n: Nested = .{};
    try n.t.init();
    defer n.t.deinit();
    try n.frame();
    try n.frame();
    t_ui.key(&n.t.ui, .escape);
    try n.frame();
    try testing.expect(n.open and !n.sub);
    t_ui.key(&n.t.ui, .escape);
    try n.frame();
    try testing.expect(!n.open);
}

test "#416: a popup opened inside a scoped theme draws with it, in its own layer, as CSS and GTK cascade" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true; // no fade: the popup's commands as they are
    var open = true;
    var f = try t.frame(200, 100, 1);
    try f.pushTheme(.light);
    if (try beginPopup(&f, @src(), &open, r(10, 10, 30, 10), 80, 40, .{})) |pop| try pop.end();
    f.pop();
    try f.end();
    // In the popup layer, put over the base by `end`: light's surface.
    var surface = false;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, Theme.light.colors.surface)) {
        surface = true;
    };
    try testing.expect(surface);
}

test "#697: a popover's edge is a quiet 1 px line, a step off its surface, over a soft shadow; high contrast keeps the strong border" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    for ([_]Theme{ .dark, .light, Theme.dark.highContrast() }) |theme| {
        var open = true;
        var f = try t.frame(200, 100, 1);
        try f.pushTheme(theme);
        if (try beginPopup(&f, @src(), &open, r(10, 10, 30, 10), 80, 40, .{})) |pop| try pop.end();
        f.pop();
        try f.end();
        const edge = t_ui.first(&f, .border).?;
        try testing.expectEqual(1, edge.width);
        try testing.expectEqual(if (theme.level == .aaa) theme.colors.border else theme.colors.control_hover, edge.color);
        const shadow = t_ui.first(&f, .shadow).?;
        try testing.expect(shadow.color.a <= 0x40 and shadow.blur >= 16);
    }
}
