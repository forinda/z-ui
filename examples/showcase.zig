// SPDX-License-Identifier: MIT

//! Styles as data (#957): a screen of zui's own widgets (`showcase.zon`)
//! whose whole look comes from a file, `showcase_styles.zon`, read at
//! run time (`zui.Styles`): cards lifting on hover, gradient buttons
//! with hover, pressed and focus looks, shadows, a tilted button, a
//! disabled one, a segmented control's chosen look, and a frosted panel
//! over a gradient whose text has room between its lines. Its widgets
//! name the styles (`.style_name = "card"`); nothing about the look is
//! in code.
//!
//! In a Debug build the file is read again as it's saved
//! (`zui.LiveStyles`): edit the colors, the window follows. Run it from
//! the repository's root, where its path is.
//!
//! `zig build showcase` runs it (Linux).

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");

/// Info logs shown: the styles file's problems among them.
pub const std_options: std.Options = .{ .log_level = .info };

/// The styles file, built in: what a release build shows.
pub const styles_file = @embedFile("showcase_styles.zon");
/// Where a Debug run reads it again as it changes.
const styles_path = "examples/showcase_styles.zon";

/// The showcase's state: what its screen binds and counts.
pub const App = struct {
    /// The segmented control's choice: Day, Week, Month.
    range: usize = 1,
    /// Times Open was pressed.
    opened: u32 = 0,
    /// Times Explore was pressed.
    explored: u32 = 0,
    /// The styles file followed live, when it is.
    look: ?*zui.LiveStyles = null,

    /// The screen's messages: its two buttons.
    pub const Msg = enum { opened, explored };

    /// Counts a press.
    pub fn update(app: *App, msg: Msg) void {
        switch (msg) {
            .opened => app.opened += 1,
            .explored => app.explored += 1,
        }
    }

    /// The screen (`showcase.zon`), then the live styles file's bar.
    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "showcase";
        try zui.builder.show(f, app, @import("showcase.zon"), .{});
        if (app.look) |l| try l.show(f);
    }
};

/// Opens the window and runs the showcase.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var styles = try zui.Styles.load(gpa, styles_file, null);
    defer styles.deinit();
    ui.styles = &styles;

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "showcase", null);
    defer window.close();

    var app: App = .{};
    var look: zui.LiveStyles = try .init(gpa, styles_path);
    defer look.deinit();
    if (builtin.mode == .debug) app.look = &look;
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// A Ui with the showcase's styles, the bundled sans and reduced
/// motion (no transitions half way).
const Setup = struct {
    ui: zui.Ui,
    styles: zui.Styles,

    fn init(s: *Setup) !void {
        s.ui = zui.Ui.init(testing.allocator);
        s.styles = try zui.Styles.load(testing.allocator, styles_file, null);
        s.ui.styles = &s.styles;
        s.ui.reduced_motion = true;
    }

    fn deinit(s: *Setup) void {
        s.ui.deinit();
        s.styles.deinit();
    }

    fn run(s: *Setup, w: *zui.headless.Window, app: *App) !void {
        try s.ui.run(testing.io, w, app, App.build);
    }
};

fn tree(ui: *const zui.Ui) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try zui.semantics.write(ui.semantics, &out.writer);
    return out.toOwnedSlice();
}

test "showcase: its styles file loads, every style the screen names in it" {
    var s = try zui.Styles.load(testing.allocator, styles_file, null);
    defer s.deinit();
    for ([_][]const u8{ "card", "primary", "tilted", "quiet", "choice", "stage", "frosted" }) |n| {
        if (s.get(n) == null) return error.TestMissingStyle;
    }
    // Nothing in it under its contrast minimum, over either preset.
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(0, try s.audit(&w));
}

test "showcase: its window and tree, dark, light and high contrast, audited" {
    const gpa = testing.allocator;
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    var app: App = .{};
    for ([_]zui.Theme{ .dark, .light, .dark }, [_]bool{ false, false, true }, [_][]const u8{ "showcase", "showcase_light", "showcase_hc" }) |theme, hc, name| {
        s.ui.theme = theme;
        s.ui.high_contrast = hc;
        var w: zui.headless.Window = try .open(gpa, 640, 480, 1);
        defer w.close();
        try s.run(&w, &app);
        var path: [64]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(w.bitmap(), try std.fmt.bufPrint(&path, "examples/testdata/golden/{s}.png", .{name}));
        const t = try tree(&s.ui);
        defer gpa.free(t);
        try zui.testing.golden.expectTextMatchesFile(t, try std.fmt.bufPrint(&path, "examples/testdata/{s}.tree.txt", .{name}));
        var audit = try zui.testing.audit(gpa, .fromUi(&s.ui, w.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
    }
}

test "showcase: a card hovered lifts, drawn anew; a click and a choice reach the app" {
    const gpa = testing.allocator;
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    var app: App = .{};
    var w1: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w1.close();
    try s.run(&w1, &app);
    const find: zui.testing.Finder = .of(&s.ui);
    const card = try find.one(.{ .role = .group, .label = "Ocean" });
    const open = try find.one(.{ .role = .button, .label = "Open" });
    const month = try find.one(.{ .role = .radio, .label = "Month" });
    const before = try gpa.dupe(u32, w1.bitmap().pixels);
    defer gpa.free(before);

    // The pointer over the card's text (not its button): the card lifts.
    var w2: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w2.close();
    w2.inject(.{ .pointer_enter = .{ .x = card.bounds.x + 20, .y = card.bounds.y + card.bounds.h / 2 } });
    try s.run(&w2, &app);
    var moved: usize = 0;
    const width: usize = 640;
    const top: usize = @intFromFloat(@max(0, card.bounds.y - 4));
    const bottom: usize = @intFromFloat(card.bounds.y + card.bounds.h);
    for (top..bottom) |y| for (@intFromFloat(card.bounds.x)..@intFromFloat(card.bounds.x + card.bounds.w)) |x| {
        moved += @intFromBool(before[y * width + x] != w2.bitmap().pixels[y * width + x]);
    };
    try testing.expect(moved > 100);

    // A click on Open, then Month chosen: each once.
    var w3: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w3.close();
    zui.testing.click(&w3, open);
    try s.run(&w3, &app);
    var w4: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w4.close();
    zui.testing.click(&w4, month);
    try s.run(&w4, &app);
    try testing.expectEqual(1, app.opened);
    try testing.expectEqual(0, app.explored);
    try testing.expectEqual(2, app.range);
}

test "showcase: its styles file edited while it runs: the next look draws the new card; a broken save keeps the last good look" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "styles.zon", .data = styles_file });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/styles.zon", .{tmp.sub_path});
    var look: zui.LiveStyles = try .init(gpa, path);
    defer look.deinit();
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    var app: App = .{ .look = &look };
    var w: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w.close();
    try s.run(&w, &app);
    try testing.expect(s.ui.styles == look.current().?);
    const card = look.current().?.get("card").?;
    try testing.expectEqual(zui.Color.hexa(0x89b4fa33), card.background.?.linear.stops[0].color);

    const edited = try std.mem.replaceOwned(u8, gpa, styles_file, "#89b4fa33", "#f5c2e726");
    defer gpa.free(edited);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "styles.zon", .data = edited });
    w.advance(600);
    try s.run(&w, &app);
    try testing.expectEqual(zui.Color.hexa(0xf5c2e726), s.ui.styles.?.get("card").?.background.?.linear.stops[0].color);

    // Saved half way: the look stays, the bar says why once a second
    // look agrees.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "styles.zon", .data = ".{ .styles = .{ .card = .{ .radius = " });
    w.advance(600);
    try s.run(&w, &app);
    try testing.expectEqual(zui.Color.hexa(0xf5c2e726), s.ui.styles.?.get("card").?.background.?.linear.stops[0].color);
    _ = try zui.testing.Finder.of(&s.ui).one(.{ .role = .alert });
}
