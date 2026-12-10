// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Progress: a bar (filled to a fraction, or indeterminate), a ring and
//! a spinner.
//!
//!     try zui.widgets.progress(f, rect, done / total, .{ .label = "Indexing" });
//!     try zui.widgets.progress(f, rect, null, .{ .label = "Searching", .busy = results_id });
//!     try zui.widgets.progress(f, rect, null, .{ .label = "Downloading", .value_text = "3.2 MB received" });
//!     try zui.widgets.progressRing(f, rect, 0.42, .{ .label = "Upload" });
//!     try zui.widgets.spinner(f, rect, .{ .label = "Loading" });
//!
//! Spec: https://www.w3.org/TR/wai-aria-1.2/#progressbar,
//! https://www.w3.org/TR/wai-aria-1.2/#aria-busy,
//! https://www.w3.org/TR/wai-aria-1.2/#aria-valuetext
// ponytail: motion runs off the frame clock, not from when a spinner
// appeared: one may come in mid-turn, and all turn together (no state
// kept). Horizontal bars only. A start time per id when it shows.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const path = @import("../render/path.zig");
const common = @import("common.zig");

/// How a progress bar, ring or spinner is built.
pub const ProgressOptions = struct {
    /// What is in progress, for the semantic tree.
    label: []const u8 = "",
    /// The region the work is for (results being loaded), by its node's
    /// id: while the work's length is unknown (an indeterminate bar, a
    /// spinner) its node is marked busy (aria-busy). The node must be
    /// described before this widget is built: an open `beginNode`
    /// holding it, or one before it. `.none` for none.
    busy: Id = .none,
    /// The value in words, for a screen reader ("3.2 MB of 10 MB",
    /// "3.2 MB received"): aria-valuetext, AT-SPI's value text, read in
    /// place of the percent when the bar is read; a bar of unknown length
    /// (null), which has no range, has it as its value. Not drawn: an
    /// amount shown on screen is a label the app lays out beside the bar
    /// (the same text is fine). Never put it in `label`: the label names
    /// what is in progress, this says how far it has got. Each change
    /// sends a value event, so round it to change rarely (Orca speaks a
    /// moving bar's percent, and the words when the bar is read). Kept,
    /// as `label`, until the frame ends. Empty for none.
    value_text: []const u8 = "",
};

/// A bar filled to `fraction` (0 to 1; outside it or NaN, clamped), or,
/// with null, indeterminate: a block going back and forth, a frame asked
/// for every screen frame while it's on screen (`Frame.redraw`); under
/// reduced motion, still in the middle. Indeterminate, its node has no
/// range, its value is `opts.value_text` (none by default), and
/// `opts.busy` is marked busy.
pub fn progress(f: *Ui.Frame, rect: Rect, fraction: ?f32, opts: ProgressOptions) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const radius: DrawList.Radii = .all(@min(rect.h / 2, f.theme.radii.md * f.scale));
    const t = fraction orelse {
        try f.describe(.{ .role = .progressbar, .label = opts.label, .value = opts.value_text, .bounds = rect });
        const shown = common.onScreen(f, rect);
        f.setBusy(opts.busy);
        var at_t: f32 = 0.5;
        if (!f.reduceMotion()) {
            // There and back, eased at the ends, as GTK's activity mode.
            const ms = @mod(f.time_ms, 2 * pass_ms);
            at_t = easeInOutSine(@as(f32, @floatFromInt(@min(ms, 2 * pass_ms - ms))) / pass_ms);
            if (shown) f.redraw = true;
        }
        const block = rect.w / 5;
        try f.add(.{ .rect = .{ .rect = rect, .color = c.control, .radius = radius } });
        try f.add(.{ .rect = .{ .rect = .{ .x = rect.x + (rect.w - block) * at_t, .y = rect.y, .w = block, .h = rect.h }, .color = c.accent, .radius = radius } });
        return;
    };
    const v = clamp(t);
    try describeValue(f, rect, v, opts);
    try f.add(.{ .rect = .{ .rect = rect, .color = c.control, .radius = radius } });
    try f.add(.{ .rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .w = rect.w * v, .h = rect.h }, .color = c.accent, .radius = radius } });
}

/// A ring filled clockwise from the top to `fraction` (0 to 1; outside
/// it or NaN, clamped), as big as fits in the middle of `rect`: a track
/// in the control color, the arc in the accent, an eighth of its size
/// wide.
pub fn progressRing(f: *Ui.Frame, rect: Rect, fraction: f32, opts: ProgressOptions) error{OutOfMemory}!void {
    const v = clamp(fraction);
    try describeValue(f, rect, v, opts);
    const r = @floor(@min(rect.w, rect.h) / 2);
    if (!(r > 0)) return;
    const c = f.theme.colors;
    const mid = center(rect);
    const width = r / 4;
    try circle(f, mid, r - width / 2, width, c.control);
    if (v >= 1) return circle(f, mid, r - width / 2, width, c.accent);
    if (v > 0) try arc(f, mid, r - width / 2, -std.math.pi / 2.0, -std.math.pi / 2.0 + 2 * std.math.pi * v, width, c.accent);
}

/// A spinner: work of unknown length, as big as fits in the middle of
/// `rect` (at most 64 logical pixels, as libadwaita's). An arc that
/// grows, shrinks and turns over a faint track, in the text color: the
/// motion of libadwaita's `AdwSpinner`. While on screen it asks for a
/// frame on a 33 ms grid (`Frame.redraw_in`), about 30 a second, the
/// same for every spinner. Under reduced motion it's a still hourglass,
/// as GTK 4's `GtkSpinner`. Its node is a busy `progressbar` with no
/// range, as GTK's, its value `opts.value_text`, and `opts.busy` is
/// marked busy too.
pub fn spinner(f: *Ui.Frame, rect: Rect, opts: ProgressOptions) error{OutOfMemory}!void {
    try f.describe(.{ .role = .progressbar, .label = opts.label, .value = opts.value_text, .bounds = rect, .busy = true });
    const shown = common.onScreen(f, rect);
    f.setBusy(opts.busy);
    const r = @min(@floor(@min(rect.w, rect.h) / 2), 32 * f.scale);
    if (!(r > 0)) return;
    const ink = f.theme.colors.text;
    const mid = center(rect);
    if (f.reduceMotion()) {
        // GTK's sand-watch.svg (CC0, Jakub Steiner), drawn in a 16 px box.
        const s = 2 * r / 16;
        return f.add(.{ .path = .{
            .segments = &hourglass,
            .paint = .{ .solid = ink },
            .stroke = .{ .width = 2, .join = .round, .cap = .round },
            .transform = .{ .a = s, .d = s, .e = mid.x - 7.5 * s, .f = mid.y - 7.5 * s },
        } });
    }
    if (shown) {
        const left: u32 = @intCast(step_ms - @mod(f.time_ms, step_ms));
        f.redraw_in = @min(f.redraw_in orelse left, left);
    }
    const width = r / 4; // AdwSpinner: 2 px for 16 px
    const ring = r - width / 2;
    try circle(f, mid, ring, width, .{ .r = ink.r, .g = ink.g, .b = ink.b, .a = @intFromFloat(@round(@as(f32, @floatFromInt(ink.a)) * 0.15)) });
    // AdwSpinnerPaintable: the arc's ends lead and trail a base angle
    // that turns once every 1.2 s; it loops after 53 turns.
    const turns: f64 = @floatFromInt(@mod(f.time_ms, spin_ms * 53));
    const base: f32 = @floatCast(turns / spin_ms * 2 * std.math.pi);
    const start_angle = std.math.pi * 0.35;
    try arc(f, mid, ring, base + arcEnd(base) + start_angle, base + arcStart(base) + start_angle, width, ink);
}

/// A spinner's step and turn, a bar's pass, in ms.
// A spinner a few dozen pixels across moves at most ~4 px a step at 30
// Hz, smooth to the eye (GTK 3's spinner stepped 12 times a turn), at
// half the frames of 60 Hz; on one grid, several spinners wake once. A
// bar's block travels its width a second: stepped, it would judder, so
// it asks for every screen frame.
const step_ms = 33;
const spin_ms = 1200;
const pass_ms = 1000;

// AdwSpinnerPaintable's arc, in radians of the base angle: idle, extend
// (the start leads), contract (the end catches up), overlapping.
// https://gitlab.gnome.org/GNOME/libadwaita/-/blob/main/src/adw-spinner-paintable.c
const min_arc = std.math.pi * 0.015;
const max_arc = std.math.pi * 0.9;
const idle_distance = std.math.pi * 0.9;
const overlap_distance = std.math.pi * 0.7;
const extend_distance = std.math.pi * 1.1;
const contract_distance = std.math.pi * 1.35;
const cycle = idle_distance + extend_distance + contract_distance - overlap_distance;

fn arcStart(angle: f32) f32 {
    const a = @mod(angle, cycle);
    const t = if (a > extend_distance) 1 else easeInOutSine(a / extend_distance);
    return std.math.lerp(min_arc, max_arc, t) - a * max_arc / cycle;
}

fn arcEnd(angle: f32) f32 {
    const a = @mod(angle, cycle);
    const t = if (a < extend_distance - overlap_distance) 0 else if (a > cycle - idle_distance) 1 else easeInOutSine((a - extend_distance + overlap_distance) / contract_distance);
    return std.math.lerp(0, max_arc - min_arc, t) - a * max_arc / cycle;
}

fn easeInOutSine(t: f32) f32 {
    return -(@cos(std.math.pi * t) - 1) / 2;
}

const hourglass = [_]path.Segment{
    .{ .move = .{ .x = 11, .y = 1 } },                                                                                                .{ .line = .{ .x = 11, .y = 4 } },
    .{ .cubic = .{ .c1 = .{ .x = 11, .y = 4.62474 }, .c2 = .{ .x = 10.6878, .y = 5.20815 }, .to = .{ .x = 10.1679, .y = 5.5547 } } }, .{ .line = .{ .x = 8, .y = 7 } },
    .{ .line = .{ .x = 8, .y = 8 } },                                                                                                 .{ .line = .{ .x = 10.1679, .y = 9.4453 } },
    .{ .cubic = .{ .c1 = .{ .x = 10.6878, .y = 9.79185 }, .c2 = .{ .x = 11, .y = 10.3753 }, .to = .{ .x = 11, .y = 11 } } },          .{ .line = .{ .x = 11, .y = 14 } },
    .{ .move = .{ .x = 4, .y = 1 } },                                                                                                 .{ .line = .{ .x = 4, .y = 4 } },
    .{ .cubic = .{ .c1 = .{ .x = 4, .y = 4.62474 }, .c2 = .{ .x = 4.31223, .y = 5.20815 }, .to = .{ .x = 4.83205, .y = 5.5547 } } },  .{ .line = .{ .x = 7, .y = 7 } },
    .{ .line = .{ .x = 7, .y = 8 } },                                                                                                 .{ .line = .{ .x = 4.83205, .y = 9.4453 } },
    .{ .cubic = .{ .c1 = .{ .x = 4.31223, .y = 9.79185 }, .c2 = .{ .x = 4, .y = 10.3753 }, .to = .{ .x = 4, .y = 11 } } },            .{ .line = .{ .x = 4, .y = 14 } },
    .{ .move = .{ .x = 2, .y = 14 } },                                                                                                .{ .line = .{ .x = 13, .y = 14 } },
    .{ .move = .{ .x = 2, .y = 1 } },                                                                                                 .{ .line = .{ .x = 13, .y = 1 } },
};

fn describeValue(f: *Ui.Frame, rect: Rect, v: f32, opts: ProgressOptions) error{OutOfMemory}!void {
    const percent: u8 = @intFromFloat(@round(v * 100));
    const value = if (opts.value_text.len > 0) opts.value_text else try std.fmt.allocPrint(f.arena, "{d}%", .{percent});
    try f.describe(.{ .role = .progressbar, .label = opts.label, .value = value, .bounds = rect, .range = .{ .min = 0, .max = 100, .value = 100 * v } });
}

fn center(rect: Rect) DrawList.Point {
    return .{ .x = @round(rect.x + rect.w / 2), .y = @round(rect.y + rect.h / 2) };
}

fn circle(f: *Ui.Frame, mid: DrawList.Point, r: f32, width: f32, color: @import("../render/color.zig").Color) error{OutOfMemory}!void {
    var b: path.Builder = .init(f.arena);
    try b.ellipse(mid, r, r);
    try f.add(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = color }, .stroke = .{ .width = width } } });
}

/// An arc clockwise on screen from angle `from` to `to` (radians, 0 at
/// the right), with round ends.
fn arc(f: *Ui.Frame, mid: DrawList.Point, r: f32, from: f32, to: f32, width: f32, color: @import("../render/color.zig").Color) error{OutOfMemory}!void {
    var b: path.Builder = .init(f.arena);
    try b.moveTo(.{ .x = mid.x + r * @cos(from), .y = mid.y + r * @sin(from) });
    try b.arcTo(r, r, 0, to - from > std.math.pi, true, .{ .x = mid.x + r * @cos(to), .y = mid.y + r * @sin(to) });
    try f.add(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = color }, .stroke = .{ .width = width, .cap = .round } } });
}

fn clamp(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");

const at: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 20 };

/// The accent rects in `f`'s list: a bar's fill or block.
fn accentRect(f: *const Ui.Frame) ?Rect {
    var out: ?Rect = null;
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, f.theme.colors.accent)) {
        out = cmd.rect.rect;
    };
    return out;
}

fn paths(f: *const Ui.Frame) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| n += @intFromBool(c == .path);
    return n;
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
        try testing.expectApproxEqAbs(c[1], accentRect(&f).?.w, 0.01);
        try testing.expect(!f.redraw and f.redraw_in == null);
    }
}

test "an indeterminate bar: a progressbar with no value, its region busy; a block goes back and forth" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const region = Id.of(.none, @src(), 0);
    // At 0 ms the block is at the left, at 1000 at the right, then back.
    for ([_]struct { i64, f32 }{ .{ 0, 0 }, .{ 500, 0.5 }, .{ 1000, 1 }, .{ 1500, 0.5 }, .{ 2000, 0 } }) |c| {
        t.ui.clock_ms = c[0];
        var f = try t.frame(200, 100, 1);
        try f.beginNode(.{ .id = region, .role = .group, .label = "Results", .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 } });
        try progress(&f, at, null, .{ .label = "Searching", .busy = region });
        f.endNode();
        const n = f.semantics.nodes.items;
        try testing.expect(n[0].state.busy);
        try testing.expectEqual(.progressbar, n[1].role);
        try testing.expectEqualStrings("Searching", n[1].label);
        try testing.expectEqualStrings("", n[1].value);
        try testing.expectEqual(null, n[1].range);
        const block = accentRect(&f).?;
        try testing.expectApproxEqAbs(at.w / 5, block.w, 0.01);
        try testing.expectApproxEqAbs(at.x + (at.w - block.w) * c[1], block.x, 0.01);
        try testing.expect(f.redraw); // every frame while it moves
    }
    // Determinate, the region isn't marked.
    var f = try t.frame(200, 100, 1);
    try f.beginNode(.{ .id = region, .role = .group, .bounds = at });
    try progress(&f, at, 0.5, .{ .busy = region });
    f.endNode();
    try testing.expect(!f.semantics.nodes.items[0].state.busy);
}

test "under reduced motion an indeterminate bar is still: its block in the middle, no frames asked" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    for ([_]i64{ 0, 300, 1000 }) |ms| {
        t.ui.clock_ms = ms;
        var f = try t.frame(200, 100, 1);
        try progress(&f, at, null, .{});
        const block = accentRect(&f).?;
        try testing.expectApproxEqAbs(at.x + (at.w - block.w) / 2, block.x, 0.01);
        try testing.expect(!f.redraw and f.redraw_in == null);
    }
}

test "a spinner: a busy progressbar with no value; a track and an arc that turns; a frame about every 33 ms" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const region = Id.of(.none, @src(), 0);
    var first: ?u64 = null;
    for ([_]i64{ 1000, 1300 }) |ms| {
        t.ui.clock_ms = ms;
        var f = try t.frame(200, 100, 1);
        try f.beginNode(.{ .id = region, .role = .group, .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 } });
        try spinner(&f, .{ .x = 10, .y = 10, .w = 32, .h = 32 }, .{ .label = "Loading", .busy = region });
        f.endNode();
        const n = f.semantics.nodes.items;
        try testing.expect(n[0].state.busy);
        try testing.expectEqual(.progressbar, n[1].role);
        try testing.expect(n[1].state.busy);
        try testing.expectEqualStrings("Loading", n[1].label);
        try testing.expectEqualStrings("", n[1].value);
        try testing.expectEqual(null, n[1].range);
        try testing.expectEqual(2, paths(&f));
        // To the next step of the 33 ms grid: shared by every spinner.
        try testing.expectEqual(@as(u32, @intCast(33 - @mod(ms, 33))), f.redraw_in.?);
        try testing.expect(!f.redraw);
        // The arc (the last path) moved.
        var last: path.Path = undefined;
        for (f.list.commands.items) |c| if (c == .path) {
            last = c.path;
        };
        const h = path.hash(last);
        if (first) |was| try testing.expect(was != h) else first = h;
    }
}

test "under reduced motion a spinner is a still hourglass, as GTK's spinner, and asks for no frames" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var first: ?u64 = null;
    for ([_]i64{ 0, 450 }) |ms| {
        t.ui.clock_ms = ms;
        var f = try t.frame(200, 100, 1);
        try spinner(&f, .{ .x = 10, .y = 10, .w = 32, .h = 32 }, .{});
        try testing.expect(f.semantics.nodes.items[0].state.busy);
        try testing.expectEqual(1, paths(&f));
        try testing.expect(!f.redraw and f.redraw_in == null);
        const h = path.hash(t_ui.first(&f, .path).?);
        if (first) |was| try testing.expectEqual(was, h) else first = h;
    }
}

test "spinners and bars off the screen or clipped away ask for no frames; nor once they aren't built" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    try spinner(&f, .{ .x = 300, .y = 10, .w = 32, .h = 32 }, .{});
    try progress(&f, .{ .x = 10, .y = -50, .w = 100, .h = 8 }, null, .{});
    try f.add(.{ .push_clip = .{ .x = 0, .y = 0, .w = 50, .h = 50 } });
    try spinner(&f, .{ .x = 60, .y = 10, .w = 32, .h = 32 }, .{});
    try progress(&f, .{ .x = 60, .y = 10, .w = 100, .h = 8 }, null, .{});
    try f.add(.pop_clip);
    try spinner(&f, .{ .x = 10, .y = 10, .w = 0, .h = 32 }, .{});
    try testing.expect(!f.redraw and f.redraw_in == null);
    // Shown, then not built.
    f = try t.frame(200, 100, 1);
    try spinner(&f, .{ .x = 10, .y = 10, .w = 32, .h = 32 }, .{});
    try progress(&f, at, null, .{});
    try testing.expect(f.redraw and f.redraw_in != null);
    f = try t.frame(200, 100, 1);
    try testing.expect(!f.redraw and f.redraw_in == null);
}

test "a spinner under run: frames on the 33 ms grid while built, then the window idles" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 40, 40, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const App = struct {
        frames: usize = 0,
        last_ms: i64 = 0,
        gaps_ok: bool = true,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            app.frames += 1;
            if (app.frames > 1 and f.time_ms - app.last_ms < 30) app.gaps_ok = false;
            app.last_ms = f.time_ms;
            if (app.frames <= 10) try spinner(f, .{ .x = 4, .y = 4, .w = 32, .h = 32 }, .{});
        }
    };
    var app: App = .{};
    w.advance(10_000);
    try ui.run(testing.io, &w, &app, App.build);
    // Ten spinner frames, then one without that asks for nothing: run
    // ends when the window's time runs out, not frame by frame.
    try testing.expect(app.frames >= 11 and app.frames <= 13);
    try testing.expect(app.gaps_ok);
}

test "a progress ring: a progressbar with its range; a track and an arc from the top" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const ring: Rect = .{ .x = 10, .y = 10, .w = 32, .h = 32 };
    for ([_]struct { f32, []const u8, usize }{ .{ 0.42, "42%", 2 }, .{ 0, "0%", 1 }, .{ std.math.nan(f32), "0%", 1 }, .{ 1, "100%", 2 }, .{ 7, "100%", 2 } }) |c| {
        var f = try t.frame(200, 100, 1);
        try progressRing(&f, ring, c[0], .{ .label = "Upload" });
        const n = f.semantics.nodes.items[0];
        try testing.expectEqual(.progressbar, n.role);
        try testing.expectEqualStrings("Upload", n.label);
        try testing.expectEqualStrings(c[1], n.value);
        try testing.expectEqual(@as(f32, 100), n.range.?.max);
        try testing.expectEqual(c[2], paths(&f));
        try testing.expect(!f.redraw and f.redraw_in == null);
    }
}

test "value text: read in place of the percent, the range kept; an indeterminate bar's or a spinner's is its value" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const ring: Rect = .{ .x = 10, .y = 10, .w = 32, .h = 32 };
    var f = try t.frame(200, 100, 1);
    try progress(&f, at, 0.32, .{ .label = "Downloading", .value_text = "3.2 MB of 10 MB" });
    try progressRing(&f, ring, 0.32, .{ .label = "Upload", .value_text = "3.2 MB of 10 MB" });
    try progress(&f, at, null, .{ .label = "Downloading", .value_text = "3.2 MB received" });
    try spinner(&f, ring, .{ .label = "Loading", .value_text = "12 files" });
    const n = f.semantics.nodes.items;
    for (n[0..2]) |bar| {
        try testing.expectEqualStrings("3.2 MB of 10 MB", bar.value);
        try testing.expectApproxEqAbs(@as(f64, 32), bar.range.?.value, 0.001);
    }
    try testing.expectEqualStrings("Downloading", n[0].label);
    try testing.expectEqualStrings("3.2 MB received", n[2].value);
    try testing.expectEqual(null, n[2].range);
    try testing.expectEqualStrings("Downloading", n[2].label);
    try testing.expectEqualStrings("12 files", n[3].value);
    try testing.expectEqual(null, n[3].range);
    // Empty is none: the percent.
    try progress(&f, at, 0.5, .{ .value_text = "" });
    try testing.expectEqualStrings("50%", f.semantics.nodes.items[4].value);
}

test "out of memory building a spinner, a ring or a bar comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            for ([_]?bool{ null, true }) |reduced| {
                ui.reduced_motion = reduced;
                var f = try ui.begin(200, 100, 1);
                try spinner(&f, .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .{ .label = "Loading" });
                try progressRing(&f, .{ .x = 40, .y = 0, .w = 32, .h = 32 }, 0.6, .{});
                try progress(&f, .{ .x = 80, .y = 0, .w = 100, .h = 8 }, null, .{});
                try f.end();
            }
        }
    }.run, .{});
}

test "golden: spinners, an indeterminate bar and rings at a fixed time, dark, light and under reduced motion" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    inline for (.{ "progress_dark", "progress_light", "progress_reduced_motion" }, 0..) |name, k| {
        t.ui.theme = if (k == 1) Theme.light else Theme.dark;
        t.ui.reduced_motion = k == 2;
        t.ui.clock_ms = 700;
        var f = try t.frame(200, 64, 1);
        try spinner(&f, .{ .x = 8, .y = 8, .w = 16, .h = 16 }, .{});
        try spinner(&f, .{ .x = 32, .y = 8, .w = 32, .h = 32 }, .{});
        try progressRing(&f, .{ .x = 72, .y = 8, .w = 32, .h = 32 }, 0.42, .{});
        try progressRing(&f, .{ .x = 112, .y = 8, .w = 32, .h = 32 }, 0.9, .{});
        try progress(&f, .{ .x = 8, .y = 50, .w = 184, .h = 6 }, null, .{});
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#499: a spinner in the clip and in the window, but not where they meet, asks for no frames" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    try f.add(.{ .push_clip = .{ .x = -40, .y = 0, .w = 30, .h = 50 } });
    try spinner(&f, .{ .x = -40, .y = 10, .w = 60, .h = 32 }, .{});
    try progress(&f, .{ .x = -40, .y = 10, .w = 60, .h = 8 }, null, .{});
    try f.add(.pop_clip);
    try testing.expect(!f.redraw and f.redraw_in == null);
}
