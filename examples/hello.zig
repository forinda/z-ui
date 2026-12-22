// SPDX-License-Identifier: MIT

//! The smallest zui app: a window with a line of text and a button that
//! counts its clicks, one under the other (`zui.builder`). The getting
//! started guide walks through it
//! (https://zui.forinda.org/guide/getting-started).
//!
//! `zig build hello` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

/// The app's state, kept across frames. zui is immediate mode: the
/// screen is drawn from it every frame. Public so zui's benchmarks build
/// its frames too.
pub const App = struct {
    clicks: u32 = 0,

    /// What the screen asks for: here, one thing.
    pub const Msg = enum { clicked };

    /// What `hello.zon`, the same screen as a file, leaves to code.
    pub const Slot = enum { text };

    /// Changes the state for a message, after the frame's widgets.
    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .clicked => app.clicks += 1,
        }
    }

    /// The window: a column padded from its edges, the text (a title in
    /// the theme's type scale: bold, larger), then the button, each as
    /// big as its content. Sizes are logical pixels; spacing a theme
    /// step.
    fn screen(app: *const App, ui: *Ui) void {
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .xl).mount(.{
            text(app, ui),
            ui.button("Click me").set(.kind, .primary).on(.click, .clicked),
        });
    }

    /// The text, counting the clicks.
    fn text(app: *const App, ui: *Ui) Ui.Node {
        const words = switch (app.clicks) {
            0 => "Hello from zui.",
            1 => "Clicked once.",
            else => ui.fmt("Clicked {d} times.", .{app.clicks}),
        };
        return ui.label(words).set(.role, .title).node();
    }

    /// Draws a frame: lays the screen out in the window (less its title
    /// bar, when zui draws one), builds its widgets, then sends
    /// `update` what was clicked.
    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "hello";
        try zui.builder.render(f, app, screen);
    }
};

const Ui = zui.builder.Ui(App);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    // Widgets draw text with `ui.faces`: here zui's bundled sans (Inter),
    // with its SemiBold and Bold for headings and titles.
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);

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
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{};

    // A first run, with no input, to see where the button is.
    var w1: zui.headless.Window = try .open(gpa, 400, 200, 1);
    defer w1.close();
    try ui.run(testing.io, &w1, &app, App.build);
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w1.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
    const find: zui.testing.Finder = .of(&ui);
    const button = try find.one(.{ .role = .button, .label = "Click me" });

    // Then a click on it.
    var w2: zui.headless.Window = try .open(gpa, 400, 200, 1);
    defer w2.close();
    zui.testing.click(&w2, button);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(1, app.clicks);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .label, .label = "Clicked once." });
}

test "hello: the text over the button, padded from the window's edges, on the theme's background" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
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

/// The last frame's semantic tree as text, for a golden.
fn tree(ui: *const zui.Ui) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try zui.semantics.write(ui.semantics, &out.writer);
    return out.toOwnedSlice();
}

test "hello: its window and tree as they were drawn, at 1x and 2x (the builder's bar, #848)" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{ .clicks = 3 };
    for ([_]f32{ 1, 2 }, [_][]const u8{ "hello", "hello_2x" }) |scale, name| {
        var w: zui.headless.Window = try .open(gpa, @intFromFloat(400 * scale), @intFromFloat(200 * scale), scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        var path: [64]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(w.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}.png", .{name}));
        const t = try tree(&ui);
        defer gpa.free(t);
        try zui.testing.golden.expectTextMatchesFile(t, try std.fmt.bufPrint(&path, "examples/testdata/{s}.tree.txt", .{name}));
    }
}

test "hello: hello.zon, its screen as a file, draws its window and tree as the chain does (#850)" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = .{ .clicks = 3 };
    const build = struct {
        fn build(a: *App, f: *zui.Ui.Frame) !void {
            f.title = "hello";
            try zui.builder.show(f, a, @import("hello.zon"), .{ .text = App.text });
        }
    }.build;
    for ([_]f32{ 1, 2 }, [_][]const u8{ "hello", "hello_2x" }) |scale, name| {
        var w: zui.headless.Window = try .open(gpa, @intFromFloat(400 * scale), @intFromFloat(200 * scale), scale);
        defer w.close();
        try ui.run(testing.io, &w, &app, build);
        var path: [64]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(w.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}.png", .{name}));
        const t = try tree(&ui);
        defer gpa.free(t);
        try zui.testing.golden.expectTextMatchesFile(t, try std.fmt.bufPrint(&path, "examples/testdata/{s}.tree.txt", .{name}));
        var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
    }
}
