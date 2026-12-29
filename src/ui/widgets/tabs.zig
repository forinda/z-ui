// SPDX-License-Identifier: MIT

//! Tabs: a strip of labels, one of them chosen.
//!
//!     if (try zui.widgets.tabs(f, @src(), strip, names, &app.tab, .{})) app.show(app.tab);
//!
//! A click chooses a tab. The strip is one Tab stop: focused, Left and
//! Right choose the previous and next tab (wrapping around), Home and
//! End the first and last; the choice follows at once (WAI-ARIA's tabs
//! with automatic activation). The chosen tab is underlined in the accent.
//!
//! Tabs wider than the strip scroll, as libadwaita's AdwTabBar does
//! (the wheel; the chosen tab kept in view), rather than GtkNotebook's
//! arrow buttons: nothing takes room from the tabs, and the close
//! buttons follow AdwTabBar too. `tabBar` closes and moves tabs:
//!
//!     const r = try zui.widgets.tabBar(f, @src(), strip, names, &app.tab, .{ .closable = true, .reorder = true });
//!     if (r.moved) |m| app.move(m.from, m.to);
//!     const closed = try gpa.dupe(usize, r.closed);
//!     std.mem.sort(usize, closed, {}, std.sort.desc(usize)); // the others keep their indexes
//!     for (closed) |k| {
//!         app.tab = zui.widgets.tabAfterClose(app.tab, k, app.docs.items.len);
//!         app.remove(k);
//!     }
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/tabs/,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.TabBar.html
// ponytail: a drag doesn't scroll the strip near its ends, so a tab
// lands only where the strip shows; scroll with the wheel while dragging.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const Id = @import("../core/id.zig").Id;
const list = @import("list.zig");
const icon = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");
const Interaction = @import("../core/input.zig").Interaction;
const Icon = @import("../icons/icons.zig").Icon;

/// How a tab strip is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`);
    /// its look (#952) each tab's: `background`, `border`, `shadows` (a
    /// hovered tab keeps the theme's fill), `outline` the chosen tab's
    /// focus ring.
    style: Ui.Style = .{},
    /// Tells apart strips built by the same call (in a loop).
    key: u64 = 0,
    /// What the tabs choose between, for the semantic tree.
    label: []const u8 = "",
    /// The panel the chosen tab shows, by its id (`beginPanel`'s
    /// `PanelOptions.id`): the chosen tab controls it. `.none`: none
    /// described.
    panel: Id = .none,
    /// Each tab has a close button (Lucide's x, a `button` node "Close
    /// <label>" in the tab's), drawn on the chosen tab and the one under
    /// the pointer (libadwaita's AdwTabBar); a middle click on a tab, or
    /// Ctrl+W while the strip has the keys, closes too. Only `tabBar`
    /// says what was closed (`Result.closed`).
    closable: bool = false,
    /// Tabs are dragged to new places, a line marking where one lands;
    /// Ctrl+Shift+PageUp and PageDown move the chosen tab (GTK's
    /// notebook keys). Only `tabBar` says what moved (`Result.moved`).
    /// The drag holds the tab by its index: keep the tabs as they are
    /// while it is on (`Frame.dragged`).
    reorder: bool = false,
    /// Which tabs hold unsaved changes, by index (shorter than the tabs:
    /// the rest don't): a dot where the close button goes, the close
    /// button again while the tab is hovered (VS Code, Zed); described
    /// "Modified".
    modified: []const bool = &.{},
    /// Each tab's icon, by index (shorter than the tabs, or null: none),
    /// drawn before its label at 16 px (an editor's file icons), tinted
    /// with the label's color where the icon says `currentColor`.
    /// Presentational: the tab is read by its label.
    icons: []const ?Icon = &.{},
    /// Tabs that don't close, by index (shorter than the tabs: the rest
    /// do), in a closable strip: no close button, and neither a middle
    /// click nor Ctrl+W closes them.
    fixed: []const bool = &.{},
    /// #795: what each tab's drag carries besides its strip and index, by
    /// index (shorter than the tabs: `no_tag` for the rest): a dock
    /// layout's panel, so another window's layout knows which it is.
    tags: []const u64 = &.{},
};

/// A tab moved: `from` its index now, `to` its index once moved (the
/// tabs between shift by one), as `list.zig`'s rows.
pub const Move = list.Move;

/// What happened to a tab strip this frame. Indexes are into this
/// frame's `labels`.
pub const Result = struct {
    /// Another tab was chosen (`selected` says which).
    changed: bool = false,
    /// Tabs asked closed: each once, in the order asked. The strip
    /// closes nothing itself: the app removes them (highest first, so
    /// the others keep their indexes) and picks the tab chosen next,
    /// `afterClose` for each. Valid for the frame.
    closed: []const usize = &.{},
    /// A tab moved (dragged, or the keys): the app moves its tab the
    /// same way. `selected` already follows it: the same tab stays
    /// chosen. A frame has moves or closes, not both: the first asked
    /// wins.
    // ponytail: the other kind's input in that frame is dropped, not
    // kept for the next; it takes a close and a move landing in one
    // frame. A queue of changes if that shows up.
    moved: ?Move = null,
    /// The strip's id: what its tabs' drags carry (`TabDrag.strip`).
    strip: Id = .none,
};

/// The tab chosen once tab `closed` of `count` is removed, `selected`
/// chosen before: the tab after it, sliding into its place, or the one
/// before when it was the last (AdwTabView's choice); a tab before the
/// chosen one closing shifts it down. Always within the tabs left (0
/// when none are).
pub fn afterClose(selected: usize, closed: usize, count: usize) usize {
    const left = count -| 1;
    const sel = if (closed < selected) selected - 1 else selected;
    return @min(sel, left -| 1);
}

/// A strip of tabs across `rect`, one per label, each as wide as its
/// label and the theme's large spacing either side. `selected` is the
/// chosen tab's index (pulled back inside the list); true when it
/// changed. `tabBar` for tabs that close and move.
pub fn tabs(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, labels: []const []const u8, selected: *usize, opts: Options) error{OutOfMemory}!bool {
    return (try tabBar(f, src, rect, labels, selected, opts)).changed;
}

fn iconOf(opts: Options, k: usize) ?Icon {
    return if (k < opts.icons.len) opts.icons[k] else null;
}

/// A tab's width in pixels in `f`'s theme (without `Options.style`):
/// its text's, with room for a close button or modified dot
/// (`button`) and an icon (`with_icon`).
pub fn tabWidth(f: *const Ui.Frame, text: []const u8, button: bool, with_icon: bool) f32 {
    const s = f.scale;
    const pad = f.theme.spacing.lg * s;
    const bgap = @round(pad / 2);
    const tw = if (f.faces.len > 0) measure.width(f.faces, text, f.theme.text_sizes.body * s) else 0;
    return @ceil(tw + 2 * pad + (if (button) @round(24 * s) + bgap else 0) + (if (with_icon) @round(16 * s) + bgap else 0));
}

/// Whether tab `k` has a close button and closes.
fn closes(opts: Options, k: usize) bool {
    return opts.closable and !(k < opts.fixed.len and opts.fixed[k]);
}

fn isModified(opts: Options, k: usize) bool {
    return k < opts.modified.len and opts.modified[k];
}

/// The drag kind of a strip's tabs: only strips take it, each its own
/// (and a dock layout, #231: a tab dropped into another stack).
pub const tab_kind = "zui/tab";

/// What a tab drag carries: which strip (`Result.strip`), which tab,
/// and its `Options.tags` entry (`no_tag` without one).
pub const TabDrag = extern struct { strip: u64, tab: u64, tag: u64 = no_tag };

/// A tab drag's tag when the strip gave none.
pub const no_tag = std.math.maxInt(u64);

/// The tab a drag payload carries, if it is a strip's tab.
pub fn tabDragOf(p: @import("../core/drag.zig").Payload) ?TabDrag {
    if (!std.mem.eql(u8, p.kind, tab_kind) or p.data.len != @sizeOf(TabDrag)) return null;
    return std.mem.bytesToValue(TabDrag, p.data);
}

const State = struct {
    /// How far the strip is scrolled (pixels): where it glides to.
    offset: f32 = 0,
    /// The tab chosen last frame: a new choice is scrolled into view.
    seen: ?usize = null,
    /// The tab a press went down on: the one a drag holds.
    held: ?usize = null,
    /// Where the chosen tab was last frame, unscrolled: tabs widened or
    /// narrowed before it (a modified mark) bring it into view again.
    seen_at: [2]f32 = .{ 0, 0 },
};

/// `tabs`, saying what was closed and moved too (`Options.closable`,
/// `reorder`). Tabs wider than the strip scroll, as libadwaita's
/// AdwTabBar does: the wheel (up and down too) moves them, the chosen
/// tab is scrolled into view, gliding there (`common.glide`), and its
/// underline goes along. `selected` changes only once the whole frame
/// is built: out of memory leaves it as it was.
pub fn tabBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, labels: []const []const u8, selected: *usize, opts: Options) error{OutOfMemory}!Result {
    const n = labels.len;
    const id = f.id(src, opts.key);
    const sty = try common.beginStyled(f, id, rect, opts.style, .{}, .{ .text = &.{ .text, .text_muted }, .mark = .accent }); // the chosen tab and the rest; its underline
    defer sty.end();
    const st = f.state(State, id) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // the strip's own id
    };
    const held_before = st.held;
    errdefer st.held = held_before;
    const old = @min(selected.*, n -| 1);
    var sel = old;
    const c = f.theme.colors;
    const s = f.scale;
    const pad = f.theme.spacing.lg * s;
    const bsize = @round(24 * s); // a close button's side: WCAG 2.5.8's least target
    const bgap = @round(pad / 2); // and the room after it
    const icon_size = @round(16 * s); // a tab's icon

    // Where each tab starts in the unscrolled strip; xs[n] is its width.
    const xs = try f.arena.alloc(f32, n + 1);
    xs[0] = 0;
    for (labels, 0..) |text, k| xs[k + 1] = xs[k] + tabWidth(f, text, closes(opts, k) or isModified(opts, k), iconOf(opts, k) != null);
    const closed = try f.arena.alloc(usize, f.events.len);
    var n_closed: usize = 0;
    try f.pushId(id);
    defer f.popId();

    // The strip takes the keys and the wheel; tabs and close buttons,
    // clicks (where they were last frame).
    const i = try f.interact(id, rect, .{ .focus = true, .scroll = true });
    var clicked_tab: ?usize = null;
    var clicked_close: ?usize = null;
    for (0..n) |k| {
        const ti = f.interaction(tabId(f, k));
        if (ti.clicked) clicked_tab = k;
        if (closes(opts, k) and f.interaction(closeId(f, k)).clicked) clicked_close = k;
        if (opts.reorder and ti.pressed) st.held = k;
    }
    // Events in the order they came: a click counts at its release.
    const click_at = if (clicked_tab != null or clicked_close != null) releaseAt(f) else f.events.len;
    var kind: enum { none, close, move } = .none;
    var moved: ?Move = null;
    var wheel: f32 = 0;
    for (f.events, 0..) |e, ev| {
        if (ev == click_at) {
            if (clicked_tab) |k| sel = k;
            if (clicked_close) |k| if (kind != .move) {
                kind = .close;
                n_closed = addOnce(closed, n_closed, k);
            };
        }
        switch (e) {
            .pointer_button => if (opts.closable) for (0..n) |k| {
                if (!common.middlePressed(f, ev, tabId(f, k), .{}) and !common.middlePressed(f, ev, closeId(f, k), .{})) continue;
                if (kind == .move or !closes(opts, k)) break;
                kind = .close;
                n_closed = addOnce(closed, n_closed, k);
            },
            .scroll => |d| if (ev < f.targets.len and f.targets[ev] == id) {
                const step = @round(48 * s);
                wheel += if (d.steps_x != 0 or d.steps_y != 0) (d.steps_x + d.steps_y) * step else d.x + d.y;
            },
            .key => |k| if (n > 0 and k.pressed and common.sentTo(f, ev, id, i)) {
                const m = k.mods;
                if (m.alt or m.super) continue;
                if (m.ctrl and !m.shift and k.sym == .w and !k.repeat) {
                    if (!closes(opts, sel) or kind == .move) continue;
                    kind = .close;
                    n_closed = addOnce(closed, n_closed, sel);
                } else if (m.ctrl and m.shift and (k.sym == .page_up or k.sym == .page_down)) {
                    if (!opts.reorder or kind == .close) continue;
                    // Keys move the chosen tab; another tab moving in the
                    // same frame isn't one move.
                    if (moved) |mv| if (mv.to != sel) continue;
                    const to = if (k.sym == .page_down) @min(sel + 1, n - 1) else sel -| 1;
                    if (to == sel) continue;
                    kind = .move;
                    const from = if (moved) |mv| mv.from else sel; // not in the result location: it reads `moved`
                    moved = .{ .from = from, .to = to };
                    sel = to;
                } else if (!m.ctrl and !m.shift) {
                    sel = switch (k.sym) {
                        .right => (sel + 1) % n,
                        .left => (sel + n - 1) % n,
                        .home => 0,
                        .end => n - 1,
                        else => continue,
                    };
                }
            },
            else => {},
        }
    }
    if (moved) |mv| if (mv.from == mv.to) {
        moved = null;
    };

    // A tab dragged over the strip: the gap it would land in.
    var gap: ?usize = null;
    if (opts.reorder and n > 0) {
        if (st.held) |h| if (h < n) {
            const mine: TabDrag = .{ .strip = @backingInt(id), .tab = h, .tag = if (h < opts.tags.len) opts.tags[h] else no_tag };
            _ = try f.dragSource(id, f.interaction(tabId(f, h)), .{ .kind = tab_kind, .data = std.mem.asBytes(&mine) });
            if (f.dragged() == null and !f.interaction(tabId(f, h)).active) st.held = null;
        };
        // Another strip's tabs aren't taken: not even shown as taken.
        const ours = if (f.dragged()) |p| p.data.len == @sizeOf(TabDrag) and std.mem.eql(u8, p.kind, tab_kind) and std.mem.bytesToValue(TabDrag, p.data).strip == @backingInt(id) else false;
        if (ours) if (f.dropTarget(rect, &.{tab_kind})) |d| {
            const r = std.mem.bytesToValue(TabDrag, d.payload.data);
            // In the strip's own coordinates: where it shows, scrolled.
            const cx = d.at.x - rect.x + st.offset;
            var g: usize = 0;
            while (g < n and (xs[g] + xs[g + 1]) / 2 < cx) g += 1;
            gap = g;
            if (d.dropped) {
                gap = null;
                st.held = null;
                if (r.tab < n and kind == .none) {
                    const from: usize = @intCast(r.tab);
                    const to = if (g > from) g - 1 else g;
                    if (to != from) {
                        kind = .move;
                        moved = .{ .from = from, .to = to };
                        sel = movedIndex(sel, moved.?);
                    }
                }
            }
        };
    }
    const changed = n > 0 and sel != (if (moved) |mv| movedIndex(old, mv) else old);

    // Scrolled by the wheel, then to show a new choice or a moved tab.
    const max_off = @max(0, xs[n] - rect.w);
    var target = std.math.clamp(st.offset + wheel, 0, max_off);
    const moved_place = n > 0 and wheel == 0 and (st.seen_at[0] != xs[sel] or st.seen_at[1] != xs[sel + 1]);
    if (n > 0 and (st.seen != sel or moved != null or moved_place)) {
        if (xs[sel] < target) target = xs[sel];
        if (xs[sel + 1] > target + rect.w) target = @min(xs[sel], xs[sel + 1] - rect.w);
    }
    target = std.math.clamp(target, 0, max_off);
    const off = try common.glide(f, Id.of(id, @src(), 0), target);

    try f.beginNode(.{ .id = id, .role = .tab_list, .label = opts.label, .bounds = rect });
    const rects = try f.arena.alloc(Rect, n);
    for (rects, 0..) |*r, k| r.* = .{ .x = rect.x + xs[k] - off, .y = rect.y, .w = xs[k + 1] - xs[k], .h = rect.h };
    try f.draw(.{ .push_clip = rect });
    for (labels, rects, 0..) |text, r, k| {
        const chosen = k == sel;
        const tid = tabId(f, k);
        // Only what shows takes the pointer.
        const vis = clipX(r, rect);
        const ti = if (vis.w > 0) try f.interact(tid, vis, .{ .click = true }) else f.interaction(tid);
        const cr: Rect = .{ .x = r.x + r.w - bgap - bsize, .y = @round(r.y + (r.h - bsize) / 2), .w = bsize, .h = bsize };
        const cid = closeId(f, k);
        const cvis = clipX(cr, rect);
        const can_close = closes(opts, k);
        const ci = if (!can_close) Interaction{} else if (cvis.w > 0) try f.interact(cid, cvis, .{ .click = true }) else f.interaction(cid);
        const mod = isModified(opts, k);
        try f.beginNode(.{ .id = tid, .role = .tab, .label = text, .bounds = r, .selected = chosen, .controls = if (chosen) opts.panel else .none });
        if (mod) f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = "Modified";
        if (can_close) try f.describe(.{ .id = cid, .role = .button, .label = try std.fmt.allocPrint(f.arena, "Close {s}", .{text}), .bounds = cr });
        f.endNode();
        const hovered = ti.hovered or ci.hovered;
        const fill = hovered and !chosen;
        // Its style in its state (#953): the chosen tab is checked, the
        // keyboard's focused.
        const part = try common.beginPart(f, tid, r, opts.style, .{ .hover = hovered, .pressed = ti.active and ti.hovered, .checked = chosen, .focused = chosen and i.focused and f.focusVisible() });
        defer part.end();
        const pc = f.theme.colors;
        try common.paintBox(f, r, .{}, part.look.unless(fill), if (fill) pc.control else null);
        var text_r: Rect = .{ .x = r.x, .y = r.y, .w = if (can_close or mod) r.w - bsize - bgap else r.w, .h = r.h };
        if (iconOf(opts, k)) |ic| {
            try icon.icon(f, .{ .x = r.x + pad, .y = @round(r.y + (r.h - icon_size) / 2), .w = icon_size, .h = icon_size }, ic, .{ .color = if (chosen) pc.text else pc.text_muted });
            text_r.x += icon_size + bgap;
            text_r.w -= icon_size + bgap;
        }
        try label.draw(f, text_r, text, .{ .@"align" = .center, .color = if (chosen) pc.text else pc.text_muted });
        // Hovered, or the chosen tab with the keyboard: its close button,
        // when it has one.
        if (mod and !(can_close and (hovered or (chosen and i.focused)))) {
            // The dot in the close button's place, in the label's color.
            const d = @round(8 * s);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = @round(cr.x + (cr.w - d) / 2), .y = @round(cr.y + (cr.h - d) / 2), .w = d, .h = d }, .color = if (chosen) pc.text else pc.text_muted, .radius = .all(d / 2) } });
        } else if (can_close and (chosen or hovered)) {
            if (ci.hovered or ci.active) try f.draw(.{ .rect = .{ .bounds = cr, .color = pc.control_hover, .radius = .all(f.theme.radii.sm * s) } });
            try icon.icon(f, cr, lucide.x, .{ .size = 16, .color = if (chosen) pc.text else pc.text_muted });
        }
        if (chosen) {
            // The underline slides from the tab chosen before: its place
            // in tabs glides (`common.glide`), so a strip that moves,
            // resizes or scrolls takes it along at once.
            const h = @max(2, @round(2 * s));
            const u = between(rects, try common.glide(f, .of(id, @src(), 0), @floatFromInt(k)));
            try f.draw(.{ .rect = .{ .bounds = .{ .x = u.x, .y = r.y + r.h - h, .w = u.w, .h = h }, .color = pc.accent } });
            if (i.focused) {
                const in = @round(3 * s);
                try common.focusOutline(f, .{ .x = r.x + in, .y = r.y + in, .w = @max(0, r.w - 2 * in), .h = @max(0, r.h - 2 * in) }, f.theme.radii.sm * s, part.look.outline);
            }
        }
    }
    if (gap) |g| {
        const w = @max(2, @round(2 * s));
        try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x + xs[g] - off - w / 2, .y = rect.y, .w = w, .h = rect.h }, .color = c.accent } });
    }
    try f.draw(.pop_clip);
    f.endNode();
    // The whole frame built: the choice and the scroll take.
    st.offset = target;
    st.seen = sel;
    if (n > 0) st.seen_at = .{ xs[sel], xs[sel + 1] };
    selected.* = sel;
    return .{ .changed = changed, .closed = closed[0..n_closed], .moved = moved, .strip = id };
}

/// Where tab `k` is after move `m`, as an index.
fn movedIndex(k: usize, m: Move) usize {
    if (k == m.from) return m.to;
    if (m.from < k and k <= m.to) return k - 1;
    if (m.to <= k and k < m.from) return k + 1;
    return k;
}

/// `k` added to `out[0..len]` unless there; the new length.
fn addOnce(out: []usize, len: usize, k: usize) usize {
    if (std.mem.indexOfScalar(usize, out[0..len], k) != null or len >= out.len) return len;
    out[len] = k;
    return len + 1;
}

/// The id of tab `k`, in the strip's scope.
fn tabId(f: *Ui.Frame, k: usize) Id {
    return f.id(@src(), k);
}

/// The id of tab `k`'s close button, in the strip's scope.
fn closeId(f: *Ui.Frame, k: usize) Id {
    return f.id(@src(), k);
}

/// The index of the frame's first left release (where a click ends).
fn releaseAt(f: *const Ui.Frame) usize {
    for (f.events, 0..) |e, k| if (e == .pointer_button and !e.pointer_button.pressed and e.pointer_button.button == .left) return k;
    return f.events.len;
}

/// `r` cut to `clip`'s left and right.
fn clipX(r: Rect, clip: Rect) Rect {
    const x0 = @max(r.x, clip.x);
    const x1 = @min(r.x + r.w, clip.x + clip.w);
    return .{ .x = x0, .y = r.y, .w = @max(0, x1 - x0), .h = r.h };
}

/// The rect at place `p` among `rects` (`rects[1]` at 1, half way from
/// it to `rects[2]` at 1.5), clamped to the ends.
fn between(rects: []const Rect, p: f32) Rect {
    const last: f32 = @floatFromInt(rects.len - 1);
    const at = if (p > 0) @min(p, last) else 0; // NaN is 0
    const k0: usize = @intFromFloat(@floor(at));
    const k1 = @min(k0 + 1, rects.len - 1);
    const t = at - @floor(at);
    const a = rects[k0];
    const b = rects[k1];
    return .{ .x = a.x + (b.x - a.x) * t, .y = a.y, .w = a.w + (b.w - a.w) * t, .h = a.h };
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const strip: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 32 };
const names = [_][]const u8{ "main.zig", "Ui.zig", "README" };

fn files(f: *Ui.Frame, sel: *usize) !bool {
    return tabs(f, @src(), strip, &names, sel, .{ .label = "Open files" });
}

/// Where tab `k` starts: each is its text and the large spacing either side.
fn tabX(t: *t_ui.TestUi, k: usize) f32 {
    var x: f32 = 0;
    for (names[0..k]) |n| x += @ceil(measure.width(&t.faces, n, 14) + 24);
    return x;
}

test "a click on a tab selects it and says it changed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    try testing.expect(!try files(&f, &sel));
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(try files(&f, &sel));
    try testing.expectEqual(2, sel);
    // The chosen one again: nothing changes.
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(!try files(&f, &sel));
}

test "focused, the arrows choose the next and previous tab, wrapping; Home and End the ends" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    for ([_]struct { Key, usize }{ .{ .right, 1 }, .{ .right, 2 }, .{ .right, 0 }, .{ .left, 2 }, .{ .home, 0 }, .{ .end, 2 } }) |c| {
        t_ui.key(&t.ui, c[0]);
        f = try t.frame(300, 100, 1);
        try testing.expect(try files(&f, &sel));
        try testing.expectEqual(c[1], sel);
    }
}

test "the chosen tab is underlined in the accent, in the text color; the others muted" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 1;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    var underline: ?Rect = null;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) {
        underline = c.rect.bounds;
    };
    try testing.expectEqual(tabX(&t, 1), underline.?.x);
    try testing.expectEqual(tabX(&t, 2) - tabX(&t, 1), underline.?.w);
    try testing.expectEqual(strip.y + strip.h, underline.?.y + underline.?.h);
    var muted: usize = 0;
    var bright: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        if (std.meta.eql(c.glyph.color, f.theme.colors.text)) bright += 1;
        if (std.meta.eql(c.glyph.color, f.theme.colors.text_muted)) muted += 1;
    };
    try testing.expectEqual(6, bright); // "Ui.zig"
    try testing.expectEqual(8 + 6, muted);
}

fn underlineOf(f: *const Ui.Frame) ?Rect {
    var u: ?Rect = null;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) {
        u = c.rect.bounds;
    };
    return u;
}

test "#413: the underline slides to the new tab over GNOME's 200 ms, then the strip idles" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    t_ui.click(&t.ui, tabX(&t, 2) + 5, 10);
    f = try t.frame(300, 100, 1);
    try testing.expect(try files(&f, &sel));
    try testing.expectEqual(tabX(&t, 0), underlineOf(&f).?.x); // still where it was
    try testing.expect(f.redraw);
    t.ui.clock_ms = 100;
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    const half = @import("../core/animate.zig").transition.tween.ease.at(0.5);
    // Two tabs on, half way along in time: past the middle tab.
    const mid = underlineOf(&f).?;
    const p = 2 * half - 1;
    try testing.expectApproxEqAbs(tabX(&t, 1) + (tabX(&t, 2) - tabX(&t, 1)) * p, mid.x, 0.01);
    try testing.expect(f.redraw);
    t.ui.clock_ms = 200;
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    try testing.expectEqual(tabX(&t, 2), underlineOf(&f).?.x);
    try testing.expectEqual(tabX(&t, 3) - tabX(&t, 2), underlineOf(&f).?.w);
    try testing.expect(!f.redraw);
    // Reduced motion: it jumps.
    t.ui.reduced_motion = true;
    t_ui.click(&t.ui, tabX(&t, 0) + 5, 10);
    f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    try testing.expectEqual(tabX(&t, 0), underlineOf(&f).?.x);
    try testing.expect(!f.redraw);
}

test "tabs say what they are: a tab list of tabs, the chosen one selected" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 2;
    var f = try t.frame(300, 100, 1);
    _ = try files(&f, &sel);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(4, n.len);
    try testing.expectEqual(.tab_list, n[0].role);
    try testing.expectEqualStrings("Open files", n[0].label);
    for (n[1..], 0..) |tab, k| {
        try testing.expectEqual(.tab, tab.role);
        try testing.expectEqual(1, tab.depth);
        try testing.expectEqualStrings(names[k], tab.label);
        try testing.expectEqual(k == 2, tab.state.selected);
        try testing.expect(!tab.state.checked);
    }
}

test "#465: the chosen tab controls the panel it shows" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 1;
    var f = try t.frame(300, 100, 1);
    const shows = f.id(@src(), 0);
    _ = try tabs(&f, @src(), strip, &names, &sel, .{ .panel = shows });
    for (f.semantics.nodes.items[1..], 0..) |tab, k| try testing.expectEqual(if (k == 1) shows else Id.none, tab.controls);
}

test "tabs wider than their strip are clipped to it; a choice past the end is pulled back; none is fine" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 7;
    var f = try t.frame(300, 100, 1);
    _ = try tabs(&f, @src(), .{ .x = 0, .y = 0, .w = 60, .h = 30 }, &names, &sel, .{});
    try testing.expectEqual(2, sel);
    try testing.expect(t_ui.first(&f, .push_clip) != null);
    f = try t.frame(300, 100, 1);
    _ = try tabs(&f, @src(), strip, &.{}, &sel, .{});
    try testing.expectEqual(0, sel);
}

test "tabs cut off by a narrow strip take no clicks past its end; those out of view are clipped nodes" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var sel: usize = 0;
    const narrow: Rect = .{ .x = 0, .y = 0, .w = 90, .h = 30 };
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 150, 10); // where tab 2 would be
        var f = try t.frame(300, 100, 1);
        _ = try tabs(&f, @src(), narrow, &names, &sel, .{});
        // Tabs wholly past the end are clipped nodes (#432: they scroll
        // into view, so they are in the tree).
        for (f.semantics.nodes.items[1..]) |n| try testing.expectEqual(n.bounds.x >= narrow.w, n.state.clipped);
    }
    try testing.expectEqual(0, sel);
}

// #432: tabs that overflow scroll, close and move.

const docs = [_][]const u8{ "Getting started", "Installation", "Configuration", "Keyboard shortcuts", "Troubleshooting", "Release notes" };
const Key = @import("../platform/key.zig").Key;
const semantics = @import("../core/semantics.zig");

/// A strip of `docs` (or `names`) in a window, its result and nodes kept
/// past the frame.
const Strip = struct {
    t: t_ui.TestUi = undefined,
    labels: []const []const u8 = &docs,
    rect: Rect = strip,
    sel: usize = 0,
    opts: Options = .{ .label = "Documents", .closable = true, .reorder = true },
    r: Result = .{},
    closed: [16]usize = undefined,
    nodes: std.ArrayList(semantics.Node) = .empty,
    /// Accent rects drawn: the underline, a drop marker.
    accents: std.ArrayList(Rect) = .empty,
    /// Vector paths drawn (close buttons' x).
    paths: usize = 0,
    /// Round dots drawn (modified tabs).
    dots: usize = 0,
    /// Where the leftmost path is placed (an icon's grid origin).
    icon_x: ?f32 = null,
    /// Where the leftmost glyph is drawn.
    glyph_x: ?f32 = null,

    /// The strip built moved this far right (a transform).
    moved_by: ?f32 = null,
    /// A drop target of the app's own, outside the strip (#1071), and the
    /// tab it was given, read through `zui.widgets`' exports.
    drop: ?Rect = null,
    dropped: ?@import("widgets.zig").TabDrag = null,

    fn init(x: *Strip) !void {
        x.* = .{};
        try x.t.init();
        x.t.ui.reduced_motion = true; // scrolls land at once
    }

    fn deinit(x: *Strip) void {
        x.nodes.deinit(testing.allocator);
        x.accents.deinit(testing.allocator);
        x.t.deinit();
    }

    fn frame(x: *Strip) !void {
        var f = try x.t.frame(400, 100, 1);
        if (x.moved_by) |d| try f.pushTransform(.translation(d, 0));
        x.r = try tabBar(&f, @src(), x.rect, x.labels, &x.sel, x.opts);
        if (x.moved_by != null) try f.popTransform();
        if (x.drop) |r| if (f.dropTarget(r, &.{@import("widgets.zig").tab_drag_kind})) |d| {
            if (d.dropped) x.dropped = @import("widgets.zig").tabDragOf(d.payload);
        };
        @memcpy(x.closed[0..x.r.closed.len], x.r.closed);
        x.r.closed = x.closed[0..x.r.closed.len];
        try f.end();
        x.nodes.clearRetainingCapacity();
        try x.nodes.appendSlice(testing.allocator, f.semantics.nodes.items);
        x.accents.clearRetainingCapacity();
        x.paths = 0;
        x.dots = 0;
        x.icon_x = null;
        x.glyph_x = null;
        for (f.list.commands.items) |c| switch (c) {
            .rect => |r| {
                if (std.meta.eql(r.color, f.theme.colors.accent)) try x.accents.append(testing.allocator, r.bounds);
                if (r.bounds.w == r.bounds.h and r.bounds.w < 12 and r.radius.top_left == r.bounds.w / 2) x.dots += 1;
            },
            .glyph => |g| x.glyph_x = @min(x.glyph_x orelse g.x, g.x),
            .path => |p| {
                x.paths += 1;
                x.icon_x = @min(x.icon_x orelse p.transform.e, p.transform.e);
            },
            else => {},
        };
    }

    fn tab(x: *const Strip, k: usize) semantics.Node {
        var n: usize = 0;
        for (x.nodes.items) |node| if (node.role == .tab) {
            if (n == k) return node;
            n += 1;
        };
        unreachable;
    }

    fn closeOf(x: *const Strip, k: usize) ?semantics.Node {
        var buf: [64]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "Close {s}", .{x.labels[k]}) catch unreachable;
        for (x.nodes.items) |node| if (node.role == .button and std.mem.eql(u8, node.label, want)) return node;
        return null;
    }

    fn shows(x: *const Strip, k: usize) bool {
        const b = x.tab(k).bounds;
        return b.x >= x.rect.x and b.x + b.w <= x.rect.x + x.rect.w;
    }

    fn at(x: *Strip, k: usize) struct { f32, f32 } {
        const b = x.tab(k).bounds;
        return .{ b.x + b.w / 2, b.y + b.h / 2 };
    }

    fn hover(x: *Strip, px: f32, py: f32) !void {
        x.t.ui.addEvent(.{ .pointer_motion = .{ .x = px, .y = py } });
        try x.frame();
    }

    fn button(x: *Strip, b: @import("../platform/event.zig").Event.MouseButton, px: f32, py: f32, pressed: bool) void {
        x.t.ui.addEvent(.{ .pointer_button = .{ .button = b, .pressed = pressed, .x = px, .y = py } });
    }
};

test "#432: tabs wider than the strip scroll: the chosen one is kept in view, the underline under it" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    try testing.expect(x.shows(0));
    try testing.expect(!x.shows(5));
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try testing.expectEqual(5, x.sel);
    try testing.expect(x.shows(5));
    try testing.expect(!x.shows(0));
    try testing.expect(x.tab(0).state.clipped);
    // The underline follows the scrolled tab.
    const u = x.accents.items[0];
    try testing.expectEqual(x.tab(5).bounds.x, u.x);
    try testing.expectEqual(x.tab(5).bounds.w, u.w);
    t_ui.key(&x.t.ui, .home);
    try x.frame();
    try testing.expect(x.shows(0));
}

test "#432: the wheel scrolls the strip, up and down as well as sideways, and stops at its ends" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    const x0 = x.tab(0).bounds.x;
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 10 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = 1 } });
    try x.frame();
    try testing.expect(x.tab(0).bounds.x < x0);
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_x = 100 } });
    try x.frame();
    const last = x.tab(5).bounds;
    try testing.expectEqual(strip.x + strip.w, last.x + last.w);
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = -100 } });
    try x.frame();
    try testing.expectEqual(x0, x.tab(0).bounds.x);
    try testing.expectEqual(0, x.sel); // scrolling chooses nothing
}

test "#432: a click on a tab half in view chooses it and scrolls it in; the scroll glides, the underline with it" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.t.ui.reduced_motion = false;
    try x.frame();
    var k: usize = 0;
    while (x.shows(k + 1)) k += 1;
    const cut = k + 1; // the first tab cut off
    try testing.expect(x.tab(cut).bounds.x < strip.x + strip.w);
    t_ui.click(&x.t.ui, x.tab(cut).bounds.x + 3, 10);
    try x.frame();
    try testing.expectEqual(cut, x.sel);
    x.t.ui.clock_ms = 1000;
    try x.frame();
    try testing.expect(x.shows(cut));
    try testing.expectEqual(x.tab(cut).bounds.x, x.accents.items[0].x);
}

test "#735: a tab with an icon draws it before its label and is that much wider; one without none; the tab read by its label" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    const plain = [_]f32{ x.tab(0).bounds.w, x.tab(1).bounds.w, x.tab(2).bounds.w };
    const close_paths = x.paths; // the chosen tab's x
    x.opts.icons = &.{ lucide.file_code, null }; // README: none (the list is short)
    try x.frame();
    try testing.expect(x.paths > close_paths); // tab 0's icon
    try testing.expectEqual(plain[0] + 16 + 6, x.tab(0).bounds.w); // the icon and half the spacing after it
    try testing.expectEqual(plain[1], x.tab(1).bounds.w);
    try testing.expectEqual(plain[2], x.tab(2).bounds.w);
    try testing.expectEqualStrings("main.zig", x.tab(0).label);
    // The icon left, the label right of it.
    try testing.expect(x.icon_x.? >= x.tab(0).bounds.x + 12 - 0.5 and x.icon_x.? < x.tab(0).bounds.x + 13);
    try testing.expect(x.glyph_x.? >= x.icon_x.? + 16 + 6 - 0.5); // the label after it
    for (x.nodes.items) |n| try testing.expect(n.role != .image);
}

test "#668: a modified tab shows a dot in its close button's place, the close button when hovered" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.opts.modified = &.{ false, true };
    try x.frame();
    try testing.expectEqual(1, x.dots); // tab 1's
    try testing.expectEqual(1, x.paths); // the chosen tab's close only
    try testing.expectEqualStrings("Modified", x.tab(1).description);
    try testing.expectEqualStrings("", x.tab(0).description);
    const p = x.at(1);
    try x.hover(p[0], p[1]);
    try testing.expectEqual(0, x.dots);
    try testing.expectEqual(2, x.paths);
    // Still closes.
    const b = x.closeOf(1).?.bounds;
    t_ui.click(&x.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    try x.frame();
    try testing.expectEqualSlices(usize, &.{1}, x.r.closed);
}

test "#668: the chosen tab, modified, shows its dot until hovered; a strip that doesn't close shows dots too" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.opts.modified = &.{true};
    try x.frame();
    try testing.expectEqual(1, x.dots);
    try testing.expectEqual(0, x.paths);
    x.opts.closable = false;
    try x.frame();
    try testing.expectEqual(1, x.dots);
    try testing.expectEqualStrings("Modified", x.tab(0).description);
    // Hovered, with no close button to show, the dot stays (#673).
    const p = x.at(0);
    try x.hover(p[0], p[1]);
    try testing.expectEqual(1, x.dots);
}

test "#673: the chosen tab, modified, shows its close button while the strip has the keyboard focus" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.opts.modified = &.{ true, true };
    try x.frame();
    try testing.expectEqual(2, x.dots);
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try testing.expectEqual(1, x.dots); // tab 1's, not chosen
    try testing.expectEqual(1, x.paths); // the chosen tab's close
}

test "#673: the chosen tab is kept in view when a modified mark widens the tabs before it" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.opts.closable = false;
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try testing.expect(x.shows(5));
    var mod: [6]bool = .{ true, true, true, true, true, false };
    x.opts.modified = &mod;
    try x.frame();
    try testing.expect(x.shows(5));
    // The wheel still moves it away.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 10 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 0, .steps_y = -100 } });
    try x.frame();
    try testing.expect(!x.shows(5));
}

test "#432: closable: each tab has a close button node in it; drawn on the chosen tab and the one hovered" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    for (0..names.len) |k| {
        const b = x.closeOf(k).?;
        try testing.expectEqual(2, b.depth); // the tab's child
        const t = x.tab(k).bounds;
        try testing.expect(b.bounds.x >= t.x and b.bounds.x + b.bounds.w <= t.x + t.w);
    }
    try testing.expectEqual(1, x.paths); // the chosen tab's
    const p = x.at(2);
    try x.hover(p[0], p[1]);
    try testing.expectEqual(2, x.paths);
    // Off: none.
    x.opts.closable = false;
    try x.frame();
    try testing.expectEqual(null, x.closeOf(0));
    try testing.expectEqual(0, x.paths);
}

test "#432: a click on a close button closes that tab, choosing nothing" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    try x.hover(x.at(2)[0], x.at(2)[1]);
    const b = x.closeOf(2).?.bounds;
    t_ui.click(&x.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    try x.frame();
    try testing.expectEqualSlices(usize, &.{2}, x.r.closed);
    try testing.expectEqual(0, x.sel);
    try testing.expect(!x.r.changed);
    try x.frame();
    try testing.expectEqual(0, x.r.closed.len);
}

test "#432: a middle click on a tab closes it; Ctrl+W closes the chosen one while the strip has the keys" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.sel = 1;
    try x.frame();
    const p = x.at(2);
    x.button(.middle, p[0], p[1], true);
    x.button(.middle, p[0], p[1], false);
    try x.frame();
    try testing.expectEqualSlices(usize, &.{2}, x.r.closed);
    try testing.expectEqual(1, x.sel);
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true }); // not focused: not ours
    try x.frame();
    try testing.expectEqual(0, x.r.closed.len);
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualSlices(usize, &.{1}, x.r.closed);
    // Not closable: neither closes.
    x.opts.closable = false;
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    x.button(.middle, p[0], p[1], true);
    try x.frame();
    try testing.expectEqual(0, x.r.closed.len);
}

test "#947: a fixed tab has no close button, and neither a middle click nor Ctrl+W closes it" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.opts.fixed = &.{ false, true };
    x.sel = 1;
    try x.frame();
    try testing.expect(x.closeOf(0) != null);
    try testing.expectEqual(null, x.closeOf(1));
    try testing.expect(x.closeOf(2) != null);
    try testing.expectEqual(0, x.paths); // the chosen tab's close button isn't drawn
    const one = x.at(1);
    x.button(.middle, one[0], one[1], true);
    x.button(.middle, one[0], one[1], false);
    try x.frame();
    try testing.expectEqual(0, x.r.closed.len);
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(0, x.r.closed.len);
    // A middle click on a tab that closes, and Ctrl+W on the fixed one
    // chosen, in one frame: only the first closes.
    const two = x.at(2);
    x.button(.middle, two[0], two[1], true);
    x.button(.middle, two[0], two[1], false);
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualSlices(usize, &.{2}, x.r.closed);
}

test "#432: a close and a choice in one frame both come back, in the order they came" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    // A middle click on 1, then a click on 2, then Ctrl+W: 2 is chosen
    // by then.
    const one = x.at(1);
    const two = x.at(2);
    x.button(.middle, one[0], one[1], true);
    t_ui.click(&x.t.ui, two[0], two[1]);
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, x.r.closed);
    try testing.expectEqual(2, x.sel);
    try testing.expect(x.r.changed);
    // Ctrl+W before the click closes the tab chosen then.
    x.sel = 0;
    try x.frame();
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    t_ui.click(&x.t.ui, two[0], two[1]);
    try x.frame();
    try testing.expectEqualSlices(usize, &.{0}, x.r.closed);
    try testing.expectEqual(2, x.sel);
}

test "#432: several closes in a frame come back in order, each tab once" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.sel = 1;
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    const two = x.at(2);
    const zero = x.at(0);
    x.button(.middle, two[0], two[1], true);
    x.button(.middle, two[0], two[1], false);
    x.button(.middle, zero[0], zero[1], true);
    x.button(.middle, zero[0], zero[1], false);
    x.button(.middle, two[0], two[1], true);
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualSlices(usize, &.{ 2, 0, 1 }, x.r.closed);
}

test "#432: afterClose: the chosen tab closed gives the one after it, or the one before at the end; others shift down" {
    try testing.expectEqual(1, afterClose(1, 1, 3)); // the next slides into its place
    try testing.expectEqual(1, afterClose(2, 2, 3)); // the last: the one before
    try testing.expectEqual(0, afterClose(0, 0, 1)); // none left
    try testing.expectEqual(1, afterClose(2, 0, 3)); // one before it closed
    try testing.expectEqual(0, afterClose(0, 2, 3)); // one after it
    try testing.expectEqual(1, afterClose(5, 9, 3)); // out of range: the last left
    // An app closing what a frame asked, highest first.
    var sel: usize = 2;
    var n: usize = 4;
    var closed = [_]usize{ 2, 0, 1 };
    std.mem.sort(usize, &closed, {}, std.sort.desc(usize));
    for (closed) |k| {
        sel = afterClose(sel, k, n);
        n -= 1;
    }
    try testing.expectEqual(0, sel); // tab 3, now the only one
}

test "#432: Ctrl+Shift+PageDown and PageUp move the chosen tab, the choice going with it; several in a frame are one move" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    const cs: @import("../platform/key.zig").Mods = .{ .ctrl = true, .shift = true };
    t_ui.keyWith(&x.t.ui, .page_down, cs);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 0, .to = 1 }), x.r.moved);
    try testing.expectEqual(1, x.sel);
    try testing.expect(!x.r.changed); // the same tab
    t_ui.keyWith(&x.t.ui, .page_down, cs);
    t_ui.keyWith(&x.t.ui, .page_down, cs);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 1, .to = 2 }), x.r.moved); // stops at the end
    t_ui.keyWith(&x.t.ui, .page_down, cs);
    try x.frame();
    try testing.expectEqual(null, x.r.moved);
    t_ui.keyWith(&x.t.ui, .page_up, cs);
    t_ui.keyWith(&x.t.ui, .page_up, cs);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 2, .to = 0 }), x.r.moved);
    try testing.expectEqual(0, x.sel);
    x.opts.reorder = false;
    t_ui.keyWith(&x.t.ui, .page_down, cs);
    try x.frame();
    try testing.expectEqual(null, x.r.moved);
}

test "review of #997: a strip moved by a transform puts a dragged tab in the gap drawn under the pointer" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.rect.w = 280;
    x.moved_by = 100;
    try x.frame();
    const t1 = x.tab(1).bounds; // as drawn
    try dragTab(&x, 0, t1.x + t1.w - 4); // past tab 1's middle
    x.button(.left, t1.x + t1.w - 4, 10, false);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 0, .to = 1 }), x.r.moved);
}

/// Drags tab `from` to `to_x` (pixels), a frame per step.
fn dragTab(x: *Strip, from: usize, to_x: f32) !void {
    const p = x.at(from);
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = p[0], .y = p[1] } });
    x.button(.left, p[0], p[1], true);
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = to_x, .y = p[1] } });
    try x.frame();
}

test "#1071: an app's own drop target takes a strip's tab and reads it through zui.widgets" {
    const widgets = @import("widgets.zig");
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.rect.w = 400;
    x.opts.tags = &.{ 10, 11 }; // the third tab has none
    x.drop = .{ .x = 0, .y = 60, .w = 400, .h = 40 };
    try x.frame();
    for ([_]usize{ 1, 2 }) |k| {
        x.dropped = null;
        const p = x.at(k);
        try dragTab(&x, k, p[0] + 20);
        x.t.ui.addEvent(.{ .pointer_motion = .{ .x = p[0], .y = 80 } });
        try x.frame();
        x.button(.left, p[0], 80, false);
        try x.frame();
        const d = x.dropped.?;
        try testing.expectEqual(@backingInt(x.r.strip), d.strip);
        try testing.expectEqual(@as(u64, k), d.tab);
        try testing.expectEqual(if (k == 1) @as(u64, 11) else widgets.no_tag, d.tag);
    }
    // Another kind's payload isn't a tab's.
    try testing.expectEqual(@as(?widgets.TabDrag, null), widgets.tabDragOf(.{ .kind = "text/plain", .data = "abc" }));
}

test "#432: a tab dragged past others moves there, a line marking where; the chosen tab stays chosen" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    x.rect.w = 400; // every tab in view
    x.sel = 1;
    try x.frame();
    const t2 = x.tab(2).bounds;
    try dragTab(&x, 0, t2.x + t2.w - 4); // past tab 2's middle
    // The marker: a thin accent line at the end of tab 2.
    var marker = false;
    for (x.accents.items) |r| if (r.w <= 2 and @abs(r.x - (t2.x + t2.w)) <= 2) {
        marker = true;
    };
    try testing.expect(marker);
    x.button(.left, t2.x + t2.w - 4, 10, false);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 0, .to = 2 }), x.r.moved);
    try testing.expectEqual(0, x.sel); // Ui.zig, now first
    try testing.expect(!x.r.changed);
    // Dropped where it was: nothing.
    try dragTab(&x, 1, x.at(1)[0] + 6);
    x.button(.left, x.at(1)[0] + 6, 10, false);
    try x.frame();
    try testing.expectEqual(null, x.r.moved);
}

test "#432: a tab dragged while the strip is scrolled lands where it shows" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.sel = 5;
    try x.frame();
    try x.frame(); // scrolled to the end
    try testing.expect(!x.shows(0));
    const t4 = x.tab(4).bounds;
    try testing.expect(t4.x + t4.w / 2 > strip.x + 4); // its middle in view, the strip scrolled
    try dragTab(&x, 5, strip.x + 4); // before tab 4's middle
    x.button(.left, strip.x + 4, 10, false);
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 5, .to = 4 }), x.r.moved);
    try testing.expectEqual(4, x.sel);
}

test "#432: a move and a close in one frame: the first kind wins, the other waits for its own frame" {
    var x: Strip = undefined;
    try x.init();
    defer x.deinit();
    x.labels = &names;
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    t_ui.keyWith(&x.t.ui, .page_down, .{ .ctrl = true, .shift = true });
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(@as(?Move, .{ .from = 0, .to = 1 }), x.r.moved);
    try testing.expectEqual(0, x.r.closed.len);
    t_ui.keyWith(&x.t.ui, .w, .{ .ctrl = true });
    t_ui.keyWith(&x.t.ui, .page_down, .{ .ctrl = true, .shift = true });
    try x.frame();
    try testing.expectEqualSlices(usize, &.{1}, x.r.closed);
    try testing.expectEqual(null, x.r.moved);
}

test "#432: out of memory in any frame of closes and moves comes back as an error, the choice as it was" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            ui.reduced_motion = true;
            var sel: usize = 1;
            const steps = [_]@import("../platform/event.zig").Event{
                .{ .key = .{ .sym = .tab, .code = 0, .pressed = true } },
                .{ .key = .{ .sym = .page_down, .code = 0, .mods = .{ .ctrl = true, .shift = true }, .pressed = true } },
                .{ .key = .{ .sym = .w, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } },
                .{ .key = .{ .sym = .right, .code = 0, .pressed = true } },
            };
            for (steps) |e| {
                ui.addEvent(e);
                var f = try ui.begin(400, 100, 1);
                const before = sel;
                _ = tabBar(&f, @src(), strip, &docs, &sel, .{ .closable = true, .reorder = true }) catch |err| {
                    try testing.expectEqual(before, sel);
                    return err;
                };
                try f.end();
            }
        }
    }.run, .{});
}
