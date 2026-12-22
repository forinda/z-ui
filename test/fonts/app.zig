// SPDX-License-Identifier: MIT

//! #888: an app that sets no fonts, run headless. Built twice by
//! build.zig: with zui's bundled sans (the default), its label draws
//! five glyphs; with `zui_options.bundled_sans` off (the `sans` option
//! false), none, and one warning says why. check.zig then compares
//! the two binaries' sizes: the fonts left out leave the binary.

const std = @import("std");
const zui = @import("zui");
const sans = @import("options").sans;

pub const zui_options: zui.Options = .{ .bundled_sans = sans };

var warnings: usize = 0;

pub const std_options: std.Options = .{ .logFn = log, .log_level = .warn };

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    _ = scope;
    _ = format;
    _ = args;
    if (level == .warn) warnings += 1;
}

const App = struct {
    glyphs: usize = 0,
    fn build(app: *App, f: *zui.Ui.Frame) !void {
        try zui.widgets.label(f, .{ .x = 0, .y = 0, .w = 200, .h = 40 }, "Hello", .{});
        app.glyphs = 0;
        for (f.list.commands.items) |c| if (c == .glyph) {
            app.glyphs += 1;
        };
    }
};

pub fn main(init: std.process.Init) !void {
    var ui = zui.Ui.init(init.gpa);
    defer ui.deinit();
    var app: App = .{};
    for (0..2) |_| {
        var w: zui.headless.Window = try .open(init.gpa, 200, 100, 1);
        defer w.close();
        try ui.run(init.io, &w, &app, App.build);
    }
    const want_glyphs: usize = if (sans) 5 else 0;
    const want_warnings: usize = if (sans) 0 else 1;
    if (app.glyphs != want_glyphs or warnings != want_warnings) {
        std.debug.print("sans {}: {d} glyphs (want {d}), {d} warnings (want {d})\n", .{ sans, app.glyphs, want_glyphs, warnings, want_warnings });
        return error.WrongFonts;
    }
}
