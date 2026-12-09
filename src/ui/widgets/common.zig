// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! What interactive widgets share: keyboard activation, the focus ring,
//! the height of a control, fixed sizes for layout, and transitions.
//!
//! Transitions are GNOME's: libadwaita's stylesheet gives its buttons,
//! checks and switches `background 200ms $ease-out-quad`
//! (`animate.transition`). They change only what's drawn: input goes
//! where it would without them, from the first frame. Under reduced
//! motion (`Frame.reduceMotion`) they snap, and once there they ask for
//! no frames.
//!
//! Spec: https://gitlab.gnome.org/GNOME/libadwaita/-/blob/main/src/stylesheet/_common.scss

// ponytail: things fade in, never out: a popup, menu, tooltip or toast
// is gone the frame it closes (GTK's popovers close at once too), as
// fading out would mean drawing it after it's gone, with no input. A
// list's disclosure chevron and menu items' highlight don't move (GNOME
// highlights menu items at once). Fading draws the popup through an
// offscreen group for those 200 ms. Add fade-outs with a "closing" state
// kept by the popup when one is asked for.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Interaction = @import("../core/input.zig").Interaction;
const Key = @import("../platform/key.zig").Key;
const Id = @import("../core/id.zig").Id;
const fuzzy = @import("../text/fuzzy.zig");
const zui_utf8 = @import("../text/utf8.zig");
const text_run = @import("../text/run.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const animate = @import("../core/animate.zig");
const Color = @import("../render/color.zig").Color;

/// Two presses closer than this (ms) are a double click: the desktop's
/// time (`Frame.system.double_click_ms`), else GTK's default, 400.
pub fn doubleClickMs(f: *const Ui.Frame) u32 {
    return f.system.double_click_ms orelse 400;
}

/// Whether event `k` of the frame was sent to widget `id`: it was
/// focused when the event came (`Frame.targets`). In a frame built by
/// hand, without targets, whether the widget is focused now (`i`).
pub fn sentTo(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    if (f.targets.len != f.events.len) return i.focused;
    return id != .none and f.targets[k] == id;
}

/// Makes `sel` (the text from byte `at` of a field's) the primary
/// selection when it is a new selection: `last` (the field's state) is
/// a hash of the one offered last, 0 for none. An empty selection sets
/// nothing (the primary selection stays, as GTK's) but resets `last`, so
/// selecting the same text again offers it again.
pub fn offerPrimary(f: *Ui.Frame, last: *u64, sel: []const u8, at: usize) error{OutOfMemory}!void {
    if (sel.len == 0) {
        last.* = 0;
        return;
    }
    const h = std.hash.Wyhash.hash(at, sel) | 1;
    if (h == last.*) return;
    last.* = h;
    _ = try f.copyPrimary(sel);
}

/// Whether event `k`, a middle press, landed on widget `id` (a
/// middle-click paste): it was the press's target. In a frame built by
/// hand, without targets, whether the widget is hovered (`i`).
pub fn middlePressed(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    const b = switch (f.events[k]) {
        .pointer_button => |b| b,
        else => return false,
    };
    if (b.button != .middle or !b.pressed) return false;
    if (f.targets.len != f.events.len) return i.hovered;
    return id != .none and f.targets[k] == id;
}

/// Whether one of `keys` went down this frame, sent to `id` (`sentTo`),
/// with no Ctrl, Alt or Super held. Repeats of a held key count only
/// with `repeat`.
pub fn keyPressed(f: *const Ui.Frame, id: Id, i: Interaction, keys: []const Key, repeat: bool) bool {
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and (repeat or !e.key.repeat) and sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        for (keys) |k| if (e.key.key == k) return true;
    };
    return false;
}

/// Clicked, or Space or Enter while focused (WAI-ARIA's button keys),
/// once per press: holding the key doesn't repeat it.
pub fn activated(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{ .space, .enter }, false);
}

/// Clicked, or Space while focused (a checkbox's, a switch's keys), once
/// per press.
pub fn toggled(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{.space}, false);
}

/// Draws the focus ring: the accent, 2 logical pixels wide, just outside
/// `rect`, its corners following `radius` (pixels).
pub fn focusRing(f: *Ui.Frame, rect: Rect, radius: f32) error{OutOfMemory}!void {
    const w = @round(2 * f.scale);
    const r: Rect = .{ .x = rect.x - w, .y = rect.y - w, .w = rect.w + 2 * w, .h = rect.h + 2 * w };
    try f.add(.{ .border = .{ .rect = r, .color = f.theme.colors.accent, .width = w, .radius = .all(radius + w) } });
}

/// The height of a one-line control (button, text field): a line of body
/// text and the theme's small spacing above and below, whole pixels.
pub fn controlHeight(f: *const Ui.Frame) f32 {
    const size = f.theme.text.body * f.scale;
    const line = if (f.faces.len > 0) measure.lineMetrics(f.faces[0].font, size).height else size * 1.25;
    return @ceil(line + 2 * f.theme.spacing.sm * f.scale);
}

/// Content of a fixed size, for layout (`layout.Content`).
pub fn fixedContent(f: *Ui.Frame, w: f32, h: f32) error{OutOfMemory}!layout.Content {
    const c = try f.arena.create(f32);
    c.* = h;
    return .{ .ctx = c, .max_width = w, .min_width = w, .height = heightOf };
}

fn heightOf(ctx: *const anyopaque, _: f32) f32 {
    return @as(*const f32, @ptrCast(@alignCast(ctx))).*;
}

/// 0..1, gliding toward 1 while `on` and 0 while not, on the kit's
/// transition (`animate.transition`): a hover color fading, a check
/// coming. `key` is an id of its own (`Id.of(id, @src(), n)`).
pub fn transition(f: *Ui.Frame, key: Id, on: bool) error{OutOfMemory}!f32 {
    return glide(f, key, if (on) 1 else 0);
}

/// `target`, reached on the kit's transition from where the value was
/// (a place sliding: a tab's underline). `key` as for `transition`.
pub fn glide(f: *Ui.Frame, key: Id, target: f32) error{OutOfMemory}!f32 {
    return f.animate(key, target, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
}

/// A control's background: control, fading to control_hover while it's
/// under the pointer or held (`transition`). `id` is the control's.
pub fn hoverFill(f: *Ui.Frame, id: Id, i: Interaction) error{OutOfMemory}!Color {
    const c = f.theme.colors;
    return c.control.mix(c.control_hover, try transition(f, .of(id, @src(), 0), i.hovered or i.active));
}

/// 0 the first frame `key` is asked for, rising to 1 on the kit's
/// transition: what's just appeared fading in (`beginFade`). Asked for
/// every frame it shows; left out a frame, it starts over.
pub fn appear(f: *Ui.Frame, key: Id) error{OutOfMemory}!f32 {
    return f.animateFrom(key, 0, 1, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable,
    };
}

/// Draws what comes until `endFade` at opacity `t` (0..1), within
/// `area`: a group (`push_group`) while `t` is short of 1, nothing at 1,
/// so a settled widget draws as it would without it. Returns whether
/// `endFade` is due.
pub fn beginFade(f: *Ui.Frame, area: Rect, t: f32) error{OutOfMemory}!bool {
    if (t >= 1) return false;
    const k = if (t > 0) t else 0;
    try f.add(.{ .push_group = .{ .rect = area, .opacity = @intFromFloat(@round(255 * k)) } });
    return true;
}

/// Ends what `beginFade` started, when it returned true.
pub fn endFade(f: *Ui.Frame, began: bool) error{OutOfMemory}!void {
    if (began) try f.add(.pop_group);
}

/// `r` grown by `d` on every side: a shadow's reach.
pub fn grow(r: Rect, d: f32) Rect {
    return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
}

/// Draws a disclosure chevron centred on `cx`, `cy` (pixels): pointing
/// right (`>`) at `t` 0, turned a quarter clockwise to point down (`v`)
/// at 1 (a list's tree rows, an expander's header).
pub fn chevron(f: *Ui.Frame, cx: f32, cy: f32, t: f32, color: Color) error{OutOfMemory}!void {
    const d = @round(3 * f.scale);
    const width = @max(1, @round(1.5 * f.scale));
    // Exact at the ends: a settled chevron lands on the same pixels.
    const q = if (t > 0) @min(t, 1) else 0; // NaN is 0
    const cos: f32 = if (q == 0) 1 else if (q == 1) 0 else @cos(q * std.math.pi / 2);
    const sin: f32 = if (q == 0) 0 else if (q == 1) 1 else @sin(q * std.math.pi / 2);
    const ends = [3][2]f32{ .{ -d / 2, -d }, .{ d / 2, 0 }, .{ -d / 2, d } };
    var p: [3]@import("../render/DrawList.zig").Point = undefined;
    for (ends, &p) |e, *pt| pt.* = .{ .x = cx + e[0] * cos - e[1] * sin, .y = cy + e[0] * sin + e[1] * cos };
    // Past half way drawn from the other end: as a list drew its open
    // chevron, pixel for pixel.
    if (q > 0.5) std.mem.swap(@TypeOf(p[0]), &p[0], &p[2]);
    for (0..2) |k| try f.add(.{ .line = .{ .from = p[k], .to = p[k + 1], .width = width, .color = color } });
}

/// The letters of `text` that `query` matches (`fuzzy.positions`), in
/// the accent, for a label's `highlight`: what the palette and the
/// combobox show of a filter. Empty when it doesn't match; in the arena.
pub fn matched(f: *Ui.Frame, query: []const u8, text: []const u8) error{OutOfMemory}![]const text_run.Colored {
    const at = try fuzzy.positions(f.arena, query, text) orelse return &.{};
    const lit = try f.arena.alloc(text_run.Colored, at.len);
    for (at, lit) |b, *h| h.* = .{ .start = @intCast(b), .end = @intCast(b + zui_utf8.decode(text[b..]).len), .color = f.theme.colors.accent };
    return lit;
}

/// The part of `rect` that shows: in the window (in a popup on a surface
/// of its own, its box where the system put it, which may pass the
/// window's edge) and in the clip drawing is cut to now (in a layer,
/// its own clips); null when none does.
pub fn visible(f: *const Ui.Frame, rect: Rect) ?Rect {
    var x0: f32 = 0;
    var y0: f32 = 0;
    var x1 = f.width;
    var y1 = f.height;
    const open = f.open_layers.items;
    const from = if (open.len > 0) open[open.len - 1].clips_from else 0;
    if (open.len > 0) {
        const key = f.layers.items[open[open.len - 1].index].popup;
        if (key != 0) if (f.popupPlace(key)) |pl| {
            const b = pl.box orelse return null; // closed, or not placed yet
            x0 = b.x;
            y0 = b.y;
            x1 = b.x + b.w;
            y1 = b.y + b.h;
        };
    }
    if (f.clips.items.len > from) {
        const c = f.clips.items[f.clips.items.len - 1];
        x0 = @max(x0, c.x);
        y0 = @max(y0, c.y);
        x1 = @min(x1, c.x + c.w);
        y1 = @min(y1, c.y + c.h);
    }
    x0 = @max(x0, rect.x);
    y0 = @max(y0, rect.y);
    x1 = @min(x1, rect.x + rect.w);
    y1 = @min(y1, rect.y + rect.h);
    if (!(x0 < x1 and y0 < y1)) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Whether `rect`, its node just described, shows: in the window, not
/// clipped away. Off it, nothing that moves or changes with time asks
/// for frames: scrolled back, it is built again anyway.
pub fn onScreen(f: *const Ui.Frame, rect: Rect) bool {
    const nodes = f.semantics.nodes.items;
    if (nodes.len > 0 and nodes[nodes.len - 1].state.clipped) return false;
    return visible(f, rect) != null;
}
