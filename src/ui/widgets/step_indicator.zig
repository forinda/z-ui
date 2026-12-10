// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Step indicator: where a multi-step form (`zui.Form` with
//! `Options.steps`) stands, as a row of numbered steps with titles.
//!
//!     _ = try zui.widgets.stepIndicator(f, @src(), top, &app.form, .{});
//!
//! Each visible step gets an equal share of the row: a circle, its
//! title, and a line on to the next (in the accent once the step is
//! done). The circle says where the step stands, by shape as well as
//! colour:
//! - done (left with Next, no errors): the accent, with a check;
//! - with errors that show: the theme's `invalid` alert icon, and the
//!   count told to screen readers;
//! - current: the accent, with its number, the title underlined;
//! - upcoming: an outline, with its number.
//!
//! A step before the current one can be clicked (or reached with Tab
//! and pressed with Space or Enter) to go back to it (`Form.go`, never
//! checked); the current one and those after it take no input: going
//! ahead is Next's, which checks the step.
//!
//! GTK has no step indicator: GtkAssistant (deprecated since 4.10)
//! moves through its pages with Back and Next only, and
//! GtkStackSwitcher, a `TAB_LIST` of `TAB`s, switches pages freely.
//! Free switching is what a form's steps don't give, so this is a
//! `list` of `list_item`s, as WAI-ARIA marks a wizard's position with
//! `aria-current="step"` on a list item. Neither GTK's accessible
//! states nor AT-SPI's have a current one, so the current step is
//! `selected` (a list item is selectable to AT-SPI); later steps are
//! `disabled`, steps with errors `invalid` with "2 errors" as their
//! description, done steps described "Done".
//!
//! Spec: https://www.w3.org/TR/wai-aria-1.2/#aria-current,
//! https://docs.gtk.org/gtk4/class.Assistant.html,
//! https://docs.gtk.org/gtk4/class.StackSwitcher.html,
//! https://docs.gtk.org/gtk4/enum.AccessibleState.html
// ponytail: every earlier step is a Tab stop of its own; one stop with
// the arrows moving (a focus group) when forms grow many steps.
// ponytail: a row only; titles too long for their share end in an
// ellipsis. A vertical variant (a sidebar) when an app needs one.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const measure = @import("../text/measure.zig");
const lucide = @import("../icons/lucide.zig");
const label = @import("label.zig");
const icon = @import("icon.zig");
const common = @import("common.zig");

/// How a step indicator is built.
pub const Options = struct {
    /// Overrides for the theme's tokens (`Ui.Style`, laid over the
    /// theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart indicators built by the same call.
    key: u64 = 0,
    /// The list's name, for the semantic tree.
    label: []const u8 = "Steps",
};

/// The steps of `form` (a `*zui.Form(T)` with steps) across `rect`
/// (pixels); see the file's doc. True when a click went back to an
/// earlier step (the form's current step changed).
pub fn stepIndicator(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, form: anytype, opts: Options) error{OutOfMemory}!bool {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const id = f.id(src, opts.key);
    const list = try form.steps(f);
    try f.beginNode(.{ .id = id, .role = .list, .label = opts.label, .bounds = rect });
    defer f.endNode();
    if (list.len == 0) return false;
    const c = f.theme.colors;
    const s = f.scale;
    const gap = @round(f.theme.spacing.md * s);
    const line_w = @max(1, @round(s));
    const size = f.theme.text.body * s;
    const d = @min(@round(24 * s), rect.h);
    const cy = rect.y + rect.h / 2;
    const share = rect.w / @as(f32, @floatFromInt(list.len));
    const cur = for (list, 0..) |p, k| {
        if (p.current) break k;
    } else list.len;
    var went = false;
    for (list, 0..) |p, k| {
        const x0 = rect.x + share * @as(f32, @floatFromInt(k));
        const seg: Rect = .{ .x = @round(x0), .y = rect.y, .w = @round(x0 + share) - @round(x0), .h = rect.h };
        const circle: Rect = .{ .x = seg.x, .y = @round(cy - d / 2), .w = d, .h = d };
        const tx = circle.x + d + gap;
        // The title, then a line on to the next step in what's left.
        const room = @max(0, seg.x + seg.w - tx - if (k + 1 < list.len) 2 * gap else 0);
        const tw = if (f.faces.len > 0) @min(room, @ceil(measure.width(f.faces, p.title, size))) else 0;
        const title: Rect = .{ .x = tx, .y = seg.y, .w = tw, .h = seg.h };

        // Earlier steps go back; the rest take nothing.
        const item: Id = .of(id, @src(), p.index);
        const earlier = k < cur;
        if (earlier) {
            const i = try f.interact(item, seg, .{ .click = true, .focus = true });
            if (i.focused) try common.focusRing(f, seg, f.theme.radii.sm * s);
            if (common.activated(f, item, i) and form.go(f, p.id)) went = true;
        }
        try f.describe(.{
            .id = if (earlier) item else .none,
            .role = .list_item,
            .label = p.title,
            .bounds = seg,
            .selected = p.current,
            .disabled = k > cur,
            .invalid = p.error_count > 0,
            .busy = p.busy,
        });
        const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        node.description = if (p.error_count > 0)
            try std.fmt.allocPrint(f.arena, "{d} error{s}", .{ p.error_count, if (p.error_count == 1) "" else "s" })
        else if (p.busy) "Checking" else if (p.done) "Done" else "";

        const number = try std.fmt.allocPrint(f.arena, "{d}", .{k + 1});
        if (p.error_count > 0) {
            try icon.icon(f, circle, lucide.circle_alert, .{ .color = c.invalid });
        } else if (p.done or p.current) {
            try f.add(.{ .rect = .{ .rect = circle, .color = c.accent, .radius = .all(d / 2) } });
            if (p.done)
                try icon.icon(f, circle, lucide.check, .{ .size = 16, .weight = 1.25, .color = c.on_accent })
            else
                try label.draw(f, circle, number, .{ .@"align" = .center, .color = c.on_accent });
        } else {
            try f.add(.{ .border = .{ .rect = circle, .color = c.border, .width = line_w, .radius = .all(d / 2) } });
            try label.draw(f, circle, number, .{ .@"align" = .center });
        }
        try label.draw(f, title, p.title, .{ .color = if (p.error_count > 0) c.invalid else c.text });
        if (p.current) {
            const uy = @round(cy + size * 0.75);
            try f.add(.{ .line = .{ .from = .{ .x = tx, .y = uy }, .to = .{ .x = tx + tw, .y = uy }, .width = @round(2 * s), .color = c.accent } });
        }
        if (k + 1 < list.len) {
            const from = tx + tw + gap;
            const to = seg.x + seg.w - gap;
            if (to > from) try f.add(.{ .line = .{ .from = .{ .x = from, .y = @round(cy) }, .to = .{ .x = to, .y = @round(cy) }, .width = line_w, .color = if (p.done) c.accent else c.border } });
        }
    }
    return went;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;
const semantics = @import("../core/semantics.zig");
const Form = @import("form.zig").Form;

const Text = std.ArrayList(u8);
const Plan = enum { free, paid };
const Sign = struct { email: Text = .empty, plan: Plan = .paid, qty: f64 = 1, card: Text = .empty };
const F = Form(Sign);

fn paid(v: *const Sign) bool {
    return v.plan == .paid;
}

const sign_steps = [_]F.Step{
    F.step("account", "Account", &.{"email"}, null),
    F.step("plan", "Plan", &.{ "plan", "qty" }, null),
    F.step("billing", "Billing", &.{"card"}, paid),
    F.step("review", "Review", &.{}, null),
};
const sign_rules = [_]F.PathRules{
    F.rule("email", &.{.required}),
    F.rule("qty", &.{.range(1, 9)}),
    F.rule("card", &.{.required}),
};

const strip: Rect = .{ .x = 10, .y = 10, .w = 520, .h = 40 };

/// The indicator alone, then `navs` (true: Next, false: Back).
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    form: F = undefined,
    went: bool = false,

    fn init(s: *Scene) !void {
        s.* = .{};
        try s.t.init();
        s.form = try F.init(testing.allocator, .{}, .{ .rules = &sign_rules, .steps = &sign_steps });
        try s.form.values.email.appendSlice(s.form.gpa, "ada");
        try s.form.values.card.appendSlice(s.form.gpa, "4242");
    }

    fn deinit(s: *Scene) void {
        s.form.deinit();
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(540, 60, 1);
        s.went = try stepIndicator(&s.f, @src(), strip, &s.form, .{});
        try s.f.end();
    }

    /// Next from the first step to the third: Account and Plan done.
    fn toBilling(s: *Scene) !void {
        for (0..2) |_| {
            var f = try s.t.frame(540, 60, 1);
            try testing.expect(try s.form.next(&f));
            try f.end();
        }
    }
};

fn items(f: *const Ui.Frame) []const semantics.Node {
    const all = f.semantics.nodes.items;
    for (all, 0..) |n, k| if (n.role == .list) return all[k + 1 ..];
    return &.{};
}

test "#531: the indicator is a list of the visible steps: the current one selected, later ones disabled, done and errors described" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.toBilling();
    s.form.values.qty = 0; // Plan, left, wrong again
    try s.frame();
    const list = for (s.f.semantics.nodes.items) |n| {
        if (n.role == .list) break n;
    } else return error.NoList;
    try testing.expectEqualStrings("Steps", list.label);
    try testing.expectEqual(strip, list.bounds);
    const it = items(&s.f);
    try testing.expectEqual(4, it.len);
    for (it, [_][]const u8{ "Account", "Plan", "Billing", "Review" }) |n, title| {
        try testing.expectEqual(.list_item, n.role);
        try testing.expectEqualStrings(title, n.label);
    }
    try testing.expectEqualStrings("Done", it[0].description);
    try testing.expect(!it[0].state.invalid and !it[0].state.disabled);
    try testing.expectEqualStrings("1 error", it[1].description);
    try testing.expect(it[1].state.invalid);
    try testing.expect(it[2].state.selected and !it[2].state.disabled);
    try testing.expect(!it[3].state.selected and it[3].state.disabled);
    for (it[0..2]) |n| try testing.expect(!n.state.selected);
    // Free: Billing is hidden, its place gone.
    s.form.values.plan = .free;
    try s.frame();
    try testing.expectEqual(3, items(&s.f).len);
    try testing.expect(items(&s.f)[1].state.selected); // moved to Plan
}

test "#532: a step whose Next waits on an async check is busy" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.form.deinit();
    s.form = try F.init(testing.allocator, .{}, .{ .rules = &sign_rules, .steps = &sign_steps, .async_rules = &sign_async });
    try s.form.values.email.appendSlice(s.form.gpa, "ada");
    var f = try s.t.frame(540, 60, 1);
    try testing.expect(!try s.form.next(&f));
    try f.end();
    try s.frame();
    try testing.expect(items(&s.f)[0].state.busy);
    try testing.expectEqualStrings("Checking", items(&s.f)[0].description);
    try testing.expect(!items(&s.f)[1].state.busy);
    try testing.expect(try s.form.answer(&s.f, 7, .ok));
    try s.frame();
    try testing.expect(!items(&s.f)[0].state.busy);
}

fn startSeven(_: ?*anyopaque, _: *Ui.Frame, _: []const u8) anyerror!u32 {
    return 7;
}
const sign_async = [_]F.AsyncRule{F.asyncRule("email", startSeven, "Couldn't check.")};

test "#531: a step before the current one goes back when clicked or pressed; the current one and later ones take nothing" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.toBilling();
    try s.frame();
    const it = items(&s.f);
    const review = it[3].bounds;
    const current = it[2].bounds;
    const account = it[0].bounds;
    // A click a frame (input keeps one).
    t_ui.click(&s.t.ui, review.x + review.w / 2, review.y + review.h / 2);
    try s.frame();
    try testing.expect(!s.went);
    try testing.expectEqual(2, s.form.currentStep());
    t_ui.click(&s.t.ui, current.x + current.w / 2, current.y + current.h / 2);
    try s.frame();
    try testing.expect(!s.went);
    t_ui.click(&s.t.ui, account.x + account.w / 2, account.y + account.h / 2);
    try s.frame();
    try testing.expect(s.went);
    try testing.expectEqual(0, s.form.currentStep());
    try testing.expect(!s.form.submitted);
    // Keys: Tab to Plan (Account is current now: back to Billing first).
    var f = try s.t.frame(540, 60, 1);
    try testing.expect(s.form.go(&f, "billing"));
    try f.end();
    try s.frame();
    try testing.expectEqual(2, s.form.currentStep());
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(items(&s.f)[1].state.focused);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(s.went);
    try testing.expectEqual(1, s.form.currentStep());
}

test "#531: out of memory building the indicator comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var form = try F.init(gpa, .{}, .{ .rules = &sign_rules, .steps = &sign_steps });
            defer form.deinit();
            for (0..2) |_| {
                var f = try ui.begin(540, 60, 1);
                _ = try stepIndicator(&f, @src(), strip, &form, .{});
                _ = try form.next(&f);
                try f.end();
            }
        }
    }.run, .{});
}

test "golden: a step indicator (done, with an error, current, upcoming), dark, light and high contrast" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.toBilling();
    s.form.values.qty = 0;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "step_indicator_dark", "step_indicator_light", "step_indicator_high_contrast" }, 0..) |gname, k| {
        s.t.ui.theme = themes[k];
        var f = try s.t.frame(540, 60, 1);
        _ = try stepIndicator(&f, @src(), strip, &s.form, .{});
        const bm = try s.t.render(&f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
    }
}
