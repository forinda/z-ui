// SPDX-License-Identifier: MIT

//! A sign-up in steps, on zui's form engine (`zui.Form` with
//! `Options.steps`): Account (email, password), Plan (free or paid) and
//! Billing (a card), shown only for the paid plan. A step indicator at
//! the top (`widgets.stepIndicator`) shows where it stands; a step
//! already passed can be clicked to go back.
//!
//! Next checks only the step shown: its errors show and its first
//! invalid field gets focus, the other steps' wait. Enter means Next
//! too, except on a button. Back never checks. The last step shown
//! (Billing, or Plan when the plan is free) lists what was entered and
//! sends it: Create account checks everything and, if something is
//! wrong, goes to the step that holds it. With the free plan the card
//! isn't asked for, and an empty one doesn't count.
//!
//! `zig build signup` runs it (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

const Text = std.ArrayList(u8);

const Plan = enum { free, paid };

/// What the sign-up edits.
const Signup = struct {
    email: Text = .empty,
    password: Text = .empty,
    plan: Plan = .free,
    card: Text = .empty,
};

const F = zui.Form(Signup);

const rules = [_]F.PathRules{
    F.rule("email", &.{ .required, .maxLen(254), .email }),
    F.rule("password", &.{ .required, .minLen(8) }),
    F.rule("card", &.{ .required, .minLen(12), .maxLen(19) }),
};

fn paid(v: *const Signup) bool {
    return v.plan == .paid;
}

const steps = [_]F.Step{
    F.step("account", "Account", &.{ "email", "password" }, null),
    F.step("plan", "Plan", &.{"plan"}, null),
    F.step("billing", "Billing", &.{"card"}, paid),
};

/// The app's state; `build` draws a frame from it. Public so zui's
/// benchmarks (tools/bench) build its frames.
pub const App = struct {
    form: F,
    /// How many accounts were created.
    sent: u32 = 0,

    const Ui = zui.builder.Ui(App);
    pub const Msg = enum { back, next, create };

    /// An empty form allocating with `gpa`; free with `deinit`.
    pub fn init(gpa: std.mem.Allocator) !App {
        return .{ .form = try .init(gpa, .{}, .{ .rules = &rules, .steps = &steps }) };
    }

    /// Frees what the app holds.
    pub fn deinit(app: *App) void {
        app.form.deinit();
    }

    pub fn update(app: *App, f: *zui.Ui.Frame, msg: Msg) !void {
        switch (msg) {
            .back => _ = app.form.back(f),
            .next => _ = try app.form.next(f),
            // Checks every visible step; if one is wrong, goes there and
            // focuses its first field to fix.
            .create => if (try app.form.submit(f)) {
                app.sent += 1;
                app.form.finish(); // sent at once here; a real send finishes later
            },
        }
    }

    /// Whether the step shown is the last one shown.
    fn onLast(app: *App) bool {
        const step = app.form.currentStep();
        var last: usize = 0;
        for (steps, 0..) |st, k| if (st.visible == null or st.visible.?(&app.form.values)) {
            last = k;
        };
        return step >= last;
    }

    fn screen(shown: *const App, ui: *Ui) void {
        // `currentStep` moves off a step hidden since: the form's to change.
        const app = @constCast(shown);
        const step = app.form.currentStep();
        const last = app.onLast();
        // The step's fields only: the others aren't built.
        const fields = switch (step) {
            0 => ui.column().set(.width, .grow).set(.cross_align, .stretch).set(.gap, .md).mount(.{
                ui.formField(.form, "email", .{}, "Email").set(.hint, "We never share it.").set(.max_len, 254),
                ui.formField(.form, "password", .{}, "Password").set(.hint, "At least 8 characters.").set(.control, .password).set(.max_len, 254),
            }),
            1 => ui.column().set(.width, .grow).set(.cross_align, .stretch).mount(.{
                ui.formField(.form, "plan", .{}, "Plan").set(.hint, "Paid adds the billing step.").set(.control, .segmented).set(.options, &.{ "Free", "Paid" }),
            }),
            else => ui.column().set(.width, .grow).set(.cross_align, .stretch).mount(.{
                ui.formField(.form, "card", .{}, "Card number").set(.max_len, 19).set(.placeholder, "4242 4242 4242 4242"),
            }),
        };
        // The last step lists what will be sent.
        const summary = if (!last) ui.column() else ui.column().set(.width, .grow).set(.gap, .md).mount(.{
            ui.label(ui.fmt("Email: {s}", .{app.form.values.email.items})).set(.color, ui.f.theme.colors.text_muted).set(.width, .grow),
            ui.label(ui.fmt("Plan: {s}", .{if (app.form.values.plan == .paid) "Paid" else "Free"})).set(.color, ui.f.theme.colors.text_muted).set(.width, .grow),
        });
        const bw: zui.layout.Size = .fixed(130);
        var buttons = ui.row().set(.width, .grow).set(.gap, .md).set(.main_align, .end);
        if (step != 0) buttons = buttons.mount(.{ui.button("Back").set(.width, bw).on(.click, .back)});
        buttons = buttons.mount(.{if (last)
            ui.button("Create account").set(.kind, .primary).set(.width, bw).on(.click, .create)
        else
            ui.button("Next").set(.kind, .primary).set(.width, bw).on(.click, .next)});
        _ = ui.root().set(.padding, .all(.xl)).set(.gap, .md).mount(.{
            ui.custom(@constCast(&app.form), indicator).set(.width, .grow).set(.height, .fixed(32)),
            fields,
            summary,
            ui.column().set(.height, .grow),
            buttons,
        });
    }

    fn indicator(form: *F, f: *zui.Ui.Frame, r: zui.DrawList.Rect) !void {
        _ = try zui.widgets.stepIndicator(f, @src(), r, form, .{ .label = "Sign-up steps" });
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "signup";
        try zui.builder.render(f, app, screen);
        // Enter in a field means Next (after the step's widgets).
        if (!app.onLast()) _ = try app.form.nextOnEnter(f);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "signup", null);
    defer window.close();
    try ui.connectDesktop(init.environ_map);

    var app: App = try .init(gpa);
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The node with `role` and `label` in the last frame's tree.
fn node(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) !zui.semantics.Node {
    return zui.testing.Finder.of(ui).one(.{ .role = role, .label = label });
}

/// Runs the app on a new headless window with `events` queued; a click
/// a run (input routes one a frame).
fn run(ui: *zui.Ui, app: *App, events: []const Ev) !void {
    var w: zui.headless.Window = try .open(testing.allocator, 560, 420, 1);
    defer w.close();
    for (events) |e| switch (e) {
        .click => |n| zui.testing.click(&w, n),
        .text => |t| zui.testing.typeText(&w, t),
        .enter => zui.testing.press(&w, .enter, .{}),
    };
    try ui.run(testing.io, &w, app, App.build);
}

const Ev = union(enum) { click: zui.semantics.Node, text: []const u8, enter };

fn steps3(ui: *const zui.Ui) !usize {
    var n: usize = 0;
    for (ui.semantics) |x| n += @intFromBool(x.role == .list_item);
    return n;
}

test "signup: Next checks the step shown, Enter means Next, Billing only for the paid plan, Create account goes to the step to fix" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();

    // Account: Next with nothing typed stays, says why, focuses Email.
    try run(&ui, &app, &.{});
    try testing.expectEqual(2, try steps3(&ui)); // free: no Billing
    try testing.expect((try node(&ui, .list_item, "Account")).state.selected);
    try run(&ui, &app, &.{.{ .click = try node(&ui, .button, "Next") }});
    try testing.expectEqual(0, app.form.currentStep());
    // Both fields say what's wrong; Email, the first, has the focus.
    const required = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .alert, .label = "This is required." });
    defer gpa.free(required);
    try testing.expectEqual(2, required.len);
    try testing.expect((try node(&ui, .text_input, "Email")).state.focused);

    // Typed, then Enter in the password field: Plan.
    try run(&ui, &app, &.{
        .{ .text = "ada@example.org" },
        .{ .click = try node(&ui, .password_input, "Password") },
    });
    try run(&ui, &app, &.{ .{ .text = "correct horse" }, .enter });
    try testing.expectEqual(1, app.form.currentStep());
    try testing.expectEqualStrings("Done", (try node(&ui, .list_item, "Account")).description);
    // Free: Plan is the last step, with what will be sent.
    _ = try node(&ui, .label, "Email: ada@example.org");
    _ = try node(&ui, .button, "Create account");

    // Paid: Billing appears; Next to it, Next there refused (no card).
    try run(&ui, &app, &.{.{ .click = try node(&ui, .radio, "Paid") }});
    try testing.expectEqual(3, try steps3(&ui));
    try run(&ui, &app, &.{.{ .click = try node(&ui, .button, "Next") }});
    try testing.expectEqual(2, app.form.currentStep());
    try run(&ui, &app, &.{.{ .click = try node(&ui, .button, "Create account") }});
    try testing.expectEqual(0, app.sent);
    try testing.expectEqual(2, app.form.currentStep());
    try testing.expect((try node(&ui, .text_input, "Card number")).state.focused);

    // Back to Account by the indicator; the email broken there; then
    // via Plan (free) Create account: goes to Account, Email focused.
    try run(&ui, &app, &.{.{ .click = try node(&ui, .list_item, "Account") }});
    try testing.expectEqual(0, app.form.currentStep());
    try run(&ui, &app, &.{ .{ .click = try node(&ui, .text_input, "Email") }, .{ .text = "@" } });
    try run(&ui, &app, &.{.{ .click = try node(&ui, .list_item, "Plan") }});
    try testing.expectEqual(0, app.form.currentStep()); // later steps take no clicks
    // On Plan again (the app may set the step itself: it's a plain index).
    app.form.current = 1;
    try run(&ui, &app, &.{});
    try run(&ui, &app, &.{.{ .click = try node(&ui, .radio, "Free") }});
    try run(&ui, &app, &.{.{ .click = try node(&ui, .button, "Create account") }});
    try testing.expectEqual(0, app.sent);
    try testing.expectEqual(0, app.form.currentStep());
    try testing.expect((try node(&ui, .text_input, "Email")).state.focused);

    // Fixed: on to Plan (free, the last), then sent; the empty card
    // isn't counted, Billing being hidden.
    app.form.values.email.clearRetainingCapacity();
    try app.form.values.email.appendSlice(app.form.gpa, "ada@example.org");
    try run(&ui, &app, &.{.enter});
    try testing.expectEqual(1, app.form.currentStep());
    try run(&ui, &app, &.{.{ .click = try node(&ui, .button, "Create account") }});
    try testing.expectEqual(1, app.sent);
    try testing.expectEqual(0, app.form.values.card.items.len);
}

test "signup: a step's fields span the window, as the indicator and the buttons do" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans: zui.fonts.Sans = undefined;
    try sans.init(&ui);
    var app: App = try .init(gpa);
    defer app.deinit();
    try run(&ui, &app, &.{});
    const email = (try node(&ui, .text_input, "Email")).bounds;
    const next = (try node(&ui, .button, "Next")).bounds;
    try testing.expectEqual(next.x + next.w, email.x + email.w);
}
