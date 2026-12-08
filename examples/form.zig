// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A form laid out on a grid (`zui.layout`, `Style.grid`): a column of
//! labels as wide as the longest one (`fit`), a column of fields taking
//! the rest (`fr(1)`), and a row of buttons spanning both. The window
//! can be any width: the labels keep theirs and the fields stretch.
//!
//! Each field is a `zui.widgets.beginField`/`endField` around its
//! control, its label beside it in the grid's label column. The values
//! are checked by `zui.validate`: Email is required and an email,
//! Password at least 8 characters, and its confirmation required and
//! the same. Errors show once a field is left or the form sent
//! (`ShowError.when_touched`: never while someone types a first time, as
//! the GNOME HIG asks), and from then on follow what's typed. Send checks
//! every field and focuses the first one to fix.
//! zui shows the message, marks the control invalid and has a screen
//! reader say it.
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
    password: std.ArrayList(u8) = .empty,
    confirm: std.ArrayList(u8) = .empty,
    subscribe: bool = false,
    /// Send was pressed: errors show from then on.
    submitted: bool = false,
    /// How many times the form was sent (with no errors).
    sent: u32 = 0,

    fn deinit(app: *App) void {
        for ([_]*std.ArrayList(u8){ &app.name, &app.email, &app.password, &app.confirm }) |t| t.deinit(app.gpa);
    }

    fn clear(app: *App) void {
        for ([_]*std.ArrayList(u8){ &app.name, &app.email, &app.password, &app.confirm }) |t| t.clearRetainingCapacity();
        app.subscribe = false;
        app.submitted = false;
    }

    const V = zui.validate;
    const email_rules = [_]V.Rule{ .required, .maxLen(254), .email };
    const password_rules = [_]V.Rule{ .required, .minLen(8) };

    fn confirmRules(app: *const App) [2]V.Rule {
        return .{ .required, .matches(app.password.items) };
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
        const confirm_rules = app.confirmRules();
        const checked: w.FieldOptions = .{ .label_rect = beside, .required = true, .show = .when_touched, .submitted = app.submitted };
        var email_opts = checked;
        email_opts.hint = "We never share it.";
        email_opts.@"error" = try V.messageOf(f, V.check(app.email.items, &email_rules));
        var password_opts = checked;
        password_opts.hint = "At least 8 characters.";
        password_opts.@"error" = try V.messageOf(f, V.check(app.password.items, &password_rules));
        var confirm_opts = checked;
        confirm_opts.@"error" = try V.messageOf(f, V.check(app.confirm.items, &confirm_rules));

        // Labels fit, fields take the rest; a row a field, then the
        // checkbox under the fields, then the buttons.
        var l: L.Layout = .init(f.arena);
        const grid = try l.node(.none, .{
            .width = .grow,
            .padding = .all(pad),
            .gap = @round(f.theme.spacing.md * s),
            .grid = .{
                .columns = &.{ .fit, .fr(1) },
                .rows = &.{ .fit, .fit, .fit, .fit, .fit, .fit },
                .row_gap = gap,
            },
        });
        const labels = [_][]const u8{ "Name", "Email", "Password", "Confirm password" };
        const opts = [_]w.FieldOptions{ .{ .label_rect = beside }, email_opts, password_opts, confirm_opts };
        var label_nodes: [labels.len]L.Node = undefined;
        var fields: [labels.len]L.Node = undefined;
        for (labels, opts, &label_nodes, &fields, 0..) |text, o, *ln, *fd, row| {
            ln.* = try l.node(grid, .{ .content = try w.fieldLabelContent(f, text, o), .cell = .{ .row = @intCast(row) } });
            fd.* = try l.node(grid, .{ .content = try w.fieldContent(f, text, try w.fixedContent(f, 0, h), o), .cell = .{ .column = 1, .row = @intCast(row) } });
        }
        const check = try l.node(grid, .{ .height = .fixed(h), .cell = .{ .column = 1, .row = 4 } });
        // Across both columns, the buttons at its end.
        const buttons = try l.node(grid, .{ .gap = gap, .main_align = .end, .cell = .{ .row = 5, .column_span = 2 } });
        const cancel = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        const send = try l.node(buttons, .{ .width = .fixed(@round(90 * s)), .height = .fixed(h) });
        // In the window less its title bar, when zui draws one.
        l.solve(f.content);

        // Each field's control, kept for `validate.form` to focus.
        const texts = [_]*std.ArrayList(u8){ &app.name, &app.email, &app.password, &app.confirm };
        var controls: [labels.len]zui.Id = undefined;
        for (labels, opts, texts, fields, label_nodes, &controls, 0..) |text, field_opts, value, fd, ln, *control, k| {
            // Built by one call in a loop: a key tells them apart.
            var o = field_opts;
            o.key = k;
            o.label_rect = l.rect(ln);
            const fld = try w.beginField(f, @src(), l.rect(fd), text, o);
            control.* = (try w.textInput(f, @src(), fld.control, app.gpa, value, .{
                .key = k,
                .max_len = 100,
                .password = value == &app.password or value == &app.confirm,
                .placeholder = if (value == &app.email) "you@example.org" else "",
            })).id;
            try w.endField(f, fld);
        }
        _ = try w.checkbox(f, @src(), l.rect(check), "Send me news", &app.subscribe, .{});
        if (try w.button(f, @src(), l.rect(cancel), "Clear", .{})) app.clear();
        if (try w.button(f, @src(), l.rect(send), "Send", .{ .kind = .primary })) {
            app.submitted = true;
            // Checked again: what was typed this frame came after the
            // rules above were made. The first field to fix gets focus.
            const confirm_now = app.confirmRules();
            const checks = [_]struct { []const u8, []const V.Rule, zui.Id }{
                .{ app.email.items, &email_rules, controls[1] },
                .{ app.password.items, &password_rules, controls[2] },
                .{ app.confirm.items, &confirm_now, controls[3] },
            };
            for (checks) |c| {
                if (V.check(c[0], c[1]) != null) {
                    f.focus(c[2]);
                    break;
                }
            } else app.sent += 1;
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

test "form: labels fit their column, fields take the rest, the buttons span both; errors show on leaving a field and on send, focus goes to the first to fix" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = .{ .gpa = gpa };
    defer app.deinit();

    for ([_]i32{ 400, 640 }) |width| {
        var w: zui.headless.Window = try .open(gpa, width, 360, 1);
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

    // Nothing shows while someone types a first time: "ada" isn't an
    // email yet, but the field wasn't left.
    var w2: zui.headless.Window = try .open(gpa, 640, 360, 1);
    defer w2.close();
    click(&w2, try find(&ui, .text_input, "Email"));
    w2.inject(.{ .text = .init("ada") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(find(&ui, .alert, email_message) == error.NotFound);
    try testing.expect(!try invalid(&ui, .text_input, "Email"));

    // Leaving it (to Password) shows the error: an alert, the control
    // invalid. Password, focused, says nothing yet.
    var w3: zui.headless.Window = try .open(gpa, 640, 360, 1);
    defer w3.close();
    click(&w3, try find(&ui, .password_input, "Password"));
    w3.inject(.{ .text = .init("short") });
    try ui.run(testing.io, &w3, &app, App.build);
    _ = try find(&ui, .alert, email_message);
    try testing.expect(try invalid(&ui, .text_input, "Email"));
    try testing.expect(!try invalid(&ui, .password_input, "Password"));

    // Fixing the email clears its error as it's typed; sending with a
    // short password and no confirmation: not sent, both say why, and
    // the first to fix, Password, has focus.
    var w4: zui.headless.Window = try .open(gpa, 640, 360, 1);
    defer w4.close();
    click(&w4, try find(&ui, .label, "Email"));
    w4.inject(.{ .text = .init("@example.org") });
    click(&w4, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqualStrings("ada@example.org", app.email.items);
    try testing.expectEqual(0, app.sent);
    try testing.expect(find(&ui, .alert, email_message) == error.NotFound);
    _ = try find(&ui, .alert, "At least 8 characters.");
    _ = try find(&ui, .alert, "This is required.");
    try testing.expect(try focused(&ui, .password_input, "Password"));

    // A long enough password, a confirmation that differs: it says so.
    var w5: zui.headless.Window = try .open(gpa, 640, 360, 1);
    defer w5.close();
    w5.inject(.{ .text = .init("-enough") });
    click(&w5, try find(&ui, .password_input, "Confirm password"));
    w5.inject(.{ .text = .init("short") });
    click(&w5, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expectEqual(0, app.sent);
    _ = try find(&ui, .alert, "Doesn't match.");
    try testing.expect(try focused(&ui, .password_input, "Confirm password"));

    // Matching: sent.
    var w6: zui.headless.Window = try .open(gpa, 640, 360, 1);
    defer w6.close();
    w6.inject(.{ .text = .init("-enough") });
    click(&w6, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w6, &app, App.build);
    try testing.expect(find(&ui, .alert, "Doesn't match.") == error.NotFound);
    try testing.expectEqual(1, app.sent);
}

const email_message = "Enter an email address, like name@example.org.";

/// Whether the node `role` `label` is focused in the last frame.
fn focused(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) !bool {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.state.focused;
    return error.NotFound;
}

/// Whether the node `role` `label` is marked invalid in the last frame.
fn invalid(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) !bool {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.state.invalid;
    return error.NotFound;
}
