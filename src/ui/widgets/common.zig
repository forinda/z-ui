// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! What interactive widgets share: keyboard activation, the focus ring,
//! the height of a control, and fixed sizes for layout.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Interaction = @import("../core/input.zig").Interaction;
const Key = @import("../platform/key.zig").Key;
const Id = @import("../core/id.zig").Id;
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");

/// Whether event `k` of the frame was sent to widget `id`: it was
/// focused when the event came (`Frame.targets`). In a frame built by
/// hand, without targets, whether the widget is focused now (`i`).
pub fn sentTo(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    if (f.targets.len != f.events.len) return i.focused;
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
