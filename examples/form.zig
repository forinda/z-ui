// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A form laid out on a grid (`zui.layout`, `Style.grid`): a column of
//! labels as wide as the longest one (`fit`), a column of fields taking
//! the rest (`fr(1)`), and a row of buttons spanning both. The window
//! can be any width: the labels keep theirs and the fields stretch.
//!
//! `zig build form` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const App = struct {
    gpa: std.mem.Allocator,
    name: std.ArrayList(u8) = .empty,
    email: std.ArrayList(u8) = .empty,
    subscribe: bool = false,
    /// How many times the form was sent.
    sent: u32 = 0,

    fn deinit(app: *App) void {
        app.name.deinit(app.gpa);
        app.email.deinit(app.gpa);
    }

    fn clear(app: *App) void {
        app.name.clearRetainingCapacity();
        app.email.clearRetainingCapacity();
        app.subscribe = false;
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "form";
        const w = zui.widgets;
        const L = zui.layout;
        const s = f.scale;
        const pad = @round(f.theme.spacing.lg * s);
        const gap = @round(f.theme.spacing.sm * s);
        const h = w.controlHeight(f);
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        // Labels fit, fields take the rest; a row a field, then the
        // checkbox under the fields, then the buttons.
        var l: L.Layout = .init(f.arena);
        const grid = try l.node(.none, .{
            .width = .grow,
            .padding = .all(pad),
            .gap = @round(f.theme.spacing.md * s),
            .grid = .{
                .columns = &.{ .fit, .fr(1) },
                .rows = &.{ .fit, .fit, .fit, .fit },
                .row_gap = gap,
            },
        });
        // Labels for the two text fields; the checkbox (row 2) has its own.
        const labels = [_][]const u8{ "Name", "Email" };
        var label_nodes: [labels.len]L.Node = undefined;
        for (labels, &label_nodes, 0..) |text, *n, row| n.* = try l.node(grid, .{ .content = try w.labelContent(f, text, .{}), .cell = .{ .row = @intCast(row), .alignment = .center } });
        var fields: [3]L.Node = undefined;
        for (&fields, 0..) |*n, row| n.* = try l.node(grid, .{ .height = .fixed(h), .cell = .{ .column = 1, .row = @intCast(row) } });
        // Across both columns, the buttons at its end.
        const buttons = try l.node(grid, .{ .gap = gap, .main_align = .end, .cell = .{ .row = 3, .column_span = 2 } });
        const cancel = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        const send = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        // In the window less its title bar, when zui draws one.
        l.solve(f.content);

        for (labels, label_nodes) |text, n| try w.label(f, l.rect(n), text, .{});
        _ = try w.textInput(f, @src(), l.rect(fields[0]), app.gpa, &app.name, .{ .label = "Name", .max_len = 100 });
        _ = try w.textInput(f, @src(), l.rect(fields[1]), app.gpa, &app.email, .{ .label = "Email", .placeholder = "you@example.org", .max_len = 100 });
        _ = try w.checkbox(f, @src(), l.rect(fields[2]), "Send me news", &app.subscribe, .{});
        if (try w.button(f, @src(), l.rect(cancel), "Clear", .{})) app.clear();
        if (try w.button(f, @src(), l.rect(send), "Send", .{ .kind = .primary })) app.sent += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "form", null);
    defer window.close();
    try ui.connectDesktop(init.environ_map);

    var app: App = .{ .gpa = gpa };
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The bounds of the first node with `role` and `label` in the last
/// frame's semantic tree.
fn find(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) !zui.DrawList.Rect {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.bounds;
    return error.NotFound;
}

fn click(w: *zui.headless.Window, r: zui.DrawList.Rect) void {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

test "form: labels fit their column, fields take the rest, the buttons span both" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .gpa = gpa };
    defer app.deinit();

    for ([_]i32{ 400, 640 }) |width| {
        var w: zui.headless.Window = try .open(gpa, width, 240, 1);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        const name_label = try find(&ui, .label, "Name");
        const email_label = try find(&ui, .label, "Email");
        const name = try find(&ui, .text_input, "Name");
        const email = try find(&ui, .text_input, "Email");
        const send = try find(&ui, .button, "Send");
        // One column of labels, as wide as "Email"; fields after it, to
        // the padding on the right; labels centred on their field's row.
        try testing.expectEqual(name_label.x, email_label.x);
        try testing.expectEqual(name.x, email.x);
        try testing.expect(name.x >= email_label.x + email_label.w);
        try testing.expectEqual(@as(f32, @floatFromInt(width)) - name_label.x, name.x + name.w);
        try testing.expectApproxEqAbs(name.y + name.h / 2, name_label.y + name_label.h / 2, 1);
        try testing.expect(email.y > name.y);
        // The buttons' row spans both columns: Send ends at the fields' end.
        try testing.expectEqual(name.x + name.w, send.x + send.w);
        try testing.expect(send.y > email.y);
    }

    // Typing a name and sending: the button below the fields takes it.
    const name = try find(&ui, .text_input, "Name");
    const send = try find(&ui, .button, "Send");
    var w2: zui.headless.Window = try .open(gpa, 640, 240, 1);
    defer w2.close();
    click(&w2, name);
    w2.inject(.{ .text = .init("Ada") });
    try ui.run(testing.io, &w2, &app, App.build);
    var w3: zui.headless.Window = try .open(gpa, 640, 240, 1);
    defer w3.close();
    click(&w3, send);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqualStrings("Ada", app.name.items);
    try testing.expectEqual(1, app.sent);
}
