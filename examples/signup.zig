// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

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

    /// An empty form allocating with `gpa`; free with `deinit`.
    pub fn init(gpa: std.mem.Allocator) !App {
        return .{ .form = try .init(gpa, .{}, .{ .rules = &rules, .steps = &steps }) };
    }

    /// Frees what the app holds.
    pub fn deinit(app: *App) void {
        app.form.deinit();
    }

    pub fn build(app: *App, f: *zui.Ui.Frame) !void {
        f.title = "signup";
        const w = zui.widgets;
        const L = zui.layout;
        const form = &app.form;
        const s = f.scale;
        const gap = @round(f.theme.spacing.md * s);
        const h = w.controlHeight(f);
        // zui draws only what's built: the window's background first.
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        // The step shown, and whether it's the last one shown.
        const step = form.currentStep();
        const progress = try form.steps(f);
        const last = progress.len == 0 or progress[progress.len - 1].current;
        const first = progress.len == 0 or progress[0].current;
        const fields: []const Row = switch (step) {
            0 => &.{
                .{ .label = "Email", .hint = "We never share it." },
                .{ .label = "Password", .hint = "At least 8 characters." },
            },
            1 => &.{.{ .label = "Plan", .hint = "Paid adds the billing step." }},
            else => &.{.{ .label = "Card number" }},
        };
        // The last step lists what will be sent.
        const summary: []const []const u8 = if (!last) &.{} else &.{
            try std.fmt.allocPrint(f.arena, "Email: {s}", .{form.values.email.items}),
            try std.fmt.allocPrint(f.arena, "Plan: {s}", .{if (form.values.plan == .paid) "Paid" else "Free"}),
        };

        // A column: the indicator, the step's fields, the summary, then
        // the buttons at the bottom right.
        var l: L.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(@round(f.theme.spacing.xl * s)), .gap = gap });
        const indicator = try l.node(col, .{ .width = .grow, .height = .fixed(@round(32 * s)) });
        const ctl = try w.fixedContent(f, 0, h);
        const field_nodes = try f.arena.alloc(L.Node, fields.len);
        for (fields, field_nodes) |r, *n| n.* = try l.node(col, .{ .width = .grow, .content = try F.fieldContent(f, r.label, ctl, .{ .hint = r.hint }) });
        const line_nodes = try f.arena.alloc(L.Node, summary.len);
        for (summary, line_nodes) |line, *n| n.* = try l.node(col, .{ .width = .grow, .content = try w.labelContent(f, line, .{}) });
        _ = try l.node(col, .{ .height = .grow });
        const buttons = try l.node(col, .{ .width = .grow, .gap = gap, .main_align = .end });
        const bw: L.Size = .fixed(@round(130 * s));
        const back = if (first) null else try l.node(buttons, .{ .width = bw, .height = .fixed(h) });
        const go_on = try l.node(buttons, .{ .width = bw, .height = .fixed(h) });
        l.solve(f.content);

        _ = try w.stepIndicator(f, @src(), l.rect(indicator), form, .{ .label = "Sign-up steps" });
        // The step's fields only: the others aren't built.
        switch (step) {
            0 => inline for (.{ "email", "password" }, 0..) |path, k| {
                const fld = try form.field(f, path, .{}, l.rect(field_nodes[k]), fields[k].label, .{ .hint = fields[k].hint });
                _ = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .key = k, .max_len = 254, .password = k == 1 });
                try form.endField(f, fld);
            },
            1 => {
                const fld = try form.field(f, "plan", .{}, l.rect(field_nodes[0]), fields[0].label, .{ .hint = fields[0].hint });
                var choice: usize = @backingInt(fld.value.*);
                if (try w.segmented(f, @src(), fld.control, &.{ "Free", "Paid" }, &choice, .{ .label = "Plan" }))
                    fld.value.* = @fromBackingInt(@intCast(choice));
                try form.endField(f, fld);
            },
            else => {
                const fld = try form.field(f, "card", .{}, l.rect(field_nodes[0]), fields[0].label, .{});
                _ = try w.textInput(f, @src(), fld.control, form.gpa, fld.value, .{ .max_len = 19, .placeholder = "4242 4242 4242 4242" });
                try form.endField(f, fld);
            },
        }
        for (summary, line_nodes) |line, n| try w.label(f, l.rect(n), line, .{ .color = f.theme.colors.text_muted });

        if (back) |n| if (try w.button(f, @src(), l.rect(n), "Back", .{})) {
            _ = form.back(f);
        };
        if (last) {
            if (try w.button(f, @src(), l.rect(go_on), "Create account", .{ .kind = .primary })) {
                // Checks every visible step; if one is wrong, goes there
                // and focuses its first field to fix.
                if (try form.submit(f)) {
                    app.sent += 1;
                    form.finish(); // sent at once here; a real send finishes later
                }
            }
        } else {
            if (try w.button(f, @src(), l.rect(go_on), "Next", .{ .kind = .primary })) _ = try form.next(f);
            // Enter in a field means Next (after the step's widgets).
            _ = try form.nextOnEnter(f);
        }
    }
};

/// A field of a step: its label and hint.
const Row = struct { label: []const u8, hint: []const u8 = "" };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    var window = try zui.Window.openFromEnv(gpa, init.environ_map, "signup", null);
    defer window.close();
    try ui.connectDesktop(init.environ_map);

    var app: App = try .init(gpa);
    defer app.deinit();
    try ui.run(init.io, &window, &app, App.build);
}

const testing = std.testing;

/// The first node with `role` and `label` in the last frame's tree.
fn node(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) !zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
    return error.NotFound;
}

fn click(w: *zui.headless.Window, r: zui.DrawList.Rect) void {
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

fn enter(w: *zui.headless.Window) void {
    w.inject(.{ .key = .{ .key = .enter, .code = 0, .pressed = true } });
}

/// Runs the app on a new headless window with `events` queued; a click
/// a run (input routes one a frame).
fn run(ui: *zui.Ui, app: *App, events: []const Ev) !void {
    var w: zui.headless.Window = try .open(testing.allocator, 560, 420, 1);
    defer w.close();
    for (events) |e| switch (e) {
        .click => |r| click(&w, r),
        .text => |t| w.inject(.{ .text = .init(t) }),
        .enter => enter(&w),
    };
    try ui.run(testing.io, &w, app, App.build);
}

const Ev = union(enum) { click: zui.DrawList.Rect, text: []const u8, enter };

fn steps3(ui: *const zui.Ui) !usize {
    var n: usize = 0;
    for (ui.semantics) |x| n += @intFromBool(x.role == .list_item);
    return n;
}

test "signup: Next checks the step shown, Enter means Next, Billing only for the paid plan, Create account goes to the step to fix" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;
    var app: App = try .init(gpa);
    defer app.deinit();

    // Account: Next with nothing typed stays, says why, focuses Email.
    try run(&ui, &app, &.{});
    try testing.expectEqual(2, try steps3(&ui)); // free: no Billing
    try testing.expect((try node(&ui, .list_item, "Account")).state.selected);
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .button, "Next")).bounds }});
    try testing.expectEqual(0, app.form.currentStep());
    _ = try node(&ui, .alert, "This is required.");
    try testing.expect((try node(&ui, .text_input, "Email")).state.focused);

    // Typed, then Enter in the password field: Plan.
    try run(&ui, &app, &.{
        .{ .text = "ada@example.org" },
        .{ .click = (try node(&ui, .password_input, "Password")).bounds },
    });
    try run(&ui, &app, &.{ .{ .text = "correct horse" }, .enter });
    try testing.expectEqual(1, app.form.currentStep());
    try testing.expectEqualStrings("Done", (try node(&ui, .list_item, "Account")).description);
    // Free: Plan is the last step, with what will be sent.
    _ = try node(&ui, .label, "Email: ada@example.org");
    _ = try node(&ui, .button, "Create account");

    // Paid: Billing appears; Next to it, Next there refused (no card).
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .radio, "Paid")).bounds }});
    try testing.expectEqual(3, try steps3(&ui));
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .button, "Next")).bounds }});
    try testing.expectEqual(2, app.form.currentStep());
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .button, "Create account")).bounds }});
    try testing.expectEqual(0, app.sent);
    try testing.expectEqual(2, app.form.currentStep());
    try testing.expect((try node(&ui, .text_input, "Card number")).state.focused);

    // Back to Account by the indicator; the email broken there; then
    // via Plan (free) Create account: goes to Account, Email focused.
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .list_item, "Account")).bounds }});
    try testing.expectEqual(0, app.form.currentStep());
    try run(&ui, &app, &.{ .{ .click = (try node(&ui, .text_input, "Email")).bounds }, .{ .text = "@" } });
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .list_item, "Plan")).bounds }});
    try testing.expectEqual(0, app.form.currentStep()); // later steps take no clicks
    // On Plan again (the app may set the step itself: it's a plain index).
    app.form.current = 1;
    try run(&ui, &app, &.{});
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .radio, "Free")).bounds }});
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .button, "Create account")).bounds }});
    try testing.expectEqual(0, app.sent);
    try testing.expectEqual(0, app.form.currentStep());
    try testing.expect((try node(&ui, .text_input, "Email")).state.focused);

    // Fixed: on to Plan (free, the last), then sent; the empty card
    // isn't counted, Billing being hidden.
    app.form.values.email.clearRetainingCapacity();
    try app.form.values.email.appendSlice(app.form.gpa, "ada@example.org");
    try run(&ui, &app, &.{.enter});
    try testing.expectEqual(1, app.form.currentStep());
    try run(&ui, &app, &.{.{ .click = (try node(&ui, .button, "Create account")).bounds }});
    try testing.expectEqual(1, app.sent);
    try testing.expectEqual(0, app.form.values.card.items.len);
}
