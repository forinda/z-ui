// SPDX-License-Identifier: MIT

//! A form built on zui's form engine (`zui.Form`), its screen a
//! `zui.builder` grid: a column of labels as wide as the longest one
//! (`fit`, each a `formLabel`), a column of fields taking the rest
//! (`fr(1)`, each a `formField` drawn `.beside` its label), the error
//! summary (`formErrors`) and the buttons spanning both.
//!
//! The values are one struct, `Signup`, the form's; rules per path
//! (`F.rule`): Email required and an email, Password at least 8
//! characters, every link's address (`links[].url`) required and a web
//! address. Country is a combobox (`widgets.combobox`): typing filters
//! the countries, Down and Enter (or a click) pick one. A check across fields (`confirmMatches`) says when the
//! confirmation differs from the password. Links are rows, added and
//! removed; each has an id of its own, so its touched state stays with
//! it when a row above goes.
//!
//! Username is checked with a server (`F.asyncRule`, a stand-in
//! answering after 600 ms): once it's left, or 300 ms after the last
//! edit, a spinner in the field meanwhile; a taken name ("ada", "admin",
//! "root") is the field's error. Send pressed while it's being checked
//! sends nothing (the button busy): press it again once it's answered.
//!
//! Errors show once a field is left or the form sent (`Show.blur`:
//! never while someone types a first time, as the GNOME HIG asks), and
//! from then on follow what's typed. Send checks everything, lists the
//! problems at the top (`formErrors`, each a link to its field) and
//! focuses the first field to fix. zui shows the message, marks the
//! control invalid and has a screen reader say it.
//!
//! `zig build form` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Text = std.ArrayList(u8);

/// A link to the person's site or profile: a row of the form.
const Link = struct {
    /// The row's own identity: its fields' `key`.
    id: u64 = 0,
    url: Text = .empty,
};

/// What the form edits.
const Signup = struct {
    name: Text = .empty,
    /// Checked with the server (an async rule): taken or not.
    username: Text = .empty,
    /// One of `countries`, picked in a combobox (none: left empty).
    country: Text = .empty,
    email: Text = .empty,
    password: Text = .empty,
    confirm: Text = .empty,
    links: std.ArrayList(Link) = .empty,
    subscribe: bool = false,
};

const F = zui.Form(Signup);

/// What Country offers: typing filters them.
const countries = [_][]const u8{ "Argentina", "Australia", "Brazil", "Canada", "Egypt", "Ethiopia", "France", "Germany", "Ghana", "India", "Japan", "Kenya", "Mexico", "Nigeria", "Rwanda", "South Africa", "Tanzania", "Uganda", "United Kingdom", "United States" };

const rules = [_]F.PathRules{
    F.rule("username", &.{ .minLen(3), .maxLen(32) }),
    F.rule("email", &.{ .required, .maxLen(254), .email }),
    F.rule("password", &.{ .required, .minLen(8) }),
    F.rule("confirm", &.{.required}),
    F.rule("links[].url", &.{ .required, .url }),
};

/// The confirmation is the password again: a check across two fields.
fn confirmMatches(v: *const Signup, issues: *F.Issues) void {
    if (v.confirm.items.len > 0 and !std.mem.eql(u8, v.password.items, v.confirm.items))
        issues.fail("confirm", .{}, "Doesn't match the password.");
}

/// Asks the server whether the username is free: once its rules pass,
/// when the field is left or 300 ms after the last edit, and on Send.
const async_rules = [_]F.AsyncRule{F.asyncRule("username", App.askServer, "Couldn't check the username. Try again.")};

/// What the stand-in server says is taken.
const taken = [_][]const u8{ "ada", "admin", "root" };

/// The app's state; `build` draws a frame from it. Public so zui's
/// benchmarks (tools/bench) build its frames.
pub const App = struct {
    form: F,
    /// The next link's id.
    next_id: u64 = 1,
    /// How many times the form was sent (with no errors).
    sent: u32 = 0,
    /// The server's question: its id (0: none) and when it answers. A
    /// stand-in for `f.fetch` of a real endpoint, so the example runs
    /// offline; a real app passes the fetch's id to `form.answer`.
    asked: u32 = 0,
    asking: u32 = 0,
    answer_at: i64 = 0,
    question: [64]u8 = undefined,
    question_len: usize = 0,
    /// Frames drawn with the spinner (for the tests).
    spinner_frames: u32 = 0,

    /// An empty form allocating with `gpa`; free with `deinit`.
    pub fn init(gpa: std.mem.Allocator) !App {
        return .{ .form = try .init(gpa, .{}, .{ .rules = &rules, .checks = &.{confirmMatches}, .async_rules = &async_rules }) };
    }

    /// The username's check (`F.Start`): asked, answered 600 ms later.
    fn askServer(ctx: ?*anyopaque, f: *zui.Ui.Frame, name: []const u8) anyerror!u32 {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        app.asked += 1;
        app.asking = app.asked;
        app.answer_at = f.time_ms + 600;
        f.redrawIn(600);
        app.question_len = @min(name.len, app.question.len);
        @memcpy(app.question[0..app.question_len], name[0..app.question_len]);
        return app.asking;
    }

    /// The server's answer, once it's due.
    fn hearServer(app: *App, f: *zui.Ui.Frame) !void {
        if (app.asking == 0) return;
        if (f.time_ms < app.answer_at) {
            f.redrawIn(@intCast(app.answer_at - f.time_ms));
            return;
        }
        const name = app.question[0..app.question_len];
        const is_taken = for (taken) |t| {
            if (std.ascii.eqlIgnoreCase(t, name)) break true;
        } else false;
        _ = try app.form.answer(f, app.asking, if (is_taken) .{ .invalid = "That username is taken." } else .ok);
        app.asking = 0;
    }

    /// Frees what the app holds.
    pub fn deinit(app: *App) void {
        app.form.deinit();
    }

    fn addLink(app: *App) !void {
        try app.form.values.links.append(app.form.gpa, .{ .id = app.next_id });
        app.next_id += 1;
    }

    fn removeLink(app: *App, k: usize) void {
        var l = app.form.values.links.orderedRemove(k);
        l.url.deinit(app.form.gpa);
    }

    const Ui = zui.builder.Ui(App);
    pub const Msg = union(enum) { add_link, remove: u64, clear, send };

    pub fn update(app: *App, f: *zui.Ui.Frame, msg: Msg) !void {
        switch (msg) {
            .add_link => try app.addLink(),
            .remove => |id| for (app.form.values.links.items, 0..) |l, k| {
                if (l.id == id) break app.removeLink(k);
            },
            .clear => try app.form.reset(null),
            // Checks everything (fields not built too) and focuses the
            // first to fix; true when the values can go. Pressed while
            // the username is being checked, it sends nothing.
            .send => if (try app.form.submit(f)) {
                app.sent += 1;
                app.form.finish(); // sent at once here; a real send finishes later
            },
        }
    }

    /// A grid: labels in the first column as wide as the longest
    /// (`fit`), fields in the rest (`fr(1)`); the summary and the
    /// buttons across both.
    fn screen(app: *const App, ui: *Ui) void {
        const grid = ui.grid().set(.width, .grow).set(.padding, .all(.lg)).set(.gap, .md).set(.row_gap, .sm)
            .set(.columns, &.{ .fit, .fr(1) });
        const Row = struct { path: []const u8, label: []const u8, hint: []const u8 = "", password: bool = false, placeholder: []const u8 = "" };
        const rows = [_]Row{
            .{ .path = "name", .label = "Name" },
            .{ .path = "email", .label = "Email", .hint = "We never share it.", .placeholder = "you@example.org" },
            .{ .path = "password", .label = "Password", .hint = "At least 8 characters.", .password = true },
            .{ .path = "confirm", .label = "Confirm password", .password = true },
        };
        var g = grid.mount(.{ui.formErrors(.form).set(.column_span, 2)});
        inline for (rows) |r| g = g.mount(.{
            ui.formLabel(.form, r.path, r.label),
            ui.formField(.form, r.path, .{}, r.label).set(.beside, true).set(.hint, r.hint).set(.max_len, 100)
                .set(.placeholder, r.placeholder).set(.control, if (r.password) .password else .auto),
        });
        g = g.mount(.{
            // Checked with the server: a spinner while it waits.
            ui.formLabel(.form, "username", "Username"),
            ui.formField(.form, "username", .{}, "Username").set(.beside, true).set(.max_len, 32).set(.checking, "Checking the username"),
            ui.formLabel(.form, "country", "Country"),
            ui.formField(.form, "country", .{}, "Country").set(.beside, true).set(.options, &countries).set(.placeholder, "Type to search"),
        });
        for (app.form.values.links.items, 0..) |link, k| g = g.mount(.{
            ui.formLabel(.form, "links[].url", "Link").set(.key, link.id),
            // Keyed by the row's id: its state stays with it.
            ui.row().set(.key, link.id).set(.gap, .sm).mount(.{
                ui.formField(.form, "links[].url", .{k}, "Link").set(.key, link.id).set(.beside, true).set(.width, .grow)
                    .set(.max_len, 200).set(.placeholder, "https://"),
                ui.button("Remove").on(.click, .{ .remove = link.id }),
            }),
        });
        _ = g.mount(.{
            ui.button("Add a link").set(.column, 1).set(.cell_main_align, .start).on(.click, .add_link),
            ui.formField(.form, "subscribe", .{}, "Send me news").set(.column, 1),
            ui.row().set(.column_span, 2).set(.gap, .sm).set(.main_align, .end).mount(.{
                ui.button("Clear").set(.width, .fixed(90)).on(.click, .clear),
                // Busy while the username is being checked.
                ui.button("Send").set(.kind, .primary).set(.width, .fixed(90)).set(.busy, app.form.checking()).on(.click, .send),
            }),
        });
        _ = ui.root().mount(.{grid});
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "form";
        app.form.ctx = app; // the app moves before its first frame: set here
        try app.hearServer(f);
        try zui.builder.render(f, app, screen);
        if (app.form.pending("username")) app.spinner_frames += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "form", null);
    defer window.close();
    try ui.connectDesktop(init.environ_map);

    var app: App = try .init(gpa);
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
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();

    for ([_]i32{ 400, 640 }) |width| {
        var w: zui.headless.Window = try .open(gpa, width, 360, 1);
        defer w.close();
        try ui.run(testing.io, &w, &app, App.build);
        var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
        defer audit.deinit();
        try audit.expectAccessible(.{});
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
    var w2: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w2.close();
    click(&w2, try find(&ui, .text_input, "Email"));
    w2.inject(.{ .text = .init("ada") });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(find(&ui, .alert, email_message) == error.NotFound);
    try testing.expect(!try invalid(&ui, .text_input, "Email"));

    // Leaving it (to Password) shows the error: an alert, the control
    // invalid. Password, focused, says nothing yet.
    var w3: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w3.close();
    click(&w3, try find(&ui, .password_input, "Password"));
    w3.inject(.{ .text = .init("short") });
    try ui.run(testing.io, &w3, &app, App.build);
    _ = try find(&ui, .alert, email_message);
    try testing.expect(try invalid(&ui, .text_input, "Email"));
    try testing.expect(!try invalid(&ui, .password_input, "Password"));

    // Fixing the email clears its error as it's typed; sending with a
    // short password and no confirmation: not sent, both say why, the
    // summary at the top lists them, and the first to fix, Password,
    // has focus.
    var w4: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w4.close();
    click(&w4, try find(&ui, .label, "Email"));
    w4.inject(.{ .text = .init("@example.org") });
    click(&w4, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w4, &app, App.build);
    try testing.expectEqual(0, app.sent);
    try testing.expect(find(&ui, .alert, email_message) == error.NotFound);
    _ = try find(&ui, .alert, "At least 8 characters.");
    _ = try find(&ui, .alert, "This is required.");
    _ = try find(&ui, .alert, "2 problems to fix");
    _ = try find(&ui, .link, "Confirm password: This is required.");
    try testing.expect(try focused(&ui, .password_input, "Password"));

    // A long enough password, a confirmation that differs: the check
    // across the two says so, at the confirmation.
    var w5: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w5.close();
    w5.inject(.{ .text = .init("-enough") });
    click(&w5, try find(&ui, .password_input, "Confirm password"));
    w5.inject(.{ .text = .init("short") });
    click(&w5, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w5, &app, App.build);
    try testing.expectEqual(0, app.sent);
    _ = try find(&ui, .alert, "Doesn't match the password.");
    try testing.expect(try focused(&ui, .password_input, "Confirm password"));

    // Matching, and a link row added: its address is required, so not
    // sent, and focus goes to it.
    var w6: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w6.close();
    w6.inject(.{ .text = .init("-enough") });
    click(&w6, try find(&ui, .button, "Add a link"));
    try ui.run(testing.io, &w6, &app, App.build);
    var w7: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w7.close();
    click(&w7, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w7, &app, App.build);
    try testing.expectEqual(0, app.sent);
    try testing.expect(find(&ui, .alert, "Doesn't match the password.") == error.NotFound);
    try testing.expect(try focused(&ui, .text_input, "Link"));
    _ = try find(&ui, .link, "Link 1: This is required.");

    // Removing the row (a click a frame: input routes one), then Send:
    // sent.
    var w8: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w8.close();
    click(&w8, try find(&ui, .button, "Remove"));
    try ui.run(testing.io, &w8, &app, App.build);
    try testing.expect(find(&ui, .text_input, "Link") == error.NotFound);
    var w9: zui.headless.Window = try .open(gpa, 640, 480, 1);
    defer w9.close();
    click(&w9, try find(&ui, .button, "Send"));
    try ui.run(testing.io, &w9, &app, App.build);
    try testing.expectEqual(1, app.sent);
    try testing.expect(find(&ui, .alert, "1 problem to fix") == error.NotFound);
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

test "form: Country is a combobox filtering as it's typed; Down and Enter pick, text naming no country goes as the field is left" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 640, 520, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    var w2: zui.headless.Window = try .open(gpa, 640, 520, 1);
    defer w2.close();
    click(&w2, try find(&ui, .combobox, "Country"));
    w2.inject(.{ .text = .init("ken") });
    w2.inject(.{ .key = .{ .sym = .down, .code = 0, .pressed = true } });
    w2.inject(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true } });
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expectEqualStrings("Kenya", app.form.values.country.items);
    var w3: zui.headless.Window = try .open(gpa, 640, 520, 1);
    defer w3.close();
    click(&w3, try find(&ui, .combobox, "Country"));
    w3.inject(.{ .key = .{ .sym = .end, .code = 0, .pressed = true } });
    w3.inject(.{ .text = .init("x") });
    w3.inject(.{ .key = .{ .sym = .tab, .code = 0, .pressed = true } });
    w3.advance(1000);
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expectEqualStrings("", app.form.values.country.items);
}

test "form: Username is checked with the server once left: a taken one says so, another passes; a spinner while it waits" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();
    var w: zui.headless.Window = try .open(gpa, 640, 560, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    // Typed, then left: the check starts at once; the window runs until
    // the server answers, a spinner meanwhile.
    var w2: zui.headless.Window = try .open(gpa, 640, 560, 1);
    defer w2.close();
    click(&w2, try find(&ui, .text_input, "Username"));
    w2.inject(.{ .text = .init("ada") });
    try ui.run(testing.io, &w2, &app, App.build);
    w2.inject(.{ .key = .{ .sym = .tab, .code = 0, .pressed = true } });
    w2.advance(1000);
    try ui.run(testing.io, &w2, &app, App.build);
    try testing.expect(app.spinner_frames > 0);
    try testing.expect(find(&ui, .status, "Checking the username…") == error.NotFound); // gone once answered
    _ = try find(&ui, .alert, "That username is taken.");
    try testing.expect(try invalid(&ui, .text_input, "Username"));
    try testing.expect(!app.form.pending("username"));
    // Another name: no error once answered.
    var w3: zui.headless.Window = try .open(gpa, 640, 560, 1);
    defer w3.close();
    click(&w3, try find(&ui, .text_input, "Username"));
    w3.inject(.{ .key = .{ .sym = .end, .code = 0, .pressed = true } });
    w3.inject(.{ .text = .init("2") });
    try ui.run(testing.io, &w3, &app, App.build);
    w3.inject(.{ .key = .{ .sym = .tab, .code = 0, .pressed = true } });
    w3.advance(1000); // past the server's 600 ms
    try ui.run(testing.io, &w3, &app, App.build);
    try testing.expect(find(&ui, .alert, "That username is taken.") == error.NotFound);
    try testing.expect(!try invalid(&ui, .text_input, "Username"));
    try testing.expect(!app.form.pending("username")); // answered, not still asking
    try testing.expectEqual(2, app.asked);
}

test "form: at 400 px a link's field and its Remove button fit inside the window" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();
    try app.addLink();
    var w: zui.headless.Window = try .open(gpa, 400, 640, 1);
    defer w.close();
    try ui.run(testing.io, &w, &app, App.build);
    const remove = try find(&ui, .button, "Remove");
    const name = try find(&ui, .text_input, "Name");
    try testing.expect(remove.x + remove.w <= name.x + name.w);
    // The checkbox row is a checkbox high: no message line under it.
    const news = try find(&ui, .checkbox, "Send me news");
    try testing.expect(news.h <= name.h);
}
