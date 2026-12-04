// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The smallest zui app: a window with a line of text and a button that
//! counts its clicks. The getting started guide walks through it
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
const App = struct {
    clicks: u32 = 0,

    /// Draws a frame. Sizes are in pixels: the theme's are logical, so
    /// they're multiplied by `f.scale` (2 on a HiDPI screen).
    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "hello";
        const pad = f.theme.spacing.xl * f.scale;
        const h = zui.widgets.controlHeight(f);
        // The window less its title bar, when zui draws one.
        const c = f.content;

        var buf: [64]u8 = undefined;
        const text = switch (app.clicks) {
            0 => "Hello from zui.",
            1 => "Clicked once.",
            else => try std.fmt.bufPrint(&buf, "Clicked {d} times.", .{app.clicks}),
        };
        try zui.widgets.label(f, .{ .x = c.x + pad, .y = c.y + pad, .w = c.w - 2 * pad, .h = h }, text, .{});

        // `@src()` gives the button a stable identity across frames, so
        // zui can tell it's the one pressed (and keep its hover, focus).
        const button: zui.DrawList.Rect = .{ .x = c.x + pad, .y = c.y + pad + h + pad / 2, .w = 120 * f.scale, .h = h };
        if (try zui.widgets.button(f, @src(), button, "Click me", .{ .kind = .primary })) app.clicks += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const env = init.environ_map;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // Widgets draw text with `ui.faces`: here zui's bundled sans (Inter).
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    // A Wayland window: the compositor's socket from the environment.
    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var window = try zui.wayland.Window.open(gpa, try zui.wayland.Connection.connect(socket), "hello");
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
