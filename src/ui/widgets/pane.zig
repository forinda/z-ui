// SPDX-License-Identifier: MIT

//! The workbench's frame: split panes with a draggable divider, panels
//! and a status bar.
//!
//!     const sides = try zui.widgets.split(f, @src(), rect, .row, &app.sidebar, .{ .min_a = 120 });
//!     const files = try zui.widgets.beginPanel(f, sides[0], .{ .title = "Files" });
//!     // ... the widgets in `files.rect`: its children in the semantic tree
//!     files.end();
//!     try zui.widgets.statusBar(f, bar, &.{ "main", "UTF-8" }, &.{"Ln 12, Col 4"});
//!
//! A split's divider is a focusable window splitter (WAI-ARIA): dragged
//! with the pointer, moved with the arrows, to the panes' minimums with
//! Home and End. The fraction is the caller's, written only when the
//! divider moves, so a window too small for the minimums doesn't lose it.
//! `splitN` holds any number of panes, each with a size the app keeps
//! (and saves), a minimum, and a way to fold away (Enter or a double
//! click on a divider beside it).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/windowsplitter/
// ponytail: a panel's title has no buttons (collapse, close) yet.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Dir = @import("../core/layout.zig").Dir;
const Interaction = @import("../core/input.zig").Interaction;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const common = @import("common.zig");
const Id = @import("../core/id.zig").Id;
const semantics = @import("../core/semantics.zig");

/// How a split is built.
pub const SplitOptions = struct {
    /// Tells apart splits built by the same call (in a loop).
    key: u64 = 0,
    /// The smallest each pane gets while there is room, logical pixels:
    /// `a` is the first (left or top), `b` the second.
    min_a: f32 = 0,
    min_b: f32 = 0,
    /// What the divider separates, for the semantic tree.
    label: []const u8 = "",
};

/// Splits `rect` into two panes, side by side (`.row`) or stacked
/// (`.column`), the first taking `fraction` of the room, with a divider
/// between them; returns the panes' rects (whole pixels).
pub fn split(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, dir: Dir, fraction: *f32, opts: SplitOptions) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)![2]Rect {
    const id = f.id(src, opts.key);
    const row = dir == .row;
    const line = @max(1, @round(f.scale));
    const start = if (row) rect.x else rect.y;
    const length = if (row) rect.w else rect.h;
    const total = if (length - line > 0) length - line else 0; // NaN too
    const lo = @round(opts.min_a * f.scale);
    const hi = total - @round(opts.min_b * f.scale);
    const fr = if (std.math.isNan(fraction.*)) 0.5 else fraction.*;
    var want = fr * total;
    var moved = false;

    // The divider takes presses a little either side of its line.
    const old = place(@round(within(want, lo, hi)), total);
    const grab = @round(3 * f.scale);
    const handle: Rect = if (row)
        .{ .x = start + old - grab, .y = rect.y, .w = line + 2 * grab, .h = rect.h }
    else
        .{ .x = rect.x, .y = start + old - grab, .w = rect.w, .h = line + 2 * grab };
    const i = try f.interact(id, handle, .{ .click = true, .focus = true });
    if (i.hovered or i.active) f.cursor = if (row) .ew_resize else .ns_resize;
    // Where on the handle it was grabbed, from the line's start: the
    // line keeps that distance from the pointer, so a press alone
    // doesn't move it.
    const offset = try f.state(f32, id);
    // In the space it's laid out in (review of #997: a transform).
    if (i.pressed) if (f.layoutPoint(i.pressed_at)) |p| {
        offset.* = (if (row) p.x else p.y) - start - old;
    };
    if (i.active) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| {
        const to = (if (row) p.x else p.y) - start - offset.*;
        if (@round(within(to, lo, hi)) != old) {
            want = to;
            moved = true;
        }
    };
    const step = 16 * f.scale;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        want = switch (e.key.sym) {
            .right, .down => within(want, lo, hi) + step,
            .left, .up => within(want, lo, hi) - step,
            .home => lo,
            .end => hi,
            else => continue,
        };
        moved = true;
    };
    const a = place(@round(within(want, lo, hi)), total);
    if (moved and total > 0) fraction.* = a / total;
    const percent: u32 = if (total > 0) @intFromFloat(@round(a / total * 100)) else 0;
    try f.describe(.{ .id = id, .role = .separator, .label = opts.label, .value = try std.fmt.allocPrint(f.arena, "{d}%", .{percent}), .bounds = handle });

    const c = f.theme.colors;
    const hot = i.active or i.focused or i.hovered;
    const bar: Rect = if (row)
        .{ .x = start + a, .y = rect.y, .w = line, .h = rect.h }
    else
        .{ .x = rect.x, .y = start + a, .w = rect.w, .h = line };
    try f.draw(.{ .rect = .{ .bounds = bar, .color = if (hot) c.accent else c.dividerColor() } });
    const b = total - a;
    return if (row) .{
        .{ .x = rect.x, .y = rect.y, .w = a, .h = rect.h },
        .{ .x = start + a + line, .y = rect.y, .w = b, .h = rect.h },
    } else .{
        .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = a },
        .{ .x = rect.x, .y = start + a + line, .w = rect.w, .h = b },
    };
}

/// `v` within `lo`..`hi`; `lo` when they cross (the first pane's minimum
/// wins) or `v` is NaN.
fn within(v: f32, lo: f32, hi: f32) f32 {
    if (!(v >= lo)) return lo;
    return if (v > hi) @max(lo, hi) else v;
}

/// `a` within the room there is, 0 to `total`.
fn place(a: f32, total: f32) f32 {
    return within(a, 0, total);
}

/// A pane of `splitN`: the app's, kept across frames (and saved with its
/// settings: plain numbers).
pub const Pane = struct {
    /// Its share of the room against the other open panes' (a weight:
    /// `splitN` writes back fractions of the room, summing to 1, when a
    /// divider moves). A collapsed pane keeps its own, to open to.
    size: f32 = 1,
    /// The least it gets while there is room, logical pixels.
    min: f32 = 0,
    /// The user may fold it away: Enter on a divider beside it, or a
    /// double click on the divider.
    collapsible: bool = false,
    /// Folded away: no room, its dividers kept.
    collapsed: bool = false,
};

/// How a split of n panes is built.
pub const SplitNOptions = struct {
    /// Tells apart splits built by the same call (in a loop).
    key: u64 = 0,
    /// What the dividers separate, for the semantic tree.
    label: []const u8 = "",
};

/// Splits `rect` into `panes.len` panes side by side (`.row`) or
/// stacked (`.column`), each taking its `size`'s share of the room and
/// at least its `min`, with a divider between each two; returns the
/// panes' rects (whole pixels, in the arena; a collapsed one empty, at
/// its place). Each divider is a window splitter: dragged, moved with
/// the arrows, to its panes' minimums with Home and End; Enter or a
/// double click folds the collapsible pane beside it away, or opens it
/// again (the last open pane stays). Moving a divider writes every open
/// pane's `size` back, as fractions of the room.
pub fn splitN(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, dir: Dir, panes: []Pane, opts: SplitNOptions) (error{OutOfMemory} || @import("../core/store.zig").Store.Error)![]Rect {
    const out = try f.arena.alloc(Rect, panes.len);
    if (panes.len == 0) return out;
    const id = f.id(src, opts.key);
    const row = dir == .row;
    const line = @max(1, @round(f.scale));
    const start = if (row) rect.x else rect.y;
    const length = if (row) rect.w else rect.h;
    const lines = line * @as(f32, @floatFromInt(panes.len - 1));
    const total = if (length - lines > 0) @floor(length - lines) else 0; // NaN too
    var lay = try paneSizes(f, panes, total);
    const grab = @round(3 * f.scale);
    const step = 16 * f.scale;
    const hot = try f.arena.alloc(bool, panes.len - 1);
    var moved = false;
    var toggled = false;

    // The panes before divider k, carried along (each pass adds pane k's
    // size as it ends up).
    var before: f32 = 0;
    for (0..panes.len - 1) |k| {
        defer before += lay.px[k];
        const did = Id.of(id, @src(), k);
        const at = start + before + lay.px[k] + line * @as(f32, @floatFromInt(k));
        const handle: Rect = if (row)
            .{ .x = at - grab, .y = rect.y, .w = line + 2 * grab, .h = rect.h }
        else
            .{ .x = rect.x, .y = at - grab, .w = rect.w, .h = line + 2 * grab };
        const i = try f.interact(did, handle, .{ .click = true, .focus = true });
        hot[k] = i.active or i.focused or i.hovered;
        if (i.hovered or i.active) f.cursor = if (row) .ew_resize else .ns_resize;
        const pair = lay.px[k] + lay.px[k + 1];
        const lo = if (panes[k].collapsed) 0 else @min(lay.min[k], pair);
        const hi = pair - (if (panes[k + 1].collapsed) 0 else lay.min[k + 1]);
        const st = try f.state(Divider, did);
        var want: ?f32 = null;
        var toggle = false;
        if (i.pressed) {
            if (f.layoutPoint(i.pressed_at)) |q| st.offset = (if (row) q.x else q.y) - at;
            const t = pressTime(f);
            toggle = st.primed and t != 0 and t -% st.time <= common.doubleClickMs(f);
            st.primed = !toggle and t != 0;
            st.time = t;
        }
        if (i.active) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| {
            const to = (if (row) p.x else p.y) - (start + before + line * @as(f32, @floatFromInt(k))) - st.offset;
            if (@round(within(to, lo, hi)) != lay.px[k]) want = to;
        };
        for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, did, i)) {
            const m = e.key.mods;
            if (m.ctrl or m.alt or m.super) continue;
            switch (e.key.sym) {
                .right, .down => want = within(want orelse lay.px[k], lo, hi) + step,
                .left, .up => want = within(want orelse lay.px[k], lo, hi) - step,
                .home => want = lo,
                .end => want = hi,
                .enter => toggle = !toggle,
                else => {},
            }
        };
        if (want) |w| {
            const a = @round(within(w, lo, hi));
            if (a != lay.px[k]) {
                lay.px[k] = a;
                lay.px[k + 1] = pair - a;
                // Dragged open: a folded pane given room is open again.
                if (a > 0) panes[k].collapsed = false;
                if (pair - a > 0) panes[k + 1].collapsed = false;
                moved = true;
            }
        }
        if (toggle and fold(panes, k)) toggled = true;
    }
    if (moved and total > 0) {
        for (panes, lay.px) |*p, px| if (!p.collapsed) {
            p.size = px / total;
        };
    }
    if (toggled) lay = try paneSizes(f, panes, total);

    // The panes and the dividers as they now are.
    var at = start;
    before = 0;
    for (panes, 0..) |_, k| {
        const w = lay.px[k];
        defer before += w;
        out[k] = if (row) .{ .x = at, .y = rect.y, .w = w, .h = rect.h } else .{ .x = rect.x, .y = at, .w = rect.w, .h = w };
        at += w;
        if (k + 1 == panes.len) break;
        const did = Id.of(id, @src(), k);
        const pair = lay.px[k] + lay.px[k + 1];
        const lo = before + (if (panes[k].collapsed) 0 else @min(lay.min[k], pair));
        const hi = before + pair - (if (panes[k + 1].collapsed) 0 else lay.min[k + 1]);
        const pos = before + w;
        const pc = if (total > 0) 100 / total else 0;
        const handle: Rect = if (row)
            .{ .x = at - grab, .y = rect.y, .w = line + 2 * grab, .h = rect.h }
        else
            .{ .x = rect.x, .y = at - grab, .w = rect.w, .h = line + 2 * grab };
        try f.describe(.{
            .id = did,
            .role = .separator,
            .label = opts.label,
            .value = try std.fmt.allocPrint(f.arena, "{d}%", .{@as(u32, @intFromFloat(@round(pos * pc)))}),
            .range = .{ .min = lo * pc, .max = @max(lo, hi) * pc, .value = pos * pc },
            .bounds = handle,
        });
        const bar: Rect = if (row) .{ .x = at, .y = rect.y, .w = line, .h = rect.h } else .{ .x = rect.x, .y = at, .w = rect.w, .h = line };
        try f.draw(.{ .rect = .{ .bounds = bar, .color = if (hot[k]) f.theme.colors.accent else f.theme.colors.dividerColor() } });
        at += line;
    }
    return out;
}

/// A divider's state: where on it it was grabbed, and its last press
/// (for a double click).
const Divider = struct {
    offset: f32 = 0,
    time: u32 = 0,
    primed: bool = false,
};

/// The time of the frame's last left press; 0 when it has none or the
/// platform gave none.
pub fn pressTime(f: *const Ui.Frame) u32 {
    var t: u32 = 0;
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.button == .left and e.pointer_button.pressed) {
        t = e.pointer_button.time;
    };
    return t;
}

/// Folds away or opens the collapsible pane beside divider `k`: a
/// folded one opens (the first's before the second's), else the first
/// folds, else the second, unless it's the last open pane. True when
/// one did.
fn fold(panes: []Pane, k: usize) bool {
    for ([2]usize{ k, k + 1 }) |j| if (panes[j].collapsible and panes[j].collapsed) {
        panes[j].collapsed = false;
        return true;
    };
    var open: usize = 0;
    for (panes) |p| open += @intFromBool(!p.collapsed);
    if (open < 2) return false;
    for ([2]usize{ k, k + 1 }) |j| if (panes[j].collapsible) {
        panes[j].collapsed = true;
        return true;
    };
    return false;
}

/// Panes' widths in whole pixels (`px`, summing to `total`) and their
/// minimums (`min`, pixels, cut to fit `total` together).
const Sizes = struct { px: []f32, min: []f32 };

/// Lays `panes` out over `total` pixels: each open pane its size's share
/// (sizes that aren't positive numbers count 0; all 0, equal shares),
/// those under their minimum raised to it and the rest shared again
/// (water filling); a folded pane none.
fn paneSizes(f: *Ui.Frame, panes: []const Pane, total: f32) error{OutOfMemory}!Sizes {
    const n = panes.len;
    const px = try f.arena.alloc(f32, n);
    const min = try f.arena.alloc(f32, n);
    const weight = try f.arena.alloc(f32, n);
    const fixed = try f.arena.alloc(bool, n);
    var weights: f32 = 0;
    var mins: f32 = 0;
    for (panes, 0..) |p, k| {
        weight[k] = if (std.math.isFinite(p.size) and p.size > 0 and !p.collapsed) p.size else 0;
        min[k] = if (p.min > 0 and std.math.isFinite(p.min) and !p.collapsed) @round(p.min * f.scale) else 0;
        fixed[k] = p.collapsed;
        weights += weight[k];
        mins += min[k];
    }
    if (weights == 0) for (panes, weight) |p, *w| {
        w.* = if (p.collapsed) 0 else 1;
    };
    // Minimums that don't fit shrink together.
    if (mins > total) for (min) |*m| {
        m.* = @floor(m.* * total / mins);
    };
    const raw = try f.arena.alloc(f32, n);
    @memset(raw, 0);
    for (0..n + 1) |_| {
        var room = total;
        var free: f32 = 0;
        for (0..n) |k| if (fixed[k]) {
            room -= raw[k];
        } else {
            free += weight[k];
        };
        var raised = false;
        for (0..n) |k| if (!fixed[k]) {
            raw[k] = if (free > 0) weight[k] / free * @max(0, room) else 0;
            if (raw[k] < min[k]) {
                raw[k] = min[k];
                fixed[k] = true;
                raised = true;
            }
        };
        if (!raised) break;
    }
    // Whole pixels: each edge rounded, so they sum to the total.
    var acc: f32 = 0;
    var edge: f32 = 0;
    for (raw, px) |r, *p| {
        acc += r;
        const e = @round(acc);
        p.* = e - edge;
        edge = e;
    }
    return .{ .px = px, .min = min };
}

/// How a panel is built.
pub const PanelOptions = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`),
    /// for it and what it holds; its look (#952) its own box's alone:
    /// `background`, `border`, `shadows` (a card); `backdrop` (#956)
    /// what's beneath frosted under a translucent `background` in place
    /// of the surface (a glass panel). With an `id` and a hover
    /// variant it's a card (#953): hovered while the pointer is over it
    /// or what it holds, or the keyboard's focus is in it. A card takes
    /// no click itself and isn't a Tab stop: a card that opens
    /// something holds a button (or is one) for it, so the keyboard and
    /// a screen reader reach it.
    style: Ui.Style = .{},
    /// Shown at the top; empty for none. Its name in the semantic tree.
    title: []const u8 = "",
    /// Its node's id, for relations to it (a tab controls its panel:
    /// `TabsOptions.panel`); `.none` for none.
    id: Id = .none,
    /// What it is in the semantic tree: a `group`, or the `tab_panel` a
    /// tab strip shows, or a `toolbar`.
    role: semantics.Role = .group,
};

/// A panel: the theme's surface with a border and, with a title, a
/// header. Returns the rect for its content, inside its padding. Its
/// node holds nothing: `beginPanel` for one that holds its widgets.
pub fn panel(f: *Ui.Frame, rect: Rect, opts: PanelOptions) error{OutOfMemory}!Rect {
    const p = try beginPanel(f, rect, opts);
    p.end();
    return p.rect;
}

/// A panel `beginPanel` started.
pub const PanelView = struct {
    f: *Ui.Frame,
    /// The room inside it, below its title (pixels).
    rect: Rect,
    style: common.Styled,
    /// It's a card: `Frame.beginWithin` began.
    within: bool = false,

    /// Ends the panel: the widgets built since are its children in the
    /// semantic tree.
    pub fn end(p: PanelView) void {
        p.f.endNode();
        p.style.end(); // beginPanel's style
        if (p.within) p.f.endWithin();
    }
};

/// Like `panel`, and the widgets built until its `end` are its children
/// in the semantic tree (a screen reader reads them as its) and draw
/// with its `style` (a sidebar in another tone).
pub fn beginPanel(f: *Ui.Frame, rect: Rect, opts: PanelOptions) error{OutOfMemory}!PanelView {
    // A card (#953): a style with a hover look, and an id, is hovered
    // while the pointer is over it or what it holds
    // (`Frame.beginWithin`), or the keyboard's focus is on what it held
    // last frame (CSS's :hover and :focus-visible within).
    // ponytail: a card isn't pressed or checked (CSS's :active).
    const card = opts.id != .none and opts.style.states.hover != null;
    const i = if (card) try f.beginWithin(opts.id, rect) else Interaction{};
    errdefer if (card) f.endWithin();
    const focus_in = card and !f.inert and f.focusVisible() and if (f.input) |in| in.holdsFocus(opts.id) else false;
    const st = try common.beginStyled(f, opts.id, rect, opts.style, .{ .hover = i.hovered or focus_in }, .{ .beneath = .surface });
    errdefer st.end();
    try f.beginNode(.{ .id = opts.id, .role = opts.role, .label = opts.title, .bounds = rect });
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    // A translucent paint over the surface: it stays opaque, as a
    // popup's (what `Theme.auditStyle` reads it over).
    var box = st.look;
    box.under = c.surface;
    box.backdrop = common.backdropOf(f, opts.style);
    try common.paintBox(f, rect, .all(radius), box, c.surface);
    if (st.look.border == null) try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    const pad = @round(opts.style.paddingOr(f.theme.spacing.md) * f.scale);
    var top = rect.y + pad;
    if (opts.title.len > 0) {
        const h = @round(f.theme.text_sizes.body * f.scale * 1.5);
        try label.draw(f, .{ .x = rect.x + pad, .y = top, .w = @max(0, rect.w - 2 * pad), .h = h }, opts.title, .{});
        top += h + @round(f.theme.spacing.sm * f.scale);
    }
    return .{ .f = f, .style = st, .within = card, .rect = .{ .x = rect.x + pad, .y = top, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.y + rect.h - pad - top) } };
}

/// A status bar across `rect`: the `left` items from its start, the
/// `right` ones at its end, in small muted text, on the surface color
/// with a line along its top.
pub fn statusBar(f: *Ui.Frame, rect: Rect, left: []const []const u8, right: []const []const u8) error{OutOfMemory}!void {
    var all: std.ArrayList(u8) = .empty;
    for ([2][]const []const u8{ left, right }) |items| for (items) |item| {
        if (all.items.len > 0) try all.appendSlice(f.arena, "  ");
        try all.appendSlice(f.arena, item);
    };
    try f.describe(.{ .role = .status, .label = all.items, .bounds = rect });
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(1, @round(f.scale)) }, .color = c.border } });
    if (f.faces.len == 0) return;
    const size = f.theme.text_sizes.caption * f.scale;
    const pad = @round(f.theme.spacing.md * f.scale);
    const gap = @round(f.theme.spacing.lg * f.scale);
    const opts: label.Options = .{ .size = f.theme.text_sizes.caption, .color = c.text_muted };
    try f.draw(.{ .push_clip = rect });
    // The end's items first (the cursor's place matters more than the
    // branch); the start's get the room left, the last one cut short.
    var x = rect.x + rect.w - pad;
    var k = right.len;
    while (k > 0) {
        k -= 1;
        const w = @ceil(measure.width(f.faces, right[k], size));
        x -= w;
        try label.draw(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, right[k], opts);
        x -= gap;
    }
    const end = x;
    x = rect.x + pad;
    for (left) |item| {
        const room = end - x;
        if (room <= 0) break;
        const w = @min(@ceil(measure.width(f.faces, item, size)), room);
        try label.draw(f, .{ .x = x, .y = rect.y, .w = w, .h = rect.h }, item, opts);
        x += w + gap;
    }
    try f.draw(.pop_clip);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const Color = @import("../render/color.zig").Color;

const area: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };

fn sides(f: *Ui.Frame, fr: *f32, opts: SplitOptions) ![2]Rect {
    return split(f, @src(), area, .row, fr, opts);
}

test "a split shares its rect at the fraction, a whole-pixel divider between" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.25;
    var f = try t.frame(200, 100, 1);
    const p = try sides(&f, &fr, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 50, .h = 100 }, p[0]);
    try testing.expectEqual(Rect{ .x = 51, .y = 0, .w = 149, .h = 100 }, p[1]); // 1 px divider
    const line = t_ui.first(&f, .rect).?;
    try testing.expectEqual(Rect{ .x = 50, .y = 0, .w = 1, .h = 100 }, line.bounds);
    try testing.expectEqual(f.theme.colors.dividerColor(), line.color);
    const n = f.semantics.nodes.items[0];
    try testing.expectEqual(.separator, n.role);
    try testing.expectEqualStrings("25%", n.value);
    // A column split stacks its panes.
    var col: f32 = 0.5;
    f = try t.frame(200, 100, 1);
    const q = try split(&f, @src(), area, .column, &col, .{});
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 50 }, q[0]);
    try testing.expectEqual(Rect{ .x = 0, .y = 51, .w = 200, .h = 49 }, q[1]);
}

test "dragging the divider moves it with the pointer, each pane kept to its minimum" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    var f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    // The divider takes presses a little either side of its line.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 102, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 102, .y = 50 } });
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(.ew_resize, f.cursor);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 140, .y = 50 } });
    f = try t.frame(200, 100, 1);
    var p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(138, p[0].w); // pressed 2 px right of the line: it stays 2 px left of the pointer
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 199, .y = 50 } });
    f = try t.frame(200, 100, 1);
    p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(40, p[1].w); // its minimum
    t.ui.addEvent(.{ .pointer_motion = .{ .x = -50, .y = 50 } });
    f = try t.frame(200, 100, 1);
    p = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
    try testing.expectEqual(30, p[0].w);
}

test "review of #997: a divider under a transform follows the pointer as drawn, in split and splitN" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    // Stretched twice and moved 100 px: a move alone would cancel out
    // (the drag is relative to its press), a stretch doesn't.
    const tr = @import("../render/path.zig").Transform.scaling(2, 1).then(.translation(100, 0));
    var fr: f32 = 0.5;
    var got: [2]Rect = undefined;
    for (0..3) |k| {
        if (k == 1) {
            // The line at 100, drawn at 300.
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 302, .y = 50 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 302, .y = 50 } });
        }
        if (k == 2) t.ui.addEvent(.{ .pointer_motion = .{ .x = 380, .y = 50 } }); // 140 laid out
        var f = try t.frame(600, 100, 1);
        try f.pushTransform(tr);
        got = try sides(&f, &fr, .{ .min_a = 30, .min_b = 40 });
        try f.popTransform();
        try f.end();
    }
    try testing.expectEqual(139, got[0].w); // pressed 1 px right of the line
    var panes = [_]Pane{ .{ .size = 1 }, .{ .size = 2, .min = 40 }, .{ .size = 1, .min = 30 } };
    var r: []Rect = &.{};
    for (0..3) |k| {
        if (k == 1) {
            // The second divider at 226, drawn at 552.
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 552, .y = 50 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 552, .y = 50 } });
        }
        if (k == 2) t.ui.addEvent(.{ .pointer_motion = .{ .x = 492, .y = 50 } }); // 196 laid out
        var f = try t.frame(800, 100, 1);
        try f.pushTransform(tr);
        r = try three(&f, &panes);
        try f.popTransform();
        try f.end();
        if (k == 2) try testing.expectEqual(120, r[1].w);
    }
}

test "a focused divider moves with the arrows, to the minimums with Home and End" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    var f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30 });
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{ .min_a = 30 });
    t_ui.key(&t.ui, .right); // 16 logical pixels
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(116, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w);
    t_ui.key(&t.ui, .home);
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(30, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w);
    t_ui.key(&t.ui, .end);
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(199, (try sides(&f, &fr, .{ .min_a = 30 }))[0].w); // b at 0
}

test "minimums that don't both fit, a NaN fraction, an empty rect: no panic, panes inside the rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr = std.math.nan(f32);
    var f = try t.frame(200, 100, 1);
    var p = try sides(&f, &fr, .{ .min_a = 150, .min_b = 150 });
    try testing.expect(p[0].w >= 0 and p[1].w >= 0 and p[0].w + p[1].w <= 200);
    f = try t.frame(200, 100, 1);
    p = try split(&f, @src(), .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .row, &fr, .{});
    try testing.expect(p[0].w == 0 and p[1].w == 0);
}

const room3: Rect = .{ .x = 0, .y = 0, .w = 302, .h = 100 };

fn three(f: *Ui.Frame, panes: []Pane) ![]Rect {
    return splitN(f, @src(), room3, .row, panes, .{ .label = "Panes" });
}

fn dividers(f: *const Ui.Frame) ![]semantics.Node {
    var out: std.ArrayList(semantics.Node) = .empty;
    for (f.semantics.nodes.items) |n| if (n.role == .separator) try out.append(f.arena, n);
    return out.items;
}

test "#434: n panes share the rect by size, a whole-pixel divider between each two, each a separator with its range" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .size = 1 }, .{ .size = 2 }, .{ .size = 1 } };
    var f = try t.frame(302, 100, 1);
    const r = try three(&f, &panes);
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 0, .y = 0, .w = 75, .h = 100 },
        .{ .x = 76, .y = 0, .w = 150, .h = 100 },
        .{ .x = 227, .y = 0, .w = 75, .h = 100 },
    }, r);
    const d = try dividers(&f);
    try testing.expectEqual(2, d.len);
    try testing.expectEqualStrings("Panes", d[0].label);
    try testing.expectEqualStrings("25%", d[0].value);
    try testing.expectEqualStrings("75%", d[1].value);
    // Each moves between its neighbours' far edges.
    try testing.expectEqual(semantics.Range{ .min = 0, .max = 75, .value = 25 }, d[0].range.?);
    try testing.expectEqual(semantics.Range{ .min = 25, .max = 100, .value = 75 }, d[1].range.?);
    // Nothing moved: the sizes are the app's, untouched.
    try testing.expectEqual(2, panes[1].size);
    // A column stacks them.
    f = try t.frame(302, 100, 1);
    var two = [_]Pane{ .{}, .{} };
    const c = try splitN(&f, @src(), .{ .x = 0, .y = 0, .w = 50, .h = 101 }, .column, &two, .{});
    try testing.expectEqualSlices(Rect, &.{ .{ .x = 0, .y = 0, .w = 50, .h = 50 }, .{ .x = 0, .y = 51, .w = 50, .h = 50 } }, c);
}

test "#434: dragging a divider moves only its two panes, each kept to its minimum; the sizes written back sum to 1" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .size = 1 }, .{ .size = 2, .min = 40 }, .{ .size = 1, .min = 30 } };
    var f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    // The second divider, at 226.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 226, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 226, .y = 50 } });
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    try testing.expectEqual(.ew_resize, f.cursor);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 196, .y = 50 } });
    f = try t.frame(302, 100, 1);
    var r = try three(&f, &panes);
    try testing.expectEqual(75, r[0].w);
    try testing.expectEqual(120, r[1].w);
    try testing.expectEqual(105, r[2].w);
    var sum: f32 = 0;
    for (panes) |p| sum += p.size;
    try testing.expectApproxEqAbs(1, sum, 1e-5);
    try testing.expectApproxEqAbs(120.0 / 300.0, panes[1].size, 1e-5);
    // Past the second pane's minimum: held there.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 10, .y = 50 } });
    f = try t.frame(302, 100, 1);
    r = try three(&f, &panes);
    try testing.expectEqual(75, r[0].w);
    try testing.expectEqual(40, r[1].w);
    // And the third's the other way.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 400, .y = 50 } });
    f = try t.frame(302, 100, 1);
    r = try three(&f, &panes);
    try testing.expectEqual(30, r[2].w);
    try testing.expectEqual(75, r[0].w);
}

test "#434: a focused divider moves with the arrows, to its neighbours' minimums with Home and End; Tab goes divider to divider" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .size = 1, .min = 20 }, .{ .size = 2 }, .{ .size = 1, .min = 30 } };
    var f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    t_ui.key(&t.ui, .right); // 16 logical pixels
    f = try t.frame(302, 100, 1);
    var r = try three(&f, &panes);
    try testing.expectEqual(91, r[0].w);
    try testing.expectEqual(134, r[1].w);
    t_ui.key(&t.ui, .home);
    f = try t.frame(302, 100, 1);
    r = try three(&f, &panes);
    try testing.expectEqual(20, r[0].w);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    t_ui.key(&t.ui, .end);
    f = try t.frame(302, 100, 1);
    r = try three(&f, &panes);
    try testing.expectEqual(30, r[2].w);
    try testing.expectEqual(20, r[0].w);
}

fn loneSplit(f: *Ui.Frame, panes: []Pane) ![]Rect {
    return splitN(f, @src(), room3, .row, panes, .{});
}

test "#434: Enter or a double click on a divider folds its collapsible pane away and opens it again at its size; the last open pane stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .size = 1, .collapsible = true }, .{ .size = 2 }, .{ .size = 1, .collapsible = true } };
    var f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    t_ui.key(&t.ui, .enter);
    f = try t.frame(302, 100, 1);
    var r = try three(&f, &panes);
    try testing.expect(panes[0].collapsed);
    try testing.expectEqual(0, r[0].w);
    try testing.expectEqual(200, r[1].w); // 2 to 1 of the 300
    try testing.expectEqual(100, r[2].w);
    try testing.expectEqual(1, panes[0].size); // kept, to open to
    t_ui.key(&t.ui, .enter);
    f = try t.frame(302, 100, 1);
    r = try three(&f, &panes);
    try testing.expect(!panes[0].collapsed);
    try testing.expectEqual(75, r[0].w);
    // A frame that took input is built again before it's shown (`run`):
    // the dividers' regions where they now are.
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    // A double click on the second divider (at 226): the third pane,
    // the one beside it that folds.
    for ([_]u32{ 1000, 1200 }) |time| {
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 226, .y = 50 } });
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 226, .y = 50, .time = time } });
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 226, .y = 50, .time = time + 50 } });
        f = try t.frame(302, 100, 1);
        r = try three(&f, &panes);
    }
    try testing.expect(panes[2].collapsed);
    try testing.expectEqual(0, r[2].w);
    // Only the middle one open, which can't fold: the first can, but not
    // the last open one.
    panes[0].collapsed = true;
    var only = [_]Pane{.{ .collapsible = true }};
    f = try t.frame(302, 100, 1);
    r = try splitN(&f, @src(), room3, .row, &only, .{});
    try testing.expectEqual(302, r[0].w);
    try testing.expectEqual(0, (try dividers(&f)).len);
    var lone = [_]Pane{ .{ .collapsible = true }, .{ .collapsed = true, .collapsible = true } };
    f = try t.frame(302, 100, 1);
    _ = try loneSplit(&f, &lone);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(302, 100, 1);
    _ = try loneSplit(&f, &lone);
    t_ui.key(&t.ui, .enter); // folds the second? it is folded: opens it
    f = try t.frame(302, 100, 1);
    _ = try loneSplit(&f, &lone);
    try testing.expect(!lone[1].collapsed);
    lone = .{ .{ .collapsible = true }, .{ .collapsed = true } };
    t_ui.key(&t.ui, .enter); // the first is the last open one: stays
    f = try t.frame(302, 100, 1);
    r = try loneSplit(&f, &lone);
    try testing.expect(!lone[0].collapsed);
    try testing.expectEqual(301, r[0].w);
}

test "#434: a pane under its minimum is raised to it and the others share the rest by size; minimums past the room shrink together; sizes all 0 share equally" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .size = 1 }, .{ .size = 1, .min = 60 }, .{ .size = 8 } };
    var f = try t.frame(302, 100, 1);
    var r = try three(&f, &panes);
    try testing.expectEqual(27, r[0].w); // 240 shared 1 to 8
    try testing.expectEqual(60, r[1].w);
    try testing.expectEqual(213, r[2].w);
    var two = [_]Pane{ .{ .size = 1, .min = 200 }, .{ .size = 0.0001, .min = 200 } };
    f = try t.frame(302, 100, 1);
    r = try loneSplit(&f, &two);
    try testing.expectEqual(301, r[0].w + r[1].w);
    try testing.expect(r[0].w >= 150 and r[1].w >= 150);
    two = .{ .{ .size = 0 }, .{ .size = 0 } };
    f = try t.frame(302, 100, 1);
    r = try loneSplit(&f, &two);
    try testing.expectEqual(301, r[0].w + r[1].w);
    try testing.expect(r[0].w >= 150 and r[1].w >= 150);
}

test "#434: a folded pane dragged open is open again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .collapsible = true, .collapsed = true }, .{} };
    var f = try t.frame(302, 100, 1);
    _ = try loneSplit(&f, &panes);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 0, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 0, .y = 50 } });
    f = try t.frame(302, 100, 1);
    _ = try loneSplit(&f, &panes);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 50 } });
    f = try t.frame(302, 100, 1);
    const r = try loneSplit(&f, &panes);
    try testing.expect(!panes[0].collapsed);
    try testing.expectEqual(100, r[0].w);
    try testing.expectApproxEqAbs(100.0 / 301.0, panes[0].size, 1e-5);
}

test "#434: minimums past the room, NaN and negative sizes, no panes, an empty rect: no panic, panes inside the rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var panes = [_]Pane{ .{ .min = 200 }, .{ .size = std.math.nan(f32), .min = 200 }, .{ .size = -3 } };
    var f = try t.frame(302, 100, 1);
    var r = try three(&f, &panes);
    var sum: f32 = 0;
    for (r) |x| {
        try testing.expect(x.w >= 0 and x.x >= 0 and x.x + x.w <= 302);
        sum += x.w;
    }
    try testing.expect(sum <= 300);
    try testing.expectEqual(0, (try splitN(&f, @src(), room3, .row, &.{}, .{})).len);
    r = try splitN(&f, @src(), .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .row, &panes, .{});
    for (r) |x| try testing.expectEqual(0, x.w);
}

test "a panel draws its surface and title, and gives the room below the title" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const inner = try panel(&f, area, .{ .title = "Files" });
    try testing.expectEqual(f.theme.colors.surface, t_ui.first(&f, .rect).?.color);
    try testing.expect(t_ui.glyphs(&f) == 5);
    try testing.expect(inner.y > area.y + 14 and inner.y + inner.h <= area.y + area.h);
    try testing.expectEqual(.group, f.semantics.nodes.items[0].role);
    try testing.expectEqualStrings("Files", f.semantics.nodes.items[0].label);
    // Without a title: the whole rect inside its padding.
    f = try t.frame(200, 100, 1);
    const plain = try panel(&f, area, .{});
    const pad = f.theme.spacing.md;
    try testing.expectEqual(Rect{ .x = pad, .y = pad, .w = 200 - 2 * pad, .h = 100 - 2 * pad }, plain);
    // #1158: a card of no padding: its content reaches its edge, and the
    // spacing inside stays the theme's.
    f = try t.frame(200, 100, 1);
    const view = try beginPanel(&f, area, .{ .style = .{ .padding = 0 } });
    try testing.expectEqual(area, view.rect);
    try testing.expectEqual(t.ui.theme.spacing.md, f.theme.spacing.md);
    view.end();
}

test "#465: a panel begun holds what is built until it ends; a tab panel is labelled" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const id = f.id(@src(), 0);
    const pnl = try beginPanel(&f, area, .{ .title = "Controls", .id = id, .role = .tab_panel });
    const inner = pnl.rect;
    try label.label(&f, inner, "inside", .{});
    pnl.end();
    try label.label(&f, inner, "after", .{});
    const n = f.semantics.nodes.items;
    try testing.expectEqual(3, n.len);
    try testing.expectEqual(.tab_panel, n[0].role);
    try testing.expectEqual(id, n[0].id);
    try testing.expectEqualStrings("Controls", n[0].label);
    try testing.expectEqual(0, n[1].parent.?);
    try testing.expectEqual(null, n[2].parent);
    // `panel` is the same panel, holding nothing.
    f = try t.frame(200, 100, 1);
    try testing.expectEqual(inner, try panel(&f, area, .{ .title = "Controls" }));
    try label.label(&f, inner, "after", .{});
    try testing.expectEqual(null, f.semantics.nodes.items[1].parent);
}

test "a status bar puts its items at the start and the end, in small muted text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const bar: Rect = .{ .x = 0, .y = 76, .w = 200, .h = 24 };
    try statusBar(&f, bar, &.{ "main", "UTF-8" }, &.{"Ln 1"});
    var min_x: f32 = 1000;
    var max_x: f32 = 0;
    for (f.list.commands.items) |c| if (c == .glyph) {
        try testing.expectEqual(f.theme.colors.text_muted, c.glyph.color);
        try testing.expectEqual(12, c.glyph.size);
        min_x = @min(min_x, c.glyph.x);
        max_x = @max(max_x, c.glyph.x);
    };
    try testing.expectEqual(f.theme.spacing.md, min_x);
    try testing.expect(max_x > 150);
    const n = f.semantics.nodes.items;
    try testing.expectEqual(.status, n[0].role);
    try testing.expectEqualStrings("main  UTF-8  Ln 1", n[0].label);
}

test "pressing the divider without moving leaves it, and its fraction, where they were" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fr: f32 = 0.5;
    const wide: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 200 };
    for (0..3) |frame| {
        if (frame == 1) {
            t.ui.addEvent(.{ .pointer_motion = .{ .x = 194, .y = 50 } });
            t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 194, .y = 50 } });
        }
        if (frame == 2) t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 194, .y = 50 } });
        var f = try t.frame(400, 200, 2);
        const p = try split(&f, @src(), wide, .row, &fr, .{});
        try testing.expectEqual(199, p[0].w);
    }
    try testing.expectEqual(0.5, fr);
}

test "a narrow status bar keeps its items inside it, the end's first" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    const bar: Rect = .{ .x = 0, .y = 76, .w = 80, .h = 24 };
    try statusBar(&f, bar, &.{ "main", "UTF-8", "LF" }, &.{"Ln 12"});
    const end_x = bar.w - 8 - @ceil(measure.width(&t.faces, "Ln 12", 12)); // where "Ln 12" starts
    var right_seen = false;
    for (f.list.commands.items) |c| if (c == .glyph) {
        try testing.expect(c.glyph.x < bar.x + bar.w);
        if (c.glyph.x >= end_x - 0.5) right_seen = true;
    };
    try testing.expect(right_seen);
    // The left items end before it, cut short.
    var left_end: f32 = 0;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.x < end_x - 0.5) {
        left_end = @max(left_end, c.glyph.x + 6);
    };
    try testing.expect(left_end <= end_x);
}

test "#416: a panel's style is its tone, and the widgets inside it draw with it until its end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    const app = f.theme;
    const tone: Color = .hex(0x11111b);
    const pnl = try beginPanel(&f, .{ .x = 0, .y = 0, .w = 150, .h = 200 }, .{ .title = "Files", .style = .{ .colors = .{ .surface = tone }, .padding = 4, .radius = 0 } });
    const inner = pnl.rect;
    try testing.expectEqual(tone, t_ui.first(&f, .rect).?.color);
    try testing.expectEqual(4, inner.x); // the style's padding
    try testing.expectEqual(tone, f.theme.colors.surface); // inside: the panel's
    pnl.end();
    try testing.expectEqual(app, f.theme);
    try f.end();
}

test "#752: a resting divider in the theme's divider color, the border at half by default; focused, the accent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const c = t.ui.theme.colors;
    try testing.expectEqual(c.border.fade(0.5), c.dividerColor());
    var named = c;
    named.divider = .hex(0x123456);
    try testing.expectEqual(Color.hex(0x123456), named.dividerColor());
    // split: at rest, then focused.
    var fr: f32 = 0.5;
    var f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{});
    try testing.expectEqual(c.dividerColor(), t_ui.first(&f, .rect).?.color);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{});
    f = try t.frame(200, 100, 1);
    _ = try sides(&f, &fr, .{});
    try testing.expectEqual(c.accent, t_ui.first(&f, .rect).?.color);
    // splitN: every resting divider.
    var panes = [_]Pane{ .{}, .{}, .{} };
    f = try t.frame(302, 100, 1);
    _ = try three(&f, &panes);
    var n: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .rect) {
        try testing.expectEqual(c.dividerColor(), cmd.rect.color);
        n += 1;
    };
    try testing.expectEqual(2, n);
    // High contrast: the border itself, at its 4.5:1.
    const hc = t.ui.theme.highContrast();
    try testing.expectEqual(hc.colors.border, hc.colors.dividerColor());
}
