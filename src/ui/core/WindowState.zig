// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A window's size and maximized state, saved in the settings store
//! (`Settings`) and given back at the next launch, so the app opens as
//! the user left it. A helper the app calls, nothing automatic:
//!
//! ```zig
//! if (zui.WindowState.load(&settings)) |ws| try ws.apply(&window); // before the first frame
//! try ui.run(io, &window, &app, build);
//! try zui.WindowState.of(&window).save(&settings);
//! try settings.save();
//! ```
//!
//! The size saved is the one the window comes back to when unmaximized
//! (the restore size), not the maximized size. The position isn't saved:
//! Wayland doesn't let a client place its window
//! (https://wayland.app/protocols/xdg-shell#xdg_toplevel), the compositor
//! does. The values are read defensively: a file is something a person
//! can edit.

const std = @import("std");
const Settings = @import("Settings.zig");
const frame = @import("../platform/frame.zig");

const WindowState = @This();

/// The size to come back to when not maximized, in logical pixels.
width: i32,
height: i32,
maximized: bool = false,

/// The keys used in the store.
// ponytail: fixed keys, one window's state; a key prefix per window when
// several windows come (#230).
pub const width_key = "window.width";
pub const height_key = "window.height";
pub const maximized_key = "window.maximized";

/// The state of `window` (a Wayland or headless window): its restore
/// size and whether it is maximized.
pub fn of(window: anytype) WindowState {
    return .{ .width = window.restore_width, .height = window.restore_height, .maximized = window.state.maximized };
}

/// The state saved in `s`, or null when there is none or its size is
/// unusable (missing, not an integer, 0 or less). Sides over
/// `frame.max_side` are cut to it; a `window.maximized` that isn't a
/// bool is false.
pub fn load(s: *const Settings) ?WindowState {
    return .{
        .width = side(s.getInt(width_key) orelse return null) orelse return null,
        .height = side(s.getInt(height_key) orelse return null) orelse return null,
        .maximized = s.getBool(maximized_key) orelse false,
    };
}

/// A saved side: null if 0 or less, cut to `frame.max_side`.
fn side(n: i64) ?i32 {
    if (n <= 0) return null;
    return @intCast(@min(n, frame.max_side));
}

/// Puts the state in `s`; the app saves the store (`Settings.save`).
pub fn save(ws: WindowState, s: *Settings) Settings.SetError!void {
    try s.setInt(width_key, ws.width);
    try s.setInt(height_key, ws.height);
    try s.setBool(maximized_key, ws.maximized);
}

/// Gives `window` this state: its size (`setSize`), then maximized if
/// it was. Call it after the window opens, before `Ui.run`.
pub fn apply(ws: WindowState, window: anytype) !void {
    try window.setSize(ws.width, ws.height);
    if (ws.maximized) try window.request(.maximize);
}

const testing = std.testing;
const Headless = @import("../platform/headless/Window.zig");

fn store() !Settings {
    return Settings.init(testing.allocator, testing.io, "unused", "settings.toml");
}

test "save and load round trip; maximized keeps the size to come back to" {
    var w = try Headless.open(testing.allocator, 100, 100, 2);
    defer w.close();
    try w.setSize(640, 480);
    try w.request(.maximize);
    try w.resize(3840, 2160, 2); // the compositor's maximized size
    const ws = of(&w);
    try testing.expectEqual(WindowState{ .width = 640, .height = 480, .maximized = true }, ws);

    var s = try store();
    defer s.deinit();
    try ws.save(&s);
    try testing.expectEqual(640, s.getInt(width_key).?);
    // Through the file's text, as the next launch reads it.
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try s.write(&text.writer);
    var back = try store();
    defer back.deinit();
    try back.parse(text.written());
    const loaded = load(&back).?;
    try testing.expectEqual(ws, loaded);

    var next = try Headless.open(testing.allocator, 800, 600, 1);
    defer next.close();
    try loaded.apply(&next);
    try testing.expectEqual(640, next.width);
    try testing.expectEqual(480, next.height);
    try testing.expect(next.state.maximized);
    try testing.expectEqualSlices(frame.Request, &.{.maximize}, next.requests());
}

test "bad saved values: an unusable size is ignored, a huge one cut" {
    const Case = struct { []const u8, ?WindowState };
    for ([_]Case{
        .{ "", null },
        .{ "window.width = 800", null },
        .{ "window.width = 0\nwindow.height = 600", null },
        .{ "window.width = -5\nwindow.height = 600", null },
        .{ "window.width = 800\nwindow.height = -9223372036854775808", null },
        .{ "window.width = \"wide\"\nwindow.height = 600", null },
        .{ "window.width = 800.5\nwindow.height = 600", null },
        .{ "window.width = 9223372036854775807\nwindow.height = 600", .{ .width = frame.max_side, .height = 600 } },
        .{ "window.width = 800\nwindow.height = 600\nwindow.maximized = 3", .{ .width = 800, .height = 600 } },
        .{ "window.width = 800\nwindow.height = 600\nwindow.maximized = true", .{ .width = 800, .height = 600, .maximized = true } },
    }) |c| {
        var s = try store();
        defer s.deinit();
        try s.parse(c[0]);
        testing.expectEqual(c[1], load(&s)) catch |e| {
            std.debug.print("for: {s}\n", .{c[0]});
            return e;
        };
    }
}
