// SPDX-License-Identifier: MIT

//! Time label: when something happened, relative to now: "5 minutes
//! ago" (`ago`, an activity feed) or "Yesterday at 14:05" (`calendar`,
//! a file list), by `time.relative` in the frame's zone at its wall
//! clock (`Frame.now`, `Frame.zone`).
//!
//!     try zui.widgets.timeLabel(f, @src(), rect, file.modified, .{ .kind = .calendar });
//!
//! The relative text is the node's name, as drawn (a name that differs
//! from the text breaks find, braille and Label in Name, WCAG 2.5.3);
//! the absolute date and time in words ("Wednesday 9 December 2026 at
//! 14:05") is its description and a tooltip, the timestamp Atlassian
//! asks always be within reach; AT-SPI has no `<time>` element. The
//! node is a plain label, never a `status` or `alert`: a time that
//! moves on is not news.
//!
//! The text changes only where `time.relative` says it does, so a
//! screen reader hears a name change (an AT-SPI event) only then, and
//! a frame is asked for (`Frame.redrawAt`, on the wall clock: through a
//! suspend, and again when the clock is set) only at the earliest
//! change of all the labels a frame builds: a list of 10,000 asks one.
//!
//! Spec: https://atlassian.design/foundations/content/date-time,
//! https://primer.style/product/components/relative-time/guidelines

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Color = @import("../render/color.zig").Color;
const Store = @import("../core/store.zig").Store;
const layout = @import("../core/layout.zig");
const time = @import("../time/time.zig");
const label = @import("label.zig");
const tooltip = @import("tooltip.zig");
const common = @import("common.zig");

/// Which text: `ago` ("5 minutes ago", `time.relative.ago`) or
/// `calendar` ("Yesterday at 14:05", `time.relative.calendar`).
pub const Kind = enum { ago, calendar };

/// How a time label reads and is drawn.
pub const Options = struct {
    kind: Kind = .ago,
    /// A Tab stop: focused by the keyboard it shows the absolute time
    /// as a tooltip, and a screen reader reads it with the label.
    focusable: bool = false,
    /// Tells apart labels built by the same call (in a loop).
    key: u64 = 0,
    /// `calendar`: `day` names the day alone ("Yesterday").
    grain: time.Grain = .minute,
    /// The app's clock; null: the desktop's (`Frame.clock`), else `names`'.
    clock: ?time.Clock = null,
    names: *const time.Names = &time.english,
    /// Text size in logical pixels; null for the theme's body size.
    size: ?f32 = null,
    /// Null for the theme's text color.
    color: ?Color = null,
    @"align": label.Align = .start,
};

/// Draws when `at` was, relative to the frame's wall clock, into
/// `rect`: a `label` node named by the text and described by the
/// absolute date and time, shown as a tooltip too; asks a frame for
/// when the text next changes.
pub fn timeLabel(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, at: time.Instant, opts: Options) (error{OutOfMemory} || Store.Error || time.FormatError)!void {
    const id = f.id(src, opts.key);
    const r = try relativeText(f, at, opts);
    // A focus-only region: hover stays with the row beneath unless the
    // label is a Tab stop.
    if (opts.focusable) _ = try f.interact(id, rect, .{ .focus = true });
    try f.describe(.{ .id = id, .role = .label, .label = r.text, .bounds = rect });
    const shown = common.onScreen(f, rect);
    const absolute = try absoluteText(f, at, opts);
    try f.describeBy(id, absolute);
    try label.draw(f, rect, r.text, .{ .size = opts.size, .color = opts.color, .@"align" = opts.@"align" });
    // Its own key: labels built by one call in a loop each have one. Its
    // widget the label: not a row beneath of the same rect.
    try tooltip.tooltip(f, @src(), rect, absolute, .{ .key = @backingInt(id), .widget = id });
    // Out of view nothing is asked: scrolled back, it is built again.
    // The earliest change of all a frame's labels wins; one not after
    // now would ask frames over and over.
    if (r.next) |next| if (shown and next.ns > f.now().ns) f.redrawAt(next);
}

/// A time label's size for layout: `labelContent` of its text now.
pub fn content(f: *Ui.Frame, at: time.Instant, opts: Options) (error{OutOfMemory} || time.FormatError)!layout.Content {
    return label.content(f, (try relativeText(f, at, opts)).text, .{ .size = opts.size });
}

const Text = struct { text: []const u8, next: ?time.Instant };

/// The relative text, in the frame's arena.
fn relativeText(f: *Ui.Frame, at: time.Instant, opts: Options) (error{OutOfMemory} || time.FormatError)!Text {
    var out: std.Io.Writer.Allocating = .init(f.arena);
    const write = switch (opts.kind) {
        .ago => &time.relative.ago,
        .calendar => &time.relative.calendar,
    };
    // Long words only: "5 min." and "3 hr." are read badly by speech.
    const r = write(&out.writer, at, f.now(), f.zone(), .{ .grain = opts.grain, .clock = opts.clock orelse f.clock(), .names = opts.names }) catch |e| return switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
    return .{ .text = out.written(), .next = r.next };
}

/// "Wednesday 9 December 2026 at 14:05", in the frame's zone.
fn absoluteText(f: *Ui.Frame, at: time.Instant, opts: Options) (error{OutOfMemory} || time.FormatError)![]const u8 {
    var out: std.Io.Writer.Allocating = .init(f.arena);
    const here: time.ZonedDateTime = .{ .instant = at, .zone = f.zone() };
    time.format(&out.writer, here, .{ .date = .full, .time = .short, .clock = opts.clock orelse f.clock(), .names = opts.names }) catch |e| return switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
    return out.written();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const box: Rect = .{ .x = 10, .y = 10, .w = 240, .h = 24 };
const min_ns: i96 = 60 * std.time.ns_per_s;
const h_ns: i96 = 60 * min_ns;

/// 2026-12-09 12:00 UTC, a Wednesday.
const noon: time.Instant = .{ .ns = 1796817600 * std.time.ns_per_s };

fn node(f: *const Ui.Frame) ?*const @import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |*n| if (n.role == .label) return n;
    return null;
}

test "#586: the relative text is the label's name, the absolute date and time its description" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 5 * min_ns }, .{});
    try f.end();
    const n = node(&f).?;
    try testing.expectEqualStrings("5 minutes ago", n.label);
    try testing.expectEqualStrings("Wednesday 9 December 2026 at 11:55", n.description);
    // It turns to 6 at 5.5 minutes: 30 s on, on the wall clock.
    try testing.expectEqual(@as(?time.Instant, .{ .ns = noon.ns + 30 * std.time.ns_per_s }), f.redraw_at);
    try testing.expectEqual(null, f.redraw_in);

    f = try t.frame(400, 300, 1);
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 20 * h_ns }, .{ .kind = .calendar, .clock = .h12 });
    try f.end();
    try testing.expectEqualStrings("Yesterday at 4:00 PM", node(&f).?.label);
    try testing.expectEqualStrings("Tuesday 8 December 2026 at 4:00 PM", node(&f).?.description);
    // Midnight is 12 hours on: a frame then, whatever the machine does
    // in between.
    try testing.expectEqual(@as(?time.Instant, .{ .ns = noon.ns + 12 * h_ns }), f.redraw_at);
    try testing.expectEqual(null, f.redraw_in);
}

test "#577: a time label follows the desktop's clock unless the app says" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    t.ui.system.clock_24h = false;
    var f = try t.frame(400, 300, 1);
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 20 * h_ns }, .{ .kind = .calendar });
    try f.end();
    try testing.expectEqualStrings("Yesterday at 4:00 PM", node(&f).?.label);
    try testing.expectEqualStrings("Tuesday 8 December 2026 at 4:00 PM", node(&f).?.description);
    f = try t.frame(400, 300, 1);
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 20 * h_ns }, .{ .kind = .calendar, .clock = .h23 });
    try f.end();
    try testing.expectEqualStrings("Yesterday at 16:00", node(&f).?.label);
}

test "#586: a label whose text never changes asks no frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 800 * 24 * h_ns }, .{ .kind = .calendar });
    try f.end();
    try testing.expectEqualStrings("30 Sep 2024", node(&f).?.label);
    try testing.expectEqual(null, f.redraw_at);
}

test "#586: a list of 1,000 labels asks one frame, at the earliest change of them all" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    // All of them in view.
    var f = try t.frame(400, 20_000, 1);
    for (0..1000) |i| {
        // 3 minutes ago and every minute back, each turning 30 s on;
        // the 20th 12 s further back, turning 18 s on.
        const ago_ns = 3 * min_ns + @as(i96, @intCast(i)) * min_ns + @as(i96, if (i == 20) 12 * std.time.ns_per_s else 0);
        try timeLabel(&f, @src(), .{ .x = 0, .y = @floatFromInt(i * 20), .w = 200, .h = 20 }, .{ .ns = noon.ns - ago_ns }, .{ .key = i });
    }
    try f.end();
    try testing.expectEqual(@as(?time.Instant, .{ .ns = noon.ns + 18 * std.time.ns_per_s }), f.redraw_at);
    var labels: usize = 0;
    for (f.semantics.nodes.items) |n| labels += @intFromBool(n.role == .label);
    try testing.expectEqual(1000, labels);
}

test "#586: between boundaries no text changes and no AT-SPI event is sent; at one, the name changes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const events = @import("../platform/atspi/events.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var tracker: events.Tracker = .{};
    defer tracker.deinit(testing.allocator);
    var out: std.ArrayList(events.Event) = .empty;
    defer out.deinit(testing.allocator);
    const at: time.Instant = .{ .ns = noon.ns - 5 * min_ns };
    // At 5 minutes, then every second to 5 min 29 s: "5 minutes ago";
    // at 5.5 minutes, "6 minutes ago", a name change.
    var s: i96 = 0;
    while (s <= 30) : (s += 1) {
        t.ui.wall = .{ .ns = noon.ns + s * std.time.ns_per_s };
        var f = try t.frame(400, 300, 1);
        try timeLabel(&f, @src(), box, at, .{});
        try f.end();
        try testing.expectEqualStrings(if (s < 30) "5 minutes ago" else "6 minutes ago", node(&f).?.label);
        out.clearRetainingCapacity();
        try tracker.diff(testing.allocator, f.semantics.nodes.items, true, &out);
        if (s > 0 and s < 30) try testing.expectEqual(0, out.items.len);
    }
    var named = false;
    for (out.items) |e| named = named or (e.kind == .property and std.mem.eql(u8, e.detail, "accessible-name"));
    try testing.expect(named);
}

test "#586: resting the pointer on a label shows the absolute time as a tooltip" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
    for ([_]i64{ 0, 1000 }) |ms| {
        t.ui.clock_ms = ms;
        var f = try t.frame(400, 300, 1);
        try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 5 * min_ns }, .{});
        try f.end();
        if (ms == 0) continue;
        var tip: ?[]const u8 = null;
        for (f.semantics.nodes.items) |n| if (n.role == .tooltip) {
            tip = n.label;
        };
        try testing.expectEqualStrings("Wednesday 9 December 2026 at 11:55", tip.?);
    }
}

test "#586: content fits the text now, for layout" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    const short = try content(&f, noon, .{});
    const long = try content(&f, .{ .ns = noon.ns - 20 * h_ns }, .{ .kind = .calendar });
    try testing.expect(short.max_width > 0 and long.max_width > short.max_width);
    try f.end();
}

test "#586: a focusable label is a Tab stop: focused by the keyboard it shows the absolute time, which Escape hides" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    const B = struct {
        fn build(tu: *t_ui.TestUi, ms: i64) !Ui.Frame {
            tu.ui.clock_ms = ms;
            var f = try tu.frame(400, 300, 1);
            try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 5 * min_ns }, .{ .focusable = true });
            try f.end();
            return f;
        }
        fn tip(f: *const Ui.Frame) ?[]const u8 {
            for (f.semantics.nodes.items) |n| if (n.role == .tooltip) return n.label;
            return null;
        }
    };
    _ = try B.build(&t, 0);
    t_ui.key(&t.ui, .tab);
    var f = try B.build(&t, 100);
    try testing.expect(node(&f).?.state.focused);
    f = try B.build(&t, 1000);
    try testing.expectEqualStrings("Wednesday 9 December 2026 at 11:55", B.tip(&f).?);
    t_ui.key(&t.ui, .escape);
    f = try B.build(&t, 1100);
    try testing.expectEqual(null, B.tip(&f));
}

test "#586: a label scrolled or clipped out of view asks no frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 400, .h = 5 } });
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 5 * min_ns }, .{});
    try f.draw(.pop_clip);
    try timeLabel(&f, @src(), .{ .x = 10, .y = 400, .w = 100, .h = 20 }, .{ .ns = noon.ns - 5 * min_ns }, .{});
    try f.end();
    try testing.expectEqual(null, f.redraw_at);
}

test "review of #589: a label on a popup of its own surface, past the window's edge, still asks its frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    f.popup_native = true;
    const key = 7;
    f.popup_places = &.{.{ .key = key, .box = .{ .x = 40, .y = 250, .w = 200, .h = 150 } }};
    _ = try f.pushPopup(.popup, .{ .key = key, .anchor = .{ .x = 40, .y = 240, .w = 10, .h = 10 }, .width = 200, .height = 150, .side = .below, .gap = 0 });
    try timeLabel(&f, @src(), .{ .x = 60, .y = 330, .w = 100, .h = 20 }, .{ .ns = noon.ns - 5 * min_ns }, .{});
    // Past the popup's box: out of view there.
    try timeLabel(&f, @src(), .{ .x = 300, .y = 280, .w = 50, .h = 20 }, .{ .ns = noon.ns - 50 * std.time.ns_per_s }, .{});
    try f.popLayer();
    try f.end();
    // "5 minutes ago" turns to 6 half a minute on.
    try testing.expectEqual(@as(?time.Instant, .{ .ns = noon.ns + 30 * std.time.ns_per_s }), f.redraw_at);
}

test "#598: a label's tooltip binds to the label, not to a row beneath of the same rect" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.wall = noon;
    var f = try t.frame(400, 300, 1);
    const row = f.id(@src(), 0);
    _ = try f.interact(row, box, .{ .click = true });
    try f.describe(.{ .id = row, .role = .row, .label = "Row", .bounds = box });
    try timeLabel(&f, @src(), box, .{ .ns = noon.ns - 5 * min_ns }, .{});
    try f.end();
    for (f.semantics.nodes.items) |n| if (n.role == .row) try testing.expectEqualStrings("", n.description);
}
