// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The smallest zui app: a window with a line of text and a button that
//! counts its clicks, one under the other (`zui.layout`). The getting
//! started guide walks through it
//! (https://forinda.github.io/z-ui-website/guide/getting-started).
//!
//! `zig build hello` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

/// The app's state, kept across frames. zui is immediate mode: `build`
/// draws the whole window from it every frame, and widgets report what
/// happened to them (a button returns true on the frame it's pressed).
/// Public so zui's benchmarks build its frames too.
pub const App = struct {
    clicks: u32 = 0,

    /// Draws a frame. Sizes are in pixels: the theme's are logical, so
    /// they're multiplied by `f.scale` (2 on a HiDPI screen).
    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        f.title = "hello";
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        var buf: [64]u8 = undefined;
        const text = switch (app.clicks) {
            0 => "Hello from zui.",
            1 => "Clicked once.",
            else => try std.fmt.bufPrint(&buf, "Clicked {d} times.", .{app.clicks}),
        };

        // A column, padded from the window's edges: the text, then the
        // button, each as big as its content (`labelContent`,
        // `buttonContent`). `solve` places them in `f.content`: the
        // window less its title bar, when zui draws one.
        const pad = f.theme.spacing.xl * f.scale;
        var l: zui.layout.Layout = .init(f.arena);
        const column = try l.node(.none, .{ .dir = .column, .padding = .all(pad), .gap = pad });
        const label = try l.node(column, .{ .content = try w.labelContent(f, text, .{}) });
        const button = try l.node(column, .{ .content = try w.buttonContent(f, "Click me") });
        l.solve(f.content);

        // Then each widget is drawn at its node's rect. `@src()` gives
        // the button a stable identity across frames, so zui can tell
        // it's the one pressed (and keep its hover, focus).
        try w.label(f, l.rect(label), text, .{});
        if (try w.button(f, @src(), l.rect(button), "Click me", .{ .kind = .primary })) app.clicks += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // Widgets draw text with `ui.faces`: here zui's bundled sans (Inter).
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    // The system's window (Wayland on Linux), on the display the
    // environment names.
    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "hello", null);
    defer window.close();

    // Builds a frame whenever something changed, until the window closes.
    var app: App = .{};
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

test "hello: clicking the button counts" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};

    // A first run, with no input, to see where the button is.
    var w1: zui.headless.Window = try .open(gpa, 400, 200, 1);
    defer w1.close();
    try ui.run(testing.io, &w1, &app, App.build);
    const button = for (ui.semantics) |n| {
        if (n.role == .button) break n.bounds;
    } else return error.NoButton;

    // Then a click on it.
    var w2: zui.headless.Window = try .open(gpa, 400, 200, 1);
    defer w2.close();
    const x = button.x + button.w / 2;
    const y = button.y + button.h / 2;
    w2.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w2.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w2.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(1, app.clicks);
    for (ui.semantics) |n| {
        if (n.role == .label) return testing.expectEqualStrings("Clicked once.", n.label);
    }
    return error.NoLabel;
}

test "hello: the text over the button, padded from the window's edges, on the theme's background" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{};
    for ([_]f32{ 1, 2 }) |scale| {
        var w: zui.headless.Window = try .open(gpa, @intFromFloat(400 * scale), @intFromFloat(200 * scale), scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        const label = for (ui.semantics) |n| {
            if (n.role == .label) break n.bounds;
        } else return error.NoLabel;
        const button = for (ui.semantics) |n| {
            if (n.role == .button) break n.bounds;
        } else return error.NoButton;
        // One column, the window's padding around it.
        const pad = zui.Theme.dark.spacing.xl * scale;
        try testing.expectEqual(pad, label.x);
        try testing.expectEqual(pad, label.y);
        try testing.expectEqual(label.x, button.x);
        try testing.expect(button.y >= label.y + label.h);
        // The button as wide as its label needs, not a guess.
        try testing.expect(button.w < 100 * scale);
        // Every pixel drawn: the window's corner is the background.
        const bg = zui.Theme.dark.colors.background;
        try testing.expectEqual(@as(u32, 0xff000000) | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b, w.bitmap().pixels[0]);
    }
}
