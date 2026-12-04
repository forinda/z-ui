// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Tooltips: a short text shown below a widget once the pointer has
//! rested on it a moment, gone when it leaves or presses. The wait asks
//! the frame loop for a frame when it's over (`Frame.redraw_in`), so an
//! idle window stays idle. WAI-ARIA tooltip pattern:
//! https://www.w3.org/WAI/ARIA/apg/patterns/tooltip/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Store = @import("../core/store.zig").Store;
const measure = @import("../text/measure.zig");
const label = @import("label.zig");
const popup = @import("popup.zig");

/// How a tooltip behaves.
pub const Options = struct {
    /// Tells apart tooltips built by the same call (in a loop).
    key: u64 = 0,
    /// How long the pointer rests before it shows, in ms.
    delay_ms: u32 = 500,
};

const State = struct {
    /// When the pointer came to rest on the widget (`Frame.time_ms`).
    since: ?i64 = null,
    /// Pressed since: hidden until the pointer leaves.
    pressed: bool = false,
};

/// Shows `text` below `rect` (a widget's) once the pointer has been over
/// it for `delay_ms`; call it after the widget. It takes no input, so
/// the widget keeps its hover and clicks.
// ponytail: geometry only: a popup over the widget doesn't hide its
// tooltip, and the keyboard (focus) doesn't show one (#340).
pub fn tooltip(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, text: []const u8, opts: Options) (error{OutOfMemory} || Store.Error)!void {
    const st = try f.state(State, f.id(src, opts.key));
    const over = if (f.pointer) |p| p.x >= rect.x and p.x < rect.x + rect.w and p.y >= rect.y and p.y < rect.y + rect.h else false;
    if (!over) {
        st.* = .{};
        return;
    }
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
        st.pressed = true;
    };
    if (st.pressed or f.input.?.active != .none) return;
    // A clock that went back (a test's, a system clock set) starts over.
    const since = if (st.since) |at| if (at <= f.time_ms) at else f.time_ms else f.time_ms;
    st.since = since;
    const waited = f.time_ms - since;
    if (waited < opts.delay_ms) {
        const left: u32 = @intCast(opts.delay_ms - waited);
        f.redraw_in = @min(f.redraw_in orelse left, left);
        return;
    }

    const s = f.scale;
    const size = f.theme.text.small * s;
    const pad_x = @round(f.theme.spacing.md * s);
    const pad_y = @round(f.theme.spacing.xs * s);
    const line = @ceil(measure.lineMetricsFor(f.faces, text, size).height);
    const w = @ceil(measure.width(f.faces, text, size)) + 2 * pad_x;
    const h = line + 2 * pad_y;
    const screen: Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    const box = popup.place(rect, w, h, screen, .below, @round(f.theme.spacing.sm * s));
    try f.pushLayer(.tooltip);
    // Text on the text color: the contrast of text, in either theme.
    const c = f.theme.colors;
    try f.add(.{ .rect = .{ .rect = box, .color = c.text, .radius = .all(f.theme.radii.md * s) } });
    try label.draw(f, box, text, .{ .size = f.theme.text.small, .color = c.background, .@"align" = .center });
    try f.describe(.{ .role = .tooltip, .label = text, .bounds = box });
    try f.popLayer();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const target: Rect = .{ .x = 50, .y = 50, .w = 80, .h = 30 };

fn tip(t: *t_ui.TestUi, now: i64) !Ui.Frame {
    t.ui.clock_ms = now;
    var f = try t.frame(400, 300, 1);
    try tooltip(&f, @src(), target, "Save the file", .{});
    try f.end();
    return f;
}

fn shown(f: *const Ui.Frame) ?Rect {
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) return n.bounds;
    return null;
}

test "a tooltip shows once the pointer has rested on its widget, below it; the wait asks for its frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try tip(&t, 0);
    try testing.expectEqual(null, f.redraw_in); // nothing to wait for
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try tip(&t, 1000);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(500, f.redraw_in.?);
    f = try tip(&t, 1400);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(100, f.redraw_in.?);
    f = try tip(&t, 1500);
    const r = shown(&f).?;
    try testing.expect(r.y >= target.y + target.h);
    try testing.expect(r.w > 40 and r.h > 10);
    for (f.semantics.nodes.items) |n| if (n.role == .tooltip) try testing.expectEqualStrings("Save the file", n.label);
    try testing.expectEqual(null, f.redraw_in);
}

test "leaving or pressing hides it; back on the widget it waits again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 0);
    var f = try tip(&t, 600);
    try testing.expect(shown(&f) != null);
    // A press hides it while the pointer stays.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 60, .y = 60 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 60, .y = 60 } });
    f = try tip(&t, 700);
    try testing.expectEqual(null, shown(&f));
    f = try tip(&t, 2000);
    try testing.expectEqual(null, shown(&f));
    // Out and back: the wait starts over.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 300, .y = 200 } });
    f = try tip(&t, 2100);
    try testing.expectEqual(null, f.redraw_in);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    f = try tip(&t, 2200);
    try testing.expectEqual(null, shown(&f));
    f = try tip(&t, 2700);
    try testing.expect(shown(&f) != null);
}

test "a tooltip doesn't take the widget's hover or clicks" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const button = @import("button.zig").button;
    const Two = struct {
        fn build(f: *Ui.Frame) !bool {
            const clicked = try button(f, @src(), target, "Save", .{});
            try tooltip(f, @src(), target, "Save the file", .{});
            try f.end();
            return clicked;
        }
    };
    var f = try t.frame(400, 300, 1);
    _ = try Two.build(&f);
    t_ui.click(&t.ui, 60, 60);
    f = try t.frame(400, 300, 1);
    try testing.expect(try Two.build(&f));
}

test "a clock that goes back starts the wait over" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 60 } });
    _ = try tip(&t, 10_000_000_000);
    const f = try tip(&t, 0);
    try testing.expectEqual(null, shown(&f));
    try testing.expectEqual(500, f.redraw_in.?);
}
