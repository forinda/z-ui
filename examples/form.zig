// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A form laid out on a grid (`zui.layout`, `Style.grid`): a column of
//! labels as wide as the longest one (`fit`), a column of fields taking
//! the rest (`fr(1)`), and a row of buttons spanning both. The window
//! can be any width: the labels keep theirs and the fields stretch.
//!
//! Each field is a `zui.widgets.beginField`/`endField` around its
//! control, its label beside it in the grid's label column. Email is
//! required: sending the form empty shows its error, and from then on
//! the error follows what's typed (`ShowError.when_touched`: never while
//! someone types a first time, as the GNOME HIG asks). The app checks
//! the value; zui shows the message, marks the control invalid and has
//! a screen reader say it.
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
    /// Send was pressed: errors show from then on.
    submitted: bool = false,
    /// How many times the form was sent (with no errors).
    sent: u32 = 0,

    fn deinit(app: *App) void {
        app.name.deinit(app.gpa);
        app.email.deinit(app.gpa);
    }

    fn clear(app: *App) void {
        app.name.clearRetainingCapacity();
        app.email.clearRetainingCapacity();
        app.subscribe = false;
        app.submitted = false;
    }

    /// The app's validation: what's wrong with the email, or null.
    fn emailError(app: *const App) ?[]const u8 {
        if (app.email.items.len == 0) return "Enter an email.";
        if (std.mem.indexOfScalar(u8, app.email.items, '@') == null) return "An email has an @ in it.";
        return null;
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

        // The fields' options: the labels go beside, in the grid's first
        // column (`label_rect`, set once it's laid out).
        const beside: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const name_opts: w.FieldOptions = .{ .label_rect = beside };
        const email_opts: w.FieldOptions = .{
            .label_rect = beside,
            .required = true,
            .hint = "We never share it.",
            .@"error" = app.emailError(),
            .show = .when_touched,
            .submitted = app.submitted,
        };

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
        const labels = [_][]const u8{ "Name", "Email" };
        const opts = [_]w.FieldOptions{ name_opts, email_opts };
        var label_nodes: [labels.len]L.Node = undefined;
        var fields: [labels.len]L.Node = undefined;
        for (labels, opts, &label_nodes, &fields, 0..) |text, o, *ln, *fd, row| {
            ln.* = try l.node(grid, .{ .content = try w.fieldLabelContent(f, text, o), .cell = .{ .row = @intCast(row) } });
            fd.* = try l.node(grid, .{ .content = try w.fieldContent(f, text, try w.fixedContent(f, 0, h), o), .cell = .{ .column = 1, .row = @intCast(row) } });
        }
        const check = try l.node(grid, .{ .height = .fixed(h), .cell = .{ .column = 1, .row = 2 } });
        // Across both columns, the buttons at its end.
        const buttons = try l.node(grid, .{ .gap = gap, .main_align = .end, .cell = .{ .row = 3, .column_span = 2 } });
        const cancel = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        const send = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        // In the window less its title bar, when zui draws one.
        l.solve(f.content);

        var o = name_opts;
        o.label_rect = l.rect(label_nodes[0]);
        const name = try w.beginField(f, @src(), l.rect(fields[0]), "Name", o);
        _ = try w.textInput(f, @src(), name.control, app.gpa, &app.name, .{ .max_len = 100 });
        try w.endField(f, name);
        o = email_opts;
        o.label_rect = l.rect(label_nodes[1]);
        const email = try w.beginField(f, @src(), l.rect(fields[1]), "Email", o);
        _ = try w.textInput(f, @src(), email.control, app.gpa, &app.email, .{ .placeholder = "you@example.org", .max_len = 100 });
        try w.endField(f, email);
        _ = try w.checkbox(f, @src(), l.rect(check), "Send me news", &app.subscribe, .{});
        if (try w.button(f, @src(), l.rect(cancel), "Clear", .{})) app.clear();
        if (try w.button(f, @src(), l.rect(send), "Send", .{ .kind = .primary })) {
            app.submitted = true;
            if (app.emailError() == null) app.sent += 1;
        }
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

test "form: labels fit their column, fields take the rest, the buttons span both; Email is required, its error shown on send" {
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

    // Sending with no email: Email shows its error, is invalid, and the
    // form isn't sent. The error's node is an alert: a screen reader says it.
    var w2: zui.headless.Window = try .open(gpa, 640, 240, 1);
    defer w2.close();
    click(&w2, try find(&ui, .text_input, "Name"));
    w2.inject(.{ .text = .init("Ada") });
    click(&w2, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("Ada", app.name.items);
    try testing.expectEqual(0, app.sent);
    _ = try find(&ui, .alert, "Enter an email.");
    try testing.expect(try invalid(&ui, "Email"));

    // Typing an email (through its label): the error goes in the very
    // frame that shows the typing (run builds a frame that took input
    // again before showing it); then Send sends.
    var w3: zui.headless.Window = try .open(gpa, 640, 240, 1);
    defer w3.close();
    click(&w3, try find(&ui, .label, "Email"));
    w3.inject(.{ .text = .init("ada@example.org") });
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(find(&ui, .alert, "Enter an email.") == error.NotFound);
    try testing.expect(!try invalid(&ui, "Email"));
    var w4: zui.headless.Window = try .open(gpa, 640, 240, 1);
    defer w4.close();
    click(&w4, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(1, app.sent);
}

/// Whether the text field `label` is marked invalid in the last frame.
fn invalid(ui: *const zui.Ui, label: []const u8) !bool {
    for (ui.semantics) |n| if (n.role == .text_input and std.mem.eql(u8, n.label, label)) return n.state.invalid;
    return error.NotFound;
}
