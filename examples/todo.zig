// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A to-do list on zui: a text field to type into, a button and Enter
//! to add, a checkbox per item, and a count in a status bar. Shows the
//! app owning its data (the list, the text being typed) while widgets
//! keep only what they need between frames.
//!
//! `zig build todo` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Item = struct { text: []u8, done: bool = false };

const App = struct {
    gpa: std.mem.Allocator,
    /// What's typed in the field: the app's, edited by `textInput`.
    draft: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Item) = .empty,

    fn deinit(app: *App) void {
        for (app.items.items) |it| app.gpa.free(it.text);
        app.items.deinit(app.gpa);
        app.draft.deinit(app.gpa);
    }

    /// Adds what's typed as an item, unless it's only spaces.
    fn add(app: *App) !void {
        const text = std.mem.trim(u8, app.draft.items, " \t");
        if (text.len == 0) return;
        const owned = try app.gpa.dupe(u8, text);
        errdefer app.gpa.free(owned);
        try app.items.append(app.gpa, .{ .text = owned });
        app.draft.clearRetainingCapacity();
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "todo";
        const w = zui.widgets;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = w.controlHeight(f);
        const button_w = @round(80 * s);
        const status_h = @round(f.theme.text.small * s * 2);
        // The window less its title bar, when zui draws one.
        const c = f.content;
        const bottom = c.y + c.h;
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        // The field and the Add button on the first row; Enter adds too.
        const field: zui.DrawList.Rect = .{ .x = c.x + pad, .y = c.y + pad, .w = @max(0, c.w - 2 * pad - gap - button_w), .h = h };
        const typed = try w.textInput(f, @src(), field, app.gpa, &app.draft, .{ .placeholder = "What needs doing?", .max_len = 200 });
        const pressed = try w.button(f, @src(), .{ .x = field.x + field.w + gap, .y = field.y, .w = button_w, .h = h }, "Add", .{ .kind = .primary });
        if (typed.submitted or pressed) try app.add();

        // One checkbox per item; a key per item tells their IDs apart.
        var y = field.y + h + pad;
        var done: usize = 0;
        for (app.items.items, 0..) |*it, i| {
            if (y + h > bottom - status_h) break; // ponytail: no scrolling; a long list is cut
            _ = try w.checkbox(f, @src(), .{ .x = c.x + pad, .y = y, .w = c.w - 2 * pad, .h = h }, it.text, &it.done, .{ .key = i });
            y += h + gap;
        }
        for (app.items.items) |it| done += @intFromBool(it.done);

        const count = try std.fmt.allocPrint(f.arena, "{d} of {d} done", .{ done, app.items.items.len });
        try w.statusBar(f, .{ .x = c.x, .y = bottom - status_h, .w = c.w, .h = status_h }, &.{count}, &.{});
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const env = init.environ_map;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var window = try zui.wayland.Window.open(gpa, try zui.wayland.Connection.connect(socket), "todo");
    defer window.close();

    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The first node with `role` (and `label`, unless empty) in the last
/// frame's semantic tree.
fn find(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and (label.len == 0 or std.mem.eql(u8, n.label, label))) return n;
    return null;
}

fn click(w: *zui.headless.Window, r: zui.DrawList.Rect) void {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

test "todo: type, add with Enter and the button, check one off" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .gpa = gpa };
    defer app.deinit();

    var w: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const field = (find(&ui, .text_input, "") orelse return error.NoField).bounds;

    // Click the field, type, press Enter.
    var w2: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w2.close();
    click(&w2, field);
    w2.inject(.{ .text = .init("Buy milk") });
    w2.inject(.{ .key = .{ .key = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqual(1, app.items.items.len);
    try testing.expectEqualStrings("Buy milk", app.items.items[0].text);
    try testing.expectEqual(0, app.draft.items.len);

    // Type again and press the button; check the first item.
    const add = (find(&ui, .button, "Add") orelse return error.NoButton).bounds;
    const first = (find(&ui, .checkbox, "Buy milk") orelse return error.NoItem).bounds;
    var w3: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w3.close();
    click(&w3, field);
    w3.inject(.{ .text = .init("Write docs") });
    click(&w3, add);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqual(2, app.items.items.len);
    // One click a frame: zui keeps a single clicked widget per frame.
    var w4: zui.headless.Window = try .open(gpa, 480, 320, 1);
    defer w4.close();
    click(&w4, first);
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expect(app.items.items[0].done and !app.items.items[1].done);
    try testing.expectEqualStrings("1 of 2 done", (find(&ui, .status, "") orelse return error.NoStatus).label);
}
