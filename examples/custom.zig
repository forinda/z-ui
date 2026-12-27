// SPDX-License-Identifier: MIT

//! Widgets of an app's own, built from scratch (#1041): a knob, a color
//! wheel and a bar chart.
//! The custom widgets guide walks through it
//! (https://zui.forinda.org/guide/custom-widgets).
//!
//! A widget is a function that draws into a rect, the kit's as well as
//! this one: an id from the call site, `interact` for the pointer and
//! the keys, a semantic node for screen readers, drawing into the frame's
//! draw list in the theme's colors. `knob` is a control; `colorWheel`
//! picks a color from a disc of pixels it makes, as paint programs do;
//! `bars`, a bar chart, is data drawn. Each is placed on a screen by the
//! builder's `custom` node.
//!
//! Its keys follow WAI-ARIA's slider
//! (https://www.w3.org/WAI/ARIA/apg/patterns/slider/): arrows a step,
//! Page Up/Down ten, Home/End the ends. A drag up or right turns it up;
//! so does the wheel.
//!
//! `zig build custom` runs it (Linux, Wayland or X11).

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const Rect = zui.DrawList.Rect;

pub const std_options: std.Options = .{ .log_level = .info };

/// The knob's state between frames, kept by zui per widget id: where a
/// drag began and the value then.
const Drag = struct {
    y: f32 = 0,
    x: f32 = 0,
    from: f32 = 0,
    /// Pressed and not yet known to be let go: the frame that hears the
    /// release still takes the pointer's last place.
    held: bool = false,
};

/// The knob's sweep: 270°, from the bottom left round to the bottom
/// right, as on a hardware dial. Angles in radians, 0 straight up,
/// clockwise.
const sweep: f32 = std.math.pi * 1.5;

/// A knob in `rect` (drawn as the largest circle inside it) turning
/// `value` between `min` and `max` by `step`, its stops counted from
/// `min`. Returns true when the value changed. `name` labels it for
/// screen readers; `key` tells apart knobs made by one line (a loop).
pub fn knob(f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, key: u64, rect: Rect, name: []const u8, value: *f32, min: f32, max: f32, step: f32) !bool {
    // 1. An id: the same call gives the same id every frame, so state,
    // focus and animations stay with the widget.
    const id = f.id(src, key);

    // 2. Input: the regions widgets ask for this frame are hit by the
    // next frame's events; `interact` says what this one heard.
    const i = try f.interact(id, rect, .{ .click = true, .focus = true, .scroll = true });

    const old = value.*;
    var v = std.math.clamp(old, min, max);
    // Each change lands on a stop and inside the range at once, so two
    // keys in one frame do what they would in two.
    const stop = struct {
        fn at(x: f32, lo: f32, hi: f32, by: f32) f32 {
            return std.math.clamp(lo + @round((x - lo) / by) * by, lo, hi);
        }
    }.at;
    const drag = try f.state(Drag, id);
    // A press starts a drag; while held, the pointer's way from it
    // turns the knob: 200 logical px from end to end. A press, a move
    // and a release in one frame land where the pointer was let go.
    if (i.pressed) drag.* = .{ .x = i.pressed_at.x, .y = i.pressed_at.y, .from = v, .held = true };
    if (drag.held) {
        if (f.pointer) |p| {
            const moved = (p.x - drag.x) - (p.y - drag.y);
            v = stop(drag.from + moved / (200 * f.scale) * (max - min), min, max, step);
        }
        if (!i.active) drag.held = false;
    }
    // The wheel over it, a step a notch (pixels for a touchpad).
    for (try f.scrolled(id)) |s| {
        v = stop(v - if (s.steps_y != 0) s.steps_y * step else s.y / (20 * f.scale) * step, min, max, step);
    }
    // Keys sent to it: only while it has the focus, in the order typed.
    // Home and End go to the ends themselves, a stop or not.
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and w.sentTo(f, n, id, i)) {
        v = switch (e.key.sym) {
            .right, .up => stop(v + step, min, max, step),
            .left, .down => stop(v - step, min, max, step),
            .page_up => stop(v + 10 * step, min, max, step),
            .page_down => stop(v - 10 * step, min, max, step),
            .home => min,
            .end => max,
            else => continue,
        };
    };
    // A screen reader setting the value.
    if (f.requestedValue(id)) |want| v = stop(@floatCast(want), min, max, step);
    if (v != old) value.* = v;

    // 3. What it is to screen readers: a slider, with its range.
    try f.describe(.{
        .id = id,
        .role = .slider,
        .label = name,
        .value = try std.fmt.allocPrint(f.arena, "{d}", .{v}),
        .bounds = rect,
        .range = .{ .min = min, .max = max, .value = v, .step = step },
    });

    // 4. Drawing, in pixels (logical sizes times `f.scale`) and the
    // theme's colors, so dark, light and high contrast all read.
    const c = f.theme.colors;
    const side = @min(rect.w, rect.h);
    const face: Rect = .{ .x = rect.x + (rect.w - side) / 2, .y = rect.y + (rect.h - side) / 2, .w = side, .h = side };
    const cx = face.x + side / 2;
    const cy = face.y + side / 2;
    const thick = @round(4 * f.scale);
    const arc_r = side / 2 - thick / 2;
    // The track, then the part turned so far in the accent.
    const t = if (max > min) (v - min) / (max - min) else 0;
    try arc(f, cx, cy, arc_r, 0, 1, thick, c.control);
    try arc(f, cx, cy, arc_r, 0, t, thick, c.accent);
    // The dial: the theme's control color, fading to its hover color
    // under the pointer.
    const dial: Rect = .{ .x = face.x + 2 * thick, .y = face.y + 2 * thick, .w = side - 4 * thick, .h = side - 4 * thick };
    try w.ellipse(f, dial, .{ .fill = .{ .solid = try w.hoverFill(f, id, i) }, .border = .{ .color = c.border } });
    // Its pointer, from the middle toward the value.
    const a = angleAt(t);
    const in_r = dial.w / 2 - thick;
    try f.draw(.{ .line = .{
        .from = .{ .x = cx + @sin(a) * in_r * 0.3, .y = cy - @cos(a) * in_r * 0.3 },
        .to = .{ .x = cx + @sin(a) * in_r, .y = cy - @cos(a) * in_r },
        .width = thick,
        .color = c.text,
    } });
    // 5. The focus ring, once the keyboard is in use.
    if (i.focused) try w.focusRing(f, face, side / 2);
    return v != old;
}

/// The angle of `t` (0..1) along the sweep.
fn angleAt(t: f32) f32 {
    return -sweep / 2 + t * sweep;
}

/// A stroked arc from `t0` to `t1` along the sweep, as short lines in
/// the frame's arena (the list borrows them until it's drawn).
fn arc(f: *zui.Ui.Frame, cx: f32, cy: f32, r: f32, t0: f32, t1: f32, width: f32, color: zui.Color) !void {
    if (t1 <= t0) return;
    const n: usize = @max(2, @as(usize, @intFromFloat(@ceil((t1 - t0) * 48))));
    const segs = try f.arena.alloc(zui.path.Segment, n + 1);
    for (segs, 0..) |*s, k| {
        const a = angleAt(t0 + (t1 - t0) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n)));
        const p: zui.path.Point = .{ .x = cx + @sin(a) * r, .y = cy - @cos(a) * r };
        s.* = if (k == 0) .{ .move = p } else .{ .line = p };
    }
    try f.draw(.{ .path = .{ .segments = segs, .paint = .{ .solid = color }, .stroke = .{ .width = width, .cap = .round, .join = .round } } });
}

/// A color wheel in `rect` (the largest circle inside it), as in paint
/// programs: hue round the ring (red at the top, clockwise), saturation
/// from the grey middle out to the edge, at full brightness. A press or
/// drag picks the color under the pointer; focused, Left and Right turn
/// the hue 5° (Page Up/Down 30°), Up and Down move the saturation 5%.
/// Returns true when `hsv` changed (its `v` is left alone). `key` as for
/// `knob`.
///
/// The disc is pixels the widget makes itself, one per screen pixel,
/// handed to the draw list as an image.
pub fn colorWheel(f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, key: u64, rect: Rect, name: []const u8, hsv: *zui.Hsv) !bool {
    const id = f.id(src, key);
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });
    const side = @floor(@min(rect.w, rect.h));
    const face: Rect = .{ .x = @round(rect.x + (rect.w - side) / 2), .y = @round(rect.y + (rect.h - side) / 2), .w = side, .h = side };
    const radius = side / 2;
    const cx = face.x + radius;
    const cy = face.y + radius;

    const old = hsv.*;
    var h = old.h;
    var sat = old.s;
    // The pointer, from a press until the frame that hears its release:
    // its angle is the hue, its distance from the middle the saturation.
    // A press, a move and a release in one frame pick where it was let go.
    const held = try f.state(bool, id);
    if (i.pressed) held.* = true;
    var at: ?zui.Event.Point = null;
    if (held.*) {
        at = f.pointer orelse i.pressed_at;
        if (!i.active) held.* = false;
    }
    if (at) |p| {
        const dx = p.x - cx;
        const dy = p.y - cy;
        h = @mod(std.math.radiansToDegrees(std.math.atan2(dx, -dy)), 360);
        sat = @min(1, @sqrt(dx * dx + dy * dy) / radius);
    }
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and w.sentTo(f, n, id, i)) {
        switch (e.key.sym) {
            .right => h += 5,
            .left => h -= 5,
            .page_up => h += 30,
            .page_down => h -= 30,
            .up => sat = @min(1, sat + 0.05),
            .down => sat = @max(0, sat - 0.05),
            else => continue,
        }
    };
    // A screen reader sets the hue, the value the node carries.
    if (f.requestedValue(id)) |want| h = @floatCast(want);
    h = @mod(@round(h), 360);
    sat = std.math.clamp(@round(sat * 100) / 100, 0, 1);
    const changed = h != old.h or sat != old.s;
    if (changed) {
        hsv.h = h;
        hsv.s = sat;
    }

    // One node: a slider for the hue, its value saying both, as a
    // screen reader reads it.
    try f.describe(.{
        .id = id,
        .role = .slider,
        .label = name,
        .value = try std.fmt.allocPrint(f.arena, "hue {d}°, saturation {d}%", .{ h, @round(sat * 100) }),
        .bounds = face,
        .range = .{ .min = 0, .max = 359, .value = h, .step = 5 },
    });

    // The disc: a pixel each, premultiplied ARGB as the draw list's
    // images are, its edge covered by how much of the pixel is inside.
    const n: usize = @intFromFloat(side);
    if (n == 0) return changed;
    const pixels = try f.arena.alloc(u32, n * n);
    for (0..n) |y| for (0..n) |x| {
        const dx = @as(f32, @floatFromInt(x)) + 0.5 - radius;
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - radius;
        const d = @sqrt(dx * dx + dy * dy);
        const cover = std.math.clamp(radius - d + 0.5, 0, 1);
        const c = zui.Color.fromHsv(.{ .h = std.math.radiansToDegrees(std.math.atan2(dx, -dy)), .s = @min(1, d / radius), .v = 1 }, 255);
        const a: u32 = @intFromFloat(@round(cover * 255));
        const pre = struct {
            fn of(ch: u8, k: f32) u32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(ch)) * k));
            }
        }.of;
        pixels[y * n + x] = a << 24 | pre(c.r, cover) << 16 | pre(c.g, cover) << 8 | pre(c.b, cover);
    };
    try f.draw(.{ .image = .{ .bounds = face, .pixel_width = n, .pixel_height = n, .pixels = pixels } });

    // The pick: a ring in the text color round the color chosen.
    const a = std.math.degreesToRadians(h);
    const px = cx + @sin(a) * sat * radius;
    const py = cy - @cos(a) * sat * radius;
    const r = @round(7 * f.scale);
    const pick: Rect = .{ .x = px - r, .y = py - r, .w = 2 * r, .h = 2 * r };
    try w.ellipse(f, pick, .{ .fill = .{ .solid = zui.Color.fromHsv(.{ .h = h, .s = sat, .v = 1 }, 255) }, .border = .{ .width = 2, .color = f.theme.colors.text } });
    if (i.focused) try w.focusRing(f, face, radius);
    return changed;
}

/// A bar chart in `rect` of `values` (0 or more) named by `days`, drawn
/// to scale with the largest: data drawn, not a control. The bar under
/// the pointer lights up and shows its value. To a screen reader it is
/// one picture, `name`, described by every value. `key` as for `knob`.
pub fn bars(f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, key: u64, rect: Rect, name: []const u8, values: []const f32, days: []const []const u8) !void {
    const id = f.id(src, key);
    // Hover alone: a click does nothing here, but asking for clicks is
    // what makes a region hear the pointer.
    const i = try f.interact(id, rect, .{ .click = true });
    var words: std.ArrayList(u8) = .empty;
    for (values, days, 0..) |v, d, k| try words.print(f.arena, "{s}{s} {d}", .{ if (k > 0) ", " else "", d, v });
    try f.describe(.{ .id = id, .role = .image, .label = name, .bounds = rect });
    try f.describeBy(id, words.items);

    const c = f.theme.colors;
    var top: f32 = 0;
    for (values) |v| top = @max(top, v);
    if (values.len == 0 or top <= 0) return;
    const line_h = @round(f.theme.text_sizes.caption * 1.5 * f.scale);
    const gap = @round(6 * f.scale);
    const n: f32 = @floatFromInt(values.len);
    const bar_w = (rect.w - gap * (n - 1)) / n;
    const plot_h = rect.h - 2 * line_h;
    // Which bar the pointer is over, if any.
    const over: ?usize = if (i.hovered) if (f.pointer) |p| @as(?usize, @intFromFloat(std.math.clamp(@floor((p.x - rect.x) / (bar_w + gap)), 0, n - 1))) else null else null;
    for (values, days, 0..) |v, d, k| {
        const x = @round(rect.x + @as(f32, @floatFromInt(k)) * (bar_w + gap));
        const h = @round(plot_h * v / top);
        const y = rect.y + line_h + plot_h - h;
        const lit = over == k;
        try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = @round(bar_w), .h = h }, .color = if (lit) c.text else c.accent, .radius = .all(@round(2 * f.scale)) } });
        try w.label(f, .{ .x = x, .y = rect.y + rect.h - line_h, .w = @round(bar_w), .h = line_h }, d, .{ .role = .caption, .@"align" = .center });
        if (lit) try w.label(f, .{ .x = x - gap, .y = y - line_h, .w = @round(bar_w) + 2 * gap, .h = line_h }, try std.fmt.allocPrint(f.arena, "{d}", .{v}), .{ .role = .caption, .@"align" = .center });
    }
}

/// The app: a volume, shown in words under its knob, a color, and a week of
/// plays as a chart.
pub const App = struct {
    volume: f32 = 40,
    color: zui.Hsv = .{ .h = 210, .s = 0.6, .v = 1 },

    /// A button puts the knob back where it started.
    pub const Msg = enum { reset };

    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .reset => app.volume = 40,
        }
    }

    fn screen(app: *const App, ui: *Ui) void {
        const c = zui.Color.fromHsv(app.color, 255);
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .lg).mount(.{
            ui.row().set(.gap, .xl).mount(.{
                ui.column().set(.gap, .lg).mount(.{
                    ui.label("Volume").set(.role, .heading),
                    // The builder lays the node out and calls `drawKnob`
                    // at its rect; the app's state goes in as the
                    // node's context.
                    ui.custom(@constCast(app), drawKnob).set(.width, .fixed(96)).set(.height, .fixed(96)),
                    ui.label(ui.fmt("{d:.0}%", .{app.volume})),
                    ui.button("Reset").on(.click, .reset),
                }),
                ui.column().set(.gap, .lg).mount(.{
                    ui.label("Color").set(.role, .heading),
                    ui.custom(@constCast(app), drawWheel).set(.width, .fixed(128)).set(.height, .fixed(128)),
                    ui.label(ui.fmt("#{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b })),
                }),
            }),
            ui.label("Plays this week").set(.role, .heading),
            ui.custom({}, drawBars).set(.width, .fixed(280)).set(.height, .fixed(120)),
        });
    }

    fn drawWheel(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        _ = try colorWheel(f, @src(), 0, rect, "Color", &app.color);
    }

    fn drawKnob(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
        _ = try knob(f, @src(), 0, rect, "Volume", &app.volume, 0, 100, 1);
    }

    fn drawBars(_: void, f: *zui.Ui.Frame, rect: Rect) !void {
        const plays = [_]f32{ 3, 5, 2, 8, 6, 9, 4 };
        const days = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
        try bars(f, @src(), 0, rect, "Plays this week", &plays, &days);
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "custom";
        try zui.builder.render(f, app, screen);
    }
};

const Ui = zui.builder.Ui(App);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "custom", null);
    defer window.close();
    var app: App = .{};
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// A run of the app in a window of its own hearing `events`, each
/// run's frames built until nothing more is due.
fn runWith(ui: *zui.Ui, app: *App, events: []const zui.Event) !void {
    var win: zui.headless.Window = try .open(testing.allocator, 400, 420, 1);
    defer win.close();
    for (events) |e| win.inject(e);
    try runOnce(ui, app, &win);
}

/// One headless run of the app in `win`.
fn runOnce(ui: *zui.Ui, app: *App, win: *zui.headless.Window) !void {
    try ui.run(testing.io, win, app, App.build);
}

test "custom: a slider to screen readers, accessible, turned by keys once focused" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};

    var w1: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w1.close();
    try runOnce(&ui, &app, &w1);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w1.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
    const find: zui.testing.Finder = .of(&ui);
    const node = try find.one(.{ .role = .slider, .label = "Volume" });
    try testing.expectEqualStrings("40", node.value);

    // Focused (as a screen reader would), then keys: Up, Page Up, End.
    var w2: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w2.close();
    zui.testing.focus(&ui, node);
    zui.testing.press(&w2, .up, .{});
    zui.testing.press(&w2, .page_up, .{});
    try runOnce(&ui, &app, &w2);
    try testing.expectEqual(51, app.volume);
    var w3: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w3.close();
    zui.testing.press(&w3, .end, .{});
    try runOnce(&ui, &app, &w3);
    try testing.expectEqual(100, app.volume);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .label, .label = "100%" });
}

test "custom: a drag up turns it up, clamped at the end; the wheel steps it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    var w1: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w1.close();
    try runOnce(&ui, &app, &w1);
    const b = (try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Volume" })).bounds;
    const x = b.x + b.w / 2;
    const y = b.y + b.h / 2;

    // Held and 50 px up: a quarter of the way, 40 + 25; then let go.
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = x, .y = y } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } },
        .{ .pointer_motion = .{ .x = x, .y = y - 50 } },
    });
    try testing.expectEqual(65, app.volume);
    try runWith(&ui, &app, &.{.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y - 50 } }});
    try testing.expectEqual(65, app.volume);
    // Another drag far past the top: 100, no further.
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = x, .y = y } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } },
        .{ .pointer_motion = .{ .x = x, .y = y - 500 } },
    });
    try testing.expectEqual(100, app.volume);
    try runWith(&ui, &app, &.{.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y - 500 } }});
    // Two notches down the wheel over it: two steps down.
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = x, .y = y } },
        .{ .scroll = .{ .x = 0, .y = 30, .steps_y = 2, .source = .wheel } },
    });
    try testing.expectEqual(98, app.volume);
}

test "custom: its window and tree as they were drawn, dark and light, at 1x and 2x" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    for ([_]zui.Theme{ .dark, .light }, [_][]const u8{ "custom", "custom_light" }) |theme, name| {
        ui.theme = theme;
        for ([_]f32{ 1, 2 }, [_][]const u8{ "", "_2x" }) |scale, suffix| {
            var win: zui.headless.Window = try .open(gpa, @intFromFloat(400 * scale), @intFromFloat(420 * scale), scale);
            defer win.close();
            try runOnce(&ui, &app, &win);
            var path: [64]u8 = undefined;
            try zui.testing.golden.expectMatchesFile(win.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}{s}.png", .{ name, suffix }));
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try zui.semantics.write(ui.semantics, &out.writer);
            try zui.testing.golden.expectTextMatchesFile(out.written(), try std.fmt.bufPrint(&path, "examples/testdata/{s}{s}.tree.txt", .{ name, suffix }));
            var audit = try zui.testing.audit(gpa, .fromUi(&ui, win.bitmap()));
            defer audit.deinit();
            try audit.expectAccessible(.{});
        }
    }
}

test "custom: the chart is one picture with its values; the bar under the pointer shows its value" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    try runWith(&ui, &app, &.{});
    const chart = try zui.testing.Finder.of(&ui).one(.{ .role = .image, .label = "Plays this week" });
    try testing.expectEqualStrings("Mon 3, Tue 5, Wed 2, Thu 8, Fri 6, Sat 9, Sun 4", chart.description);
    // Over Thursday's bar (the 4th of 7): its value appears above it.
    const b = chart.bounds;
    try runWith(&ui, &app, &.{.{ .pointer_motion = .{ .x = b.x + b.w * 3.5 / 7, .y = b.y + b.h / 2 } }});
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .label, .label = "8" });
}

test "custom: the color wheel picks the hue and saturation under the pointer, and turns by keys" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    try runWith(&ui, &app, &.{});
    const wheel = try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Color" });
    try testing.expectEqualStrings("hue 210°, saturation 60%", wheel.value);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .label, .label = "#66b3ff" });
    // A click straight right of the middle, at the edge: hue 90, full.
    const b = wheel.bounds;
    const x = b.x + b.w - 1;
    const y = b.y + b.h / 2;
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = x, .y = y } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } },
    });
    try testing.expectEqual(90, app.color.h);
    try testing.expect(app.color.s >= 0.97);
    // Focused: Left 5°, Down 5%.
    var w3: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w3.close();
    zui.testing.focus(&ui, wheel);
    zui.testing.press(&w3, .left, .{});
    zui.testing.press(&w3, .down, .{});
    try runOnce(&ui, &app, &w3);
    try testing.expectEqual(85, app.color.h);
    try testing.expectApproxEqAbs(app.color.s, 0.95, 0.031);
}

test "custom: review of #1041: a press, a move and a release in one frame land where the pointer was let go" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{};
    try runWith(&ui, &app, &.{});
    const kb = (try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Volume" })).bounds;
    const wb = (try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Color" })).bounds;
    const kx = kb.x + kb.w / 2;
    const ky = kb.y + kb.h / 2;
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = kx, .y = ky } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = kx, .y = ky } },
        .{ .pointer_motion = .{ .x = kx, .y = ky - 50 } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = kx, .y = ky - 50 } },
    });
    try testing.expectEqual(65, app.volume);
    // The wheel: pressed in the middle, let go at its right edge.
    const cx = wb.x + wb.w / 2;
    const cy = wb.y + wb.h / 2;
    try runWith(&ui, &app, &.{
        .{ .pointer_motion = .{ .x = cx, .y = cy } },
        .{ .pointer_button = .{ .button = .left, .pressed = true, .x = cx, .y = cy } },
        .{ .pointer_motion = .{ .x = wb.x + wb.w - 1, .y = cy } },
        .{ .pointer_button = .{ .button = .left, .pressed = false, .x = wb.x + wb.w - 1, .y = cy } },
    });
    try testing.expectEqual(90, app.color.h);
}

test "custom: review of #1041: each key lands inside the range, so Up then Down at the top is one below it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var app: App = .{ .volume = 100, .color = .{ .h = 0, .s = 1, .v = 1 } };
    try runWith(&ui, &app, &.{});
    const f: zui.testing.Finder = .of(&ui);
    var w2: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w2.close();
    zui.testing.focus(&ui, try f.one(.{ .role = .slider, .label = "Volume" }));
    zui.testing.press(&w2, .up, .{});
    zui.testing.press(&w2, .down, .{});
    try runOnce(&ui, &app, &w2);
    try testing.expectEqual(99, app.volume);
    var w3: zui.headless.Window = try .open(gpa, 400, 420, 1);
    defer w3.close();
    zui.testing.focus(&ui, try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Color" }));
    zui.testing.press(&w3, .up, .{});
    zui.testing.press(&w3, .down, .{});
    try runOnce(&ui, &app, &w3);
    try testing.expectApproxEqAbs(0.95, app.color.s, 0.001);
}

test "custom: review of #1041: a knob's stops count from its minimum; Home and End are its ends" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // A knob of 3 to 11 by 4: stops 3, 7, 11.
    const Odd = struct {
        v: f32 = 3,
        fn build(o: *@This(), f: *zui.Ui.Frame) !void {
            _ = try knob(f, @src(), 0, .{ .x = 10, .y = 10, .w = 80, .h = 80 }, "Odd", &o.v, 3, 11, 4);
        }
    };
    var o: Odd = .{};
    var w1: zui.headless.Window = try .open(gpa, 120, 120, 1);
    defer w1.close();
    try ui.run(testing.io, &w1, &o, Odd.build);
    try testing.expectEqual(3, o.v); // drawn untouched: stays 3
    const node = try zui.testing.Finder.of(&ui).one(.{ .role = .slider, .label = "Odd" });
    var w2: zui.headless.Window = try .open(gpa, 120, 120, 1);
    defer w2.close();
    zui.testing.focus(&ui, node);
    zui.testing.press(&w2, .up, .{});
    try ui.run(testing.io, &w2, &o, Odd.build);
    try testing.expectEqual(7, o.v);
    var w3: zui.headless.Window = try .open(gpa, 120, 120, 1);
    defer w3.close();
    zui.testing.press(&w3, .end, .{});
    try ui.run(testing.io, &w3, &o, Odd.build);
    try testing.expectEqual(11, o.v);
    var w4: zui.headless.Window = try .open(gpa, 120, 120, 1);
    defer w4.close();
    zui.testing.press(&w4, .home, .{});
    try ui.run(testing.io, &w4, &o, Odd.build);
    try testing.expectEqual(3, o.v);
}
