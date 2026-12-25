// SPDX-License-Identifier: MIT

//! Dock areas: the panels an app docks along the window's edges, a
//! bottom area (a terminal, problems, output) and side areas, as VS
//! Code's panel and side bars are.
//!
//!     var v = try zui.widgets.beginDock(f, @src(), rect, &app.dock, .{});
//!     try editor(f, v.center);
//!     while (try v.next()) |p| {
//!         const id = app.dock.panels[p.panel].id;
//!         if (eql(u8, id, "terminal")) try terminal(f, p.rect);
//!         if (eql(u8, id, "problems")) try problems(f, p.rect);
//!     }
//!     try v.end();
//!
//! Each area is a strip of its panels' tabs (closable, reorderable,
//! scrolling past its width) and a menu (the panels, Move to another
//! edge, Maximize, Hide) over the panel shown, and a divider between it
//! and the center. A panel is clipped to its area: what's past it neither
//! shows nor takes clicks or Tab. Panels and areas are the app's plain values (`Dock`):
//! which edge each panel is on and whether it's closed, each area's
//! size, the panel it shows, whether it's shown or maximized. The app
//! saves and restores them; zui writes no files. A panel can keep to
//! some edges (`Panel.edges`) and stay open (`Panel.closable`); the
//! shown panel's own buttons go in its strip, after its tabs
//! (`Options.strip_actions`, left out where they'd squeeze its tabs
//! below the chosen one's width); `Dock.holding` says which area has the
//! keyboard focus.
//!
//! Resizing: an area keeps its size as a share of the window (`Area.size`;
//! `Area.px` its logical pixels as laid out), at least `Options.min` and at
//! most `Options.cap` of the room, so the center keeps the rest. Dragged
//! below half its minimum it snaps hidden (VS Code's), and dragged out
//! again, in the same drag, it comes back; Enter or a double click on the
//! divider hides it or brings it back at its size; the arrows, Home and
//! End resize it. The divider is a `separator` with a range in percent.
//!
//! Keyboard: Ctrl+PageUp/PageDown in an area show the panel before or
//! after; F6 and Shift+F6 move the focus between the center and the areas
//! shown (each part's first control); `Dock.focus` puts the focus in an
//! area's panel, showing it, or back where it came from when it's there.
//! An area hidden with the focus in it gives the focus back. Each area is
//! a `region` landmark named after its panel, its tabs `tab`s.
//!
//! See: https://code.visualstudio.com/docs/getstarted/userinterface,
//! https://www.w3.org/WAI/ARIA/apg/practices/landmark-regions/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Icon = @import("../icons/icons.zig").Icon;
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const pane = @import("pane.zig");
const tabs = @import("tabs.zig");
const menu = @import("menu.zig");
const menu_button = @import("menu_button.zig");
const Key = @import("../platform/key.zig").Key;

/// A window edge an area docks along.
pub const Edge = enum { left, right, bottom };

/// One of the app's panels.
pub const Panel = struct {
    /// What the app knows it by; borrowed.
    id: []const u8,
    /// Its tab's text and its area's name; borrowed.
    title: []const u8,
    icon: ?Icon = null,
    /// A count shown after the title (problems found); 0 for none.
    badge: u32 = 0,
    /// The area it's docked in.
    edge: Edge = .bottom,
    /// Closed from its tab: in no area until the app opens it (`Dock.show`).
    closed: bool = false,
    /// In a dock layout (`dock_layout.zig`, #231): stays in its stack,
    /// not dragged or moved by commands; in a dock or a dock layout,
    /// never closed from its tab (`closes`).
    pinned: bool = false,
    /// Closed from its tab: false keeps it in its area or stack (no close
    /// button, no Ctrl+W or middle click closing it), in a dock or a
    /// dock layout.
    closable: bool = true,
    /// The edges it may be docked on: "Move to" the others is disabled, and
    /// one on another edge (a saved state restored) goes to the first of
    /// them, left, right, bottom. Empty: every edge.
    edges: std.EnumSet(Edge) = .full,
    /// The room its strip actions take at the strip's end, before the
    /// menu, logical pixels (`Options.strip_actions`); 0 for none.
    actions_width: f32 = 0,

    /// Whether its tab closes it: `closable` and not `pinned`.
    pub fn closes(p: Panel) bool {
        return p.closable and !p.pinned;
    }
};

/// An area's state: plain values for the app to save.
pub const Area = struct {
    shown: bool = false,
    /// Its share of the window across its edge (its height for the
    /// bottom), 0..1: what a window resized keeps.
    size: f32 = 0.3,
    /// Its size as last laid out, logical pixels (written by `beginDock`).
    px: f32 = 0,
    /// The panel it shows: an index into `Dock.panels`.
    active: usize = 0,
    /// Taking the whole of the dock's rect.
    maximized: bool = false,
};

/// The app's panels and its areas.
pub const Dock = struct {
    /// The panels, in their tabs' order (a tab dragged moves its panel).
    panels: []Panel,
    areas: std.EnumArray(Edge, Area) = .initFill(.{}),
    /// Set by the app to put the keyboard focus into that area's panel
    /// (shown first), or back where it came from when it's already
    /// there; `beginDock` takes it.
    focus: ?Edge = null,
    /// The area whose panel, strip or popups (its menu, a dropdown its
    /// strip actions open) hold the keyboard focus, null for
    /// the center or outside the dock: written by `beginDock` (from last
    /// frame's places) and by `DockView.end` (this frame's), for the app
    /// to route its own keys by.
    holding: ?Edge = null,

    /// Opens panel `i` and shows it in its area.
    pub fn show(d: *Dock, i: usize) void {
        d.panels[i].closed = false;
        d.panels[i].edge = edgeFor(d.panels[i]);
        const a = d.areas.getPtr(d.panels[i].edge);
        a.shown = true;
        a.active = i;
    }
};

/// How the dock is built.
pub const Options = struct {
    /// Tells apart docks built by the same call (in a loop).
    key: u64 = 0,
    /// The least an area is, logical pixels.
    min: f32 = 100,
    /// The most of the room an area takes: the center keeps the rest.
    cap: f32 = 0.5,
    /// Builds the shown panel's own buttons in its strip, after its tabs
    /// and before the menu (in the strip's Tab order), in a rect
    /// `Panel.actions_width` wide; null for none.
    strip_actions: ?StripActions = null,
};

/// The app's strip actions: `build(ctx, f, panel, rect)` builds panel
/// `panel`'s controls in `rect`, their ids scoped by the panel's id (a
/// panel moved to another edge keeps them).
pub const StripActions = struct {
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, f: *Ui.Frame, panel: usize, rect: Rect) anyerror!void,
};

/// An area shown: the panel to build and the rect to build it in.
pub const Shown = struct { edge: Edge, panel: usize, rect: Rect };

const zero: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// The parts F6 goes between, in order: the center, then the areas.
const part_order = [_]?Edge{ null, .left, .right, .bottom };

fn partOf(e: ?Edge) usize {
    return if (e) |x| @as(usize, @backingInt(x)) + 1 else 0;
}

/// What a dock keeps across frames.
const State = struct {
    /// Where each part's (the center, then each area) input regions started and ended last frame
    /// (`DockView.from`, `to`): which part a widget was in, so one built
    /// outside the dock over an area's place is none of its.
    last_from: [4]usize = @splat(0),
    last_to: [4]usize = @splat(0),
    /// Where the focus was when `Dock.focus` took it into an area.
    back: Id = .none,
    /// The part to hand the focus to as it's built.
    hand: ?usize = null,
    /// The focused widget each part's regions held last frame, if any.
    had: [4]Id = @splat(.none),
    divider: [3]Divider = @splat(.{}),
    /// The focused widget in a popup an area or the center opened last
    /// frame (its menu, a strip action's dropdown), and that part:
    /// popups aren't inside the part's rect, so `partAt` can't place
    /// them.
    popup_focus: Id = .none,
    popup_part: usize = 0,
};

const Divider = struct { offset: f32 = 0, time: u32 = 0, primed: bool = false, grabbed: bool = false };

/// A dock being built: its center, then each area shown (`next`).
pub const DockView = struct {
    /// Ends the dock, after its areas.
    pub fn end(v: *DockView) !void {
        return endDock(v.f, v);
    }

    f: *Ui.Frame,
    id: Id,
    d: *Dock,
    st: *State,
    /// Where the app builds what the areas dock around (its editor).
    center: Rect,
    /// Each area's rect, null when it isn't shown.
    rects: std.EnumArray(Edge, ?Rect) = .initFill(null),
    step: usize = 0,
    open: ?Edge = null,
    /// Where each part's input regions start and end, this frame.
    from: [4]usize = @splat(0),
    to: [4]usize = @splat(0),
    /// Where each part's popup layers (`Frame.layers`) start and end,
    /// this frame.
    layers_from: [4]usize = @splat(0),
    layers_to: [4]usize = @splat(0),
    /// Where an area's content (past its strip) starts.
    content_from: [4]usize = @splat(0),
    /// Each area's focused widget of last frame it no longer holds:
    /// lost, unless built elsewhere this frame or the focus has moved on
    /// since (`endDock` decides); `.none` for none.
    lost: [4]Id = @splat(.none),
    /// The area open has its panel clipped (`clipTo`).
    clipped: bool = false,
    /// The app's strip actions (`Options.strip_actions`).
    actions: ?StripActions = null,

    /// The next area to build, or null once every area shown is.
    pub fn next(v: *DockView) !?Shown {
        try v.close();
        const f = v.f;
        if (v.step == 0) {
            v.to[0] = regions(f);
            v.layers_to[0] = f.layers.items.len;
        }
        while (v.step < 3) {
            const e: Edge = @fromBackingInt(@intCast(v.step));
            v.step += 1;
            const rect = v.rects.get(e) orelse continue;
            const a = v.d.areas.getPtr(e);
            const p = v.d.panels[a.active];
            v.from[partOf(e)] = regions(f);
            v.layers_from[partOf(e)] = f.layers.items.len;
            try f.beginNode(.{ .id = regionId(v.id, e), .role = .region, .label = p.title, .bounds = rect });
            v.open = e;
            const content = try strip(v, e, rect);
            v.content_from[partOf(e)] = regions(f);
            // Its strip closed or moved the panel shown: the next open
            // one, or none left, the area not built.
            if (!openIn(v.d, e, a.active)) a.active = firstIn(v.d, e) orelse {
                try v.close();
                continue;
            };
            try clipTo(f, content);
            v.clipped = true;
            return .{ .edge = e, .panel = a.active, .rect = content };
        }
        return null;
    }

    /// Ends the area built last.
    fn close(v: *DockView) !void {
        const e = v.open orelse return;
        v.open = null;
        if (v.clipped) try unclip(v.f, v.content_from[partOf(e)]);
        v.clipped = false;
        v.f.endNode();
        const k = partOf(e);
        v.to[k] = regions(v.f);
        v.layers_to[k] = v.f.layers.items.len;
        // Handed the focus: the panel shown takes it.
        const holds = holdsFocus(v.f, v.from[k], v.to[k]);
        const focused = if (v.f.input) |in| in.focused else .none;
        v.lost[k] = if (v.st.had[k] != .none and v.st.had[k] == focused and !holds) focused else .none;
        v.st.had[k] = if (holds) focused else .none;
        if (v.st.hand == k) {
            hand(v, k);
            v.st.hand = null;
        }
    }
};

/// Focuses part `k`'s panel's first Tab stop, else its strip's.
fn hand(v: *DockView, k: usize) void {
    if (!handTo(v.f, v.content_from[k], v.to[k])) _ = handTo(v.f, v.from[k], v.to[k]);
}

/// Clips a panel to `r`, drawing and input both (`core/scroll.zig`'s
/// way): content past it, taller than its area, neither shows there nor
/// takes clicks.
pub fn clipTo(f: *Ui.Frame, r: Rect) !void {
    try f.draw(.{ .push_clip = r });
    try f.pushInputClip(r);
}

/// Ends `clipTo`: the panel's regions from `from` on cut to it, and
/// those it puts wholly outside no Tab stops (nothing scrolls them in
/// view). One an inner scroll view already emptied (cut to a point of
/// its view) stays one while that view is in the panel: it scrolls it in.
pub fn unclip(f: *Ui.Frame, from: usize) !void {
    if (f.input) |in| if (f.input_clips.getLastOrNull()) |c| for (in.next.items[@min(from, in.next.items.len)..]) |*reg| {
        const r = reg.rect;
        const x1 = c.rect.x + c.rect.w;
        const y1 = c.rect.y + c.rect.h;
        const meets = if (r.w > 0 and r.h > 0)
            r.x < x1 and c.rect.x < r.x + r.w and r.y < y1 and c.rect.y < r.y + r.h
        else
            r.x >= c.rect.x and r.x <= x1 and r.y >= c.rect.y and r.y <= y1;
        if (!meets) reg.tab_stop = false;
    };
    f.popInputClip();
    try f.draw(.pop_clip);
}

/// Whether the focused widget is among this frame's regions
/// `from..to`.
fn holdsFocus(f: *const Ui.Frame, from: usize, to: usize) bool {
    const in = f.input orelse return false;
    if (in.focused == .none) return false;
    const end = @min(to, in.next.items.len);
    for (in.next.items[@min(from, end)..end]) |reg| if (reg.id == in.focused) return true;
    return false;
}

/// Whether the focused widget is in this frame's layers `from..to`
/// (popups an area opened).
fn popupHolds(f: *const Ui.Frame, from: usize, to: usize) bool {
    const in = f.input orelse return false;
    if (in.focused == .none) return false;
    const end = @min(to, f.layers.items.len);
    for (f.layers.items[@min(from, end)..end]) |l| for (l.regions) |reg| if (reg.id == in.focused) return true;
    return false;
}

fn regions(f: *const Ui.Frame) usize {
    return if (f.input) |in| in.next.items.len else 0;
}

/// Focuses the first Tab stop among this frame's regions `from..to`.
fn handTo(f: *Ui.Frame, from: usize, to: usize) bool {
    const in = f.input orelse return false;
    const end = @min(to, in.next.items.len);
    for (in.next.items[@min(from, end)..end]) |reg| if (reg.sense.focus and reg.tab_stop) {
        f.focus(reg.id);
        return true;
    };
    return false;
}

/// The id of edge `e`'s area node: what its tabs control.
pub fn regionId(dock: Id, e: Edge) Id {
    return .of(dock, @src(), @backingInt(e));
}

/// The part (0 the center, else 1 + edge) last frame's widget `w` was in.
fn partAt(st: *const State, f: *const Ui.Frame, w: Id) ?usize {
    if (w == .none) return null;
    if (w == st.popup_focus) return st.popup_part;
    const in = f.input orelse return null;
    // Popups' regions come after the base's (`Frame.end`): only the
    // base's indexes are the ones the parts were built at.
    for (in.regions.items, 0..) |reg, i| if (reg.id == w) {
        for (0..4) |k| if (i >= st.last_from[k] and i < st.last_to[k]) return k;
    };
    return null;
}

/// Whether panel `p` may be docked on edge `e` (`Panel.edges`).
fn allows(p: Panel, e: Edge) bool {
    return p.edges.count() == 0 or p.edges.contains(e);
}

/// The edge for a panel: its own when allowed, else its first allowed.
fn edgeFor(p: Panel) Edge {
    if (allows(p, p.edge)) return p.edge;
    for (std.enums.values(Edge)) |e| if (allows(p, e)) return e;
    unreachable; // an empty set allows every edge
}

/// Whether panel `i` is open in area `e`.
fn openIn(d: *const Dock, e: Edge, i: usize) bool {
    return i < d.panels.len and d.panels[i].edge == e and !d.panels[i].closed;
}

/// The first open panel of area `e`, if it has one.
fn firstIn(d: *const Dock, e: Edge) ?usize {
    for (0..d.panels.len) |i| if (openIn(d, e, i)) return i;
    return null;
}

/// The area maximized and laid out alone, if any.
fn maxedOf(d: *const Dock) ?Edge {
    var maxed: ?Edge = null;
    for (std.enums.values(Edge)) |e| {
        const a = d.areas.get(e);
        if (a.shown and a.maximized and firstIn(d, e) != null) maxed = e;
    }
    return maxed;
}

/// Starts the dock in `rect`: lays out its areas around the center
/// (`DockView.center`), takes the keys and the dividers' drags.
pub fn beginDock(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, d: *Dock, opts: Options) !DockView {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    var v: DockView = .{ .f = f, .id = id, .d = d, .st = st, .center = rect, .actions = opts.strip_actions };
    // A panel on an edge it doesn't allow (a saved state): its first,
    // shown there when its area showed it and that one isn't shown.
    for (d.panels, 0..) |*p, i| {
        const was = p.edge;
        p.edge = edgeFor(p.*);
        const old = d.areas.get(was);
        const new = d.areas.getPtr(p.edge);
        if (p.edge != was and old.shown and old.active == i and !p.closed and !new.shown) {
            new.shown = true;
            new.active = i;
        }
    }
    // Each area's panel: one open on its edge, or none (not shown).
    for (std.enums.values(Edge)) |e| {
        const a = d.areas.getPtr(e);
        if (!openIn(d, e, a.active)) a.active = firstIn(d, e) orelse 0;
    }
    const focused = if (f.input) |in| in.focused else .none;
    d.holding = if (partAt(st, f, focused)) |k| (if (k > 0) @as(?Edge, @fromBackingInt(@intCast(k - 1))) else null) else null;
    if (d.focus) |e| {
        d.focus = null;
        if (partAt(st, f, focused) == partOf(e)) {
            if (st.back != .none) f.focus(st.back) else st.hand = 0;
        } else if (firstIn(d, e) != null) {
            st.back = focused;
            d.areas.getPtr(e).shown = true;
            // Another area maximized would leave it out: restored.
            for (std.enums.values(Edge)) |o| if (o != e) {
                d.areas.getPtr(o).maximized = false;
            };
            st.hand = partOf(e);
        }
    }
    try keys(&v, focused);

    const line = @max(1, @round(f.scale));
    var room = rect;
    const maxed = maxedOf(d);
    if (maxed) |e| {
        v.rects.set(e, rect);
        d.areas.getPtr(e).px = (if (e == .bottom) rect.h else rect.w) / f.scale;
        v.center = .{ .x = rect.x, .y = rect.y, .w = 0, .h = 0 };
    } else for (std.enums.values(Edge)) |e| {
        if (firstIn(d, e) == null) continue;
        const a = d.areas.getPtr(e);
        a.maximized = false;
        const length = if (e == .bottom) room.h else room.w;
        const room_left = @max(0, length - line);
        try divider(&v, e, room, room_left, opts);
        if (!a.shown) continue;
        const px = sizeOf(a.size, room_left, f.scale, opts);
        a.px = px / f.scale;
        switch (e) {
            .left => {
                v.rects.set(e, .{ .x = room.x, .y = room.y, .w = px, .h = room.h });
                room.x += px + line;
                room.w = @max(0, room.w - px - line);
            },
            .right => {
                v.rects.set(e, .{ .x = room.x + room.w - px, .y = room.y, .w = px, .h = room.h });
                room.w = @max(0, room.w - px - line);
            },
            .bottom => {
                v.rects.set(e, .{ .x = room.x, .y = room.y + room.h - px, .w = room.w, .h = px });
                room.h = @max(0, room.h - px - line);
            },
        }
    }
    if (maxed == null) v.center = room;
    v.from[0] = regions(f);
    v.layers_from[0] = f.layers.items.len;
    return v;
}

/// An area's size in pixels, from its share of `length`: at least the
/// minimum, at most the cap (the minimum winning over the cap, and both
/// within `length`).
fn sizeOf(size: f32, length: f32, scale: f32, opts: Options) f32 {
    const share = if (std.math.isFinite(size)) size else 0.3;
    const lo = @min(opts.min * scale, length);
    const hi = @max(lo, std.math.clamp(opts.cap, 0, 1) * length);
    return @round(std.math.clamp(share * length, lo, hi));
}

/// Ends the dock `beginDock` started, after its areas.
fn endDock(f: *Ui.Frame, v: *DockView) !void {
    while (try v.next()) |_| {}
    const st = v.st;
    if (st.hand == 0) {
        _ = handTo(f, v.from[0], v.to[0]);
        st.hand = null;
    }
    // The focused widget nowhere this frame (moved to another area, it
    // is): gone with the panel it was in (Ctrl+PageDown), the area's
    // panel shown takes it; with its area, the focus goes back.
    const focused = if (f.input) |in| in.focused else .none;
    if (focused != .none and !holdsFocus(f, 0, regions(f))) {
        // Only while that widget still has it: a focus asked since (a
        // later area, the app) stays.
        const lost = for (1..4) |k| {
            if (v.lost[k] != .none and v.lost[k] == focused) break k;
        } else null;
        if (lost) |k| hand(v, k) else if (partAt(st, f, focused)) |k| if (k > 0 and v.rects.get(@fromBackingInt(@intCast(k - 1))) == null) {
            if (st.back != .none) f.focus(st.back) else _ = handTo(f, v.from[0], v.to[0]);
            st.back = .none;
        } else if (k > 0 and focused == st.popup_focus and !popupHolds(f, 0, f.layers.items.len)) {
            // Its area's popup gone with the panel that opened it
            // (Ctrl+PageDown from a strip action's dropdown): the
            // panel shown takes it.
            hand(v, k);
        };
    }
    st.popup_focus = .none;
    // A popup the center opened is the center's, wherever it lies.
    if (popupHolds(f, v.layers_from[0], v.layers_to[0])) {
        st.popup_focus = focused;
        st.popup_part = 0;
    }
    v.d.holding = for (std.enums.values(Edge)) |e| {
        const k = partOf(e);
        if (holdsFocus(f, v.from[k], v.to[k])) break e;
        if (popupHolds(f, v.layers_from[k], v.layers_to[k])) {
            st.popup_focus = focused;
            st.popup_part = k;
            break e;
        }
    } else null;
    st.last_from = v.from;
    st.last_to = v.to;
    for (std.enums.values(Edge)) |e| if (v.rects.get(e) == null) {
        st.had[partOf(e)] = .none;
    };
    st.hand = null;
}

/// Ctrl+PageUp/PageDown in an area, F6 and Shift+F6 anywhere.
fn keys(v: *DockView, focused: Id) !void {
    const f = v.f;
    for (f.events, 0..) |ev, n| {
        if (ev != .key or !ev.key.pressed) continue;
        const m = ev.key.mods;
        const to = if (f.targets.len == f.events.len) f.targets[n] else focused;
        switch (ev.key.sym) {
            .page_up, .page_down => if (m.ctrl and !m.shift and !m.alt and !m.super) {
                const k = partAt(v.st, f, to) orelse continue;
                if (k == 0) continue;
                const e: Edge = @fromBackingInt(@intCast(k - 1));
                const a = v.d.areas.getPtr(e);
                const count = v.d.panels.len;
                var i = a.active;
                for (0..count) |_| {
                    i = if (ev.key.sym == .page_down) (i + 1) % count else (i + count - 1) % count;
                    if (openIn(v.d, e, i)) break;
                }
                a.active = i;
            },
            .f6 => if (!m.ctrl and !m.alt and !m.super) {
                const here = partAt(v.st, f, to) orelse 0;
                var at: usize = 0;
                for (part_order, 0..) |p, j| if (partOf(p) == here) {
                    at = j;
                };
                // Only the parts laid out: with an area maximized, it alone.
                const maxed = maxedOf(v.d);
                for (1..part_order.len) |step| {
                    const j = if (m.shift) (at + part_order.len - step) % part_order.len else (at + step) % part_order.len;
                    const p = part_order[j];
                    if (maxed != null and p != maxed) continue;
                    if (p) |e| if (!v.d.areas.get(e).shown or firstIn(v.d, e) == null) continue;
                    v.st.hand = partOf(p);
                    break;
                }
            },
            else => {},
        }
    }
}

/// Edge `e`'s divider, at the side of `room` it docks on (its area
/// shown or not): drags, keys, double clicks; its node and line.
fn divider(v: *DockView, e: Edge, room: Rect, length: f32, opts: Options) !void {
    const f = v.f;
    const a = v.d.areas.getPtr(e);
    const did: Id = .of(v.id, @src(), @backingInt(e));
    const s = f.scale;
    const line = @max(1, @round(s));
    const grab = @round(3 * s);
    const lo = @min(opts.min * s, length);
    const hi = @max(lo, std.math.clamp(opts.cap, 0, 1) * length);
    const px: f32 = if (a.shown) sizeOf(a.size, length, s, opts) else 0;
    const horizontal = e == .bottom;
    // The line: between the area and the center, or at the edge.
    const at: f32 = switch (e) {
        .left => room.x + px,
        .right => room.x + room.w - px - line,
        .bottom => room.y + room.h - px - line,
    };
    const handle: Rect = if (horizontal)
        .{ .x = room.x, .y = at - grab, .w = room.w, .h = line + 2 * grab }
    else
        .{ .x = at - grab, .y = room.y, .w = line + 2 * grab, .h = room.h };
    const i = try f.interact(did, handle, .{ .click = true, .focus = true });
    if (i.hovered or i.active) f.cursor = if (horizontal) .ns_resize else .ew_resize;
    const ds = &v.st.divider[@backingInt(e)];
    // From the edge to the pointer: the size it asks for.
    const reach = struct {
        fn of(edge: Edge, r: Rect, p: anytype) f32 {
            return switch (edge) {
                .left => p.x - r.x,
                .right => r.x + r.w - p.x,
                .bottom => r.y + r.h - p.y,
            };
        }
    }.of;
    var toggle = false;
    var want: ?f32 = null;
    // In the space the dock is laid out in (review of #997).
    if (i.pressed) {
        const q = f.layoutPoint(i.pressed_at);
        ds.grabbed = q != null;
        if (q) |p| ds.offset = reach(e, room, p) - px;
        const t = pane.pressTime(f);
        toggle = ds.primed and t != 0 and t -% ds.time <= common.doubleClickMs(f);
        ds.primed = !toggle and t != 0;
        ds.time = t;
    }
    if (!i.active) ds.grabbed = false;
    if (i.active and !i.pressed and ds.grabbed) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| {
        const w = reach(e, room, p) - ds.offset;
        // Below half its minimum it snaps hidden; out again, it's back.
        if (w < lo / 2) {
            a.shown = false;
        } else {
            a.shown = true;
            want = w;
        }
    };
    const step = 16 * s;
    for (f.events, 0..) |ev, n| if (ev == .key and ev.key.pressed and common.sentTo(f, n, did, i)) {
        const m = ev.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        const grow: Key = switch (e) {
            .left => .right,
            .right => .left,
            .bottom => .up,
        };
        const shrink: Key = switch (e) {
            .left => .left,
            .right => .right,
            .bottom => .down,
        };
        const k = ev.key.sym;
        if (k == grow or k == shrink) {
            const now = want orelse px;
            want = now + if (k == grow) step else -step;
            a.shown = true;
        } else switch (k) {
            .home => {
                want = lo;
                a.shown = true;
            },
            .end => {
                want = hi;
                a.shown = true;
            },
            .enter => toggle = !toggle,
            else => {},
        }
    };
    if (want) |w| if (length > 0) {
        a.size = std.math.clamp(w, lo, hi) / length;
    };
    if (toggle) a.shown = !a.shown;
    const pc = if (length > 0) 100 / length else 0;
    const shown_px: f32 = if (a.shown) sizeOf(a.size, length, s, opts) else 0;
    try f.describe(.{
        .id = did,
        .role = .separator,
        .label = switch (e) {
            .left => "Left Panel",
            .right => "Right Panel",
            .bottom => "Bottom Panel",
        },
        .value = try std.fmt.allocPrint(f.arena, "{d}%", .{@as(u32, @intFromFloat(@round(shown_px * pc)))}),
        // Its largest size as laid out (rounded as `sizeOf` rounds).
        .range = .{ .min = 0, .max = sizeOf(1, length, s, opts) * pc, .value = shown_px * pc },
        .bounds = handle,
    });
    if (a.shown) {
        const hot = i.hovered or i.active or i.focused;
        const at_now: f32 = switch (e) {
            .left => room.x + shown_px,
            .right => room.x + room.w - shown_px - line,
            .bottom => room.y + room.h - shown_px - line,
        };
        const bar: Rect = if (horizontal) .{ .x = room.x, .y = at_now, .w = room.w, .h = line } else .{ .x = at_now, .y = room.y, .w = line, .h = room.h };
        try f.draw(.{ .rect = .{ .bounds = bar, .color = if (hot) f.theme.colors.accent else f.theme.colors.border } });
    }
}

/// Edge `e`'s area: its surface, its tabs and menu; returns the rect for
/// its panel.
fn strip(v: *DockView, e: Edge, rect: Rect) !Rect {
    const f = v.f;
    const d = v.d;
    const a = d.areas.getPtr(e);
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
    const h = @min(common.controlHeight(f), rect.h);
    // The open panels of this area, in order.
    var ix: std.ArrayList(usize) = .empty;
    for (0..d.panels.len) |i| if (openIn(d, e, i)) try ix.append(f.arena, i);
    const labels = try f.arena.alloc([]const u8, ix.items.len);
    const icons = try f.arena.alloc(?Icon, ix.items.len);
    const fixed = try f.arena.alloc(bool, ix.items.len);
    var sel: usize = 0;
    for (ix.items, 0..) |i, k| {
        const p = d.panels[i];
        labels[k] = try tabLabel(f, p);
        icons[k] = p.icon;
        fixed[k] = !p.closes();
        if (i == a.active) sel = k;
    }
    const mb = @round(h * 1.6); // the icon and its chevron
    const aw = try actionsFit(v, a.active, rect.w - mb);
    const bar: Rect = .{ .x = rect.x, .y = rect.y, .w = @max(0, rect.w - mb - aw), .h = h };
    const r = try tabs.tabBar(f, @src(), bar, labels, &sel, .{
        .key = @backingInt(e) + (@backingInt(v.id) << 2),
        .label = "Panels",
        .panel = regionId(v.id, e),
        .closable = true,
        .reorder = true,
        .icons = icons,
        .fixed = fixed,
    });
    // A move first: the area's panels keep their places among its tabs,
    // so the tab chosen (which follows the move) names the same panel.
    if (r.moved) |m| if (m.from < ix.items.len and m.to < ix.items.len) {
        move(d, ix.items[m.from], ix.items[m.to]);
        // Other edges' panels between them shifted: the area's anew.
        ix.clearRetainingCapacity();
        for (0..d.panels.len) |i| if (openIn(d, e, i)) ix.appendAssumeCapacity(i);
    };
    if (sel < ix.items.len) a.active = ix.items[sel];
    for (r.closed) |k| if (k < ix.items.len) {
        d.panels[ix.items[k]].closed = true;
    };
    if (r.closed.len > 0) a.active = firstIn(d, e) orelse 0;

    // The shown panel's own controls, between its tabs and the menu,
    // scoped by its id: a panel moved keeps them, another panel's of
    // the same name are its own.
    // ponytail: a tab chosen this frame builds its panel's actions in its
    // own width at once while the tabs keep the room of the one before
    // (a frame built again after input sets them right); the actions
    // don't fold into an overflow menu; two areas showing panels of one
    // id share their actions' ids.
    if (v.actions) |act| if (openIn(d, e, a.active)) {
        const w_now = try actionsFit(v, a.active, rect.w - mb);
        if (w_now > 0) {
            try f.pushId(.of(v.id, @src(), std.hash.Wyhash.hash(0, d.panels[a.active].id)));
            defer f.popId();
            try act.build(act.ctx, f, a.active, .{ .x = @max(rect.x, rect.x + rect.w - mb - w_now), .y = rect.y, .w = w_now, .h = h });
        }
    };

    // The menu: the panels, then where it goes, then its size.
    var items: std.ArrayList(menu.Item) = .empty;
    for (ix.items) |i| try items.append(f.arena, .{ .label = d.panels[i].title, .checked = i == a.active });
    try items.append(f.arena, .{ .separator = true });
    const moves = [_]struct { Edge, []const u8 }{ .{ .left, "Move to Left" }, .{ .right, "Move to Right" }, .{ .bottom, "Move to Bottom" } };
    const first_move = items.items.len;
    const here = d.panels[a.active];
    // The other edges, those the panel can't go on disabled (shown, so
    // the menu doesn't change shape from panel to panel).
    for (moves) |mv| if (mv[0] != e) try items.append(f.arena, .{ .label = mv[1], .disabled = !allows(here, mv[0]) });
    const n_moves = items.items.len - first_move;
    try items.append(f.arena, .{ .separator = true });
    const maxi = items.items.len;
    try items.append(f.arena, .{ .label = if (a.maximized) "Restore Panel Size" else "Maximize Panel Size" });
    try items.append(f.arena, .{ .label = "Hide Panel" });
    const menu_rect: Rect = .{ .x = rect.x + rect.w - mb, .y = rect.y, .w = @min(mb, rect.w), .h = h };
    if (try menu_button.menuButton(f, @src(), menu_rect, "", items.items, .{ .key = @backingInt(e) + (@backingInt(v.id) << 2), .icon = lucide.ellipsis, .label = "Panel Options", .variant = .flat })) |pick| {
        const k = pick.item;
        if (k < ix.items.len) {
            a.active = ix.items[k];
        } else if (k >= first_move and k < first_move + n_moves) {
            var n: usize = 0;
            for (moves) |mv| if (mv[0] != e) {
                if (n == k - first_move) { // a disabled one isn't picked
                    const p = a.active;
                    d.panels[p].edge = mv[0];
                    d.show(p);
                    a.active = firstIn(d, e) orelse 0;
                }
                n += 1;
            };
        } else if (k == maxi) {
            a.maximized = !a.maximized;
        } else if (k == maxi + 1) {
            a.shown = false;
            a.maximized = false;
        }
    }
    return .{ .x = rect.x, .y = rect.y + h, .w = rect.w, .h = @max(0, rect.h - h) };
}

/// A panel's tab's text: its title, and its badge's count.
fn tabLabel(f: *Ui.Frame, p: Panel) ![]const u8 {
    return if (p.badge > 0) try std.fmt.allocPrint(f.arena, "{s} ({d})", .{ p.title, p.badge }) else p.title;
}

/// Panel `i`'s strip actions' width in `room` (the strip less its
/// menu): none where they'd leave its tab less than its own width, so
/// the tab chosen stays in view (`find_bar.zig`'s fit: what doesn't fit
/// is left out, the tabs first to keep).
// ponytail: all or nothing: the actions aren't cut down to the room left
// (the app lays them out in the rect it's given).
fn actionsFit(v: *const DockView, i: usize, room: f32) !f32 {
    const w = actionsWidth(v, i, room);
    if (w == 0) return 0;
    const p = v.d.panels[i];
    const tab = tabs.tabWidth(v.f, try tabLabel(v.f, p), p.closes(), p.icon != null);
    return if (room - w >= tab) w else 0;
}

/// Panel `i`'s strip actions' width in pixels, within `room`; 0 with
/// no strip actions.
fn actionsWidth(v: *const DockView, i: usize, room: f32) f32 {
    if (v.actions == null or i >= v.d.panels.len) return 0;
    const want = v.d.panels[i].actions_width;
    if (!std.math.isFinite(want) or want <= 0) return 0;
    return std.math.clamp(@round(want * v.f.scale), 0, @max(0, room));
}

/// Moves panel `from` to where panel `to` is, the panels between
/// sliding over; each area keeps showing the same panel.
fn move(d: *Dock, from: usize, to: usize) void {
    if (from == to) return;
    const p = d.panels[from];
    if (from < to) {
        std.mem.copyForwards(Panel, d.panels[from..to], d.panels[from + 1 .. to + 1]);
    } else {
        std.mem.copyBackwards(Panel, d.panels[to + 1 .. from + 1], d.panels[to..from]);
    }
    d.panels[to] = p;
    for (std.enums.values(Edge)) |e| {
        const a = d.areas.getPtr(e);
        const i = a.active;
        a.active = if (i == from) to else if (from < to and i > from and i <= to) i - 1 else if (to < from and i >= to and i < from) i + 1 else i;
    }
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const semantics = @import("../core/semantics.zig");
const button = @import("button.zig");
const Theme = @import("../core/theme.zig").Theme;
const golden = @import("../render/golden.zig");

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    panels: [3]Panel = .{
        .{ .id = "terminal", .title = "Terminal" },
        .{ .id = "problems", .title = "Problems", .badge = 3 },
        .{ .id = "outline", .title = "Outline", .edge = .left },
    },
    d: Dock = undefined,
    w: f32 = 800,
    h: f32 = 600,
    opts: Options = .{},
    /// What `next` gave, in order.
    shown: [3]Shown = undefined,
    count: usize = 0,
    center: Rect = zero,
    /// Asked after the areas, before the dock ends: a widget built
    /// after it ("Toolbar").
    focus_after: ?Id = null,
    /// Strip actions: a "Clear" button for each panel with room for
    /// them (`Panel.actions_width`), its clicks counted by panel.
    actions: bool = false,
    cleared: [3]u32 = @splat(0),
    /// The strip actions are a dropdown (its choice) instead.
    dropdown: bool = false,
    choice: usize = 0,
    /// `Dock.holding` as `beginDock` left it.
    held: ?Edge = null,
    /// A dropdown in the center at its foot, its list opening over the
    /// bottom area.
    center_dropdown: bool = false,
    /// The dock built through this (review of #997), in a window twice
    /// as big.
    moved: ?@import("../render/path.zig").Transform = null,

    fn stripActions(ctx: *anyopaque, f: *Ui.Frame, i: usize, rect: Rect) anyerror!void {
        const s: *Scene = @ptrCast(@alignCast(ctx));
        if (s.d.panels[i].actions_width == 0) return;
        if (s.dropdown) {
            _ = try menu.dropdown(f, @src(), rect, &.{ "All", "Errors" }, &s.choice, .{});
            return;
        }
        if (try button.button(f, @src(), .{ .x = rect.x, .y = rect.y, .w = @min(60, rect.w), .h = rect.h }, "Clear", .{ .variant = .flat })) s.cleared[i] += 1;
    }

    fn init(s: *Scene) !void {
        s.* = .{};
        try s.t.init();
        s.d = .{ .panels = &s.panels };
        s.d.show(0);
    }

    fn deinit(s: *Scene) void {
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        const big: f32 = if (s.moved != null) 2 else 1;
        s.f = try s.t.frame(big * s.w, big * s.h, 1);
        if (s.moved) |tr| try s.f.pushTransform(tr);
        var o = s.opts;
        if (s.actions) o.strip_actions = .{ .ctx = s, .build = stripActions };
        var v = try beginDock(&s.f, @src(), .{ .x = 0, .y = 0, .w = s.w, .h = s.h }, &s.d, o);
        s.held = s.d.holding;
        s.center = v.center;
        _ = try button.button(&s.f, @src(), .{ .x = v.center.x + 10, .y = v.center.y + 10, .w = 80, .h = 24 }, "Editor", .{});
        if (s.center_dropdown) _ = try menu.dropdown(&s.f, @src(), .{ .x = v.center.x + 10, .y = v.center.y + v.center.h - 30, .w = 200, .h = 24 }, &.{ "Zig", "Text" }, &s.choice, .{});
        s.count = 0;
        while (try v.next()) |p| {
            s.shown[s.count] = p;
            s.count += 1;
            const id = s.d.panels[p.panel].id;
            _ = try button.button(&s.f, @src(), .{ .x = p.rect.x + 10, .y = p.rect.y + 10, .w = 80, .h = 24 }, id, .{ .key = std.hash.Wyhash.hash(0, id) });
        }
        if (s.focus_after) |w| s.f.focus(w);
        s.focus_after = null;
        try v.end();
        _ = try button.button(&s.f, @src(), .{ .x = 700, .y = 0, .w = 80, .h = 24 }, "Toolbar", .{});
        if (s.moved != null) try s.f.popTransform();
        try s.f.end();
    }

    fn node(s: *Scene, role: semantics.Role, label: []const u8) ?semantics.Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
        return null;
    }

    fn clickOn(s: *Scene, role: semantics.Role, label: []const u8) void {
        const b = s.node(role, label).?.bounds;
        t_ui.click(&s.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    }

    fn focused(s: *Scene) []const u8 {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return n.label;
        return "";
    }

    fn area(s: *Scene, e: Edge) ?Shown {
        for (s.shown[0..s.count]) |p| if (p.edge == e) return p;
        return null;
    }

    /// Drags the divider `label` from its middle by (dx, dy), over frames.
    fn drag(s: *Scene, label: []const u8, dx: f32, dy: f32) !void {
        const b = s.node(.separator, label).?.bounds;
        const x = b.x + b.w / 2;
        const y = b.y + b.h / 2;
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
        try s.frame();
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x + dx, .y = y + dy } });
        try s.frame();
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x + dx, .y = y + dy } });
        try s.frame();
    }
};

test "#749: a bottom area takes its share of the window under the center, a region named after its panel with its panels as tabs" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    try testing.expectEqual(1, s.count);
    const a = s.area(.bottom).?;
    try testing.expectEqual(0, a.panel);
    // 30% of the room less the divider's line, under the center.
    try testing.expect(s.center.y + s.center.h < a.rect.y);
    try testing.expectEqual(@round(0.3 * 599), s.d.areas.get(.bottom).px);
    const r = s.node(.region, "Terminal").?;
    try testing.expectEqual(600 - @round(0.3 * 599), r.bounds.y);
    try testing.expectEqual(@round(0.3 * 599), r.bounds.h);
    try testing.expectEqual(600, a.rect.y + a.rect.h); // its panel's rect, under the tabs
    try testing.expect(s.node(.tab, "Terminal").?.state.selected);
    try testing.expect(s.node(.tab, "Problems (3)") != null);
    try testing.expect(s.node(.tab, "Outline") == null); // the left area's, not shown
    try testing.expect(s.node(.region, "Outline") == null);
    try testing.expect(s.node(.button, "terminal") != null);
    try testing.expect(s.node(.button, "problems") == null);
}

test "#749: a window resized keeps the area's share, within its minimum and the cap" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.h = 1000;
    try s.frame();
    try testing.expectEqual(@round(0.3 * 999), s.node(.region, "Terminal").?.bounds.h);
    s.h = 250; // 30% is under the minimum: the minimum
    try s.frame();
    try testing.expectEqual(100, s.node(.region, "Terminal").?.bounds.h);
    s.d.areas.getPtr(.bottom).size = 0.9; // past the cap: half
    s.h = 1000;
    try s.frame();
    try testing.expectEqual(@round(0.5 * 999), s.node(.region, "Terminal").?.bounds.h);
    try testing.expect(s.center.h >= 499);
    s.d.areas.getPtr(.bottom).size = std.math.nan(f32); // not a number: the default share
    try s.frame();
    try testing.expectEqual(@round(0.3 * 999), s.node(.region, "Terminal").?.bounds.h);
}

test "#749: the divider is a separator with a range in percent; dragged, it resizes the area and its share follows" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const sep = s.node(.separator, "Bottom Panel").?;
    try testing.expectEqualStrings("30%", sep.value);
    try testing.expectEqual(50, @round(sep.range.?.max));
    try s.drag("Bottom Panel", 0, -60);
    const h = s.node(.region, "Terminal").?.bounds.h;
    try testing.expectEqual(@round(0.3 * 599) + 60, h);
    try testing.expectApproxEqAbs(h / 599, s.d.areas.get(.bottom).size, 0.002);
}

test "review of #997: a dock stretched by a transform resizes an area by the divider's drag as drawn" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.moved = .scaling(1, 2);
    try s.frame();
    try s.drag("Bottom Panel", 0, -120); // 60 laid out
    try testing.expectEqual(@round(0.3 * 599) + 60, s.d.areas.get(.bottom).px);
}

test "review of #997: a divider pressed where it can't be mapped (a singular transform) isn't dragged after" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const px = s.d.areas.get(.bottom).px;
    const b = s.node(.separator, "Bottom Panel").?.bounds;
    const x = b.x + b.w / 2;
    const y = b.y + b.h / 2;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    s.moved = .scaling(0, 0);
    try s.frame();
    s.moved = null;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y - 60 } });
    try s.frame();
    try testing.expectEqual(px, s.d.areas.get(.bottom).px);
}

test "#749: dragged below half its minimum the area hides, dragged out again in the same drag it's back" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const b = s.node(.separator, "Bottom Panel").?.bounds;
    const x = b.x + b.w / 2;
    const y = b.y + b.h / 2;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    try s.frame();
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = 600 - 40 } }); // 40 px: under 50
    try s.frame();
    try testing.expect(!s.d.areas.get(.bottom).shown);
    try testing.expect(s.node(.region, "Terminal") == null);
    try testing.expectEqualStrings("0%", s.node(.separator, "Bottom Panel").?.value);
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = 600 - 150 } });
    try s.frame();
    try testing.expect(s.d.areas.get(.bottom).shown);
    try testing.expectEqual(150, s.node(.region, "Terminal").?.bounds.h);
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = 600 - 150 } });
    try s.frame();
    try testing.expect(s.d.areas.get(.bottom).shown);
}

test "#749: Enter or a double click on the divider hides the area, and again brings it back at its size; arrows, Home and End resize it" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const sep = s.node(.separator, "Bottom Panel").?;
    s.t.ui.input.focused = sep.id;
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(!s.d.areas.get(.bottom).shown);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expectEqual(@round(0.3 * 599), s.node(.region, "Terminal").?.bounds.h);
    t_ui.key(&s.t.ui, .up);
    try s.frame();
    try testing.expectEqual(@round(0.3 * 599) + 16, s.node(.region, "Terminal").?.bounds.h);
    t_ui.key(&s.t.ui, .home);
    try s.frame();
    try testing.expectEqual(100, s.node(.region, "Terminal").?.bounds.h);
    t_ui.key(&s.t.ui, .end);
    try s.frame();
    try testing.expectEqual(@round(0.5 * 599), s.node(.region, "Terminal").?.bounds.h);
    // A double click: two presses within the desktop's time (a frame
    // that took input is built again first, as `run` does).
    try s.frame();
    const b = s.node(.separator, "Bottom Panel").?.bounds;
    const x = b.x + b.w / 2;
    const y = b.y + b.h / 2;
    for ([_]u32{ 1000, 1200 }) |time| {
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y, .time = time } });
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y, .time = time } });
        try s.frame();
    }
    try testing.expect(!s.d.areas.get(.bottom).shown);
}

test "#749: Ctrl+PageDown and Ctrl+PageUp in an area show the panel after and before it, wrapping" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
    try testing.expect(s.node(.region, "Problems") != null);
    try testing.expect(s.node(.tab, "Problems (3)").?.state.selected);
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true }); // past the last: the first (Outline is the left's)
    s.t.ui.input.focused = s.node(.button, "problems").?.id;
    try s.frame();
    try testing.expectEqual(0, s.d.areas.get(.bottom).active);
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    t_ui.keyWith(&s.t.ui, .page_up, .{ .ctrl = true });
    try s.frame();
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
    // In the center, the keys are left alone.
    s.t.ui.input.focused = s.node(.button, "Editor").?.id;
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
}

test "#749: the menu moves the panel to another edge, maximizes the area and back, and hides it" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.clickOn(.button, "Panel Options");
    try s.frame();
    try testing.expect(s.node(.menuitem, "Move to Bottom") == null);
    s.clickOn(.menuitem, "Move to Right");
    try s.frame();
    try s.frame();
    try testing.expectEqual(.right, s.d.panels[0].edge);
    const right = s.node(.region, "Terminal").?.bounds;
    try testing.expectEqual(800, right.x + right.w);
    try testing.expectEqual(600, right.h);
    try testing.expect(s.node(.region, "Problems") != null); // the bottom shows what's left
    // Maximized: the whole dock, and back.
    s.clickOn(.button, "Panel Options");
    try s.frame();
    s.clickOn(.menuitem, "Maximize Panel Size");
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.count);
    try testing.expectEqual(800, s.node(.region, s.d.panels[s.shown[0].panel].title).?.bounds.w);
    try testing.expect(s.node(.button, "Editor") == null or s.center.w == 0);
    s.clickOn(.button, "Panel Options");
    try s.frame();
    s.clickOn(.menuitem, "Restore Panel Size");
    try s.frame();
    try s.frame();
    try testing.expectEqual(2, s.count);
    // Hidden.
    const bottom = s.d.panels[s.area(.bottom).?.panel].title;
    _ = bottom;
    s.clickOn(.button, "Panel Options");
    try s.frame();
    s.clickOn(.menuitem, "Hide Panel");
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.count);
}

test "#749: a tab closed closes its panel; a tab moved moves its panel, the area showing the same one" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.clickOn(.tab, "Terminal");
    try s.frame();
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true, .shift = true });
    try s.frame();
    try testing.expectEqualStrings("problems", s.panels[0].id);
    try testing.expectEqualStrings("terminal", s.panels[1].id);
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
    try s.frame();
    s.clickOn(.button, "Close Terminal");
    try s.frame();
    try testing.expect(s.panels[1].closed);
    try s.frame();
    try testing.expect(s.node(.region, "Problems") != null);
    try testing.expect(s.node(.tab, "Terminal") == null);
    // The last one closed: the area goes.
    s.clickOn(.button, "Close Problems (3)");
    try s.frame();
    try s.frame();
    try testing.expectEqual(0, s.count);
    try testing.expect(s.node(.separator, "Bottom Panel") == null);
    s.d.show(1); // opened again by the app
    try s.frame();
    try testing.expect(s.node(.region, "Terminal") != null);
}

test "#749: a tab moved past another edge's panel between them keeps the area's panels and its choice" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels = .{
        .{ .id = "terminal", .title = "Terminal" },
        .{ .id = "outline", .title = "Outline", .edge = .left },
        .{ .id = "problems", .title = "Problems" },
    };
    s.d.show(0);
    try s.frame();
    s.clickOn(.tab, "Terminal");
    try s.frame();
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true, .shift = true });
    try s.frame();
    try testing.expectEqualStrings("terminal", s.panels[s.d.areas.get(.bottom).active].id);
    try testing.expectEqual(.left, s.panels[0].edge);
    try s.frame();
    try testing.expect(s.node(.region, "Terminal") != null);
    s.clickOn(.tab, "Problems");
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("problems", s.panels[s.d.areas.get(.bottom).active].id);
}

test "#749: Dock.focus puts the focus in an area's panel, showing it, and back where it was; F6 goes round the parts shown" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "Editor").?.id;
    s.d.focus = .left;
    try s.frame();
    try testing.expect(s.d.areas.get(.left).shown);
    try s.frame();
    try testing.expectEqualStrings("outline", s.focused()); // the panel's first Tab stop
    s.d.focus = .left; // there already: back
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Editor", s.focused());
    // F6: center, left, bottom, center; Shift+F6 the other way.
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("outline", s.focused());
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("terminal", s.focused());
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Editor", s.focused());
    t_ui.keyWith(&s.t.ui, .f6, .{ .shift = true });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("terminal", s.focused());
}

test "#749: an area hidden with the focus in it gives the focus back" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "Editor").?.id;
    s.d.focus = .bottom;
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("terminal", s.focused());
    s.d.areas.getPtr(.bottom).shown = false;
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Editor", s.focused());
}

test "review of #762: the sole panel of an area closed builds no panel there that frame" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.d.show(2);
    try s.frame();
    try testing.expect(s.area(.left) != null);
    s.clickOn(.button, "Close Outline");
    try s.frame();
    try testing.expectEqual(null, s.area(.left));
    try testing.expect(s.d.panels[2].closed);
}

test "review of #762: focus asked into an area while another is maximized restores it; F6 only goes where's laid out" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.d.show(2);
    s.d.areas.getPtr(.bottom).maximized = true;
    try s.frame();
    try testing.expectEqual(null, s.area(.left));
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    // F6 has nowhere else to go.
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("terminal", s.focused());
    s.d.focus = .left;
    try s.frame();
    try s.frame();
    try testing.expect(!s.d.areas.get(.bottom).maximized);
    try testing.expectEqualStrings("outline", s.focused());
}

test "review of #762: Ctrl+PageDown from a panel's control hands the focus to the next panel, so the keys go on working" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    try s.frame();
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("problems", s.focused());
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try s.frame();
    try testing.expectEqual(0, s.d.areas.get(.bottom).active);
    try testing.expectEqualStrings("terminal", s.focused());
}

test "review of #940: a panel switched away from its focused widget doesn't take back a focus asked later in the frame" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    try s.frame();
    // Ctrl+PageDown loses the terminal's button; a later part of the
    // app asks for the toolbar (built after the dock).
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    s.focus_after = s.node(.button, "Toolbar").?.id;
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Toolbar", s.focused());
}

test "review of #940: a panel's controls an inner scroll view hides stay Tab stops; those past the dock's clip don't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Scroll = @import("../core/scroll.zig").Scroll;
    var f = try t.frame(400, 300, 1);
    try clipTo(&f, .{ .x = 0, .y = 0, .w = 400, .h = 200 });
    const sc: Scroll = .{};
    try sc.begin(&f, .{ .x = 0, .y = 0, .w = 400, .h = 100 });
    // Scrolled out of the view, inside the panel.
    _ = try button.button(&f, @src(), .{ .x = 10, .y = 150, .w = 80, .h = 24 }, "Hidden", .{});
    try sc.end(&f);
    // Past the panel's area, and in a scroll view past it.
    _ = try button.button(&f, @src(), .{ .x = 10, .y = 250, .w = 80, .h = 24 }, "Past", .{});
    try sc.begin(&f, .{ .x = 0, .y = 220, .w = 400, .h = 40 });
    _ = try button.button(&f, @src(), .{ .x = 10, .y = 280, .w = 80, .h = 24 }, "Hidden past", .{});
    try sc.end(&f);
    try unclip(&f, 0);
    var seen: usize = 0;
    for (f.semantics.nodes.items) |n| if (n.role == .button) for (f.input.?.next.items) |r| if (r.id == n.id) {
        try testing.expectEqual(std.mem.eql(u8, n.label, "Hidden"), r.tab_stop);
        seen += 1;
    };
    try testing.expectEqual(3, seen);
    try f.end();
}

test "review of #762: the divider's value stays within its range at the cap" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.h = 1000; // 999 px of room: the cap 499.5, laid out 500
    try s.frame();
    s.t.ui.input.focused = s.node(.separator, "Bottom Panel").?.id;
    t_ui.key(&s.t.ui, .end);
    try s.frame();
    try s.frame();
    const r = s.node(.separator, "Bottom Panel").?.range.?;
    try testing.expect(r.value <= r.max);
    try testing.expectEqual(r.max, r.value);
}

test "#947: strip actions: the shown panel's own buttons after its tabs, in its region and in the strip's Tab order; a panel without any has the strip for its tabs" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.actions = true;
    s.panels[0].actions_width = 60;
    try s.frame();
    const region = s.node(.region, "Terminal").?;
    const clear = s.node(.button, "Clear").?;
    // Inside the region's node, in the strip's row.
    var up = clear.parent;
    while (up) |k| : (up = s.f.semantics.nodes.items[k].parent) if (s.f.semantics.nodes.items[k].id == region.id) break;
    try testing.expect(up != null);
    const bar = s.node(.tab_list, "Panels").?.bounds;
    const more = s.node(.button, "Panel Options").?.bounds;
    try testing.expectEqual(bar.x + bar.w, clear.bounds.x);
    try testing.expectEqual(more.x, bar.x + bar.w + 60);
    // Tab: the tabs, the actions, the menu, the panel.
    s.t.ui.input.focused = s.node(.tab_list, "Panels").?.id;
    try s.frame();
    for ([_][]const u8{ "Clear", "Panel Options", "terminal" }) |want| {
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        try testing.expectEqualStrings(want, s.focused());
    }
    s.clickOn(.button, "Clear");
    try s.frame();
    try testing.expectEqual(1, s.cleared[0]);
    // Problems has none: no Clear, its tabs take the room.
    s.d.areas.getPtr(.bottom).active = 1;
    try s.frame();
    try testing.expectEqual(null, s.node(.button, "Clear"));
    const wide = s.node(.tab_list, "Panels").?.bounds;
    try testing.expectEqual(s.node(.button, "Panel Options").?.bounds.x, wide.x + wide.w);
}

test "#947: a click on a panel's action and Ctrl+PageDown in one frame: the next panel's action with the same name isn't clicked" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.actions = true;
    s.panels[0].actions_width = 60;
    s.panels[1].actions_width = 60;
    try s.frame();
    s.clickOn(.button, "Clear");
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
    try testing.expectEqual(0, s.cleared[1]);
    // Each panel's own: a click on Problems' Clear is Problems'.
    s.clickOn(.button, "Clear");
    try s.frame();
    try testing.expectEqual(1, s.cleared[1]);
}

test "#947: a panel limited to some edges is offered only those to move to, and one restored on another edge goes to its first" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[0].edges = .initOne(.bottom);
    try s.frame();
    s.clickOn(.button, "Panel Options");
    try s.frame();
    // Review of #947: offered, but disabled (KDE's: shown, not hidden).
    try testing.expect(s.node(.menuitem, "Move to Left").?.state.disabled);
    try testing.expect(s.node(.menuitem, "Move to Right").?.state.disabled);
    try testing.expect(!s.node(.menuitem, "Hide Panel").?.state.disabled);
    s.clickOn(.menuitem, "Move to Left");
    try s.frame();
    try s.frame();
    try testing.expectEqual(.bottom, s.panels[0].edge);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    // Right only, from the bottom: Left disabled before it, Right picked.
    s.panels[0].edges = .initMany(&.{ .bottom, .right });
    try s.frame();
    s.clickOn(.button, "Panel Options");
    try s.frame();
    try testing.expect(s.node(.menuitem, "Move to Left").?.state.disabled);
    s.clickOn(.menuitem, "Move to Right");
    try s.frame();
    try s.frame();
    try testing.expectEqual(.right, s.panels[0].edge);
    s.panels[0].edges = .initOne(.bottom);
    s.panels[0].edge = .bottom;
    try s.frame();
    // Restored on the left (a saved state): on the bottom.
    s.panels[0].edge = .left;
    try s.frame();
    try testing.expectEqual(.bottom, s.panels[0].edge);
    // Right or bottom, from the left: the right, its first.
    s.panels[0].edges = .initMany(&.{ .bottom, .right });
    s.panels[0].edge = .left;
    try s.frame();
    try testing.expectEqual(.right, s.panels[0].edge);
    // None: every edge.
    s.panels[0].edges = .empty;
    s.panels[0].edge = .left;
    try s.frame();
    try testing.expectEqual(.left, s.panels[0].edge);
    s.d.areas.getPtr(.left).shown = true;
    s.d.areas.getPtr(.left).active = 0;
    try s.frame();
    s.clickOn(.button, "Panel Options");
    try s.frame();
    try testing.expect(s.node(.menuitem, "Move to Right") != null);
    try testing.expect(s.node(.menuitem, "Move to Bottom") != null);
}

test "#947: a panel that doesn't close has no close button; Ctrl+W and a middle click on its tab leave it in its area" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[0].closable = false;
    try s.frame();
    try testing.expectEqual(null, s.node(.button, "Close Terminal"));
    try testing.expect(s.node(.button, "Close Problems (3)") != null);
    s.t.ui.input.focused = s.node(.tab_list, "Panels").?.id;
    try s.frame();
    t_ui.keyWith(&s.t.ui, .w, .{ .ctrl = true });
    t_ui.key(&s.t.ui, .delete);
    const b = s.node(.tab, "Terminal").?.bounds;
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = b.x + b.w / 2, .y = b.y + b.h / 2 } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = b.x + b.w / 2, .y = b.y + b.h / 2 } });
    try s.frame();
    try s.frame();
    try testing.expect(!s.panels[0].closed);
    try testing.expect(s.node(.region, "Terminal") != null);
}

test "#947: Dock.holding names the area holding the focus and is null in the center, across a frame where the focus moves" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    try testing.expectEqual(null, s.d.holding);
    s.t.ui.input.focused = s.node(.button, "terminal").?.id;
    try s.frame();
    try testing.expectEqual(.bottom, s.held); // from last frame's places
    try testing.expectEqual(.bottom, s.d.holding);
    // The strip holds it too.
    s.t.ui.input.focused = s.node(.tab_list, "Panels").?.id;
    try s.frame();
    try testing.expectEqual(.bottom, s.d.holding);
    // F6 to the center: as that frame ends, no area.
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try testing.expectEqual(.bottom, s.held);
    try testing.expectEqual(null, s.d.holding);
    try s.frame();
    try testing.expectEqualStrings("Editor", s.focused());
    try testing.expectEqual(null, s.held);
    // Moved into the left area by the app: as `beginDock` saw it, then the left.
    s.d.show(2);
    s.d.focus = .left;
    try s.frame();
    try testing.expectEqual(null, s.held);
    try testing.expectEqual(.left, s.d.holding);
    try s.frame();
    try testing.expectEqualStrings("outline", s.focused());
    try testing.expectEqual(.left, s.held);
}

test "#947: out of memory in a dock with strip actions is an error, never a panic" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s: Scene = undefined;
            try s.init();
            defer s.deinit();
            s.actions = true;
            s.panels[0].actions_width = 60;
            s.panels[0].closable = false;
            s.panels[1].edges = .initOne(.bottom);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            s.f = try s.t.frame(s.w, s.h, 1);
            s.f.arena = arena.allocator();
            var v = try beginDock(&s.f, @src(), .{ .x = 0, .y = 0, .w = s.w, .h = s.h }, &s.d, .{ .strip_actions = .{ .ctx = &s, .build = Scene.stripActions } });
            while (try v.next()) |_| {}
            try v.end();
        }
    }.run, .{});
}

test "review of #947: an area too narrow for its chosen tab and the actions leaves the actions out; its tabs keep the room, no Tab stop hidden" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.actions = true;
    s.panels[2].actions_width = 60;
    s.d.areas.getPtr(.bottom).shown = false;
    s.d.show(2);
    s.d.areas.getPtr(.left).size = 0; // its minimum, 100 px
    try s.frame();
    try testing.expectEqual(null, s.node(.button, "Clear"));
    const bar = s.node(.tab_list, "Panels").?.bounds;
    const more = s.node(.button, "Panel Options").?.bounds;
    try testing.expect(bar.w > 0);
    try testing.expectEqual(more.x, bar.x + bar.w);
    const bm = try s.t.render(&s.f);
    defer testing.allocator.free(bm.pixels);
    const audit = @import("../core/audit.zig");
    var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&s.f, bm));
    defer found.deinit();
    for (found.items) |it| try testing.expect(it.rule != .hidden_focus);
    // Wide enough again: the actions are back after the tabs.
    s.d.areas.getPtr(.left).size = 0.5;
    try s.frame();
    try testing.expect(s.node(.button, "Clear") != null);
}

test "review of #947: a pinned panel (a dock layout's) doesn't close from its tab in a dock either" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[0].pinned = true;
    try s.frame();
    try testing.expectEqual(null, s.node(.button, "Close Terminal"));
    s.t.ui.input.focused = s.node(.tab_list, "Panels").?.id;
    try s.frame();
    t_ui.keyWith(&s.t.ui, .w, .{ .ctrl = true });
    try s.frame();
    try s.frame();
    try testing.expect(!s.panels[0].closed);
}

test "review of #947: the focus in an area's popups (its Panel Options menu, a strip action's dropdown) is that area's" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "Panel Options").?.id;
    try s.frame();
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try s.frame();
    // The menu has the focus (its popup's own region).
    try testing.expect(s.node(.menuitem, "Hide Panel") != null);
    try testing.expect(s.t.ui.input.focused != s.node(.button, "Panel Options").?.id);
    try testing.expectEqual(.bottom, s.d.holding);
    try s.frame();
    try testing.expectEqual(.bottom, s.held);
    try testing.expectEqual(.bottom, s.d.holding);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Panel Options", s.focused());
    try testing.expectEqual(.bottom, s.d.holding);
    // A strip action's dropdown.
    s.actions = true;
    s.dropdown = true;
    s.panels[0].actions_width = 80;
    try s.frame();
    var dd: ?semantics.Node = null;
    for (s.f.semantics.nodes.items) |n| if (n.role == .combobox) {
        dd = n;
    };
    s.t.ui.input.focused = dd.?.id;
    try s.frame();
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.menuitem, "Errors") != null);
    try testing.expect(s.t.ui.input.focused != dd.?.id);
    try testing.expectEqual(.bottom, s.d.holding);
    try s.frame();
    try testing.expectEqual(.bottom, s.held);
}

test "review of #949: Ctrl+PageDown from a strip action's dropdown hands the focus to the next panel, its dropdown gone" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.actions = true;
    s.dropdown = true;
    s.panels[0].actions_width = 80;
    try s.frame();
    for (s.f.semantics.nodes.items) |n| if (n.role == .combobox) {
        s.t.ui.input.focused = n.id;
    };
    try s.frame();
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.menuitem, "Errors") != null);
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true });
    try s.frame();
    try s.frame();
    try testing.expectEqual(1, s.d.areas.get(.bottom).active);
    try testing.expectEqualStrings("problems", s.focused());
}

test "review of #949: a widget built after the dock over an area's place keeps the focus, held by no area" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[2].edge = .right;
    s.d.show(2);
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "Toolbar").?.id;
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Toolbar", s.focused());
    // Not the dock's: no area holds it, as `beginDock` leaves it too
    // (review of #949, second round).
    try testing.expectEqual(null, s.held);
    try testing.expectEqual(null, s.d.holding);
}

test "review of #949: Dock.show of a panel limited to other edges shows it on its first; one restored there shown keeps showing" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.d.areas.getPtr(.bottom).shown = false;
    s.panels[0].edges = .initOne(.right);
    s.d.show(0);
    try s.frame();
    try testing.expectEqual(0, s.area(.right).?.panel);
    // Its edge's area showing another panel: it's shown there.
    s.panels[2].edge = .right;
    s.d.areas.getPtr(.right).active = 2;
    s.panels[0].edge = .bottom;
    try s.frame();
    try testing.expectEqual(2, s.area(.right).?.panel);
    s.panels[0].edge = .bottom;
    s.d.show(0);
    try s.frame();
    try testing.expectEqual(0, s.area(.right).?.panel);
    s.panels[2].edge = .left;
    // Shown on the bottom (a saved state), allowed only on the left.
    s.d.areas.getPtr(.right).shown = false;
    s.panels[0].edges = .initOne(.left);
    s.panels[0].edge = .bottom;
    s.d.areas.getPtr(.bottom).* = .{ .shown = true, .active = 0 };
    try s.frame();
    try testing.expectEqual(0, s.area(.left).?.panel);
    // Its new area shown with a panel of its own: that one stays.
    s.panels[0].edge = .bottom;
    s.d.areas.getPtr(.bottom).* = .{ .shown = true, .active = 0 };
    s.d.areas.getPtr(.left).active = 2;
    try s.frame();
    try testing.expectEqual(2, s.area(.left).?.panel);
}

test "review of #949: a popup the center opens over an area keeps the focus the center's, across frames" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    // An area's popup first: its part isn't kept for the center's.
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "Panel Options").?.id;
    try s.frame();
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try s.frame();
    try testing.expectEqual(.bottom, s.d.holding);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    s.center_dropdown = true;
    try s.frame();
    for (s.f.semantics.nodes.items) |n| if (n.role == .combobox) {
        s.t.ui.input.focused = n.id;
    };
    try s.frame();
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try s.frame();
    const item = s.node(.menuitem, "Text").?;
    // Over the bottom area.
    try testing.expect(item.bounds.y > s.center.y + s.center.h);
    try testing.expect(s.t.ui.input.focused != .none);
    try testing.expectEqual(null, s.d.holding);
    try s.frame();
    try testing.expectEqual(null, s.held);
    try testing.expectEqual(null, s.d.holding);
}

test "golden: dock areas (bottom and left, a badge, the divider), dark, light and both high contrasts" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.w = 480;
    s.h = 320;
    s.d.show(2);
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast(), Theme.light.highContrast() };
    inline for (.{ "dock_dark", "dock_light", "dock_high_contrast_dark", "dock_high_contrast_light" }, 0..) |gname, k| {
        s.t.ui.theme = themes[k];
        s.f = try s.t.frame(s.w, s.h, 1);
        var v = try beginDock(&s.f, @src(), .{ .x = 0, .y = 0, .w = s.w, .h = s.h }, &s.d, .{});
        _ = try button.button(&s.f, @src(), .{ .x = v.center.x + 10, .y = v.center.y + 10, .w = 80, .h = 24 }, "Editor", .{});
        while (try v.next()) |p| {
            _ = try button.button(&s.f, @src(), .{ .x = p.rect.x + 10, .y = p.rect.y + 10, .w = 80, .h = 24 }, s.d.panels[p.panel].id, .{ .key = p.panel });
        }
        try v.end();
        const bm = try s.t.render(&s.f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
    }
}

test "golden: a dock area's strip with its panel's actions, a tab that doesn't close, dark, light and both high contrasts" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.w = 480;
    s.h = 240;
    s.actions = true;
    s.panels[0].actions_width = 60;
    s.panels[0].closable = false;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast(), Theme.light.highContrast() };
    inline for (.{ "dock_actions_dark", "dock_actions_light", "dock_actions_high_contrast_dark", "dock_actions_high_contrast_light" }, 0..) |gname, k| {
        s.t.ui.theme = themes[k];
        s.f = try s.t.frame(s.w, s.h, 1);
        var v = try beginDock(&s.f, @src(), .{ .x = 0, .y = 0, .w = s.w, .h = s.h }, &s.d, .{ .strip_actions = .{ .ctx = &s, .build = Scene.stripActions } });
        while (try v.next()) |_| {}
        try v.end();
        const bm = try s.t.render(&s.f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
        const audit = @import("../core/audit.zig");
        var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&s.f, bm));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#960: a dock strip's tab clicked shows no ring; a key shows it; a click hides it again" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.t.ui.reduced_motion = true;
    try s.frame();
    s.clickOn(.tab, "Terminal");
    try s.frame();
    try testing.expectEqualStrings("Panels", s.focused()); // the strip
    try testing.expect(!t_ui.ringed(&s.f, null));
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expect(t_ui.ringed(&s.f, s.node(.tab, "Terminal").?.bounds));
    s.clickOn(.tab, "Terminal");
    try s.frame();
    try testing.expect(!t_ui.ringed(&s.f, null));
}
