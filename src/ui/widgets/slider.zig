// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Slider (a value in a range, set by dragging or keys) and progress bar.
//!
//!     _ = try zui.widgets.slider(f, @src(), rect, "Volume", &volume, 0, 10, .{ .step = 1 });
//!     try zui.widgets.progress(f, rect, done / total, .{ .label = "Indexing" });
//!
//! A slider's thumb follows the pointer while held; a press on the track
//! jumps there. Focused, the arrows move it a step, Page Up/Down ten,
//! Home/End to the ends.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/slider/,
//! https://www.w3.org/TR/wai-aria-1.2/#progressbar
// ponytail: horizontal only, and no indeterminate progress bar (it needs
// an animation clock); both join when something needs them.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const common = @import("common.zig");

/// How a slider is built.
pub const Options = struct {
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// What a key moves it by, and what the value snaps to; null for a
    /// hundredth of the range, no snapping.
    step: ?f32 = null,
    /// Shown, but takes no pointer, keys or focus.
    disabled: bool = false,
};

/// A track across `rect` with a thumb at `value` between `min` and `max`
/// (either may be the larger). Sets `value` and returns true when moved;
/// a NaN or out-of-range value is shown clamped and written once moved.
/// `text` names it for the semantic tree.
pub fn slider(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, value: *f32, min: f32, max: f32, opts: Options) error{OutOfMemory}!bool {
    const id = f.id(src, opts.key);
    // NaN or infinite bounds (or a range too wide for f32): empty, at 0.
    const finite = std.math.isFinite(min) and std.math.isFinite(max) and std.math.isFinite(max - min);
    const lo = if (finite) @min(min, max) else 0;
    const hi = if (finite) @max(min, max) else 0;
    const step: ?f32 = if (opts.step) |s| (if (s > 0 and std.math.isFinite(s)) s else null) else null;
    const i = if (opts.disabled) @import("../core/input.zig").Interaction{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    const r = @round(f.theme.text.body * f.scale / 2);
    const x0 = rect.x + r;
    const travel = @max(0, rect.w - 2 * r);
    const old = value.*;
    var v = clamp(old, lo, hi);
    var moved = false;
    // The pointer: where it pressed, then where it is while held.
    var px: ?f32 = if (i.pressed) i.pressed_at.x else null;
    if (i.active) if (f.pointer) |p| {
        px = p.x;
    };
    if (px) |x| {
        const t = if (travel > 0) std.math.clamp((x - x0) / travel, 0, 1) else 0;
        v = lo + t * (hi - lo);
        if (step) |s| v = snap(v, lo, hi, s);
        moved = true;
    }
    // A screen reader setting it: as if dragged there.
    if (!opts.disabled) if (f.requestedValue(id)) |want| {
        v = @floatCast(std.math.clamp(want, @as(f64, lo), @as(f64, hi)));
        if (step) |s| v = snap(v, lo, hi, s);
        moved = true;
    };
    if (!opts.disabled) {
        const by = step orelse (hi - lo) / 100;
        for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
            const m = e.key.mods;
            if (m.ctrl or m.alt or m.super) continue;
            v = switch (e.key.key) {
                .right, .up => v + by,
                .left, .down => v - by,
                .page_up => v + 10 * by,
                .page_down => v - 10 * by,
                .home => lo,
                .end => hi,
                else => continue,
            };
            v = if (step) |s| snap(v, lo, hi, s) else clamp(v, lo, hi);
            moved = true;
        };
    }
    const changed = moved and v != old;
    if (changed) value.* = v;
    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = .slider,
        .label = text,
        .value = try std.fmt.allocPrint(f.arena, "{d}", .{v}),
        .bounds = rect,
        .disabled = opts.disabled,
        .range = .{ .min = lo, .max = hi, .value = v, .step = step orelse 0 },
    });

    const c = f.theme.colors;
    const th = @max(2, @round(4 * f.scale));
    const track: Rect = .{ .x = rect.x, .y = @round(rect.y + (rect.h - th) / 2), .w = rect.w, .h = th };
    const t = if (hi > lo) (v - lo) / (hi - lo) else 0;
    const cx = x0 + t * travel;
    try f.add(.{ .rect = .{ .rect = track, .color = c.control, .radius = .all(th / 2) } });
    try f.add(.{ .rect = .{ .rect = .{ .x = track.x, .y = track.y, .w = cx - track.x, .h = th }, .color = if (opts.disabled) c.border else c.accent, .radius = .all(th / 2) } });
    const thumb: Rect = .{ .x = cx - r, .y = @round(rect.y + rect.h / 2 - r), .w = 2 * r, .h = 2 * r };
    const thumb_color = if (opts.disabled) c.text_muted else if (i.active or i.hovered) c.text else c.accent;
    try f.add(.{ .rect = .{ .rect = thumb, .color = thumb_color, .radius = .all(r) } });
    if (i.focused) try common.focusRing(f, thumb, r);
    return changed;
}

/// `v` within `lo`..`hi`; NaN is `lo`.
fn clamp(v: f32, lo: f32, hi: f32) f32 {
    return if (std.math.isNan(v)) lo else std.math.clamp(v, lo, hi);
}

/// `v` at the nearest step from `lo`, within the range. Worked out in
/// f64 and rounded to the step's decimals, so 9 steps of 0.1 are 0.9,
/// not 0.90000004.
fn snap(v: f32, lo: f32, hi: f32, step: f32) f32 {
    const s: f64 = step;
    const l: f64 = lo;
    var x = l + @round((@as(f64, v) - l) / s) * s;
    const scale = std.math.pow(f64, 10, @floatFromInt(decimals(s)));
    x = @round(x * scale) / scale;
    return clamp(@floatCast(x), lo, hi);
}

/// The decimals `step` has (0.25: 2), at most 6.
fn decimals(step: f64) u8 {
    var d: u8 = 0;
    var x = step;
    while (d < 6 and @abs(x - @round(x)) > 1e-6 * @max(1, @abs(x))) : (d += 1) x *= 10;
    return d;
}

/// How a progress bar is built.
pub const ProgressOptions = struct {
    /// What is in progress, for the semantic tree.
    label: []const u8 = "",
};

/// A bar filled to `fraction` (0 to 1; outside it or NaN, clamped).
pub fn progress(f: *Ui.Frame, rect: Rect, fraction: f32, opts: ProgressOptions) error{OutOfMemory}!void {
    const t = clamp(fraction, 0, 1);
    const percent: u8 = @intFromFloat(@round(t * 100));
    try f.describe(.{ .role = .progressbar, .label = opts.label, .value = try std.fmt.allocPrint(f.arena, "{d}%", .{percent}), .bounds = rect, .range = .{ .min = 0, .max = 100, .value = 100 * t } });
    const c = f.theme.colors;
    const radius: @import("../render/DrawList.zig").Radii = .all(@min(rect.h / 2, f.theme.radii.md * f.scale));
    try f.add(.{ .rect = .{ .rect = rect, .color = c.control, .radius = radius } });
    try f.add(.{ .rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .w = rect.w * t, .h = rect.h }, .color = c.accent, .radius = radius } });
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const at: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 20 };

fn volume(f: *Ui.Frame, v: *f32, opts: Options) !bool {
    return slider(f, @src(), at, "Volume", v, 0, 10, opts);
}

test "a click on a slider's track sets the value there; dragging follows the pointer, clamped" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = 0;
    var f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{});
    // The thumb's center travels from x + r to x + w - r (r: half the body size).
    const r = 7;
    t_ui.click(&t.ui, at.x + r + (at.w - 2 * r) * 0.3, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(try volume(&f, &v, .{}));
    try testing.expectApproxEqAbs(3, v, 0.01);
    // Press, then move while held: the value follows; past the end it stops.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 20 } });
    f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{});
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 500, .y = 90 } });
    f = try t.frame(200, 100, 1);
    try testing.expect(try volume(&f, &v, .{}));
    try testing.expectEqual(10, v);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = -50, .y = 90 } });
    f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{});
    try testing.expectEqual(0, v);
    // Still there, nothing changes.
    f = try t.frame(200, 100, 1);
    try testing.expect(!try volume(&f, &v, .{}));
}

test "a focused slider moves by a step with the arrows, ten with Page Up/Down, to the ends with Home/End" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = 5;
    var f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{ .step = 0.5 });
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{ .step = 0.5 });
    const Key = @import("../platform/key.zig").Key;
    const cases = [_]struct { Key, f32 }{
        .{ .right, 5.5 },  .{ .up, 6 },        .{ .left, 5.5 }, .{ .down, 5 },
        .{ .page_up, 10 }, .{ .page_down, 5 }, .{ .home, 0 },   .{ .end, 10 },
        .{ .right, 10 }, // clamped
    };
    for (cases) |c| {
        t_ui.key(&t.ui, c[0]);
        f = try t.frame(200, 100, 1);
        _ = try volume(&f, &v, .{ .step = 0.5 });
        try testing.expectEqual(c[1], v);
    }
    // Without a step: a hundredth of the range.
    t_ui.key(&t.ui, .left);
    f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{});
    try testing.expectApproxEqAbs(9.9, v, 0.001);
}

test "a slider says its role, label and value; the fill reaches the thumb" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = 2.5;
    var f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{});
    const n = f.semantics.nodes.items[0];
    try testing.expectEqual(.slider, n.role);
    try testing.expectEqualStrings("Volume", n.label);
    try testing.expectEqualStrings("2.5", n.value);
    var fill: ?Rect = null;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.accent)) {
        fill = fill orelse c.rect.rect;
    };
    try testing.expectApproxEqAbs(at.x + 7 + (at.w - 14) * 0.25, fill.?.x + fill.?.w, 0.5);
}

test "a disabled slider doesn't move" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = 5;
    var f = try t.frame(200, 100, 1);
    _ = try volume(&f, &v, .{ .disabled = true });
    t_ui.click(&t.ui, 20, 20);
    f = try t.frame(200, 100, 1);
    try testing.expect(!try volume(&f, &v, .{ .disabled = true }));
    try testing.expectEqual(5, v);
    try testing.expect(f.semantics.nodes.items[0].state.disabled);
}

test "a slider with an empty or backwards range, or a NaN value, stays put and doesn't panic" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = std.math.nan(f32);
    for (0..2) |frame| {
        if (frame == 1) t_ui.click(&t.ui, 50, 20);
        var f = try t.frame(200, 100, 1);
        _ = try slider(&f, @src(), at, "Empty", &v, 3, 3, .{});
    }
    try testing.expectEqual(3, v);
    v = 1;
    var f = try t.frame(200, 100, 1);
    _ = try slider(&f, @src(), at, "Backwards", &v, 10, 0, .{});
}

test "a progress bar fills its fraction and says it in percent" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]struct { f32, f32, []const u8 }{ .{ 0.42, 42, "42%" }, .{ 1.5, 100, "100%" }, .{ -1, 0, "0%" }, .{ std.math.nan(f32), 0, "0%" } }) |c| {
        var f = try t.frame(200, 100, 1);
        try progress(&f, at, c[0], .{ .label = "Indexing" });
        const n = f.semantics.nodes.items[0];
        try testing.expectEqual(.progressbar, n.role);
        try testing.expectEqualStrings("Indexing", n.label);
        try testing.expectEqualStrings(c[2], n.value);
        var fill: f32 = 0;
        for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, f.theme.colors.accent)) {
            fill = cmd.rect.rect.w;
        };
        try testing.expectApproxEqAbs(c[1], fill, 0.01);
    }
}

test "a slider with NaN or infinite bounds treats its range as empty: no panic, no NaN written" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const max = std.math.floatMax(f32);
    for ([_][2]f32{ .{ nan, nan }, .{ -inf, inf }, .{ -max, max }, .{ 0, inf } }) |b| {
        var v: f32 = 1;
        for (0..2) |frame| {
            if (frame == 1) t_ui.click(&t.ui, 50, 20);
            var f = try t.frame(200, 100, 1);
            _ = try slider(&f, @src(), at, "Odd", &v, b[0], b[1], .{});
        }
        try testing.expect(std.math.isFinite(v));
    }
}

fn tenths(f: *Ui.Frame, v: *f32) !bool {
    return slider(f, @src(), at, "Ten", v, 0, 1, .{ .step = 0.1 });
}

test "with a step, keys land on the steps from min, without drift" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: f32 = 0.3;
    var f = try t.frame(200, 100, 1);
    _ = try tenths(&f, &v);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try tenths(&f, &v);
    v = 0.33; // off the steps: the next key puts it on one
    for (0..6) |_| {
        t_ui.key(&t.ui, .right);
        f = try t.frame(200, 100, 1);
        _ = try tenths(&f, &v);
    }
    try testing.expectEqual(@as(f32, 0.9), v);
    try testing.expectEqualStrings("0.9", f.semantics.nodes.items[0].value);
}
